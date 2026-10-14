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
        for view in [icon, name] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        imageView = icon; textField = name
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16), icon.heightAnchor.constraint(equalToConstant: 16),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            name.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            name.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }
    func configure(name: String, image: NSImage) {
        let display = SFTPPath.display(name)
        textField?.stringValue = display; imageView?.image = image
        textField?.toolTip = display; toolTip = display
    }
}
