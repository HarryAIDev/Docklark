import SessionCore
import AppKit

@MainActor
final class WindowOpacitySettings: NSObject {
    static let shared = WindowOpacitySettings()
    static let changed = Notification.Name("Docklark.WindowOpacityChanged")
    static let defaultEnabled = true
    static let defaultPercent = 90
    static let defaultBlurEnabled = true
    static let defaultBlurPercent = 50
    private let defaults: UserDefaults
    private let windows = NSHashTable<NSWindow>.weakObjects()
    private var controller: WindowOpacityController?
    private let reduceTransparency: () -> Bool
    private(set) var enabled: Bool
    private(set) var percent: Int
    private(set) var blurEnabled: Bool
    private(set) var blurPercent: Int
    var transparencyAllowed: Bool { enabled && !reduceTransparency() }
    var backgroundOpacity: CGFloat {
        guard transparencyAllowed else { return 1 }
        let value = CGFloat(percent) / 100
        // Keep useful backdrop color at ordinary glass slider values (50–80%).
        // This controls tint only; blur radius is independent of opacity.
        return blurEnabled ? value * value * value : value
    }
    var blurRadius: Int {
        guard transparencyAllowed, blurEnabled, percent < 100, blurPercent > 0 else { return 0 }
        return max(1, Int((Double(blurPercent) * Double(WindowBackdropBlur.maximumRadius) / 100).rounded()))
    }
    var effectiveBlur: Bool { blurRadius > 0 }
    init(defaults: UserDefaults = .standard,
         reduceTransparency: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }) {
        self.defaults = defaults
        self.reduceTransparency = reduceTransparency
        enabled = defaults.object(forKey: "Docklark.WindowTransparencyEnabled") == nil
            ? Self.defaultEnabled : defaults.bool(forKey: "Docklark.WindowTransparencyEnabled")
        blurEnabled = defaults.object(forKey: "Docklark.WindowBlurEnabled") == nil
            ? Self.defaultBlurEnabled : defaults.bool(forKey: "Docklark.WindowBlurEnabled")
        let storedBlur = defaults.object(forKey: "Docklark.WindowBlurPercent") as? NSNumber
        blurPercent = min(100, max(0, storedBlur?.intValue ?? Self.defaultBlurPercent))
        let stored = defaults.object(forKey: "Docklark.WindowOpacityPercent") as? NSNumber
        percent = min(100, max(0, stored?.intValue ?? Self.defaultPercent))
        super.init()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(accessibilityChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }
    deinit { NSWorkspace.shared.notificationCenter.removeObserver(self) }
    private func apply(to window: NSWindow) {
        window.alphaValue = 1
        window.isOpaque = !transparencyAllowed
        // A tiny backing fill keeps WindowServer corner/shadow compositing stable
        // while leaving the visible tint entirely to the workspace surfaces.
        window.backgroundColor = transparencyAllowed
            ? (effectiveBlur ? NSColor(calibratedWhite: 0, alpha: 0.001) : .clear)
            : .windowBackgroundColor
        window.titlebarAppearsTransparent = transparencyAllowed
        // Changing the window's backing can reset compositor properties.
        (window.contentView as? WorkspaceBackgroundView)?.apply(self, forceBackdropRefresh: true)
    }
    func register(_ window: NSWindow) { windows.add(window); apply(to: window) }
    func unregister(_ window: NSWindow) { windows.remove(window) }
    func set(enabled: Bool, percent: Int, blurEnabled: Bool? = nil, blurPercent: Int? = nil) {
        self.enabled = enabled; self.percent = min(100, max(0, percent))
        if let blurEnabled { self.blurEnabled = blurEnabled }
        if let blurPercent { self.blurPercent = min(100, max(0, blurPercent)) }
        defaults.set(enabled, forKey: "Docklark.WindowTransparencyEnabled")
        defaults.set(self.percent, forKey: "Docklark.WindowOpacityPercent")
        defaults.set(self.blurEnabled, forKey: "Docklark.WindowBlurEnabled")
        defaults.set(self.blurPercent, forKey: "Docklark.WindowBlurPercent")
        accessibilityChanged()
    }
    @objc func accessibilityChanged() {
        for window in windows.allObjects { apply(to: window) }
        NotificationCenter.default.post(name: Self.changed, object: self)
    }
    func restoreDefaults() {
        set(enabled: Self.defaultEnabled, percent: Self.defaultPercent,
            blurEnabled: Self.defaultBlurEnabled, blurPercent: Self.defaultBlurPercent)
    }
    func makeMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: L10n.text("common.window_opacity"), action: #selector(showSettings), keyEquivalent: "")
        item.target = self; return item
    }
    @objc func showSettings() {
        if controller == nil { controller = WindowOpacityController(settings: self) }
        controller?.showWindow(nil); controller?.window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
final class WindowOpacityController: NSWindowController {
    private unowned let settings: WindowOpacitySettings
    let enabled = NSButton(checkboxWithTitle: L10n.text("window_opacity_settings.enable_window_transparency"), target: nil, action: nil)
    let blur = NSButton(checkboxWithTitle: L10n.text("window_opacity_settings.enable_blur"), target: nil, action: nil)
    let slider = NSSlider(value: Double(WindowOpacitySettings.defaultPercent), minValue: 0, maxValue: 100, target: nil, action: nil)
    let percent = label("\(WindowOpacitySettings.defaultPercent)%")
    let blurSlider = NSSlider(value: Double(WindowOpacitySettings.defaultBlurPercent), minValue: 0, maxValue: 100, target: nil, action: nil)
    let blurPercent = label("\(WindowOpacitySettings.defaultBlurPercent)%")
    init(settings: WindowOpacitySettings) {
        self.settings = settings
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 270),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = L10n.text("window_opacity_settings.window_opacity"); window.isReleasedWhenClosed = false
        enabled.target = self; enabled.action = #selector(update)
        blur.target = self; blur.action = #selector(update)
        slider.target = self; slider.action = #selector(update); slider.isContinuous = true
        blurSlider.target = self; blurSlider.action = #selector(update); blurSlider.isContinuous = true
        let opacityTitle = label(L10n.text("window_opacity_settings.opacity"))
        let blurTitle = label(L10n.text("window_opacity_settings.blur_strength"))
        for title in [opacityTitle, blurTitle] { title.widthAnchor.constraint(equalToConstant: 122).isActive = true }
        for control in [slider, blurSlider] { control.widthAnchor.constraint(equalToConstant: 275).isActive = true }
        for value in [percent, blurPercent] { value.widthAnchor.constraint(equalToConstant: 42).isActive = true }
        let row = NSStackView(views: [opacityTitle, slider, percent]); row.spacing = 10
        let blurRow = NSStackView(views: [blurTitle, blurSlider, blurPercent]); blurRow.spacing = 10
        let help = L10n.text(WindowBackdropBlur.isAvailable
            ? "window_opacity_settings.background_help" : "window_opacity_settings.fixed_blur_help")
        let note = label(help, small: true)
        note.maximumNumberOfLines = 0; note.lineBreakMode = .byWordWrapping
        note.widthAnchor.constraint(equalToConstant: 524).isActive = true
        let restore = ActionButton(L10n.text("common.restore_defaults")) { [weak settings] in settings?.restoreDefaults() }
        let stack = NSStackView(views: [enabled, row, blur, blurRow, note, restore]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 14
        if let root = window.contentView { pin(stack, to: root, inset: 18) }
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: WindowOpacitySettings.changed, object: settings)
        refresh(); window.center()
    }
    required init?(coder: NSCoder) { fatalError("Use init(settings:)") }
    @objc private func refresh() {
        enabled.state = settings.enabled ? .on : .off
        blur.state = settings.blurEnabled ? .on : .off; blur.isEnabled = settings.enabled
        slider.integerValue = settings.percent; slider.isEnabled = settings.enabled
        percent.stringValue = "\(settings.percent)%"
        blurSlider.integerValue = settings.blurPercent
        blurSlider.isEnabled = settings.enabled && settings.blurEnabled && WindowBackdropBlur.isAvailable
        blurPercent.stringValue = "\(settings.blurPercent)%"
    }
    @objc private func update() {
        settings.set(enabled: enabled.state == .on, percent: Int(slider.doubleValue.rounded()),
            blurEnabled: blur.state == .on, blurPercent: Int(blurSlider.doubleValue.rounded()))
    }
}
