import AppKit
import SessionCore
import XCTest
@testable import XShellMac

@MainActor
final class ToolCenterNavigationTests: XCTestCase {
    private func fixture() throws -> ToolCenterController {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let tools = ToolCenterController(store: CatalogStore(url: root.appendingPathComponent("catalog.json")))
        tools.show(.overview)
        addTeardownBlock { @MainActor in
            tools.close()
            try? FileManager.default.removeItem(at: root)
        }
        return tools
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func bitmap(_ view: NSView) throws -> NSBitmapImageRep {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }
    private func pixels(_ view: NSView) throws -> Data {
        let bitmap = try bitmap(view)
        let data = try XCTUnwrap(bitmap.bitmapData)
        return Data(bytes: data, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
    }

    func testEveryPageKeepsOneVisibleSelectionAndCompactNavigation() throws {
        let tools = try fixture()
        let root = try XCTUnwrap(tools.window?.contentView)
        let navigation = descendants(root).compactMap { $0 as? ToolNavigationButton }
        XCTAssertEqual(navigation.count, ToolCenterPage.allCases.count)
        for page in ToolCenterPage.allCases {
            let button = try XCTUnwrap(navigation.first { $0.identifier?.rawValue == "Docklark.Tools." + String(describing: page) })
            button.performClick(nil)
            root.layoutSubtreeIfNeeded()
            XCTAssertEqual(tools.page, page)
            XCTAssertEqual(navigation.filter(\.isCurrentPage).count, 1)
            XCTAssertTrue(button.isCurrentPage)
            XCTAssertEqual(button.accessibilityValue() as? String, toolText("已选择", "Selected"))
            XCTAssertEqual(button.bounds.width, 109, accuracy: 0.5)
            button.mouseEntered(with: NSEvent())
            button.mouseExited(with: NSEvent())
            XCTAssertTrue(button.isCurrentPage, "Hover must not replace the selected page")
        }
    }

    func testPageButtonHoverIsVisibleWithoutInvokingActionsOrMovingFocus() throws {
        let tools = try fixture()
        let window = try XCTUnwrap(tools.window), root = try XCTUnwrap(window.contentView)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            for page in ToolCenterPage.allCases {
                tools.selectPage(page)
                root.layoutSubtreeIfNeeded()
                let buttons = descendants(root).compactMap { $0 as? ToolActionButton }.filter { !($0 is ToolNavigationButton) && $0.isEnabled }
                XCTAssertFalse(buttons.isEmpty, "Missing page controls: \(page)")
                let button = try XCTUnwrap(buttons.first)
                var invoked = false
                let original = button.handler
                button.handler = { invoked = true }
                let responder = window.firstResponder
                button.hoverFeedback.setHovered(false, animated: false)
                let normal = try pixels(button)
                button.mouseEntered(with: NSEvent())
                XCTAssertNotEqual(try pixels(button), normal, "Hover must be visible on \(page)")
                XCTAssertFalse(invoked)
                XCTAssertTrue(window.firstResponder === responder)
                button.mouseExited(with: NSEvent())
                XCTAssertEqual(try pixels(button), normal)
                button.isEnabled = false
                let disabled = try pixels(button)
                button.mouseEntered(with: NSEvent())
                XCTAssertEqual(try pixels(button), disabled, "Disabled controls must not look actionable")
                button.mouseExited(with: NSEvent())
                button.isEnabled = true
                button.handler = original
            }
        }
    }

    func testCardsAndConnectionCreationControlShareHoverAndDetachCleanly() throws {
        let tools = try fixture()
        let root = try XCTUnwrap(tools.window?.contentView)
        tools.selectPage(.connections)
        root.layoutSubtreeIfNeeded()
        let create = try XCTUnwrap(descendants(root).compactMap { $0 as? ConnectionNewButton }.first)
        XCTAssertTrue(create.hoverFeedback.enabled)
        create.mouseEntered(with: NSEvent())
        XCTAssertTrue(create.hoverFeedback.isHovered)
        tools.selectPage(.themes)
        root.layoutSubtreeIfNeeded()
        XCTAssertFalse(create.hoverFeedback.isHovered)
        let card = try XCTUnwrap(descendants(root).compactMap { $0 as? ThemeCardButton }.first)
        card.hoverFeedback.setHovered(false, animated: false)
        let normal = try pixels(card)
        card.mouseEntered(with: NSEvent())
        XCTAssertNotEqual(try pixels(card), normal)
        tools.selectPage(.overview)
        XCTAssertFalse(card.hoverFeedback.isHovered)
    }

    func testNavigationHoverKeepsSameShadeAfterClickAndPageSwitch() throws {
        let tools = try fixture()
        let window = try XCTUnwrap(tools.window), root = try XCTUnwrap(window.contentView)
        let commands = try XCTUnwrap(descendants(root).compactMap { $0 as? ToolNavigationButton }.first {
            $0.identifier?.rawValue == "Docklark.Tools.commands"
        })
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            tools.selectPage(.forwarding)
            root.layoutSubtreeIfNeeded()
            commands.mouseEntered(with: NSEvent())
            let before = try pixels(commands)
            commands.highlight(true)
            XCTAssertEqual(try pixels(commands), before, "Native press tracking must not deepen the hover shade")
            commands.highlight(false)
            commands.performClick(nil)
            tools.selectPage(.forwarding)
            root.layoutSubtreeIfNeeded()
            commands.mouseEntered(with: NSEvent())
            XCTAssertEqual(try pixels(commands), before, "Returning to the page must keep the same hover shade")
            commands.mouseExited(with: NSEvent())
        }
    }

