import Foundation

public extension AIToolRecord {
    var commandTitle: String {
        guard name != "get_terminal_context", !command.isEmpty else { return name }
        var source = command
        if !["run_readonly_command", "propose_command"].contains(name), source.hasPrefix(AIToolPolicy.environmentPrefix) { source.removeFirst(AIToolPolicy.environmentPrefix.count) }
        let preview = source.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return "$ " + preview
    }
    var duration: TimeInterval? {
        guard let startedAt, let finishedAt, finishedAt >= startedAt else { return nil }
        return finishedAt.timeIntervalSince(startedAt)
    }
    /// Model inputs and locally bound execution data are distinct fields. Never
    /// reconstruct missing historical arguments or claim a planned script ran.
    func parametersJSON(target: AITerminalTarget?) -> String {
        var value: [String: Any]
        if let arguments, let json = try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any] { value = json }
        else if let arguments { value = ["arguments": arguments] }
        else { value = ["argumentsRecorded": false] }
        if let target { value["sessionId"] = target.sessionID.uuidString }
        if name != "get_terminal_context", !command.isEmpty, value["command"] == nil { value["command"] = command }
        // Keep the requested command readable; the bound, normalized script is
        // separate. Internal IDs remain stored without crowding the disclosure.
        if let executedCommand { value["executedCommand"] = executedCommand }
        let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
    func recording(_ call: AIToolCall, fallbackCommand: String = "", secrets: [String] = []) -> Self {
        var result = self
        result.callID = AIContextPolicy.redact(call.id, secrets: secrets)
        if let parameters = try? call.parameters(), let data = try? JSONSerialization.data(withJSONObject: parameters.mapValues { AIContextPolicy.redact($0, secrets: secrets) }, options: [.sortedKeys, .withoutEscapingSlashes]) {
            result.arguments = String(decoding: data, as: UTF8.self)
        } else { result.arguments = AIContextPolicy.redact(AIContextPolicy.bounded(call.arguments, maximumBytes: 16384), secrets: secrets) }
        if result.command.isEmpty { result.command = fallbackCommand }
        result.command = AIContextPolicy.redact(result.command, secrets: secrets)
        result.output = AIContextPolicy.redact(result.output, secrets: secrets)
        result.executedCommand = result.executedCommand.map { AIContextPolicy.redact($0, secrets: secrets) }
        result.actualTarget = result.actualTarget.map { AIContextPolicy.redact($0, secrets: secrets) }
        return result
    }
}
