#if DOCKLARK_LEGACY_CREDENTIAL_MIGRATION || DEBUG
import Foundation
import Security
import SessionCore

/// File-based macOS Keychains can ignore per-query UI flags. The legacy UI
/// switch is process-wide, so *all* our Security calls share this queue before
/// temporarily disabling interaction. SSH reads cannot enter that interval.
enum SystemKeychainAccess {
    private static let queue = DispatchQueue(label: "com.docklark.system-keychain-access", qos: .userInitiated)
    static func perform<T>(withoutUI: Bool = false, _ operation: () throws -> T) throws -> T {
        try queue.sync {
            guard withoutUI else { return try operation() }
            var previous = DarwinBoolean(true)
            guard SecKeychainGetUserInteractionAllowed(&previous) == errSecSuccess,
                  SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { throw AIError.storageUnavailable }
            let result = Result { try operation() }
            guard SecKeychainSetUserInteractionAllowed(previous.boolValue) == errSecSuccess else { throw AIError.storageUnavailable }
            return try result.get()
        }
    }
}

#endif
