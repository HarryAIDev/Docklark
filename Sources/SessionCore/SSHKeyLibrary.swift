import Foundation
import CSafeFiles
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// The portable key library knows no platform credential API. Production supplies encrypted storage.
public protocol SSHKeySecretStorage: Sendable {
    func privateKey(id: UUID) throws -> Data
    func savePrivateKey(id: UUID, name: String, data: Data, publicKey: String, passphrase: String, sourcePath: String) throws
    func removePrivateKey(id: UUID) throws
    func randomPassphrase() throws -> String
    func passphrase(id: UUID) throws -> String
    func validateMutation() throws
}

public final class SSHKeySecretStorageRegistry: @unchecked Sendable {
    private static let shared = SSHKeySecretStorageRegistry()
    private let lock = NSLock()
    private var storage: (any SSHKeySecretStorage)?
    public static func install(_ storage: any SSHKeySecretStorage) { shared.lock.lock(); defer { shared.lock.unlock() }; shared.storage = storage }
    static var current: (any SSHKeySecretStorage)? { shared.lock.lock(); defer { shared.lock.unlock() }; return shared.storage }
}

public struct SSHKeyRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public let fingerprint: String
    public let hasPrivateKey: Bool
    public let createdAt: Date
    public init(id: UUID, name: String, fingerprint: String, hasPrivateKey: Bool, createdAt: Date) {
        self.id = id; self.name = name; self.fingerprint = fingerprint; self.hasPrivateKey = hasPrivateKey; self.createdAt = createdAt
    }

    /// ssh-keygen escapes non-ASCII comments in the C locale, but leaves literal
    /// backslashes unchanged. Only the public key can disambiguate those comments.
    public func displayFingerprint(publicKey: String? = nil) -> String {
        let fallback = Self.singleLine(fingerprint)
        let fields = fingerprint.split(whereSeparator: \.isWhitespace)
        guard fields.count >= 3, let bits = Int(fields[0]), bits > 0,
              fields[1].hasPrefix("SHA256:"), fields[1].count > 7,
              let algorithm = fields.last, algorithm.count > 2, algorithm.first == "(", algorithm.last == ")",
              algorithm.dropFirst().dropLast().allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
              let publicKey else { return fallback }
        let line = publicKey.trimmingCharacters(in: .newlines)
        guard !line.contains("\n"), !line.contains("\r") else { return fallback }
        let parts = line.split(maxSplits: 2, whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])), blob.count >= 4 else { return fallback }
        let typeSize = blob.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard typeSize > 0, typeSize <= blob.count - 4,
              String(data: blob.dropFirst(4).prefix(Int(typeSize)), encoding: .utf8) == String(parts[0]) else { return fallback }
        let comment = parts.count == 3 ? Self.singleLine(String(parts[2])) : "no comment"
        return "\(fields[0]) \(fields[1]) \(comment) \(algorithm)"
    }

    private static func singleLine(_ text: String) -> String {
        text.unicodeScalars.map { scalar -> String in
            switch scalar.value {
            case 9: "\\t"
            case 10: "\\n"
            case 13: "\\r"
            case 0...31, 127...159, 0x2028...0x202E, 0x2066...0x2069:
                "\\u{\(String(scalar.value, radix: 16).uppercased())}"
            default: String(scalar)
            }
        }.joined()
    }
}

