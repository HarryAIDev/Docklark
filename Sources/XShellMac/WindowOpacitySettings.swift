import AppKit

@MainActor
final class WindowOpacitySettings: NSObject {
    static let shared = WindowOpacitySettings()
    static let changed = Notification.Name("Docklark.WindowOpacityChanged")
    private let defaults: UserDefaults
    private let windows = NSHashTable<NSWindow>.weakObjects()
    private var controller: WindowOpacityController?
    private(set) var enabled: Bool
    private(set) var percent: Int
    var alpha: CGFloat { enabled ? CGFloat(percent) / 100 : 1 }
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = defaults.bool(forKey: "Docklark.WindowTransparencyEnabled")
        let stored = defaults.object(forKey: "Docklark.WindowOpacityPercent") as? NSNumber
        percent = min(100, max(20, stored?.intValue ?? 100))
        super.init()
    }
    func register(_ window: NSWindow) { windows.add(window); window.alphaValue = alpha }
    func unregister(_ window: NSWindow) { windows.remove(window) }
    func set(enabled: Bool, percent: Int) {
        self.enabled = enabled; self.percent = min(100, max(20, percent))
        defaults.set(enabled, forKey: "Docklark.WindowTransparencyEnabled")
        defaults.set(self.percent, forKey: "Docklark.WindowOpacityPercent")
        for window in windows.allObjects { window.alphaValue = alpha }
        NotificationCenter.default.post(name: Self.changed, object: self)
    }
    func restoreDefaults() { set(enabled: false, percent: 100) }
    func makeMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: "窗口透明度…", action: #selector(showSettings), keyEquivalent: "")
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
    let enabled = NSButton(checkboxWithTitle: "启用窗口透明", target: nil, action: nil)
    let slider = NSSlider(value: 100, minValue: 20, maxValue: 100, target: nil, action: nil)
    let percent = label("100%")
    init(settings: WindowOpacitySettings) {
        self.settings = settings
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 470, height: 178),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "窗口透明度"; window.isReleasedWhenClosed = false
        enabled.target = self; enabled.action = #selector(update)
        slider.target = self; slider.action = #selector(update); slider.isContinuous = true
        slider.widthAnchor.constraint(equalToConstant: 275).isActive = true
        percent.widthAnchor.constraint(equalToConstant: 42).isActive = true
        let row = NSStackView(views: [label("不透明度"), slider, percent]); row.spacing = 10
        let note = label("应用于所有工作台窗口，终端文字和控件也会一起变淡。", small: true)
        let restore = ActionButton("恢复默认") { [weak settings] in settings?.restoreDefaults() }
        let stack = NSStackView(views: [enabled, row, note, restore]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 14
        if let root = window.contentView { pin(stack, to: root, inset: 18) }
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: WindowOpacitySettings.changed, object: settings)
        refresh(); window.center()
    }
    required init?(coder: NSCoder) { fatalError("Use init(settings:)") }
    @objc private func refresh() {
        enabled.state = settings.enabled ? .on : .off
        slider.integerValue = settings.percent; slider.isEnabled = settings.enabled
        percent.stringValue = "\(settings.percent)%"
    }
    @objc private func update() { settings.set(enabled: enabled.state == .on, percent: Int(slider.doubleValue.rounded())) }
}
