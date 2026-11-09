import AppKit
import SessionCore
import XCTest
@testable import Docklark

@MainActor
final class WorkspaceDividerAppearanceTests: XCTestCase {
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    func testPanelDividersRenderOpaqueGrayOverTransparentWorkspaceInBothThemes() async throws {
        _ = NSApplication.shared
        let domain = "Docklark.DividerAppearance." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
        let store = CatalogStore(url: directory.appendingPathComponent("catalog.json"))
        let opacity = WindowOpacitySettings(defaults: defaults, reduceTransparency: { false })
        opacity.set(enabled: true, percent: 0, blurEnabled: false)
        let workspace = SessionWindowController(store: store, allowsConnections: false,
            recents: RecentConnectionsStore(persists: false), colors: TerminalColorSettings(defaults: defaults),
            opacity: opacity, viewPreferences: WorkspaceViewPreferences(defaults: defaults))
        let window = try XCTUnwrap(workspace.window)
        defer {
            workspace.toolPanels.closePanels(); window.close()
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: directory)
        }
        workspace.open(.init(name: "分隔线验收", host: "example.invalid", username: "offline"), startImmediately: false)
        workspace.showWindow(nil); window.setContentSize(NSSize(width: 1440, height: 820))
        XCTAssertFalse(window.isOpaque); XCTAssertEqual(window.alphaValue, 1)

        for theme in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: theme)
            for (resources, assistant) in [(true, false), (false, true), (true, true)] {
                workspace.toolPanels.restorePanelVisibility(sidebar: true, resources: resources, files: false, assistant: assistant)
                try await Task.sleep(for: .milliseconds(120))
                let root = workspace.toolPanels.view
                root.layoutSubtreeIfNeeded(); root.displayIfNeeded()
                XCTAssertTrue(workspace.toolPanels.connectionSidebarVisible)
                XCTAssertEqual(workspace.toolPanels.inspectorVisible, resources)
                XCTAssertEqual(workspace.toolPanels.assistantEmbedded, assistant)
                let splits = descendants(root).compactMap { $0 as? NSSplitView }.filter {
                    $0.isVertical && $0.arrangedSubviews.count == 2 && $0.arrangedSubviews.allSatisfy { !$0.isHidden }
                }
                XCTAssertEqual(splits.count, 1 + (resources ? 1 : 0) + (assistant ? 1 : 0))
                for split in splits {
                    let first = split.arrangedSubviews[0].frame, second = split.arrangedSubviews[1].frame
                    XCTAssertEqual(second.minX - first.maxX, 1, accuracy: 0.01)
                    let bitmap = try XCTUnwrap(split.bitmapImageRepForCachingDisplay(in: split.bounds))
                    split.cacheDisplay(in: split.bounds, to: bitmap)
                    let x = Int((first.maxX + second.minX) / 2 * CGFloat(bitmap.pixelsWide) / split.bounds.width)
                    for fraction in [0.25, 0.5, 0.75] {
                        let color = try XCTUnwrap(bitmap.colorAt(x: x, y: Int(Double(bitmap.pixelsHigh) * fraction))?.usingColorSpace(.sRGB))
                        XCTAssertEqual(color.alphaComponent, 1, accuracy: 0.004, "分隔线不能透出工作区背景")
                        XCTAssertGreaterThan(color.redComponent, 0.25)
                        XCTAssertLessThan(color.redComponent, 0.75)
                        XCTAssertEqual(color.greenComponent, color.redComponent, accuracy: 0.005)
                        XCTAssertEqual(color.blueComponent, color.redComponent, accuracy: 0.005)
                    }
                }
                if let path = UITestEvidence.directory {
                    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
                    let capture = Process(); capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    capture.arguments = ["-x", "-o", "-l", String(window.windowNumber),
                        URL(fileURLWithPath: path).appendingPathComponent("dividers-\(theme == .aqua ? "light" : "dark")-resources-\(resources)-assistant-\(assistant).png").path]
                    try capture.run(); capture.waitUntilExit(); XCTAssertEqual(capture.terminationStatus, 0)
                }
            }
        }
    }
}
