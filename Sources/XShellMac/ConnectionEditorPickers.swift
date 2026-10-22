import AppKit
import SessionCore

@MainActor
final class ConnectionFolderPicker: NSPopUpButton, NSMenuDelegate {
    private let store: CatalogStore
    private(set) var selectedPath: String
    var requestFolder: (String, String) -> String? = { requestConnectionFolder($0, value: $1) }

    init(store: CatalogStore, selected: String) {
        self.store = store; selectedPath = selected
        super.init(frame: .zero, pullsDown: false)
        identifier = NSUserInterfaceItemIdentifier("Docklark.Connection.Folder")
        setAccessibilityLabel(L10n.text("common.folder"))
        target = self; action = #selector(selectionChanged)
        menu?.delegate = self
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: CatalogStore.changed, object: store)
        refresh()
    }
    required init?(coder: NSCoder) { fatalError("Use init(store:selected:)") }

    @objc func refresh() {
        removeAllItems()
        let paths = Set(store.value.allConnectionFolders + [selectedPath])
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        for path in paths {
            // NSMenuItem preserves distinct identities even when translated titles match.
            let item = NSMenuItem(title: ConnectionFolder.displayPath(path), action: nil, keyEquivalent: "")
            item.representedObject = path; item.toolTip = ConnectionFolder.displayPath(path); menu?.addItem(item)
        }
        menu?.addItem(.separator())
        menu?.addItem(ActionMenuItem(L10n.text("connection_editor.new_folder")) { [weak self] in self?.requestCreation() })
        select(itemArray.first { $0.representedObject as? String == selectedPath })
    }
    func menuNeedsUpdate(_ menu: NSMenu) { refresh() }
    @objc func selectionChanged() {
        if let path = selectedItem?.representedObject as? String { selectedPath = path }
    }
    private func requestCreation() {
        refresh() // The action item is never the selected directory, including on cancel.
        let initial = selectedPath == "默认" ? L10n.text("connection_editor.folder_name")
            : selectedPath + "/" + L10n.text("connection_editor.folder_name")
        guard let path = requestFolder(L10n.text("connection_editor.new_folder"), initial) else { return }
        _ = createFolder(path)
    }
    @discardableResult
    func createFolder(_ path: String) -> Bool {
        let path = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard store.modify({ try $0.addConnectionFolder(path) }) else { refresh(); return false }
        selectedPath = path; refresh(); return true
    }
}

@MainActor
final class ConnectionPrivateKeyPicker: NSPopUpButton, NSMenuDelegate {
    let library: SSHKeyLibrary
    private(set) var selectedPath: String
    private var records: [String: SSHKeyRecord] = [:]
    var reportError: (String, String) -> Void = { message($0, $1) }

    init(library: SSHKeyLibrary, selected: String) {
        self.library = library; selectedPath = selected
        super.init(frame: .zero, pullsDown: false)
        identifier = NSUserInterfaceItemIdentifier("Docklark.Connection.PrivateKey")
        setAccessibilityLabel(L10n.text("common.private_key"))
        target = self; action = #selector(selectionChanged)
        menu?.delegate = self; menu?.autoenablesItems = false
        refresh()
    }
    required init?(coder: NSCoder) { fatalError("Use init(library:selected:)") }

    func refresh() {
        removeAllItems(); records = [:]
        let placeholder = NSMenuItem(title: L10n.text("connection_editor.choose_private_key"), action: nil, keyEquivalent: "")
        placeholder.representedObject = ""; placeholder.isEnabled = false; menu?.addItem(placeholder)
        do {
            let keys = try library.records().filter(\.hasPrivateKey)
            let counts = Dictionary(grouping: keys, by: \.name)
            for key in keys {
                let path = library.privateKeyURL(key).path
                records[path] = key
                let title = counts[key.name]!.count > 1 ? "\(key.name) [\(key.id.uuidString.prefix(8))]" : key.name
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.representedObject = path
                item.toolTip = path + "\n" + key.displayFingerprint(publicKey: try? library.publicKey(key))
                menu?.addItem(item)
            }
            if keys.isEmpty {
                let empty = NSMenuItem(title: L10n.text("connection_editor.no_private_keys"), action: nil, keyEquivalent: "")
                empty.isEnabled = false; menu?.addItem(empty)
            }
        } catch {
            let failure = NSMenuItem(title: L10n.text("ssh_key_manager_controller.unable_to_read_key_library"), action: nil, keyEquivalent: "")
            failure.isEnabled = false; failure.toolTip = error.localizedDescription; menu?.addItem(failure)
        }
        if !selectedPath.isEmpty, records[selectedPath] == nil {
            let title = L10n.text("connection_editor.local_key", URL(fileURLWithPath: selectedPath).lastPathComponent)
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.representedObject = selectedPath; item.toolTip = selectedPath; menu?.addItem(item)
        }
        select(itemArray.first { $0.representedObject as? String == selectedPath })
        toolTip = selectedItem?.toolTip
    }
    func menuNeedsUpdate(_ menu: NSMenu) { refresh() }
    func selectPath(_ path: String) { selectedPath = path; refresh() }
    @objc func selectionChanged() {
        guard let path = selectedItem?.representedObject as? String else { return }
        if let record = records[path] {
            do { _ = try library.privateKeyData(record) }
            catch {
                refresh()
                reportError(L10n.text("ssh_key_manager_controller.unable_to_use_private_key"), error.localizedDescription)
                return
            }
        }
        selectedPath = path; toolTip = selectedItem?.toolTip
    }
}
