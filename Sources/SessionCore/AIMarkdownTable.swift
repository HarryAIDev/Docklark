import Foundation

public struct AIMarkdownTable: Equatable, Sendable {
    public let headers: [String]
    public let rows: [[String]]
    public init(headers: [String], rows: [[String]]) { self.headers = headers; self.rows = rows }
    public var markdown: String {
        func line(_ cells: [String]) -> String {
            "| " + cells.map { $0.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "<br>") }.joined(separator: " | ") + " |"
        }
        return ([line(headers), line(headers.map { _ in "---" })] + rows.map(line)).joined(separator: "\n") + "\n"
    }
    public var csv: String {
        ([headers] + rows).map { $0.map { "\"" + Self.exportCell($0).replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"
    }
    public var tsv: String { ([headers] + rows).map { $0.map { Self.exportCell($0).replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }.joined(separator: "\t") }.joined(separator: "\n") }
    private static func exportCell(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first, "=+-@".contains(first) else { return text }
        if trimmed.range(of: "^-?[0-9]+(?:\\.[0-9]+)?%?$", options: .regularExpression) != nil { return text }
        return "'" + text
    }
}
public enum AIMarkdownSection: Equatable, Sendable {
    case text(String), table(AIMarkdownTable)
    public static func parse(_ text: String) -> [Self] {
        let lines = text.components(separatedBy: "\n")
        var result: [Self] = [], prose: [String] = [], index = 0
        func flush() { if !prose.isEmpty { result.append(.text(prose.joined(separator: "\n"))); prose = [] } }
        while index < lines.count {
            let header = cells(lines[index])
            if index + 1 < lines.count, header.count >= 2, header.count <= 16 {
                let divider = cells(lines[index + 1])
                if divider.count == header.count && divider.allSatisfy({ $0.range(of: "^:?-{3,}:?$", options: .regularExpression) != nil }) {
                    flush(); index += 2
                    var rows: [[String]] = []
                    while index < lines.count {
                        let row = cells(lines[index]); guard row.count == header.count else { break }
                        rows.append(row); index += 1
                    }
                    result.append(.table(AIMarkdownTable(headers: header, rows: rows))); continue
                }
            }
            prose.append(lines[index]); index += 1
        }
        flush(); return result
    }
    private static func cells(_ line: String) -> [String] {
        let text = line.trimmingCharacters(in: .whitespaces)
        guard text.contains("|") else { return [] }
        var result: [String] = [], value = "", quoted = false, escaped = false
        for c in text {
            if escaped { value.append(c); escaped = false; continue }
            if c == "\\" { escaped = true; continue }
            if c == "`" { quoted.toggle(); value.append(c); continue }
            if c == "|", !quoted { result.append(value.trimmingCharacters(in: .whitespaces)); value = "" }
            else { value.append(c) }
        }
        if escaped { value.append("\\") }
        result.append(value.trimmingCharacters(in: .whitespaces))
        if text.first == "|", result.first == "" { result.removeFirst() }
        if text.last == "|", result.last == "" { result.removeLast() }
        return result
    }
}
