import AppKit

/// At most one message/layout update per display interval. Finishing, switching
/// conversations and stopping flush immediately instead of dropping the tail.
@MainActor
final class AIFrameCoalescer {
    private var pending: DispatchWorkItem?
    private var ticket: UInt64 = 0
    private let action: () -> Void
    init(action: @escaping () -> Void) { self.action = action }
    func request(immediate: Bool = false) {
        if immediate { cancel(); action(); return }
        guard pending == nil else { return }
        let expected = ticket
        let item = DispatchWorkItem { [weak self] in guard let self, ticket == expected else { return }; pending = nil; action() }
        pending = item; DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60.0, execute: item)
    }
    func cancel() { ticket &+= 1; pending?.cancel(); pending = nil }
}

/// Follow new content with continuous movement, without taking the viewport
/// away from someone reading earlier messages or dragging the scrollbar.
@MainActor
final class AIConversationScrollView: AIOverlayScrollView {
    private(set) var followsLatest = true
    var onFollowingChanged: (() -> Void)?
    var reducesMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private var timer: Timer?
    private var lastFrameTime = 0.0
    private var applyingScroll = false
    private var previousOrigin: CGFloat = 0
    private var followingOrigin: CGFloat = 0
    private var heldDocumentHeight: CGFloat = 0
    private var holdingExtent = false
    private var stabilizingExtent = false
    private var lastWidth: CGFloat = 0
    private var resizingUntil = 0.0
    private var navigatingTowardEndUntil = 0.0
    var distanceFromLatest: CGFloat { max(0, latestOrigin - contentView.bounds.minY) }
    private var latestOrigin: CGFloat {
        guard let documentView else { return 0 }
        return max(0, documentView.bounds.height - contentView.bounds.height + contentView.contentInsets.bottom)
    }
    override var documentView: NSView? {
        get { super.documentView }
        set {
            if let old = super.documentView { NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: old) }
            super.documentView = newValue
            if let newValue {
                newValue.postsFrameChangedNotifications = true
                NotificationCenter.default.addObserver(self, selector: #selector(documentResized), name: NSView.frameDidChangeNotification, object: newValue)
            }
        }
    }
    override init(frame: NSRect) {
        super.init(frame: frame)
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged), name: NSView.boundsDidChangeNotification, object: contentView)
    }
    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError("Use init") }
    func prepareContentUpdate(streaming: Bool, reset: Bool = false) {
        if reset { resetExtent() }
        if streaming, followsLatest {
            if !holdingExtent { heldDocumentHeight = documentView?.bounds.height ?? 0; followingOrigin = contentView.bounds.minY }
            holdingExtent = true
        }
    }
    private func resetExtent() {
        holdingExtent = false; heldDocumentHeight = 0
        applyingScroll = true
        var insets = contentView.contentInsets; insets.bottom = 0; contentView.contentInsets = insets
        applyingScroll = false; followingOrigin = contentView.bounds.minY
    }
    @objc private func documentResized() { stabilizeExtent(); contentDidChange() }
    private func stabilizeExtent() {
        guard holdingExtent, followsLatest, !stabilizingExtent, let documentView else { return }
        stabilizingExtent = true; defer { stabilizingExtent = false }
        let now = ProcessInfo.processInfo.systemUptime, width = contentView.bounds.width
        if lastWidth > 0, abs(width - lastWidth) > 1 { resizingUntil = now + 0.2 }
        lastWidth = width
        let height = documentView.bounds.height
        // Width changes are an explicit resize, not a stream correction.
        if now < resizingUntil { heldDocumentHeight = height; followingOrigin = contentView.bounds.minY }
        heldDocumentHeight = max(heldDocumentHeight, height)
        // Retain a small tail during Markdown/table reflow. Otherwise ClipView
        // clamps up to a temporary shorter document and then animates down again.
        let padding = min(128, max(0, heldDocumentHeight - height))
        heldDocumentHeight = height + padding
        if abs(contentView.contentInsets.bottom - padding) > 0.1 {
            applyingScroll = true
            var insets = contentView.contentInsets; insets.bottom = padding; contentView.contentInsets = insets
            applyingScroll = false
        }
        if followingOrigin > contentView.bounds.minY, followingOrigin <= latestOrigin + 0.5 { move(to: followingOrigin) }
    }
    func contentDidChange(immediate: Bool = false) {
        stabilizeExtent()
        onFollowingChanged?()
        guard followsLatest else { return }
        if immediate || reducesMotion() || window?.isVisible != true || isHiddenOrHasHiddenAncestor {
            stopAnimation(); move(to: latestOrigin); return
        }
        guard abs(latestOrigin - contentView.bounds.minY) > 0.5 else { return }
        guard timer == nil else { return }
        lastFrameTime = ProcessInfo.processInfo.systemUptime
        let next = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated { self.advance() }
        }
        timer = next; RunLoop.main.add(next, forMode: .common)
    }
    func returnToLatest(animated: Bool = true) {
        resetExtent()
        setFollowing(true)
        contentDidChange(immediate: !animated || distanceFromLatest > contentView.bounds.height * 2)
    }
    func pauseFollowing() { navigatingTowardEndUntil = 0; setFollowing(false) }
    func beginUserNavigation() { setFollowing(false); navigatingTowardEndUntil = .infinity }
    func endUserNavigation() {
        navigatingTowardEndUntil = ProcessInfo.processInfo.systemUptime + 0.3
        if distanceFromLatest < 1 { setFollowing(true) }
    }
    func stopAnimation() { timer?.invalidate(); timer = nil }
    private func setFollowing(_ value: Bool) {
        guard followsLatest != value else { return }; followsLatest = value
        if !value { stopAnimation() }; onFollowingChanged?()
    }
    private func move(to y: CGFloat) {
        applyingScroll = true
        contentView.scroll(to: NSPoint(x: 0, y: max(0, y))); reflectScrolledClipView(contentView)
        applyingScroll = false; previousOrigin = contentView.bounds.minY
        if followsLatest { followingOrigin = contentView.bounds.minY }
    }
    private func advance() {
        guard followsLatest, window?.isVisible == true, !isHiddenOrHasHiddenAncestor else { stopAnimation(); return }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = min(0.05, max(0.001, now - lastFrameTime)); lastFrameTime = now
        let target = latestOrigin, current = contentView.bounds.minY, difference = target - current
        if difference <= 1 { if difference > 0 { move(to: target) }; stopAnimation(); return }
        if reducesMotion() { move(to: target); stopAnimation(); return }
        let speed = max(720, contentView.bounds.height * 2.5)
        let step = min(abs(difference) * (1 - exp(-elapsed / 0.085)), speed * elapsed)
        move(to: current + step)
    }
    @objc private func boundsChanged() {
        let current = contentView.bounds.minY; defer { previousOrigin = current }
        guard !applyingScroll else { return }
        if !followsLatest, contentView.bounds.minY <= max(0, (documentView?.bounds.height ?? 0) - contentView.bounds.height) { resetExtent() }
        // Bounds also move when AppKit lays out text or changes insets. Only
        // actual navigation may pause/resume following, never geometry alone.
        if !followsLatest, ProcessInfo.processInfo.systemUptime <= navigatingTowardEndUntil,
           current >= previousOrigin, distanceFromLatest < 1 { setFollowing(true) }
        onFollowingChanged?()
    }
    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaY) > 0 {
            pauseFollowing()
            if event.scrollingDeltaY < 0 { navigatingTowardEndUntil = ProcessInfo.processInfo.systemUptime + 0.5 }
        }
        super.scrollWheel(with: event)
        flashScrollers()
    }
    override func keyDown(with event: NSEvent) {
        if [115, 116, 119, 121, 125, 126].contains(event.keyCode) {
            pauseFollowing()
            if [119, 121, 125].contains(event.keyCode) { navigatingTowardEndUntil = ProcessInfo.processInfo.systemUptime + 0.5 }
        }
        super.keyDown(with: event)
    }
    override func layout() { super.layout(); contentDidChange() }
    override func viewWillMove(toWindow newWindow: NSWindow?) { if newWindow == nil { stopAnimation() }; super.viewWillMove(toWindow: newWindow) }
    override func viewDidHide() { super.viewDidHide(); stopAnimation() }
}

@MainActor
final class AIResponseTextField: NSTextField {
    override func mouseDown(with event: NSEvent) {
        var parent = superview
        while let view = parent {
            if let conversation = view as? AIConversationScrollView { conversation.pauseFollowing(); break }
            parent = view.superview
        }
        super.mouseDown(with: event)
    }
}
