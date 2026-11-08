import AppKit
import Darwin
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import SessionCore

nonisolated enum AIAttachmentLoader {
    static func load(_ url: URL, imageOnly: Bool = false) throws -> AIAttachment {
        let resolved = url.resolvingSymlinksInPath()
        guard url.isFileURL, !resolved.pathComponents.contains(where: AIToolPolicy.sensitive),
              try resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw AIError.invalidAttachment }
        let descriptor = Darwin.open(resolved.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw AIError.invalidAttachment }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { Darwin.close(descriptor); throw AIError.invalidAttachment }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true); defer { try? handle.close() }
        let data = try handle.read(upToCount: 16 * 1024 * 1024 + 1) ?? Data()
        guard data.count <= 16 * 1024 * 1024 else { throw AIError.invalidAttachment }
        if !data.starts(with: Data("%PDF-".utf8)), let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary), CGImageSourceGetType(source) != nil, CGImageSourceGetCount(source) > 0 { return try image(source, name: url.lastPathComponent) }
        guard !imageOnly else { throw AIError.invalidAttachment }
        var text: String, truncated = false
        if data.starts(with: Data("%PDF-".utf8)), let pdf = PDFDocument(data: data) {
            text = ""; var hasReadableText = false
            for page in 0..<min(pdf.pageCount, 64) {
                let content = pdf.page(at: page)?.string ?? ""
                hasReadableText = hasReadableText || !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                text += "\n--- 第 \(page + 1) 页 ---\n" + content
                if text.utf8.count >= 131072 { truncated = true; break }
            }
            truncated = truncated || pdf.pageCount > 64
            guard hasReadableText else { throw AIError.toolDenied("此 PDF 没有可提取的文字，请改为添加页面图片。") }
        } else {
            guard let document = SFTPTextDocument.decode(data) else { throw AIError.toolDenied("无法读取此文件的文本，可添加文本、代码、日志、PDF 或图片。") }
            text = document.text
        }
        truncated = truncated || text.utf8.count > 131072
        let item = AIAttachment(name: url.lastPathComponent, text: AIContextPolicy.bounded(AIContextPolicy.redact(text), maximumBytes: 131072), truncated: truncated)
        try item.validate(); return item
    }
    static func imageData(_ data: Data, name: String = "粘贴的图片.png") throws -> AIAttachment {
        guard data.count <= 16 * 1024 * 1024, let source = CGImageSourceCreateWithData(data as CFData, nil) else { throw AIError.invalidAttachment }
        return try image(source, name: name)
    }
    private static func image(_ source: CGImageSource, name: String) throws -> AIAttachment {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any], let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 20000, height <= 20000, width * height <= 25_000_000,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 2048, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { throw AIError.invalidAttachment }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { throw AIError.invalidAttachment }
        CGImageDestinationAddImage(destination, image, nil); guard CGImageDestinationFinalize(destination) else { throw AIError.invalidAttachment }
        var encoded = data as Data, mime = "image/png"
        if encoded.count > 2 * 1024 * 1024 {
            let jpeg = NSMutableData()
            guard let target = CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil) else { throw AIError.invalidAttachment }
            CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
            guard CGImageDestinationFinalize(target) else { throw AIError.invalidAttachment }; encoded = jpeg as Data; mime = "image/jpeg"
        }
        var item = AIAttachment(name: name, data: encoded, mimeType: mime, width: image.width, height: image.height)
        item.truncated = CGImageSourceGetCount(source) > 1
        try item.validate(); return item
    }
}

@MainActor
final class AIAttachmentTray: NSView {
    private let row = NSStackView()
    private var current: [AIAttachment] = []
    var onRemove: ((UUID) -> Void)?
    override init(frame: NSRect) {
        super.init(frame: frame)
        row.orientation = .horizontal; row.spacing = 6; row.alignment = .centerY; row.distribution = .fill
        let scroll = AIOverlayScrollView(); scroll.documentView = row; scroll.hasHorizontalScroller = true; scroll.autohidesScrollers = true; scroll.drawsBackground = false
        row.translatesAutoresizingMaskIntoConstraints = false
        row.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor).isActive = true
        row.topAnchor.constraint(equalTo: scroll.contentView.topAnchor).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 38).isActive = true
        pin(scroll, to: self)
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    func update(_ items: [AIAttachment]) {
        isHidden = items.isEmpty
        guard current.map(\.id) != items.map(\.id) || current.map(\.byteCount) != items.map(\.byteCount) else { return }; current = items
        row.arrangedSubviews.forEach { row.removeArrangedSubview($0); $0.removeFromSuperview() }
        for item in items {
            let title = item.name + (item.truncated == true ? " · 截断/首帧" : "")
            let preview = ActionButton(title) { [weak self] in AIAttachmentPreview.show(item, from: self?.window) }
            preview.identifier = .init("Docklark.AI.Attachment." + item.id.uuidString)
            preview.image = item.kind == .image ? NSImage(data: item.data ?? Data()) : NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)
            preview.imagePosition = .imageLeading; preview.imageScaling = .scaleProportionallyDown; preview.controlSize = .small
            preview.cell?.lineBreakMode = .byTruncatingMiddle; preview.toolTip = item.name + " · " + MetricFormat.bytes(UInt64(item.byteCount))
            preview.widthAnchor.constraint(equalToConstant: 170).isActive = true
            let views: [NSView]
            if let onRemove {
                let remove = ActionButton("移除 " + item.name) { onRemove(item.id) }; remove.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil); remove.imagePosition = .imageOnly; remove.isBordered = false
                remove.identifier = .init("Docklark.AI.Attachment.Remove." + item.id.uuidString); remove.setAccessibilityLabel("移除附件 " + item.name)
                remove.widthAnchor.constraint(equalToConstant: 22).isActive = true
                views = [preview, remove]
            } else { views = [preview] }
            let chip = NSStackView(views: views); chip.spacing = 0; chip.heightAnchor.constraint(equalToConstant: 28).isActive = true
            row.addArrangedSubview(chip)
        }
    }
}

