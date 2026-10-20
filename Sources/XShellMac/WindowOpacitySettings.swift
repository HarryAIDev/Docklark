import SessionCore
import AppKit

@MainActor
final class WindowOpacitySettings: NSObject {
    static let shared = WindowOpacitySettings()
    static let changed = Notification.Name("Docklark.WindowOpacityChanged")
    private let defaults: UserDefaults
    private let windows = NSHashTable<NSWindow>.weakObjects()
    private var controller: WindowOpacityController?
    private let reduceTransparency: () -> Bool
    private(set) var enabled: Bool
    private(set) var percent: Int
    private(set) var blurEnabled: Bool
    var transparencyAllowed: Bool { enabled && !reduceTransparency() }
    var backgroundOpacity: CGFloat { transparencyAllowed ? CGFloat(percent) / 100 : 1 }
    var effectiveBlur: Bool { transparencyAllowed && blurEnabled && percent < 100 }
    init(defaults: UserDefaults = .standard,
         reduceTransparency: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }) {
        self.defaults = defaults
        self.reduceTransparency = reduceTransparency
        enabled = defaults.bool(forKey: "Docklark.WindowTransparencyEnabled")
        blurEnabled = defaults.bool(forKey: "Docklark.WindowBlurEnabled")
        let stored = defaults.object(forKey: "Docklark.WindowOpacityPercent") as? NSNumber
        percent = min(100, max(20, stored?.intValue ?? 100))
        super.init()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(accessibilityChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }
    deinit { NSWorkspace.shared.notificationCenter.removeObserver(self) }
    private func apply(to window: NSWindow) {
        window.alphaValue = 1
        window.isOpaque = !transparencyAllowed
        window.backgroundColor = transparencyAllowed ? .clear : .windowBackgroundColor
        window.titlebarAppearsTransparent = transparencyAllowed
    }
    func register(_ window: NSWindow) { windows.add(window); apply(to: window) }
    func unregister(_ window: NSWindow) { windows.remove(window) }
    func set(enabled: Bool, percent: Int, blurEnabled: Bool? = nil) {
        self.enabled = enabled; self.percent = min(100, max(20, percent))
        if let blurEnabled { self.blurEnabled = blurEnabled }
        defaults.set(enabled, forKey: "Docklark.WindowTransparencyEnabled")
        defaults.set(self.percent, forKey: "Docklark.WindowOpacityPercent")
        defaults.set(self.blurEnabled, forKey: "Docklark.WindowBlurEnabled")
        accessibilityChanged()
    }
    @objc func accessibilityChanged() {
        for window in windows.allObjects { apply(to: window) }
        NotificationCenter.default.post(name: Self.changed, object: self)
    }
    func restoreDefaults() { set(enabled: false, percent: 100, blurEnabled: false) }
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
    let slider = NSSlider(value: 100, minValue: 20, maxValue: 100, target: nil, action: nil)
    let percent = label("100%")
    init(settings: WindowOpacitySettings) {
        self.settings = settings
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 218),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = L10n.text("window_opacity_settings.window_opacity"); window.isReleasedWhenClosed = false
        enabled.target = self; enabled.action = #selector(update)
        blur.target = self; blur.action = #selector(update)
        slider.target = self; slider.action = #selector(update); slider.isContinuous = true
        slider.widthAnchor.constraint(equalToConstant: 275).isActive = true
        percent.widthAnchor.constraint(equalToConstant: 42).isActive = true
        let row = NSStackView(views: [label(L10n.text("window_opacity_settings.opacity")), slider, percent]); row.spacing = 10
        let note = label(L10n.text("window_opacity_settings.background_help"), small: true)
        note.maximumNumberOfLines = 0; note.lineBreakMode = .byWordWrapping
        note.widthAnchor.constraint(equalToConstant: 524).isActive = true
        let restore = ActionButton(L10n.text("common.restore_defaults")) { [weak settings] in settings?.restoreDefaults() }
        let stack = NSStackView(views: [enabled, row, blur, note, restore]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 14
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
    }
    @objc private func update() {
        settings.set(enabled: enabled.state == .on, percent: Int(slider.doubleValue.rounded()), blurEnabled: blur.state == .on)
    }
}
