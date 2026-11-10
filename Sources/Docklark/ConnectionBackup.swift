import Foundation
import CryptoKit
import CommonCrypto
import Security
import SessionCore

struct ConnectionBackupPassword: Codable, Sendable {
    let connectionID: UUID
    let value: String
}

/// Encoded only in memory, then encrypted before any file is created.
struct ConnectionBackupContents: Codable, Sendable {
    let archive: ConnectionArchive
    var passwords: [ConnectionBackupPassword] = []
    var privateKeys: [VaultPrivateKey]?
    var keyBindings: [String: UUID]?
    var aiProviders: [AIProviderConfiguration]?
    var aiSecrets: [String: Data]?
    var aiDefaultProviderID: UUID?

    func validate() throws {
        try archive.validate()
        let ids = Set(archive.connections.map(\.id))
        guard passwords.count <= ids.count,
              Set(passwords.map(\.connectionID)).count == passwords.count,
              passwords.allSatisfy({ ids.contains($0.connectionID) }) else {
            throw ConnectionBackupError.invalidContents
        }
        try passwords.forEach { try SSHPasswordPolicy.validate($0.value) }
        let keys = privateKeys ?? [], bindings = keyBindings ?? [:], providers = aiProviders ?? []
        guard keys.count <= 4096, Set(keys.map(\.id)).count == keys.count,
              bindings.count <= ids.count,
              Set(bindings.keys.compactMap(UUID.init(uuidString:))).count == bindings.count,
              bindings.allSatisfy({ binding in UUID(uuidString: binding.key).map(ids.contains) == true && keys.contains { $0.id == binding.value } }),
              Set(providers.map(\.id)).count == providers.count,
              Set(providers.map(\.secretReference)).count == providers.count,
              aiSecrets?[AISecretPolicy.historyAccount] == nil else { throw ConnectionBackupError.invalidContents }
        try keys.forEach { try $0.validate() }
        var ai = AIConfigurationFile(); ai.providers = providers; ai.defaultProviderID = aiDefaultProviderID; try ai.validate()
        let allowed = Set(providers.flatMap { [$0.secretReference.uuidString, "google-oauth-client-" + $0.id.uuidString, "google-oauth-session-" + $0.id.uuidString] })
        guard (aiSecrets ?? [:]).allSatisfy({ allowed.contains($0.key) && $0.value.count <= 256 * 1024 }) else { throw ConnectionBackupError.invalidContents }
    }
}

struct ConnectionExportSnapshot: Sendable {
    let contents: ConnectionBackupContents
    let missingPasswordCount: Int
}

enum ConnectionBackupError: Error, LocalizedError {
    case invalidFormat, invalidContents, cannotDecrypt, emptyPassphrase, tooLarge, cryptoFailure
    var errorDescription: String? {
        switch self {
        case .invalidFormat: L10n.text("connection_backup.invalid_format")
        case .invalidContents: L10n.text("connection_backup.invalid_contents")
        case .cannotDecrypt: L10n.text("connection_backup.cannot_decrypt")
        case .emptyPassphrase: L10n.text("connection_backup.empty_passphrase")
        case .tooLarge: L10n.text("connection_backup.too_large")
        case .cryptoFailure: L10n.text("connection_backup.crypto_failure")
        }
    }
}

/// v1: magic | version(1) | KDF(1) | iterations(4, big endian) | salt(16) |
/// nonce(12) | ciphertext | tag(16). The entire header is authenticated as AAD.
/// v1 accepts one fixed suite, so untrusted files cannot select expensive KDF parameters.
enum EncryptedConnectionArchive {
    static let maximumBytes = 8 * 1024 * 1024
    static let maximumImportBytes = 64 * 1024 * 1024
    static let magic = Data("Docklark.connection-backup\0".utf8)
    static let iterations: UInt32 = 600_000
    static let headerSize = magic.count + 6 + 16 + 12

    static func isEncrypted(_ data: Data) -> Bool { data.starts(with: magic) }

