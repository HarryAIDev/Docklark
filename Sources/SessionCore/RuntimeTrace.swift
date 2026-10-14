import Foundation

/// One application operation, not terminal I/O. IDs correlate worker and UI completion.
/// Values must be static operation names or safe numeric/enum metadata.
public struct RuntimeTrace: Sendable {
    public let id: String
    private let category: String
    private let operation: String
    private let context: [String: String]
    private let startedAt: TimeInterval
    private let logger: RuntimeLog
    private let file: String
    private let function: String
    private let line: UInt

    public init(_ category: String, _ operation: String, fields: [String: String] = [:],
                logger: RuntimeLog = .shared, file: String = #fileID,
                function: String = #function, line: UInt = #line) {
        id = UUID().uuidString; self.category = category; self.operation = operation
        context = fields; self.logger = logger; self.file = file; self.function = function; self.line = line
        startedAt = ProcessInfo.processInfo.systemUptime
        event("started")
    }
    public func event(_ stage: String, fields: [String: String] = [:]) {
        logger.debug(category, operation + "." + stage, fields: metadata(fields), file: file, function: function, line: line)
    }
    public func finish(_ outcome: String = "completed", fields: [String: String] = [:]) {
        event(outcome, fields: fields)
    }
    public func fail(_ error: Error) {
        logger.record(.error, category, operation + ".failed", fields: metadata(RuntimeLog.detailedErrorFields(error)),
                      file: file, function: function, line: line)
    }
    private func metadata(_ fields: [String: String]) -> [String: String] {
        var values = context.merging(fields) { _, new in new }
        values["operation_id"] = id
        values["elapsed_ms"] = String(Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000))
        return values
    }
}
