#if DEBUG
import AppKit
import SessionCore

/// Isolated developer UI fixture. Enabled only by a separately stamped Debug preview bundle.
/// Never opens a real catalog or starts SSH; the release executable has no preview entry point.
@MainActor
enum WorkspacePreview {
    static func run(_ application: NSApplication) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DocklarkPreview-\(UUID())")
        let delegate = PreviewDelegate(store: CatalogStore(url: directory.appendingPathComponent("catalog.json")))
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
private final class PreviewDelegate: NSObject, NSApplicationDelegate {
    let store: CatalogStore
    private var controllers: [SessionWindowController] = []
    private let appearance = AppearanceSettings()
    init(store: CatalogStore) { self.store = store }
    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu(), item = NSMenuItem()
        let appMenu = NSMenu(); item.submenu = appMenu; menu.addItem(item)
        let theme = NSMenuItem(title: "主题", action: nil, keyEquivalent: "")
        theme.submenu = appearance.makeMenu(); appMenu.addItem(theme)
        appMenu.addItem(withTitle: "退出离线预览", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        NSApp.mainMenu = menu; appearance.apply(.dark)
        let window = makeWindow()
        for (index, name) in ["开发服务器", "日志监控", "数据库", "备用连接"].enumerated() {
            window.open(ConnectionProfile(name: name, host: "example.invalid", username: "offline"), startImmediately: false)
            window.selected?.terminal.canReconnect = { false }
            window.selected?.terminal.onReconnect = nil
            window.selected?.terminal.feed(text: "DOCKLARK · OFFLINE UI TEST\r\n\r\n[\(index + 1)] \(name)\r\nserver-01 target ready\r\nserver-02 target ready\r\n中文 target 匹配\r\n")
        }
        NSApp.activate(ignoringOtherApps: true)
    }
    private func makeWindow() -> SessionWindowController {
        let window = SessionWindowController(store: store, allowsConnections: false)
        window.onCreateDetachedWindow = { [weak self] in self?.makeWindow() }
        window.onNewWindow = { [weak self] in _ = self?.makeWindow() }
        window.onClosed = { [weak self, weak window] in self?.controllers.removeAll { $0 === window } }
        controllers.append(window); window.showWindow(nil); window.window?.makeKeyAndOrderFront(nil)
        return window
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
#endif