@MainActor
enum AIAttachmentPreview {
    static func show(_ item: AIAttachment, from window: NSWindow?) {
        guard let window else { return }
        let alert = NSAlert(); alert.messageText = item.name
        alert.informativeText = item.kind == .image ? "图片将随本次消息发送到所选供应商。" : "仅发送以下文字内容；凭据已按规则遮盖。PDF 附带可提取的文字。"
        let content: NSView
        if item.kind == .image {
            let image = NSImageView(frame: NSRect(x: 0, y: 0, width: 580, height: 360)); image.image = NSImage(data: item.data ?? Data()); image.imageScaling = .scaleProportionallyUpOrDown; content = image
        } else {
            let text = NSTextView(); text.isEditable = false; text.isRichText = false; text.font = .monospacedSystemFont(ofSize: 12, weight: .regular); text.string = item.text ?? ""
            text.autoresizingMask = [.width]; text.textContainer?.widthTracksTextView = true
            let scroll = AIOverlayScrollView(frame: NSRect(x: 0, y: 0, width: 580, height: 360)); scroll.documentView = text; scroll.hasVerticalScroller = true; content = scroll
        }
        alert.accessoryView = content; alert.addButton(withTitle: "关闭"); alert.beginSheetModal(for: window)
    }
}

@MainActor
final class AIContextUsageView: NSView {
    private let ring = AIContextRing(), label = NSTextField(labelWithString: "")
    private var candidates: [String] = []
    private var preferredWidth: NSLayoutConstraint!
    override var intrinsicContentSize: NSSize {
        NSSize(width: min(160, max(56, measuredWidth(candidates.first ?? ""))), height: 14)
    }
    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = .init("Docklark.AI.ContextUsage")
        label.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular); label.textColor = .secondaryLabelColor
        label.identifier = .init("Docklark.AI.ContextCapacity"); label.setAccessibilityLabel("上下文窗口使用量")
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        label.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [ring, label]); row.spacing = 5; pin(row, to: self)
        ring.widthAnchor.constraint(equalToConstant: 14).isActive = true; ring.heightAnchor.constraint(equalToConstant: 14).isActive = true
        widthAnchor.constraint(greaterThanOrEqualToConstant: 56).isActive = true
        widthAnchor.constraint(lessThanOrEqualToConstant: 160).isActive = true
        preferredWidth = widthAnchor.constraint(equalToConstant: 56); preferredWidth.priority = .init(200); preferredWidth.isActive = true
        setContentCompressionResistancePriority(.init(100), for: .horizontal)
        setContentHuggingPriority(.defaultHigh, for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    func update(_ usage: AIContextUsageSnapshot, capacity: Int, capacityEstimated: Bool) {
        let value = Double(usage.tokens) / Double(max(1, capacity)); ring.fraction = min(1, max(0, value))
        let next = "上下文 " + (usage.estimated ? "约 " : "") + AIContextUsageSnapshot.countLabel(usage.tokens) + " / " + AIContextCapacity.label(capacity) + " Token · " + String(format: "%.1f%%", value * 100)
        let ratio = (usage.estimated ? "≈ " : "") + AIContextUsageSnapshot.countLabel(usage.tokens) + " / " + AIContextCapacity.label(capacity)
        candidates = [ratio + " · " + String(format: "%.1f%%", value * 100), ratio, String(format: "%.1f%%", value * 100)]
        preferredWidth.constant = intrinsicContentSize.width
        if bounds.width > 0 { fitLabel() } else { label.stringValue = next }
        invalidateIntrinsicContentSize()
        let detail = usage.estimated ? "预估包含最近请求、当前草稿和待发送附件；图片 Token 为估算。" : "最近一次 API 请求的输入与输出 Token，使用供应商返回的用量；不累计多轮账单用量。"
        toolTip = next + "\n" + detail + (capacityEstimated ? " 模型容量未提供，使用估算值；可在设置调整。" : " 分母为当前模型的上下文窗口。")
        label.toolTip = toolTip; ring.toolTip = toolTip
        label.setAccessibilityHelp(toolTip)
    }
    override func layout() { super.layout(); fitLabel() }
    private func measuredWidth(_ text: String) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: label.font!]).width) + 19
    }
    private func fitLabel() {
        guard bounds.width > 0, !candidates.isEmpty else { return }
        let text = candidates.first { measuredWidth($0) <= bounds.width + 0.5 } ?? candidates.last!
        if label.stringValue != text { label.stringValue = text }
    }
}

@MainActor
private final class AIContextRing: NSView {
    var fraction: Double = 0 { didSet { if abs(oldValue - fraction) > 0.00001 { needsDisplay = true } } }
    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 2, dy: 2)
        NSColor.tertiaryLabelColor.withAlphaComponent(0.4).setStroke(); let track = NSBezierPath(ovalIn: rect); track.lineWidth = 2; track.stroke()
        guard fraction > 0 else { return }
        (fraction > 0.9 ? NSColor.systemOrange : .controlAccentColor).setStroke()
        let path = NSBezierPath(); path.lineWidth = 2; path.lineCapStyle = .round
        path.appendArc(withCenter: NSPoint(x: bounds.midX, y: bounds.midY), radius: rect.width / 2, startAngle: 90, endAngle: 90 - 360 * fraction, clockwise: true); path.stroke()
    }
}
