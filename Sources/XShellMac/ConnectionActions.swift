import AppKit
import SessionCore

/// Connection actions shared by the catalog manager and favorite shortcuts.
/// Menus capture IDs, never a table selection or an active terminal session.
@MainActor
final class ConnectionActions {
    private let store: CatalogStore
    private let canPerform: () -> Bool
    private let onConnect: (ConnectionProfile) -> Void
    var presentEditor: (ConnectionProfile, Bool) -> ConnectionEdit?
    var chooseFolder: (String) -> String? = {
        requestConnectionFolder(L10n.text("catalog_manager_controller.move_selected_connections_to_folder"), value: $0)
    }
    var confirmDeletion: (Int) -> Bool = {
        confirm(L10n.plural("catalog_manager_controller.delete_selected_entries", count: $0),
                L10n.text("catalog_manager_controller.open_sessions_will_stay_connected_deleting_a_connection_removes"),
                accept: L10n.text("common.delete"))
    }
    var confirmMultipleConnections: (Int) -> Bool = {
        confirm(L10n.plural("catalog_manager_controller.connect_to_selected_hosts", count: $0),
                L10n.text("catalog_manager_controller.each_connection_opens_in_its_own_ssh_tab_input"),
                accept: L10n.text("common.connect"))
    }

    init(store: CatalogStore, colors: TerminalColorSettings = .shared,
         canPerform: @escaping () -> Bool, onConnect: @escaping (ConnectionProfile) -> Void) {
        self.store = store; self.canPerform = canPerform; self.onConnect = onConnect
        presentEditor = { profile, requiresPassword in
            ConnectionEditorController(existing: profile, colors: colors, groups: store.value.allConnectionFolders,
                keyReferences: store.value.connections.map(\.identityFile), requiresPassword: requiresPassword).run()
        }
    }
    private func profiles(_ ids: Set<UUID>) -> [ConnectionProfile] {
        guard canPerform() else { return [] }
        return store.value.connections.filter { ids.contains($0.id) }
    }
    func menu(for ids: Set<UUID>, defaultFolder: String? = nil) -> NSMenu {
        let menu = NSMenu(); populate(menu, ids: ids, defaultFolder: defaultFolder); return menu
    }
    func populate(_ menu: NSMenu, ids: Set<UUID>, defaultFolder: String? = nil) {
        menu.removeAllItems(); menu.autoenablesItems = false
        let values = profiles(ids), singleID = values.count == 1 ? values.first?.id : nil
        let favorite = !values.allSatisfy(\.favorite)
        func add(_ key: String, enabled: Bool, action: @escaping () -> Void) {
            let item = ActionMenuItem(L10n.text(key), action: action); item.isEnabled = enabled; menu.addItem(item)
        }
        add("common.connect", enabled: !values.isEmpty) { [weak self] in self?.connect(ids) }
        add("catalog_manager_controller.properties_2", enabled: singleID != nil) { [weak self] in
            if let singleID { _ = self?.edit(singleID) }
        }
        add("catalog_manager_controller.duplicate", enabled: singleID != nil) { [weak self] in
            if let singleID { _ = self?.duplicate(singleID) }
        }
        add(favorite ? "catalog_manager_controller.add_to_favorites" : "catalog_manager_controller.remove_from_favorites",
            enabled: !values.isEmpty) { [weak self] in self?.setFavorite(favorite, ids: ids) }
        add("common.delete_2", enabled: !values.isEmpty) { [weak self] in _ = self?.remove(ids) }
        add("catalog_manager_controller.move_to_folder", enabled: !values.isEmpty) { [weak self] in
            self?.move(ids, defaultFolder: defaultFolder)
        }
    }
    func connect(_ ids: Set<UUID>) {
        let count = profiles(ids).count
        guard count > 0, count == 1 || confirmMultipleConnections(count) else { return }
        for profile in profiles(ids) { if canPerform() { onConnect(profile) } }
    }
    @discardableResult
    func edit(_ id: UUID) -> Task<Void, Never>? {
        guard let source = profiles([id]).first, let edit = presentEditor(source, false) else { return nil }
        return save(edit, source: source)
    }
    @discardableResult
    func duplicate(_ id: UUID) -> Task<Void, Never>? {
        guard let source = profiles([id]).first else { return nil }
        var copy = source; copy.id = UUID(); copy.name = String(copy.name.prefix(60)) + L10n.text("common.copy_2"); copy.modifiedAt = Date()
        // The new UUID has no credential. Match the manager's existing re-entry requirement.
        guard let edit = presentEditor(copy, true) else { return nil }
        return save(edit, source: source)
    }
    private func save(_ edit: ConnectionEdit, source: ConnectionProfile) -> Task<Void, Never> {
        Task { [weak self] in
            guard let self else { return }
            let saved = await store.upsert(edit, ifCurrent: { self.profiles([source.id]).first == source })
            if saved, canPerform(), edit.connectAfterSave { onConnect(edit.profile) }
        }
    }
    func setFavorite(_ favorite: Bool, ids: Set<UUID>) {
        let existing = Set(profiles(ids).filter { $0.favorite != favorite }.map(\.id))
        guard !existing.isEmpty else { return }
        store.modify { catalog in
            for index in catalog.connections.indices where existing.contains(catalog.connections[index].id) {
                catalog.connections[index].favorite = favorite; catalog.connections[index].modifiedAt = Date()
            }
        }
    }
    @discardableResult
    func remove(_ ids: Set<UUID>) -> Task<Void, Never>? {
        let existing = Set(profiles(ids).map(\.id))
        guard !existing.isEmpty, confirmDeletion(existing.count) else { return nil }
        return Task { [weak self] in
            guard let self else { return }
            await store.modifyConnections(ifCurrent: { !self.profiles(existing).isEmpty }) { catalog in
                catalog.connections.removeAll { existing.contains($0.id) }
            }
        }
    }
    func move(_ ids: Set<UUID>, defaultFolder: String? = nil) {
        let values = profiles(ids); guard !values.isEmpty else { return }
        let initial = defaultFolder ?? (values.count == 1 ? values[0].group : "默认")
        guard let destination = chooseFolder(initial) else { return }
        let existing = Set(profiles(ids).map(\.id)); guard !existing.isEmpty else { return }
        store.modify { try $0.moveConnections(existing, to: destination) }
    }
}

@MainActor
func requestConnectionFolder(_ title: String, value: String) -> String? {
    let field = NSTextField(string: value); field.frame.size = NSSize(width: 420, height: 26)
    let alert = NSAlert(); alert.messageText = title; alert.accessoryView = field
    alert.informativeText = L10n.text("catalog_manager_controller.separate_folders_with_for_example_production_aws")
    alert.addButton(withTitle: L10n.text("common.ok")); alert.addButton(withTitle: L10n.text("common.cancel")); alert.window.initialFirstResponder = field
    return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
}
