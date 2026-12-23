import Foundation

/// Alternate spellings are search terms only. They never change a selection
/// or combine two repositories, profiles or models.
public struct MenuSearchQuery: Sendable {
    private let terms: [(raw: String, compact: String)]

    public init(_ text: String) {
        terms = text.split(whereSeparator: \.isWhitespace).map {
            let term = Self.fold(String($0))
            return (term, Self.compact(term))
        }
    }

    public func matches(_ label: String) -> Bool {
        var compact: String?
        for term in terms {
            if label.range(of: term.raw, options: [.caseInsensitive, .diacriticInsensitive]) != nil { continue }
            guard !term.compact.isEmpty else { return false }
            if compact == nil { compact = Self.compact(label) }
            if compact?.contains(term.compact) != true { return false }
        }
        return true
    }

    /// Index each name once in a large report. Keep the original spelling
    /// as well, so punctuation-only searches and exact names still work.
    public static func index(_ label: String) -> String {
        let folded = fold(label)
        let alternate = compact(folded)
        return folded == alternate || alternate.isEmpty ? folded : folded + "\n" + alternate
    }

    public var isEmpty: Bool { terms.isEmpty }

    public func matchesIndexed(_ text: String) -> Bool {
        terms.allSatisfy {
            text.contains($0.raw) || (!$0.compact.isEmpty && $0.compact != $0.raw && text.contains($0.compact))
        }
    }

    private static func fold(_ value: String) -> String {
        value.utf8.allSatisfy { $0 < 0x80 } ? value.lowercased()
            : value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private static let digits = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]

    private static func compact(_ value: String) -> String {
        let folded = fold(value)
        let words = folded.split { !$0.isLetter && !$0.isNumber }
        return words.map { word in
            guard let digit = digits.firstIndex(where: { word.hasPrefix($0) }) else { return String(word) }
            return String(digit) + word.dropFirst(digits[digit].count)
        }.joined()
    }
}
