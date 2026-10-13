import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class ResourceMonitorUITests: XCTestCase {
    func testMonitorFitsBothThemesAndNarrowPaneWithoutWrapping() async throws {
        _ = NSApplication.shared
        let suite = "Docklark.Monitor.UI.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ResourceMonitorPreferences(defaults: defaults)
        let bar = ResourceMonitorBar(preferences: settings)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 100),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; defer { window.close() }
        let root = try XCTUnwrap(window.contentView)
        bar.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(bar)
        NSLayoutConstraint.activate([bar.topAnchor.constraint(equalTo: root.topAnchor),
                                     bar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                                     bar.trailingAnchor.constraint(equalTo: root.trailingAnchor)])
        for theme in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: theme); window.makeKeyAndOrderFront(nil)
            root.layoutSubtreeIfNeeded()
            XCTAssertEqual(bar.frame.height, 30, accuracy: 0.1)
            XCTAssertFalse(bar.hasAmbiguousLayout)
            XCTAssertGreaterThan(bar.metrics.frame.width, 200)
            XCTAssertLessThanOrEqual(bar.settingsButton.frame.maxX, bar.bounds.maxX)
            XCTAssertNotNil(bar.layer?.backgroundColor)
        }
        XCTAssertTrue(settings.setInterval(17)); XCTAssertTrue(bar.settingsButton.title.contains("17秒"))
        settings.setEnabled(false); XCTAssertTrue(bar.settingsButton.title.contains("已暂停"))
    }
    func testComposerRemainsOneRowWithMultilineContent() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        let workspace = SessionWindowController(store: store, allowsConnections: false)
        defer { workspace.window?.close() }
        let profile = ConnectionProfile(name: "离线测试", host: "example.test", username: "ops", authentication: .interactive)
        workspace.open(profile, startImmediately: false)
        workspace.showWindow(nil); workspace.window?.contentView?.layoutSubtreeIfNeeded()
        let pane = try XCTUnwrap(workspace.panes[workspace.layout.activePane])
        let scroll = try XCTUnwrap(pane.composer.enclosingScrollView)
        XCTAssertEqual(scroll.frame.height, 26, accuracy: 0.1)
        pane.composer.string = Array(repeating: "echo test", count: 100).joined(separator: "\n")
        pane.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(scroll.frame.height, 26, accuracy: 0.1)
        XCTAssertTrue(pane.composer.string.contains("\n")); XCTAssertTrue(scroll.hasVerticalScroller)
        XCTAssertNil(pane.resourceMonitor.presentation.sample)
        XCTAssertFalse(pane.resourceMonitor.isCollecting)
    }
    func testCompactComposerReturnStillSubmitsOnlyOnce() async throws {
        _ = NSApplication.shared
        let composer = CommandComposerView(frame: NSRect(x: 0, y: 0, width: 300, height: 22))
        var submissions = 0; composer.onSubmit = { submissions += 1 }
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        composer.keyDown(with: event); XCTAssertEqual(submissions, 1)
    }
}