    static func seal(_ contents: ConnectionBackupContents, passphrase: String, version: UInt8 = 1) throws -> Data {
        guard !passphrase.isEmpty else { throw ConnectionBackupError.emptyPassphrase }
        guard version == 1 || version == 2 else { throw ConnectionBackupError.invalidFormat }
        guard version == 2 || (contents.privateKeys == nil && contents.aiProviders == nil && contents.keyBindings == nil && contents.aiSecrets == nil) else { throw ConnectionBackupError.invalidContents }
        try contents.validate()
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        let plaintext = try encoder.encode(contents)
        let limit = version == 1 ? maximumBytes : maximumImportBytes
        guard plaintext.count <= limit - headerSize - 16 else { throw ConnectionBackupError.tooLarge }
        let salt = try randomBytes(count: 16)
        let nonce = try AES.GCM.Nonce(data: randomBytes(count: 12))
        var header = magic
        header.append(contentsOf: [version, 1])
        header.append(contentsOf: (0..<4).reversed().map { UInt8(truncatingIfNeeded: iterations >> ($0 * 8)) })
        header.append(salt); nonce.withUnsafeBytes { header.append(contentsOf: $0) }
        let key = try deriveKey(passphrase: passphrase, salt: salt)
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: header)
        return header + sealed.ciphertext + sealed.tag
    }

    static func open(_ data: Data, passphrase: String) throws -> ConnectionBackupContents {
        guard !passphrase.isEmpty else { throw ConnectionBackupError.emptyPassphrase }
        guard data.count <= maximumImportBytes else { throw ConnectionBackupError.tooLarge }
        guard data.count > headerSize + 16, isEncrypted(data),
              (data[magic.count] == 1 || data[magic.count] == 2), data[magic.count + 1] == 1 else { throw ConnectionBackupError.invalidFormat }
        if data[magic.count] == 1 && data.count > maximumBytes { throw ConnectionBackupError.tooLarge }
        let rounds = data[(magic.count + 2)..<(magic.count + 6)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard rounds == iterations else { throw ConnectionBackupError.invalidFormat }
        let saltStart = magic.count + 6
        let salt = Data(data[saltStart..<(saltStart + 16)])
        let nonce = try AES.GCM.Nonce(data: data[(saltStart + 16)..<headerSize])
        let key = try deriveKey(passphrase: passphrase, salt: salt)
        let plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: data[headerSize..<(data.count - 16)], tag: data.suffix(16))
            plaintext = try AES.GCM.open(box, using: key, authenticating: data.prefix(headerSize))
        } catch { throw ConnectionBackupError.cannotDecrypt }
        do {
            let contents = try PropertyListDecoder().decode(ConnectionBackupContents.self, from: plaintext)
            if data[magic.count] == 1, contents.privateKeys != nil || contents.keyBindings != nil || contents.aiProviders != nil || contents.aiSecrets != nil { throw ConnectionBackupError.invalidContents }
            try contents.validate()
            return contents
        } catch { throw ConnectionBackupError.invalidContents }
    }

    private static func randomBytes(count: Int) throws -> Data {
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw ConnectionBackupError.cryptoFailure }
        return data
    }

    static func deriveKey(passphrase: String, salt: Data) throws -> SymmetricKey {
        // Use explicit UTF-8 lengths: embedded NUL and non-ASCII characters must not be truncated.
        var password = Array(passphrase.utf8), key = [UInt8](repeating: 0, count: 32)
        defer {
            _ = password.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) }
            _ = key.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) }
        }
        let count = password.count
        let status = password.withUnsafeBytes { bytes in
            salt.withUnsafeBytes { saltBytes in
                key.withUnsafeMutableBytes { keyBytes in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), bytes.baseAddress!.assumingMemoryBound(to: CChar.self),
                        count, saltBytes.baseAddress!.assumingMemoryBound(to: UInt8.self), salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations,
                        keyBytes.baseAddress!.assumingMemoryBound(to: UInt8.self), 32)
                }
            }
        }
        guard status == kCCSuccess else { throw ConnectionBackupError.cryptoFailure }
        return SymmetricKey(data: key)
    }
}
