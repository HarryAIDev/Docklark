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

    func validate() throws {
        try archive.validate()
        let ids = Set(archive.connections.map(\.id))
        guard passwords.count <= ids.count,
              Set(passwords.map(\.connectionID)).count == passwords.count,
              passwords.allSatisfy({ ids.contains($0.connectionID) }) else {
            throw ConnectionBackupError.invalidContents
        }
        try passwords.forEach { try SSHPasswordPolicy.validate($0.value) }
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
    static let magic = Data("Docklark.connection-backup\0".utf8)
    static let iterations: UInt32 = 600_000
    static let headerSize = magic.count + 6 + 16 + 12

    static func isEncrypted(_ data: Data) -> Bool { data.starts(with: magic) }

    static func seal(_ contents: ConnectionBackupContents, passphrase: String) throws -> Data {
        guard !passphrase.isEmpty else { throw ConnectionBackupError.emptyPassphrase }
        try contents.validate()
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        let plaintext = try encoder.encode(contents)
        guard plaintext.count <= maximumBytes - headerSize - 16 else { throw ConnectionBackupError.tooLarge }
        let salt = try randomBytes(count: 16)
        let nonce = try AES.GCM.Nonce(data: randomBytes(count: 12))
        var header = magic
        header.append(contentsOf: [1, 1])
        header.append(contentsOf: (0..<4).reversed().map { UInt8(truncatingIfNeeded: iterations >> ($0 * 8)) })
        header.append(salt); nonce.withUnsafeBytes { header.append(contentsOf: $0) }
        let key = try deriveKey(passphrase: passphrase, salt: salt)
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: header)
        return header + sealed.ciphertext + sealed.tag
    }

    static func open(_ data: Data, passphrase: String) throws -> ConnectionBackupContents {
        guard !passphrase.isEmpty else { throw ConnectionBackupError.emptyPassphrase }
        guard data.count <= maximumBytes else { throw ConnectionBackupError.tooLarge }
        guard data.count > headerSize + 16, isEncrypted(data),
              data[magic.count] == 1, data[magic.count + 1] == 1 else { throw ConnectionBackupError.invalidFormat }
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

    private static func deriveKey(passphrase: String, salt: Data) throws -> SymmetricKey {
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