/// Keys are separate from connection JSON. Each key occupies an immutable UUID directory.
/// Secret input travels through ssh-keygen's stdin, never argv, environment, logs or metadata.
public struct SSHKeyLibrary: Sendable {
    public let directory: URL
    private let secrets: (any SSHKeySecretStorage)?
    public var usesEncryptedStorage: Bool { secrets != nil }
    public init(directory: URL, secrets: (any SSHKeySecretStorage)? = nil) { self.directory = directory; self.secrets = secrets }
    public static var standard: Self {
        Self(directory: DocklarkDataPaths.standard.keys, secrets: SSHKeySecretStorageRegistry.current)
    }
    public enum Algorithm: String, CaseIterable, Sendable {
        case ed25519, rsa3072, rsa4096, rsa2048, ecdsa256, ecdsa384, ecdsa521
        public var title: String {
            switch self {
            case .ed25519: L10n.text("ssh_key_library.ed25519_recommended")
            case .rsa3072: "RSA 3072"
            case .rsa4096: "RSA 4096"
            case .rsa2048: L10n.text("ssh_key_library.rsa_2048_compatibility")
            case .ecdsa256: "ECDSA 256"
            case .ecdsa384: "ECDSA 384"
            case .ecdsa521: "ECDSA 521"
            }
        }
        var arguments: [String] {
            switch self {
            case .ed25519: ["-t", "ed25519"]
            case .rsa2048: ["-t", "rsa", "-b", "2048"]
            case .rsa3072: ["-t", "rsa", "-b", "3072"]
            case .rsa4096: ["-t", "rsa", "-b", "4096"]
            case .ecdsa256: ["-t", "ecdsa", "-b", "256"]
            case .ecdsa384: ["-t", "ecdsa", "-b", "384"]
            case .ecdsa521: ["-t", "ecdsa", "-b", "521"]
            }
        }
    }
    private static func validateText(_ value: String, maximum: Int, allowEmpty: Bool = true) throws {
        guard (allowEmpty || !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty), value.utf8.count <= maximum,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw ConfigurationError(L10n.text("ssh_key_library.the_key_name_comment_or_passphrase_is_too_long"))
        }
    }
    public func privateKeyURL(_ record: SSHKeyRecord) -> URL { directory.appendingPathComponent(record.id.uuidString).appendingPathComponent(secrets == nil ? "key" : "key.pub") }
    private func folderURL(_ record: SSHKeyRecord) -> URL { directory.appendingPathComponent(record.id.uuidString) }
    public func records() throws -> [SSHKeyRecord] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        try requireDirectory(directory)
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { UUID(uuidString: $0.lastPathComponent) != nil }.map { folder in
                try requireDirectory(folder)
                let record = try JSONDecoder().decode(SSHKeyRecord.self, from: Self.readRegularFile(folder.appendingPathComponent("metadata.json"), maximumBytes: 16384))
                guard record.id.uuidString == folder.lastPathComponent else { throw ConfigurationError(L10n.text("ssh_key_library.key_metadata_does_not_match_its_directory_the_original")) }
                return record
            }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    public func publicKey(_ record: SSHKeyRecord) throws -> String {
        try requireDirectory(directory); try requireDirectory(folderURL(record))
        return String(decoding: try Self.readRegularFile(folderURL(record).appendingPathComponent("key.pub"), maximumBytes: 65536), as: UTF8.self)
    }
    public func privateKeyData(_ record: SSHKeyRecord) throws -> Data {
        guard record.hasPrivateKey else { throw ConfigurationError(L10n.text("ssh_key_library.this_entry_contains_only_a_public_key_and_cannot")) }
        if let secrets { return try secrets.privateKey(id: record.id) }
        try requireDirectory(directory); try requireDirectory(folderURL(record))
        return try Self.readRegularFile(privateKeyURL(record), maximumBytes: 1024 * 1024)
    }
    public func storedPassphrase(_ record: SSHKeyRecord) throws -> String? { try secrets?.passphrase(id: record.id) }
    public func generate(name: String, algorithm: Algorithm, comment: String, passphrase: String) throws -> SSHKeyRecord {
        try secrets?.validateMutation()
        try Self.validateText(name, maximum: 256, allowEmpty: false)
        try Self.validateText(comment, maximum: 1024)
        try Self.validateText(passphrase, maximum: 1022)
        var actualPassphrase = passphrase
        if let secrets, passphrase.isEmpty { actualPassphrase = try secrets.randomPassphrase() }
        return try install(name: name, privateKey: true, passphrase: actualPassphrase) { folder in
            let key = folder.appendingPathComponent("key")
            _ = try Self.runKeygen(["-q", "-a", "100"] + algorithm.arguments + ["-C", comment, "-f", key.path], input: actualPassphrase + "\n" + actualPassphrase + "\n")
        }
    }
    public func importKey(from source: URL, name: String, privateKey: Bool, passphrase: String = "") throws -> SSHKeyRecord {
        try secrets?.validateMutation()
        try Self.validateText(name, maximum: 256, allowEmpty: false)
        try Self.validateText(passphrase, maximum: 1022)
        let data = try Self.readRegularFile(source, maximumBytes: 1024 * 1024)
        if privateKey, secrets != nil {
            // Validate the existing source without creating another plaintext private-key file.
            let publicData = try Self.runKeygen(["-y", "-f", source.path], input: passphrase + "\n")
            guard try Self.readRegularFile(source, maximumBytes: 1024 * 1024) == data else { throw ConfigurationError("私钥文件在导入期间发生变化 / Private key changed during import") }
            return try install(name: name, privateKey: true, passphrase: passphrase, privateData: data) { folder in
                try publicData.write(to: folder.appendingPathComponent("key.pub"), options: .withoutOverwriting)
            }
        }
        return try install(name: name, privateKey: privateKey) { folder in
            let destination = folder.appendingPathComponent(privateKey ? "key" : "key.pub")
            try data.write(to: destination, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            if privateKey {
                let publicData = try Self.runKeygen(["-y", "-f", destination.path], input: passphrase + "\n")
                try publicData.write(to: folder.appendingPathComponent("key.pub"), options: .withoutOverwriting)
            } else {
                let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.contains("\n"), ["ssh-ed25519 ", "ssh-rsa ", "ecdsa-sha2-"].contains(where: text.hasPrefix) else {
                    throw ConfigurationError(L10n.text("ssh_key_library.select_a_single_line_openssh_public_key_export_rfc4716"))
                }
            }
        }
    }
    public func remove(_ record: SSHKeyRecord, referencedPaths: [String]) throws {
        try secrets?.validateMutation()
        try requireDirectory(directory); try requireDirectory(folderURL(record))
        let target = privateKeyURL(record).standardizedFileURL.resolvingSymlinksInPath().path
        guard !referencedPaths.contains(where: { !$0.isEmpty && URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path == target }) else {
            throw ConfigurationError(L10n.text("ssh_key_library.saved_connections_still_use_this_private_key_update_their"))
        }
        // Deletion cannot affect source files outside this UUID directory.
        try FileManager.default.removeItem(at: folderURL(record))
        if record.hasPrivateKey { try secrets?.removePrivateKey(id: record.id) }
    }
    private func install(name: String, privateKey: Bool, passphrase: String = "", privateData: Data? = nil, populate: (URL) throws -> Void) throws -> SSHKeyRecord {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try requireDirectory(directory)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let staging = directory.appendingPathComponent(".staging-" + UUID().uuidString)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }
        try populate(staging)
        let publicURL = staging.appendingPathComponent("key.pub")
        let fingerprint = String(decoding: try Self.runKeygen(["-l", "-E", "sha256", "-f", publicURL.path]), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fingerprint.isEmpty else { throw ConfigurationError(L10n.text("ssh_key_library.unable_to_verify_the_public_key_fingerprint_the_key")) }
        let record = SSHKeyRecord(id: UUID(), name: name, fingerprint: fingerprint, hasPrivateKey: privateKey, createdAt: Date())
        let metadata = staging.appendingPathComponent("metadata.json")
        try JSONEncoder().encode(record).write(to: metadata, options: .withoutOverwriting)
        if privateKey, let secrets {
            let keyURL = staging.appendingPathComponent("key")
            let data = try privateData ?? Self.readRegularFile(keyURL, maximumBytes: 1024 * 1024)
            try secrets.savePrivateKey(id: record.id, name: name, data: data, publicKey: String(decoding: Self.readRegularFile(publicURL, maximumBytes: 65536), as: UTF8.self), passphrase: passphrase, sourcePath: privateKeyURL(record).path)
            if manager.fileExists(atPath: keyURL.path) { try manager.removeItem(at: keyURL) }
        }
        for leaf in privateKey && secrets == nil ? ["key", "key.pub", "metadata.json"] : ["key.pub", "metadata.json"] {
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staging.appendingPathComponent(leaf).path)
        }
        do { try manager.moveItem(at: staging, to: folderURL(record)) }
        catch { if privateKey { try? secrets?.removePrivateKey(id: record.id) }; throw error }
        return record
    }
    private func requireDirectory(_ url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw ConfigurationError(L10n.text("ssh_key_library.the_key_directory_is_invalid_or_is_a_symbolic")) }
    }
    public static func readRegularFile(_ url: URL, maximumBytes: Int) throws -> Data {
        var size: Int64 = 0
        let fd = xs_open_read(url.path, &size)
        guard fd >= 0 else { throw ConfigurationError(L10n.text("ssh_key_library.unable_to_read_the_file_select_a_regular_file")) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        guard size > 0, size <= maximumBytes else { throw ConfigurationError(L10n.text("ssh_key_library.the_file_is_empty_or_exceeds_the_size_limit")) }
        let data = try file.read(upToCount: maximumBytes + 1) ?? Data()
        guard data.count <= maximumBytes else { throw ConfigurationError(L10n.text("ssh_key_library.the_file_grew_while_it_was_being_read_the")) }
        return data
    }
    /// Publish a mode-0600 file without overwriting another file or following a symlink.
    public static func exportData(_ data: Data, to url: URL) throws {
        let parent = xs_open_directory(url.deletingLastPathComponent().path)
        guard parent >= 0 else { throw ConfigurationError(L10n.text("ssh_key_library.unable_to_securely_open_the_export_folder_do_not")) }
        defer { close(parent) }
        let temporary = ".docklark-export-" + UUID().uuidString
        let fd = xs_create_at(parent, temporary)
        guard fd >= 0 else { throw ConfigurationError(L10n.text("ssh_key_library.unable_to_securely_create_the_export_file")) }
        defer { _ = xs_unlink_at(parent, temporary) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        try file.write(contentsOf: data); try file.synchronize(); try file.close()
        guard xs_publish_at(parent, temporary, url.lastPathComponent) == 0 else {
            throw ConfigurationError(L10n.text("ssh_key_library.export_incomplete_the_destination_exists_or_the_folder_is"))
        }
    }
    public static func runKeygen(_ arguments: [String], input: String = "") throws -> Data {
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        let executable = "/usr/bin/ssh-keygen"
        // RP_ALLOW_STDIN still prefers /dev/tty; the C helper creates a detached session.
        // Secrets are only in this bounded pipe, never in the argument/environment arrays.
        let args = ([executable] + arguments).map { $0.withCString { strdup($0) } }
        let env = ["PATH=/usr/bin:/bin", "LANG=C", "LC_ALL=C", "SSH_ASKPASS_REQUIRE=never"].map { $0.withCString { strdup($0) } }
        defer { args.forEach { free($0) }; env.forEach { free($0) } }
        guard args.allSatisfy({ $0 != nil }), env.allSatisfy({ $0 != nil }) else { throw ConfigurationError(L10n.text("ssh_key_library.unable_to_allocate_key_utility_arguments")) }
        try stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try stdin.fileHandleForWriting.close()
        let pid = (args + [nil]).withUnsafeBufferPointer { argv in
            (env + [nil]).withUnsafeBufferPointer { environment in
                xs_spawn_detached(executable, argv.baseAddress, environment.baseAddress,
                    stdin.fileHandleForReading.fileDescriptor, stdout.fileHandleForWriting.fileDescriptor,
                    stderr.fileHandleForWriting.fileDescriptor)
            }
        }
        try? stdin.fileHandleForReading.close()
        try? stderr.fileHandleForWriting.close(); try? stdout.fileHandleForWriting.close()
        guard pid > 0 else { throw ConfigurationError(L10n.text("ssh_key_library.unable_to_start_the_isolated_system_ssh_keygen_process")) }
        // Drain stderr separately so prompts can never become part of the derived public key.
        let errorDrain = DispatchGroup(); errorDrain.enter()
        DispatchQueue.global().async { _ = stderr.fileHandleForReading.readDataToEndOfFile(); errorDrain.leave() }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        let status = xs_wait_child(pid); errorDrain.wait()
        guard status == 0 else {
            throw ConfigurationError(L10n.text("ssh_key_library.ssh_keygen_did_not_complete_the_operation_exit_code", "\(status)"))
        }
        guard data.count <= 1024 * 1024 else { throw ConfigurationError(L10n.text("ssh_key_library.unexpected_output_from_the_key_utility")) }
        return data
    }
}
