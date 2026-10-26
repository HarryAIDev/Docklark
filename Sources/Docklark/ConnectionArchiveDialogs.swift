import AppKit
import SessionCore

/// Retained for the lifetime of the native save panel; never persists the checkbox or passphrase.
@MainActor
final class ConnectionExportOptions: NSObject, NSOpenSavePanelDelegate {
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 510, height: 42))
    let includePasswords = NSButton(checkboxWithTitle: L10n.text("connection_backup.include_passwords"), target: nil, action: nil)
    let passphrase = NSSecureTextField()
    let confirmation = NSSecureTextField()
    private let fields = NSStackView()
    private var accessoryHeight: NSLayoutConstraint!
    private weak var panel: NSSavePanel?
    private let selectedCount: Int

    init(panel: NSSavePanel, selectedCount: Int) {
        self.panel = panel; self.selectedCount = selectedCount
        super.init()
        view.translatesAutoresizingMaskIntoConstraints = false
        accessoryHeight = view.heightAnchor.constraint(equalToConstant: 42)
        includePasswords.target = self; includePasswords.action = #selector(changed)
        includePasswords.identifier = NSUserInterfaceItemIdentifier("Docklark.Export.IncludePasswords")
        passphrase.identifier = NSUserInterfaceItemIdentifier("Docklark.Export.Passphrase")
        confirmation.identifier = NSUserInterfaceItemIdentifier("Docklark.Export.Confirmation")
        passphrase.setAccessibilityLabel(L10n.text("connection_backup.passphrase"))
        confirmation.setAccessibilityLabel(L10n.text("connection_backup.confirm_passphrase"))
        let grid = NSGridView(views: [
            [NSTextField(labelWithString: L10n.text("connection_backup.passphrase")), passphrase],
            [NSTextField(labelWithString: L10n.text("connection_backup.confirm_passphrase")), confirmation]
        ])
        grid.rowSpacing = 10; grid.columnSpacing = 12
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
        grid.yPlacement = .center
        let note = NSTextField(wrappingLabelWithString: L10n.text("connection_backup.passphrase_note"))
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize); note.textColor = .secondaryLabelColor
        note.preferredMaxLayoutWidth = 486
        fields.orientation = .vertical; fields.alignment = .leading; fields.spacing = 10
        fields.addArrangedSubview(grid); fields.addArrangedSubview(note)
        for child in [includePasswords, fields] {
            child.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(child)
        }
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: 510), accessoryHeight,
            includePasswords.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            includePasswords.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            includePasswords.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -12),
            fields.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            fields.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            fields.topAnchor.constraint(equalTo: includePasswords.bottomAnchor, constant: 14),
            grid.widthAnchor.constraint(equalTo: fields.widthAnchor),
            grid.heightAnchor.constraint(equalToConstant: 58),
            note.widthAnchor.constraint(equalTo: fields.widthAnchor),
            passphrase.widthAnchor.constraint(greaterThanOrEqualToConstant: 270),
            passphrase.heightAnchor.constraint(equalToConstant: 24),
            confirmation.heightAnchor.constraint(equalToConstant: 24)
        ])
        panel.accessoryView = view; panel.delegate = self
        changed()
    }

    var isEncrypted: Bool { includePasswords.state == .on }
    func validatePassphrase() throws {
        guard isEncrypted else { return }
        guard !passphrase.stringValue.isEmpty else { throw ConnectionBackupError.emptyPassphrase }
        // The KDF uses UTF-8 bytes; Swift's canonically-equivalent String comparison is too broad.
        guard passphrase.stringValue.utf8.elementsEqual(confirmation.stringValue.utf8) else {
            throw ConfigurationError(L10n.text("connection_backup.passphrase_mismatch"))
        }
    }
    func panel(_ sender: Any, validate url: URL) throws { try validatePassphrase() }
    func clearSecrets() { passphrase.stringValue = ""; confirmation.stringValue = "" }

    @objc func changed() {
        panel?.accessoryView = nil
        fields.isHidden = !isEncrypted
        if !isEncrypted { clearSecrets() }
        accessoryHeight.constant = isEncrypted ? 166 : 42
        view.setFrameSize(NSSize(width: 510, height: isEncrypted ? 166 : 42))
        guard let panel else { return }
        let current = panel.nameFieldStringValue
        let base = current.isEmpty ? "Docklark-connections" : (current as NSString).deletingPathExtension
        panel.nameFieldStringValue = base + (isEncrypted ? ".docklark" : ".json")
        let scope = selectedCount == 0 ? L10n.text("connection_backup.export_all")
            : L10n.text("connection_backup.export_selected", String(selectedCount))
        panel.message = scope + "\n" + L10n.text(isEncrypted ? "connection_backup.encrypted_description" : "connection_backup.plain_description")
        // Reattach so the native save panel updates its accessory layout when expanded/collapsed.
        panel.accessoryView = view
    }
}

@MainActor
enum ConnectionImportDialogs {
    static func passphrase(retrying: Bool) -> String? {
        let alert = NSAlert()
        alert.messageText = L10n.text("connection_backup.unlock_title")
        alert.informativeText = L10n.text(retrying ? "connection_backup.cannot_decrypt" : "connection_backup.unlock_detail")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        field.placeholderString = L10n.text("connection_backup.passphrase")
        field.setAccessibilityLabel(L10n.text("connection_backup.passphrase"))
        alert.accessoryView = field
        alert.addButton(withTitle: L10n.text("connection_backup.unlock")); alert.addButton(withTitle: L10n.text("common.cancel"))
        alert.window.initialFirstResponder = field
        defer { field.stringValue = "" }
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return field.stringValue
    }
}
