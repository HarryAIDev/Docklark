import Foundation

/// Icons are shortcuts to real shared commands, not a second text menu bar.
public struct WorkspaceToolbarItem: Equatable, Sendable {
    public let symbol: String
    public let entry: WorkspaceMenuEntry
    public init(_ symbol: String, _ entry: WorkspaceMenuEntry) { self.symbol = symbol; self.entry = entry }
}
public enum WorkspaceToolbarDefinition {
    public static let groups: [[WorkspaceToolbarItem]] = [
        [.init("plus.rectangle", .command(.newTab)), .init("folder", .command(.connections)),
         .init("clock.arrow.circlepath", .submenu(.recents)), .init("link", .command(.reconnect)),
         .init("link.badge.plus", .command(.newConnection)), .init("xmark.circle", .command(.disconnect))],
        [.init("doc.on.doc", .command(.copy)), .init("doc.on.clipboard", .command(.paste)),
         .init("magnifyingglass", .command(.find))],
        [.init("textformat.size.smaller", .command(.smallerFont)), .init("textformat.size.larger", .command(.largerFont)),
         .init("textformat", .command(.defaultFont)), .init("paintpalette", .submenu(.terminalColors)),
         .init("circle.lefthalf.filled", .submenu(.appearance))],
        [.init("folder.badge.gearshape", .command(.fileTransfer)), .init("square.and.arrow.up", .command(.upload)),
         .init("macwindow.badge.plus", .command(.newWindow)), .init("keyboard", .submenu(.keyboard)),
         .init("text.badge.plus", .command(.commands))],
        [.init("rectangle.split.2x1", .command(.splitRight)), .init("rectangle.split.1x2", .command(.splitBottom)),
         .init("arrow.up.left.and.arrow.down.right", .command(.fullScreen)), .init("pin", .command(.alwaysOnTop)),
         .init("chart.bar.xaxis", .submenu(.monitor)), .init("pencil", .command(.renameTab)),
         .init("questionmark.circle", .command(.help))]
    ]
}
