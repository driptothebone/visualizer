import Foundation

/// Alternate spellings are search terms only. They never change a selection
/// or combine two repositories, profiles or models.
public struct MenuSearchQuery {
    private let terms: [(raw: String, compact: String)]

    public init(_ text: String) {
        terms = text.split(whereSeparator: \.isWhitespace).map {
            let term = String($0)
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

    private static let digits = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]

    private static func compact(_ value: String) -> String {
        let folded = value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        let words = folded.split { !$0.isLetter && !$0.isNumber }
        return words.map { word in
            guard let digit = digits.firstIndex(where: { word.hasPrefix($0) }) else { return String(word) }
            return String(digit) + word.dropFirst(digits[digit].count)
        }.joined()
    }
}
