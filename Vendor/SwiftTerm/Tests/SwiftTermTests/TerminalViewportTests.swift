#if os(macOS)
import AppKit
import XCTest
import MetalKit
@testable import SwiftTerm

@MainActor
final class TerminalViewportTests: XCTestCase {
    private func view(history: Bool = true) -> TerminalView {
        _ = NSApplication.shared
        let view = TerminalView(frame: .zero, font: .monospacedSystemFont(ofSize: 14, weight: .regular),
            options: TerminalOptions(cols: 40, rows: 6, scrollback: 100, reflowCursorLine: false))
        view.verticalViewportAlignment = .bottomWhenFollowingOutput
        view.suspendsRenderingWhenNotVisible = false
        view.frameDriver.invalidate()
        let size = view.getOptimalFrameSize(cols: 40, rows: 6).size
        view.setFrameSize(NSSize(width: size.width, height: size.height + 5))
        if history {
            view.feed(text: (0..<30).map { "line \($0) 中文😀\r\n" }.joined() + "TAIL 中文😀")
        }
        addTeardownBlock { @MainActor in _ = view.updateUiClosed() }
        return view
    }

    private func snapshot(_ view: TerminalView) -> TerminalSnapshot {
        let result = TerminalSnapshot()
        _ = view.withTerminal { terminal in
            result.refresh(terminal: terminal, viewState: FrameViewState(view: view),
                selection: SnapshotSelectionState(selection: view.selection, search: view.search))
        }
        return result
    }

