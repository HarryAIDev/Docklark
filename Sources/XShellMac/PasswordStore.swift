import Foundation
import Security
import SessionCore

/// A transient edit result; deliberately not Codable and never written to catalog.json.
struct ConnectionEdit {
    let profile: ConnectionProfile
    let password: String?
    let connectAfterSave: Bool
    init(profile: ConnectionProfile, password: String?, connectAfterSave: Bool = false) {
        self.profile = profile; self.password = password; self.connectAfterSave = connectAfterSave
    }
}

@MainActor
protocol PasswordVault {
    func password(account: String) throws -> String?
    func save(_ password: String, account: String) throws
    func remove(account: String) throws
}

@MainActor
final class KeychainPasswords: PasswordVault {
    private let service = "com.docklark.ssh-password"
    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }
    private func failure(_ status: OSStatus) -> ConfigurationError {
        let detail = SecCopyErrorMessageString(status, nil) as String? ?? "系统错误 \(status)"
        return ConfigurationError("无法访问 macOS 钥匙串：\(detail)。请解锁登录钥匙串并允许 Docklark 访问；不会改为明文保存。")
    }
    func password(account: String) throws -> String? {
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw failure(status) }
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            throw ConfigurationError("钥匙串密码格式无效，请在编辑连接中重新输入密码。")
        }
        return value
    }
    func save(_ password: String, account: String) throws {
        try SSHPasswordPolicy.validate(password)
        let attributes: [String: Any] = [kSecValueData as String: Data(password.utf8)]
        var status = SecItemUpdate(query(account) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query(account)
            item[kSecValueData as String] = Data(password.utf8)
            item[kSecAttrLabel as String] = "Docklark SSH 密码"
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw failure(status) }
    }
    func remove(account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw failure(status) }
    }
}
