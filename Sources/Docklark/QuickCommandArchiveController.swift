import AppKit
import SessionCore
import UniformTypeIdentifiers

@MainActor
final class QuickCommandArchiveController {
    let store: CatalogStore
    private let canPerform: () -> Bool
    private(set) var task: Task<Void, Never>?
    var onWorkingChanged: (Bool) -> Void = { _ in }
    var onImported: ([UUID]) -> Void = { _ in }
    var reportResult: (String, String) -> Void = { message($0, $1) }
    var chooseImportURL: () -> URL? = {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.title = L10n.text("command_archive.import")
        panel.message = L10n.text("command_archive.import_description")
        return panel.runModal() == .OK ? panel.url : nil
    }
    var chooseExportURL: (Int, Int) -> URL? = { count, skipped in
        let panel = NSSavePanel(); panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Docklark-commands.json"; panel.canCreateDirectories = true
        panel.title = L10n.text("command_archive.export")
        panel.message = L10n.text("command_archive.export_description", String(count), String(skipped))
        return panel.runModal() == .OK ? panel.url : nil
    }

    init(store: CatalogStore, canPerform: @escaping () -> Bool) {
        self.store = store; self.canPerform = canPerform
    }

    func cancel() { task?.cancel() }

    func importCommands() {
        guard task == nil, canPerform(), let url = chooseImportURL() else { return }
        run(failureTitle: L10n.text("command_archive.import_failed")) { [self] in
            let archive = try await Task.detached(priority: .userInitiated) {
                try QuickCommandArchive.decode(SSHKeyLibrary.readRegularFile(url, maximumBytes: QuickCommandArchive.maximumBytes))
            }.value
            try checkCurrent()
            var result: QuickCommandImportResult?
            guard store.modify({ catalog in
                let merged = try archive.appending(to: catalog)
                catalog = merged.catalog; result = merged
            }), let result else { return }
            onImported(result.importedIDs)
            reportResult(L10n.text("command_archive.import_finished"),
                         L10n.text("command_archive.import_result", String(result.importedIDs.count), String(result.skippedCount)))
        }
    }

    func exportCommands() {
        guard task == nil, canPerform() else { return }
        let archive = QuickCommandArchive(catalog: store.value)
        let skipped = store.value.commands.count - archive.commands.count
        guard let url = chooseExportURL(archive.commands.count, skipped) else { return }
        run(failureTitle: L10n.text("common.export_failed")) { [self] in
            let data = try await Task.detached(priority: .userInitiated) { try archive.encoded() }.value
            try checkCurrent()
            try data.write(to: url, options: .atomic)
            reportResult(L10n.text("command_archive.export_finished"),
                         L10n.text("command_archive.export_result", String(archive.commands.count), String(skipped)))
        }
    }

    private func checkCurrent() throws {
        try Task.checkCancellation()
        guard canPerform() else { throw CancellationError() }
    }

    private func run(failureTitle: String, _ work: @escaping @MainActor () async throws -> Void) {
        guard task == nil, canPerform() else { return }
        onWorkingChanged(true)
        task = Task { [self] in
            defer { task = nil; onWorkingChanged(false) }
            do { try await work() }
            catch is CancellationError {}
            catch { if canPerform() { reportResult(failureTitle, error.localizedDescription) } }
        }
    }
}
