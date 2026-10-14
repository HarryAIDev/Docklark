import Foundation

/// UI changes and startup use the same persisted policy; the logger synchronizes worker reads.
@MainActor
public final class RuntimeLogPreferences {
    public static let shared = RuntimeLogPreferences()
    public static let storageKey = "Docklark.RuntimeLog.Verbosity"
    private let defaults: UserDefaults
    private let logger: RuntimeLog
    public init(defaults: UserDefaults = .standard, logger: RuntimeLog = .shared) {
        self.defaults = defaults; self.logger = logger
    }
    public var verbosity: RuntimeLog.Verbosity {
        RuntimeLog.Verbosity(rawValue: defaults.string(forKey: Self.storageKey) ?? "") ?? .info
    }
    public func apply() { logger.setVerbosity(verbosity) }
    public func setVerbosity(_ value: RuntimeLog.Verbosity) {
        defaults.set(value.rawValue, forKey: Self.storageKey)
        logger.setVerbosity(value)
    }
}