    func testClickedAndHoveredNavigationHasNoBlueFrameOrFill() throws {
        let tools = try fixture()
        let window = try XCTUnwrap(tools.window), root = try XCTUnwrap(window.contentView)
        let navigation = descendants(root).compactMap { $0 as? ToolNavigationButton }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            for button in navigation {
                button.performClick(nil)
                root.layoutSubtreeIfNeeded()
                window.makeFirstResponder(button)
                for hovered in [false, true] {
                    button.hoverFeedback.setHovered(hovered, animated: false)
                    let rendered = try bitmap(button)
                    var coloredPixels = 0
                    for y in 0..<rendered.pixelsHigh {
                        for x in 0..<rendered.pixelsWide {
                            guard let color = rendered.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.1 else { continue }
                            let components = [color.redComponent, color.greenComponent, color.blueComponent]
                            if components.max()! - components.min()! > 0.02 { coloredPixels += 1 }
                        }
                    }
                    XCTAssertEqual(coloredPixels, 0, "Navigation must stay neutral after clicking, focusing and hovering")
                    XCTAssertTrue(button.isCurrentPage)
                }
                button.mouseExited(with: NSEvent())
            }
        }
    }

    func testHoverFillsButtonSurfaceThroughAllFourEdges() throws {
        let tools = try fixture()
        let window = try XCTUnwrap(tools.window), root = try XCTUnwrap(window.contentView)
        root.layoutSubtreeIfNeeded()
        let button = try XCTUnwrap(descendants(root).compactMap { $0 as? ToolActionButton }.first {
            !($0 is ToolNavigationButton) && $0.isEnabled
        })
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            button.hoverFeedback.setHovered(false, animated: false)
            let normal = try bitmap(button)
            button.mouseEntered(with: NSEvent())
            let hovered = try bitmap(button)
            let width = hovered.pixelsWide, height = hovered.pixelsHigh
            for (x, y) in [(1, height / 2), (width - 2, height / 2), (width / 2, 1), (width / 2, height - 2)] {
                XCTAssertNotEqual(normal.colorAt(x: x, y: y), hovered.colorAt(x: x, y: y),
                                  "Hover must reach the button edge instead of leaving an inset ring")
            }
            for (edge, interior) in [((1, height / 2), (3, height / 2)),
                                     ((width - 2, height / 2), (width - 4, height / 2)),
                                     ((width / 2, 1), (width / 2, 3)),
                                     ((width / 2, height - 2), (width / 2, height - 4))] {
                XCTAssertEqual(hovered.colorAt(x: edge.0, y: edge.1), hovered.colorAt(x: interior.0, y: interior.1),
                               "The filled surface must not retain a second native-bezel rim")
            }
            button.mouseExited(with: NSEvent())
        }
    }
}
