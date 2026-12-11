import Foundation

/// Google Gemini model ids as the price list matches them (issue #5).
///
/// A provider namespace (`google/gemini-4-neon`, `models/gemini-4-neon`) is
/// harmless, and Antigravity's ENUMERATED effort variants (`-extra-low`,
/// `-low`, `-medium`, `-high`, `-tiered`) share their base model's price. Any
/// other suffix is not evidence of a price: `gemini-4-neon-preview-x` is not
/// `gemini-4-neon`, and routing ids such as `gemini-pro-orchestrator-neon`
/// stay themselves (Google publishes no mapping for them).
public enum GeminiModelID {
    /// Longest first, so `-extra-low` is never read as `-low`.
    public static let effortSuffixes = ["-extra-low", "-medium", "-tiered", "-high", "-low"]

    /// The id a Gemini price entry is matched against, or nil for a model that
    /// is not a Gemini id at all.
    public static func pricedBase(of model: String) -> String? {
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        guard name.hasPrefix("gemini-") else { return nil }
        for suffix in effortSuffixes where name.hasSuffix(suffix) {
            let base = String(name.dropLast(suffix.count))
            return base.count > "gemini-".count ? base : name
        }
        return name
    }

    /// A Gemini model is served by Google, whichever tool or route ran it.
    /// This names the model's backend only; it never decides billing.
    public static func isGemini(_ model: String) -> Bool { pricedBase(of: model) != nil }
}
