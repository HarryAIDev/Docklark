#if !SWIFTTERM_EMBEDDED
import Foundation

/// One compiled query and one deadline for the entire immutable text batch.
/// ICU's progress callback interrupts backtracking even before the first match.
final class BoundedSearch {
    let expression: NSRegularExpression?
    let options: SearchOptions
    let term: String
    let error: String?
    let deadline: TimeInterval
    private(set) var limited = false
    private(set) var remaining = 50_000
    init(term: String, options: SearchOptions, seconds: TimeInterval = 0.2) {
        self.term = term; self.options = options
        deadline = ProcessInfo.processInfo.systemUptime + seconds
        do {
            expression = try NSRegularExpression(pattern: options.regex ? term : NSRegularExpression.escapedPattern(for: term),
                options: options.caseSensitive ? [] : [.caseInsensitive])
            error = nil
        } catch { expression = nil; self.error = error.localizedDescription }
    }
    func shouldStop() -> Bool {
        if Task.isCancelled || remaining <= 0 || ProcessInfo.processInfo.systemUptime >= deadline { limited = true }
        return limited
    }
    func reserveCached(_ count: Int) -> Int {
        let accepted = min(count, remaining)
        remaining -= accepted
        if accepted < count { limited = true }
        return accepted
    }
    func ranges(in text: String) -> [NSRange] {
        guard !term.isEmpty, let expression, !shouldStop() else { return [] }
        var result: [NSRange] = []
        let string = text as NSString
        expression.enumerateMatches(in: text, options: [.reportProgress, .withoutAnchoringBounds, .withTransparentBounds],
                                     range: NSRange(location: 0, length: string.length)) { match, _, stop in
            if self.shouldStop() { stop.pointee = true; return }
            guard let match else { return }
            let range = match.range
            // Zero-width assertions have no terminal cells to decorate. Continue
            // enumeration (rather than dropping subsequent nonempty matches).
            guard range.length > 0 else { return }
            if self.options.wholeWord {
                let word = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_"))
                let before = range.location > 0 ? UnicodeScalar(string.character(at: range.location - 1)) : nil
                let after = NSMaxRange(range) < string.length ? UnicodeScalar(string.character(at: NSMaxRange(range))) : nil
                if before.map(word.contains) == true || after.map(word.contains) == true { return }
            }
            result.append(range); self.remaining -= 1
        }
        return result
    }
}
#endif
