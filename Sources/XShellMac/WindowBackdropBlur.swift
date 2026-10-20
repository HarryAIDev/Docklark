import AppKit
import Darwin

/// Blurs the WindowServer backdrop itself, without mixing unfiltered pixels back
/// into the window. AppKit materials do not expose an adjustable blur radius.
@MainActor
final class WindowBackdropBlur {
    typealias Setter = (UInt32, UInt32) -> Bool
    static let maximumRadius = 120

    // This is private WindowServer SPI, also used by native terminal emulators.
    // Resolve it at runtime rather than making it a required linker dependency.
    // Only our own window IDs are passed in; no screen capture is involved.
    private static let nativeSetter: Setter? = {
        typealias Connection = @convention(c) () -> UInt32
        typealias SetRadius = @convention(c) (UInt32, UInt32, UInt32) -> Int32
        guard let handle = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(handle) }
        guard let connectionSymbol = dlsym(handle, "CGSMainConnectionID"),
              let radiusSymbol = dlsym(handle, "CGSSetWindowBackgroundBlurRadius") else { return nil }
        let connection = unsafeBitCast(connectionSymbol, to: Connection.self)
        let setRadius = unsafeBitCast(radiusSymbol, to: SetRadius.self)
        return { windowID, radius in setRadius(connection(), windowID, radius) == 0 }
    }()
    static var isAvailable: Bool { nativeSetter != nil }

    private let setter: Setter?
    private(set) var windowID: UInt32?
    private(set) var appliedRadius: UInt32?

    init() { setter = Self.nativeSetter }
    init(setter: Setter?) { self.setter = setter }

    @discardableResult
    func apply(windowNumber: Int, radius: Int, force: Bool = false) -> Bool {
        guard windowNumber > 0, let nextWindowID = UInt32(exactly: windowNumber) else {
            clear()
            return false
        }
        if windowID != nextWindowID { clear() }
        let nextRadius = UInt32(min(Self.maximumRadius, max(0, radius)))
        if !force, windowID == nextWindowID, appliedRadius == nextRadius { return true }
        guard let setter, setter(nextWindowID, nextRadius) else { return false }
        windowID = nextWindowID
        appliedRadius = nextRadius
        return true
    }

    func clear() {
        if let windowID, let appliedRadius, appliedRadius > 0 { _ = setter?(windowID, 0) }
        windowID = nil
        appliedRadius = nil
    }
}
