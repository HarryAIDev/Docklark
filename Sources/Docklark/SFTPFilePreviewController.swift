import AppKit
import ImageIO
import PDFKit
import SessionCore

@MainActor
final class SFTPFilePreviewController: NSWindowController, NSWindowDelegate {
    private static var windows: [UUID: SFTPFilePreviewController] = [:]
    private let identity = UUID()
    private let endpoint: SFTPEndpoint
    private let path: SFTPRemotePath
    private let isCurrent: () -> Bool
    private let edit: () -> Void
    private let download: () -> Void
    private let content = NSView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let editButton: NSButton
    private var worker: Task<Void, Never>?
    private var validityTimer: Timer?
    private let cancellation = SFTPCancellation()
    private var open = true
    private var snapshot: SFTPTextSnapshot?
    nonisolated static let maximumBytes = 20 * 1024 * 1024
    init(endpoint: SFTPEndpoint, path: SFTPRemotePath, initialSnapshot: SFTPTextSnapshot? = nil, isCurrent: @escaping () -> Bool, edit: @escaping () -> Void, download: @escaping () -> Void) {
        self.endpoint = endpoint; self.path = path; self.isCurrent = isCurrent; self.edit = edit; self.download = download
        editButton = ActionButton(toolText("编辑文本…", "Edit text…"), action: {})
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 850, height: 620), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = toolText("预览 · ", "Preview · ") + path.display; window.isReleasedWhenClosed = false; window.minSize = NSSize(width: 560, height: 380)
        super.init(window: window); window.delegate = self
        let title = NSTextField(wrappingLabelWithString: endpoint.label + " · " + path.display)
        title.isSelectable = true; title.font = .systemFont(ofSize: 12)
        editButton.identifier = .init("Docklark.Preview.Edit"); editButton.isEnabled = false
        (editButton as? ActionButton)?.handler = { [weak self] in guard let self, self.isCurrent() else { return }; self.edit() }
        let save = ActionButton(toolText("下载…", "Download…")) { [weak self] in guard let self, self.isCurrent() else { return }; self.download() }
        let top = NSStackView(views: [title, NSView(), editButton, save]); top.spacing = 8
        let root = NSStackView(views: [top, content, status]); root.orientation = .vertical; root.alignment = .leading; root.spacing = 10
        root.distribution = .fill
        top.setContentHuggingPriority(.required, for: .vertical)
        for view in [top, content, status] { view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        status.font = .systemFont(ofSize: 11); status.isSelectable = true
        status.setContentHuggingPriority(.required, for: .vertical)
        pin(root, to: window.contentView!, inset: 12); window.center()
        status.stringValue = toolText("读取预览…", "Loading preview…")
        if let initialSnapshot { snapshot = initialSnapshot; display(initialSnapshot) } else { load() }
        validityTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkValidity() }
        }
    }
    required init?(coder: NSCoder) { fatalError("Use init") }
    func present() { Self.windows[identity] = self; showWindow(nil); window?.makeKeyAndOrderFront(nil) }
    private func load() {
        let endpoint = endpoint, path = path, token = cancellation
        worker = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { Result { () -> SFTPTextSnapshot in
                let client = try SFTPClient(endpoint: endpoint, cancellation: token); defer { client.close() }
                return try client.readSmallFile(path, maximumBytes: Self.maximumBytes)
            }}.value
            guard let self, open, !token.isCancelled else { return }; worker = nil
            guard isCurrent() else { status.stringValue = toolText("连接已变化，请重新打开预览。", "Connection changed. Open the preview again."); return }
            switch result {
            case .success(let snapshot): self.snapshot = snapshot; display(snapshot)
            case .failure(let error): status.stringValue = error.localizedDescription + toolText(" · 可下载后查看", " · Download to view")
            }
        }
    }
    private func display(_ snapshot: SFTPTextSnapshot) {
        let data = snapshot.data
        let metadata = MetricFormat.bytes(UInt64(data.count)) + " · " + (path.lastName?.display ?? "")
        if data.starts(with: Data("%PDF-".utf8)), let document = PDFDocument(data: data) {
            let pdf = PDFView(); pdf.autoScales = true; pdf.document = document; pin(pdf, to: content)
            status.stringValue = metadata + " · PDF · \(document.pageCount)"; return
        }
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 4096, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) {
            let view = NSImageView(); view.imageScaling = .scaleProportionallyUpOrDown
            view.setContentHuggingPriority(.init(1), for: .vertical)
            view.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)); pin(view, to: content)
            status.stringValue = metadata + " · \(image.width) × \(image.height)"; return
        }
        if data.count <= SFTPTextSnapshot.maximumBytes, let document = SFTPTextDocument.decode(data) {
            let text = NSTextView(); text.isEditable = false; text.isRichText = false; text.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
            text.string = document.text; text.isVerticallyResizable = true; text.autoresizingMask = [.width]; text.textContainer?.widthTracksTextView = true
            text.identifier = .init("Docklark.Preview.Text")
            let scroll = NSScrollView(); scroll.documentView = text; scroll.hasVerticalScroller = true; pin(scroll, to: content)
            editButton.isEnabled = true; status.stringValue = metadata + " · " + document.encoding.rawValue + " · " + document.lineEnding; return
        }
        let hint = NSTextField(wrappingLabelWithString: toolText("此文件无法直接预览。可以下载，或为文本选择编码后编辑。", "Preview unavailable. Download the file, or select a text encoding in the editor."))
        pin(hint, to: content); editButton.isEnabled = data.count <= SFTPTextSnapshot.maximumBytes
        status.stringValue = metadata
    }
    func checkValidity() {
        if !isCurrent() {
            cancellation.cancel(); editButton.isEnabled = false
            status.stringValue = toolText("原连接已结束，正在显示之前读取的预览。", "Connection ended. Showing the previously loaded preview.")
        }
    }
    func windowWillClose(_ notification: Notification) { open = false; validityTimer?.invalidate(); cancellation.cancel(); worker?.cancel(); Self.windows.removeValue(forKey: identity) }
}