    private func image(_ view: TerminalView) throws -> NSBitmapImageRep {
        view.frameTick()
        let context = try XCTUnwrap(CGContext(data: nil, width: Int(view.bounds.width), height: Int(view.bounds.height),
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        view.drawTerminalContents(dirtyRect: view.bounds, context: context, bufferOffset: 0)
        NSGraphicsContext.restoreGraphicsState()
        return NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
    }

    func testDefaultBackgroundIsNotPaintedAgainInFractionalRows() throws {
        let view = view(history: false)
        for alignment in [TerminalViewportAlignment.top, .bottomWhenFollowingOutput] {
            view.verticalViewportAlignment = alignment
            for color in [NSColor(srgbRed: 32 / 255, green: 36 / 255, blue: 38 / 255, alpha: 1), .white] {
                for opacity: CGFloat in [0, 0.216, 0.857375, 1] {
                    view.nativeBackgroundColor = color.withAlphaComponent(opacity)
                    let bitmap = try image(view)
                    // Core Graphics cell contents must leave the entire default
                    // background to the backing layer, including the 5 pt gap.
                    for y in 0..<bitmap.pixelsHigh {
                        XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 100, y: y)).alphaComponent, 0,
                                       accuracy: 0.001, "alignment=\(alignment), opacity=\(opacity), y=\(y)")
                    }
                }
            }
        }
        view.feed(text: "\u{1b}[41m        \u{1b}[0m")
        let bitmap = try image(view)
        XCTAssertTrue((0..<bitmap.pixelsHigh).contains { (bitmap.colorAt(x: 10, y: $0)?.alphaComponent ?? 0) > 0.99 },
                      "Explicit cell backgrounds must still be painted")
    }

    func testLastRowStaysAtBottomAcrossPixelStepsAndRowBoundaries() {
        let view = view(), h = view.cellDimension.height
        let before = view.getBufferAsData()
        let tail = view.withTerminal { $0.buffer.yBase + $0.buffer.y }
        for height in Array(stride(from: 6 * h, through: 9 * h + 3, by: 1)) +
            Array(stride(from: 9 * h + 3, through: 5 * h, by: -1)) {
            view.setFrameSize(NSSize(width: view.frame.width, height: height))
            view.frameTick()
            let state = snapshot(view)
            XCTAssertTrue(state.viewportGeometry.isBottomAligned)
            XCTAssertEqual(state.cursor?.absoluteRow, tail)
            XCTAssertEqual(state.cursor?.rowOrigin, 0)
            XCTAssertEqual(view.caretView.frame.minY, 0, accuracy: 0.001)
            XCTAssertEqual(view.calculateMouseHit(at: CGPoint(x: 2, y: h / 2)).grid.row, tail)
            XCTAssertEqual(view.getBufferAsData(), before)
            XCTAssertEqual(view.terminalDimensions.rows, Int(height / h))
        }
    }

    func testPendingResizeDrawsAllExposedHistoryWithoutChangingPTYRows() throws {
        let view = view(), h = view.cellDimension.height
        let rows = view.terminalDimensions.rows, before = view.getBufferAsData()
        view.interactiveResizeInterval = 60
        view.beginInteractiveResize()
        defer { view.endInteractiveResize() }
        view.setFrameSize(NSSize(width: view.frame.width, height: CGFloat(rows + 3) * h + 5))
        view.frameTick()
        let state = snapshot(view)
        XCTAssertEqual(state.rowCount, rows)
        XCTAssertEqual(view.terminalDimensions.rows, rows)
        XCTAssertEqual(state.rows.count, rows + 4)
        XCTAssertEqual(state.firstRow, state.yDisp - 4)
        XCTAssertEqual(state.cursor?.rowOrigin, 0)
        let hit = view.calculateMouseHit(at: CGPoint(x: 2, y: view.bounds.height - 1)).grid
        XCTAssertEqual(hit.row, state.firstRow)
        view.withTerminal { _ in
            view.selection.setSelection(start: Position(col: 0, row: hit.row), end: Position(col: 7, row: hit.row))
        }
        XCTAssertEqual(view.getSelection(), "line \(hit.row)")
        XCTAssertEqual(view.getBufferAsData(), before)
        view.setFrameSize(NSSize(width: view.frame.width, height: CGFloat(rows - 2) * h + 5))
        let shrunk = snapshot(view)
        XCTAssertEqual(shrunk.rowCount, rows)
        XCTAssertEqual(shrunk.cursor?.rowOrigin, 0)
        XCTAssertEqual(view.getBufferAsData(), before)
    }

    func testHistoryReadingEmptyScreenAndApplicationScreensStayTopAligned() {
        let empty = view(history: false)
        empty.feed(text: "new session")
        XCTAssertFalse(snapshot(empty).viewportGeometry.isBottomAligned)
        let view = view()
        XCTAssertTrue(snapshot(view).viewportGeometry.isBottomAligned)
        view.scrollUp(lines: 3)
        let reading = snapshot(view)
        XCTAssertFalse(reading.viewportGeometry.isBottomAligned)
        XCTAssertEqual(reading.viewportGeometry.gridTop, view.bounds.height)
        view.scroll(toPosition: 1)
        XCTAssertTrue(snapshot(view).viewportGeometry.isBottomAligned)
        for (enter, leave) in [("\u{1b}[?1049h", "\u{1b}[?1049l"),
                               ("\u{1b}[?1000h", "\u{1b}[?1000l"),
                               ("\u{1b}[2;5r", "\u{1b}[r")] {
            view.feed(text: enter)
            XCTAssertFalse(snapshot(view).viewportGeometry.isBottomAligned)
            view.feed(text: leave)
            XCTAssertTrue(snapshot(view).viewportGeometry.isBottomAligned)
        }
        view.verticalViewportAlignment = .top
        XCTAssertFalse(snapshot(view).viewportGeometry.isBottomAligned)
    }

    func testExistingBlankRowsBelowCursorArePreserved() {
        let view = view(), h = view.cellDimension.height
        view.feed(text: "\u{1b}[2A\u{1b}[J")
        let before = view.terminalStateSnapshot()
        let state = snapshot(view)
        XCTAssertEqual(state.cursor?.rowOrigin, 2 * h)
        view.setFrameSize(NSSize(width: view.frame.width, height: view.frame.height + 2))
        XCTAssertEqual(snapshot(view).cursor?.rowOrigin, 2 * h)
        XCTAssertEqual(view.terminalStateSnapshot().visibleRows.map(\.text), before.visibleRows.map(\.text))
    }

    func testFontChangeCaretIMEAndLocalSelectionUseTheSameGeometry() throws {
        let view = view()
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { window.close() }
        view.setMarkedText("正在输入", selectedRange: NSRange(location: 4, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        for size: CGFloat in [12, 17, 14] {
            view.font = .monospacedSystemFont(ofSize: size, weight: .regular)
            view.frameTick()
            let state = snapshot(view), caret = view.caretView.frame
            XCTAssertEqual(caret.minY, try XCTUnwrap(state.cursor).rowOrigin, accuracy: 0.001)
            let overlay = try XCTUnwrap(view.subviews.compactMap { $0 as? NSTextView }.first)
            XCTAssertEqual(overlay.frame.maxY, caret.maxY, accuracy: 0.001)
            let screenRect = view.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
            XCTAssertEqual(screenRect, window.convertToScreen(view.convert(caret, to: nil)))
            let hit = view.calculateMouseHit(at: CGPoint(x: 1, y: caret.midY))
            XCTAssertEqual(hit.grid.row, state.cursor?.absoluteRow)
            XCTAssertEqual(view.characterIndex(for: view.convert(CGPoint(x: 1, y: caret.midY), to: nil)),
                           (state.cursor?.screenRow ?? -1) * state.cols)
            XCTAssertTrue(String(decoding: view.getBufferAsData(), as: UTF8.self).contains("TAIL 中文😀"))
        }
        view.unmarkText()
    }

    func testGeometryChangeInvalidatesPreparedFrameWithoutOutput() throws {
        let view = view()
        view.frameTick()
        view.verticalViewportAlignment = .top
        let frame = try XCTUnwrap(view.prepareFrame(viewState: FrameViewState(view: view)))
        XCTAssertEqual(frame.region, view.bounds)
    }

    func testMetalFramePublishesIMEGeometryWithoutUsingAnAppKitCaret() throws {
        let view = view()
        try view.setUseMetal(true)
        view.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        let frame = try XCTUnwrap(view.prepareFrame(viewState: FrameViewState(view: view)))
        let rect = try XCTUnwrap(frame.mainEffects.inputCursor).frame
        view.caretView.frame.origin.y = 100
        view.applyFrameSideEffects(frame.mainEffects)
        XCTAssertEqual(view.caretView.frame, rect)
        XCTAssertEqual(rect.minY, 0)
        let overlay = try XCTUnwrap(view.subviews.compactMap { $0 as? NSTextView }.first)
        XCTAssertEqual(overlay.frame.maxY, rect.maxY, accuracy: 0.001)
        view.setFrameSize(NSSize(width: view.frame.width, height: view.frame.height + 3))
        view.caretView.frame.origin.y = 50
        view.applyFrameSideEffects(frame.mainEffects)
        XCTAssertEqual(view.caretView.frame.minY, 50, "An old frame must not reposition IME after a newer resize")
        view.unmarkText()
    }

    func testPartiallyExposedHistoryRendersSearchAndSelectionAtTheTop() throws {
        let view = view(), h = view.cellDimension.height
        view.interactiveResizeInterval = 60
        view.beginInteractiveResize()
        defer { view.endInteractiveResize() }
        view.setFrameSize(NSSize(width: view.frame.width, height: view.frame.height + 3 * h))
        let state = snapshot(view)
        XCTAssertEqual(state.rows.count, state.rowCount + 4)
        XCTAssertTrue(view.setSearchHighlights(view.searchSnapshot("line"), current: nil,
            palette: TerminalSearchPalette(matchBackground: 0xFF00FF, currentBackground: 0xFF00FF,
                                           matchForeground: 0xFF00FF, currentForeground: 0xFF00FF)))
        let highlighted = try image(view)
        let top = try XCTUnwrap(highlighted.colorAt(x: 2, y: 1)?.usingColorSpace(.sRGB))
        let fullRow = try XCTUnwrap(highlighted.colorAt(x: 2, y: 6)?.usingColorSpace(.sRGB))
        // Compare like-for-like rendered colors: the existing search palette
        // uses calibrated RGB, whose conversion is display-profile dependent.
        XCTAssertGreaterThan(top.alphaComponent, 0.99)
        XCTAssertGreaterThan(top.redComponent, 0.8); XCTAssertGreaterThan(top.blueComponent, 0.8)
        XCTAssertEqual(top.redComponent, fullRow.redComponent, accuracy: 0.01)
        XCTAssertEqual(top.greenComponent, fullRow.greenComponent, accuracy: 0.01)
        XCTAssertEqual(top.blueComponent, fullRow.blueComponent, accuracy: 0.01)
        view.clearSearchHighlights()
        let green = NSColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)
        view.selectedTextBackgroundColor = green; view.selectedTextForegroundColor = green
        let hit = view.calculateMouseHit(at: CGPoint(x: 2, y: view.bounds.height - 1)).grid
        view.withTerminal { _ in
            view.selection.setSelection(start: Position(col: 0, row: hit.row), end: Position(col: 10, row: hit.row))
        }
        let selected = try image(view)
        let selectionTop = try XCTUnwrap(selected.colorAt(x: 2, y: 1)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(selectionTop.greenComponent, 0.95)
        XCTAssertLessThan(selectionTop.redComponent, 0.05)
    }

    func testSelectingExposedHistoryOnlyAutoscrollsOutsideTheView() async throws {
        let view = view(), h = view.cellDimension.height
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { view.cancelMouseInteraction(); view.endInteractiveResize(); window.close() }
        view.interactiveResizeInterval = 60; view.beginInteractiveResize()
        window.setContentSize(NSSize(width: view.frame.width, height: view.frame.height + 3 * h))
        let first = snapshot(view).yDisp
        func event(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type,
                location: view.convert(CGPoint(x: x, y: y), to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
        }
        view.mouseDown(with: try event(.leftMouseDown, x: 1, y: view.bounds.height - 1))
        view.mouseDragged(with: try event(.leftMouseDragged, x: 30, y: view.bounds.height - 1))
        try await Task.sleep(for: .milliseconds(140))
        XCTAssertEqual(snapshot(view).yDisp, first)
        XCTAssertFalse((view.getSelection() ?? "").isEmpty)
        view.mouseDragged(with: try event(.leftMouseDragged, x: 30, y: view.bounds.height + 2 * h))
        try await Task.sleep(for: .milliseconds(140))
        XCTAssertLessThan(snapshot(view).yDisp, first)
        view.mouseUp(with: try event(.leftMouseUp, x: 30, y: view.bounds.height - 1))
    }

    func testMetalAndCoreGraphicsPlaceExplicitBackgroundAtTheBottom() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let view = view()
        view.nativeBackgroundColor = .black
        view.feed(text: "\r\u{1b}[48;2;240;20;30m" + String(repeating: " ", count: 35) + "\u{1b}[0m")
        view.metalScaleFactorOverride = 1
        let target = TerminalMetalLayerView(frame: view.bounds)
        target.renderDevice = device; target.renderContentsScale = 1
        target.metalLayer.framebufferOnly = false
        let renderer = try MetalTerminalRenderer(target: target)
        renderer.waitForCompletionAfterCommit = true; renderer.capturesRenderedTexture = true
        for alignment in [TerminalViewportAlignment.top, .bottomWhenFollowingOutput, .top, .bottomWhenFollowingOutput] {
            view.verticalViewportAlignment = alignment
            target.renderDrawableSize = view.bounds.size
            XCTAssertTrue(view.renderSnapshotForMetal(renderer: renderer, target: target))
            let texture = try XCTUnwrap(renderer.lastRenderedTexture)
            var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
            bytes.withUnsafeMutableBytes {
                texture.getBytes($0.baseAddress!, bytesPerRow: texture.width * 4,
                    from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
            }
            let i = ((texture.height - 2) * texture.width + 100) * 4
            XCTAssertEqual(bytes[i + 2] > 200, alignment == .bottomWhenFollowingOutput,
                           "Metal must invalidate cached row positions when alignment changes")
            let cg = try image(view)
            XCTAssertEqual((cg.colorAt(x: 100, y: cg.pixelsHigh - 2)?.redComponent ?? 0) > 0.8,
                           alignment == .bottomWhenFollowingOutput)
        }
    }
}
#endif
