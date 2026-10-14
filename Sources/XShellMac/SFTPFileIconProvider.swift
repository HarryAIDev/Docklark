import AppKit
import SessionCore
import UniformTypeIdentifiers

/// Resolve icons lazily for visible rows. Clear on directory refresh; NSCache bounds
/// memory while browsing large directories. Both loaders are injectable for native tests.
@MainActor
final class SFTPFileIconProvider {
    private let cache = NSCache<NSString, NSImage>()
    private let fileIcon: (String) -> NSImage
    private let typeIcon: (UTType) -> NSImage

    init(fileIcon: @escaping (String) -> NSImage = { NSWorkspace.shared.icon(forFile: $0) },
         typeIcon: @escaping (UTType) -> NSImage = { NSWorkspace.shared.icon(for: $0) }) {
        self.fileIcon = fileIcon; self.typeIcon = typeIcon
        cache.countLimit = 512
    }
    func reset() { cache.removeAllObjects() }
    func image(for descriptor: SFTPFileIconDescriptor) -> NSImage {
        let key: String
        switch descriptor {
        case .localFile(let path): key = "local:" + path
        case .filenameExtension(let suffix): key = "extension:" + suffix
        case .folder: key = "folder"
        case .symbolicLink: key = "symlink"
        case .executable: key = "executable"
        case .generic: key = "generic"
        }
        if let cached = cache.object(forKey: key as NSString) { return cached }
        let image: NSImage
        switch descriptor {
        case .localFile(let path): image = fileIcon(path)
        case .filenameExtension(let suffix): image = typeIcon(UTType(filenameExtension: suffix) ?? .data)
        case .folder: image = typeIcon(.folder)
        case .symbolicLink: image = typeIcon(UTType("public.symlink") ?? .item)
        case .executable: image = typeIcon(UTType("public.unix-executable") ?? .data)
        case .generic: image = typeIcon(.data)
        }
        // Do not mutate NSWorkspace's shared NSImage size/template state.
        cache.setObject(image, forKey: key as NSString)
        return image
    }
}

@MainActor
final class SFTPFileNameCell: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("Docklark.SFTP.FileNameCell")
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier
        let icon = NSImageView(), name = NSTextField(labelWithString: "")
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)
        name.font = .systemFont(ofSize: 12)
        name.lineBreakMode = .byTruncatingMiddle; name.usesSingleLineMode = true
        // The table owns this cell's frame. Use one frame-based layout for its
        // contents, rather than letting a long label's intrinsic width compete
        // with the column width (including while the cell is detached/reused).
        autoresizesSubviews = false
        for view in [icon, name] { addSubview(view) }
        imageView = icon; textField = name
        needsLayout = true
    }
    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }
    override func layout() {
        super.layout()
        guard let imageView, let textField else { return }
        let width = max(0, bounds.width), height = max(0, bounds.height)
        let inset = min(4, width / 2)
        let iconSize = min(16, height, max(0, width - inset * 2))
        imageView.frame = NSRect(x: bounds.minX + inset, y: bounds.midY - iconSize / 2,
                                 width: iconSize, height: iconSize)
        let right = bounds.maxX - inset
        let textX = min(right, imageView.frame.maxX + 6)
        let textHeight = min(height, max(0, textField.intrinsicContentSize.height))
        textField.frame = NSRect(x: textX, y: bounds.midY - textHeight / 2,
                                 width: max(0, right - textX), height: textHeight)
    }
    func configure(name: String, image: NSImage) {
        let display = SFTPPath.display(name)
        textField?.stringValue = display; imageView?.image = image
        textField?.toolTip = display; toolTip = display
        needsLayout = true
    }
}
