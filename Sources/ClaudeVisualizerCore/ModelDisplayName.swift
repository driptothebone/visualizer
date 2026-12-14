import Foundation

public enum ModelDisplayName {
    public static func shortName(for model: String) -> String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let normalized = trimmed.lowercased()
        if let claudeName = claudeShortName(from: normalized, original: trimmed) {
            return claudeName
        }

        if normalized.split(separator: "/").last == "gpt-6.3-astra" { return "GPT-6.3-astra" }
        if normalized.contains("gpt-6.1-sol") { return "GPT-6.1-sol" }
        if normalized.contains("gpt-6-astra") { return "GPT-6-astra" }
        if normalized.contains("gpt-6-sol") { return "GPT-6-sol" }
        if normalized.contains("gpt-6-luna") { return "GPT-6-luna" }
        if normalized.contains("gpt-5.6-sol") { return "GPT-5.6-sol" }
        if normalized.contains("gpt-5.6-terra") { return "GPT-5.6-terra" }
        if normalized.contains("gpt-5.6-luna") { return "GPT-5.6-luna" }
        if normalized.contains("gpt-5.6") { return "GPT-5.6" }
        if normalized.contains("gpt-5.4-mini") { return "GPT-5.4m" }
        if normalized.contains("gpt-5.4-nano") { return "GPT-5.4n" }
        if normalized.contains("gpt-5.5") { return "GPT-5.5" }
        if normalized.contains("gpt-5.4") { return "GPT-5.4" }
        if normalized.contains("gpt-5.3") { return "GPT-5.3" }
        if normalized.contains("gpt-5.2") { return "GPT-5.2" }
        if normalized.contains("gpt-5") { return "GPT-5" }
        if normalized.contains("gpt-4") { return "GPT-4" }
        if let geminiName = geminiShortName(normalized) { return geminiName }

        return trimmed
    }

    /// Issue #5: `google/gemini-4-neon-high` reads "Gemini 4 Neon High". The
    /// namespace is dropped; every other part of the id stays visible.
    private static func geminiShortName(_ normalized: String) -> String? {
        let name = normalized.split(separator: "/").last.map(String.init) ?? normalized
        guard name.hasPrefix("gemini-") else { return nil }
        let parts = name.split(separator: "-").map(String.init)
        guard parts.count >= 2 else { return nil }
        let words = parts.dropFirst().map { part -> String in
            guard let first = part.first, first.isLetter else { return part }
            return part.count <= 2 ? part : String(first).uppercased() + part.dropFirst()
        }
        return (["Gemini"] + words).joined(separator: " ")
    }

    private static func claudeShortName(from normalized: String, original: String) -> String? {
        let slug = normalized.hasPrefix("claude-")
            ? String(normalized.dropFirst("claude-".count))
            : normalized

        for family in ["fable", "mythos", "opus", "sonnet", "haiku"] {
            guard let range = slug.range(of: family) else { continue }

            let beforeFamily = trimHyphens(String(slug[..<range.lowerBound]))
            let afterFamily = trimHyphens(String(slug[range.upperBound...]))
            let versionSlug = beforeFamily.isEmpty ? afterFamily : beforeFamily
            let familyName = String(family.prefix(1)).uppercased() + String(family.dropFirst())

            if versionSlug.isEmpty {
                return familyName
            }
            return "\(familyName) \(formattedClaudeVersion(versionSlug))"
        }

        if original.lowercased().hasPrefix("claude-") {
            return String(original.dropFirst("claude-".count))
        }
        return nil
    }

    private static func formattedClaudeVersion(_ slug: String) -> String {
        let parts = slug.split(separator: "-", omittingEmptySubsequences: true).map(String.init)
        if parts.count >= 2, isNumeric(parts[0]), isNumeric(parts[1]) {
            let rest = parts.dropFirst(2)
            let suffix = rest.isEmpty ? "" : "-\(rest.joined(separator: "-"))"
            return "\(parts[0]).\(parts[1])\(suffix)"
        }
        return slug
    }

    private static func trimHyphens(_ value: String) -> String {
        value.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    private static func isNumeric(_ value: String) -> Bool {
        !value.isEmpty && value.allSatisfy { $0 >= "0" && $0 <= "9" }
    }
}
