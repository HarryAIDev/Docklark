import Foundation

/// Shared path policy for the private session bridge and OpenSSH multiplexing.
/// Validates names only; SessionBridge creates the directory exclusively with mode 0700.
public enum SSHControlPath {
    // Darwin sockaddr_un.sun_path has 104 bytes, including the terminating NUL.
    // OpenSSH muxserver_listen appends "." plus 16 random bytes before bind().
    public static let maximumPathBytes = 104 - 1 - 17

    public static func sessionDirectory(id: UUID = UUID()) -> URL {
        URL(fileURLWithPath: sessionDirectoryPath(id: id), isDirectory: true)
    }

    /// Keep the spelling passed to OpenSSH independent of Foundation URL aliases.
    public static func sessionDirectoryPath(id: UUID = UUID()) -> String {
        // Keep all UUID bits; remove only separators. Do not use the potentially
        // long macOS TMPDIR or resolve /tmp into /private/tmp.
        let token = id.uuidString.replacingOccurrences(of: "-", with: "")
        return "/tmp/docklark-\(token)"
    }

    public static func isSafeForMultiplexing(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/-")
        return path.utf8.count <= maximumPathBytes &&
            parts.count == 4 && parts[0].isEmpty && parts[1] == "tmp" &&
            parts[2].hasPrefix("docklark-") && parts[2].count > "docklark-".count &&
            !parts[3].isEmpty && path.unicodeScalars.allSatisfy(allowed.contains)
    }
}
