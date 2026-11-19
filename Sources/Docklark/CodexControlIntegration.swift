import AppKit
import Darwin
import Foundation
import SessionCore

/// Install two user-owned links. Preserve unrelated files, including dangling symlinks.
struct CodexControlInstallation {
    let launcher, skill: URL
    let executable, packagedSkill: URL

    static func current() throws -> Self {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let configured = ProcessInfo.processInfo.environment["CODEX_HOME"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
        guard let resource = Bundle.module.url(forResource: "docklark", withExtension: nil) else { throw WireError("Docklark skill resource is missing") }
        return Self(launcher: home.appendingPathComponent(".local/bin/docklark-cli"),
                    skill: (configured ?? home.appendingPathComponent(".codex")).appendingPathComponent("skills/docklark"),
                    executable: URL(fileURLWithPath: CodexControlWire.executable), packagedSkill: resource)
    }

    func install(previous: [String: String]) throws -> [String: String] {
        let fs = FileManager.default
        guard fs.isExecutableFile(atPath: executable.path), fs.isReadableFile(atPath: packagedSkill.appendingPathComponent("SKILL.md").path) else {
            throw WireError("Docklark CLI or skill resource is missing")
        }
        var links: [(url: URL, target: String, old: String?)] = []
        var installed: [String: String] = [:]
        for (url, source) in [(launcher, executable), (skill, packagedSkill)] {
            let target = source.standardizedFileURL.path
            installed[url.path] = target
            var info = stat()
            if lstat(url.path, &info) == 0 {
                let old = try? fs.destinationOfSymbolicLink(atPath: url.path)
                if old == target { continue }
                guard let old, old == previous[url.path] else { throw WireError("Existing file preserved: " + url.path) }
                links.append((url, target, old))
            } else if errno == ENOENT { links.append((url, target, nil)) }
            else { throw WireError("Cannot inspect " + url.path) }
        }
        var updated: [(url: URL, target: String, old: String?)] = []
        do {
            for link in links {
                try fs.createDirectory(at: link.url.deletingLastPathComponent(), withIntermediateDirectories: true)
                if let old = link.old { try replaceLink(link.url, expected: old, with: link.target) }
                else { try fs.createSymbolicLink(atPath: link.url.path, withDestinationPath: link.target) }
                updated.append(link)
            }
        } catch {
            for link in updated.reversed() where (try? fs.destinationOfSymbolicLink(atPath: link.url.path)) == link.target {
                if let old = link.old { try? replaceLink(link.url, expected: link.target, with: old) }
                else { try? fs.removeItem(at: link.url) }
            }
            throw error
        }
        return installed
    }
    private func replaceLink(_ url: URL, expected: String, with target: String) throws {
        let fs = FileManager.default
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".docklark-link-" + UUID().uuidString)
        try fs.createSymbolicLink(atPath: temporary.path, withDestinationPath: target)
        func swap() -> Bool { renameatx_np(AT_FDCWD, temporary.path, AT_FDCWD, url.path, UInt32(RENAME_SWAP)) == 0 }
        defer {
            if let link = try? fs.destinationOfSymbolicLink(atPath: temporary.path), link == expected || link == target {
                try? fs.removeItem(at: temporary)
            }
        }
        guard swap() else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        // Verify the item actually displaced, even if another installer changed it after preflight.
        guard (try? fs.destinationOfSymbolicLink(atPath: temporary.path)) == expected else {
            guard (try? fs.destinationOfSymbolicLink(atPath: url.path)) == target, swap() else {
                throw WireError("Concurrent installation change preserved at " + temporary.path)
            }
            throw WireError("Existing file preserved: " + url.path)
        }
    }
}

@MainActor
final class CodexControlIntegration {
    static let shared = CodexControlIntegration()
    private let enabledKey = "Docklark.CodexTabControl"
    private let linksKey = "Docklark.CodexTabControlLinks"
    private let defaults: UserDefaults
    private let installation: () throws -> CodexControlInstallation
    private let makeSocket: () -> CodexControlSocket
    private var socket: CodexControlSocket?
    private(set) var startupError: String?
    var enabled: Bool { socket != nil }

    init(defaults: UserDefaults = .standard, installation: @escaping () throws -> CodexControlInstallation = CodexControlInstallation.current,
         makeSocket: @escaping () -> CodexControlSocket = { CodexControlSocket(router: CodexControlRouter()) }) {
        self.defaults = defaults; self.installation = installation; self.makeSocket = makeSocket
    }
    func restore() {
        guard defaults.bool(forKey: enabledKey) else { return }
        do { try setEnabled(true) } catch { startupError = error.localizedDescription }
    }
    func setEnabled(_ value: Bool) throws {
        if !value { shutdown(); defaults.set(false, forKey: enabledKey); startupError = nil; return }
        guard socket == nil else { return }
        let installer = try installation()
        let next = makeSocket()
        try next.start()
        do {
            let links = try installer.install(previous: defaults.dictionary(forKey: linksKey) as? [String: String] ?? [:])
            defaults.set(links, forKey: linksKey)
        } catch { next.stop(); throw error }
        socket = next; startupError = nil
        defaults.set(true, forKey: enabledKey)
    }
    func shutdown() { socket?.stop(); socket = nil }
}
