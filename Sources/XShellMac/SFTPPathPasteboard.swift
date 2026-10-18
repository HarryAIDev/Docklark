import AppKit
import SessionCore

enum SFTPPathPasteboard {
    static let type = NSPasteboard.PasteboardType("com.docklark.sftp.paths.v2")
    static func write(_ paths: [SFTPRemotePath], to pasteboard: NSPasteboard, remote: Bool) {
        pasteboard.clearContents()
        pasteboard.setString(paths.map(\.display).joined(separator: "\n"), forType: .string)
        if remote, let data = try? JSONEncoder().encode(paths) { pasteboard.setData(data, forType: type) }
    }
    static func singlePath(from pasteboard: NSPasteboard) -> SFTPRemotePath? {
        guard let data = pasteboard.data(forType: type), data.count <= 32_768,
              let paths = try? JSONDecoder().decode([SFTPRemotePath].self, from: data), paths.count == 1,
              let path = paths.first, path.isAbsolute,
              pasteboard.string(forType: .string).map({ Data($0.utf8) }) == Data(path.display.utf8) else { return nil }
        return path
    }
}

@MainActor
final class SFTPPathField: NSTextField {
    var onPastePath: ((SFTPRemotePath) -> Void)?
}

/// AppKit sends both menu Paste and Command-V to the shared field editor.
@MainActor
final class SFTPPathFieldEditor: NSTextView {
    weak var pathField: SFTPPathField?
    var pathPasteboard: NSPasteboard = .general
    override func paste(_ sender: Any?) {
        if let action = pathField?.onPastePath, let path = SFTPPathPasteboard.singlePath(from: pathPasteboard) { action(path) }
        else { super.paste(sender) }
    }
}
