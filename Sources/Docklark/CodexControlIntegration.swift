import AppKit
import Darwin
import Foundation
import SessionCore

/// All local clients use one launcher and the same bundled skill.
struct CodexControlInstallation {
    let launcher: URL
    let skills: [URL]
    let executable, packagedSkill: URL

    static func skillLocations(home: URL, codexHome: String?) -> [URL] {
        let configured = codexHome.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
        var locations = [(configured ?? home.appendingPathComponent(".codex")).appendingPathComponent("skills/docklark"),
                         home.appendingPathComponent(".agents/skills/docklark")]
        // Avoid creating a Google configuration tree on machines without a Gemini profile.
        if FileManager.default.fileExists(atPath: home.appendingPathComponent(".gemini").path) {
            locations.append(home.appendingPathComponent(".gemini/config/skills/docklark"))
        }
        var seen = Set<String>()
        return locations.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    static func current() throws -> Self {
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard let resource = Bundle.module.url(forResource: "docklark", withExtension: nil) else { throw WireError("Docklark skill resource is missing") }
        return Self(launcher: home.appendingPathComponent(".local/bin/docklark-cli"),
                    skills: skillLocations(home: home, codexHome: ProcessInfo.processInfo.environment["CODEX_HOME"]),
                    executable: URL(fileURLWithPath: CodexControlWire.executable), packagedSkill: resource)
    }

    struct Report {
        var links: [String: String] = [:]
        var warnings: [String] = []
    }

    func install(previous: [String: String]) throws -> Report {
        let fs = FileManager.default
        guard fs.isExecutableFile(atPath: executable.path), fs.isReadableFile(atPath: packagedSkill.appendingPathComponent("SKILL.md").path) else {
            throw WireError("Docklark CLI or skill resource is missing")
        }
        func link(_ url: URL, to target: String) throws -> String? {
            var info = stat()
            if lstat(url.path, &info) == 0 {
                let old = try? fs.destinationOfSymbolicLink(atPath: url.path)
                if old == target { return old }
                guard let old, old == previous[url.path] else { throw WireError("Existing file preserved: " + url.path) }
                try replaceLink(url, expected: old, with: target)
                return old
            }
            guard errno == ENOENT else { throw WireError("Cannot inspect " + url.path) }
            try fs.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fs.createSymbolicLink(atPath: url.path, withDestinationPath: target)
            return nil
        }
        let binary = executable.standardizedFileURL.path, resource = packagedSkill.standardizedFileURL.path
        let oldLauncher = try link(launcher, to: binary)
        var report = Report()
        // An unrelated file in one client's directory must not disable the other clients.
        for skill in skills {
            do {
                _ = try link(skill, to: resource)
                report.links[skill.path] = resource
            } catch {
                report.warnings.append(error.localizedDescription)
            }
        }
        guard !report.links.isEmpty else {
            if oldLauncher != binary, (try? fs.destinationOfSymbolicLink(atPath: launcher.path)) == binary {
                if let oldLauncher { try? replaceLink(launcher, expected: binary, with: oldLauncher) }
                else { try? fs.removeItem(at: launcher) }
            }
            throw WireError(report.warnings.joined(separator: "\n"))
        }
        report.links[launcher.path] = binary
        return report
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
    // Keep the original keys so upgrading an enabled installation installs new skill links.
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
            let report = try installer.install(previous: defaults.dictionary(forKey: linksKey) as? [String: String] ?? [:])
            defaults.set(report.links, forKey: linksKey)
            startupError = report.warnings.isEmpty ? nil : toolText("部分技能未安装", "Some skills were skipped") + "\n" + report.warnings.joined(separator: "\n")
        } catch { next.stop(); throw error }
        socket = next
        defaults.set(true, forKey: enabledKey)
    }
    func shutdown() { socket?.stop(); socket = nil }
}
