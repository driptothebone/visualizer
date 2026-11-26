import Foundation

/// Context-window reading for OpenCode rows.
///
/// OpenCode stores no "context used" field, but every finished assistant
/// message carries its own call's `tokens` (`input`, `cache.read`,
/// `cache.write`), and their sum is that call's prompt — the same number
/// OpenCode's own TUI shows as context. The limit comes from the model
/// catalogue OpenCode itself caches (`~/.cache/opencode/models.json`, the
/// models.dev snapshot), with the user's `opencode.jsonc` `limit.context`
/// taking precedence for a model it declares. A model found in neither has no
/// limit, and a row with no limit shows no bar rather than a guessed one.
public enum OpenCodeContextRules {
    /// provider id → model id → context limit.
    public typealias Catalog = [String: [String: Int]]

    /// Files above this size are not read: models.json is ~5 MB today.
    public static let maximumCatalogBytes = 64 * 1024 * 1024

    /// The prompt size of one call, or nil when the counters are not a
    /// plausible finished call (an in-flight message is all zeros).
    public static func promptTokens(input: Int64?, cacheRead: Int64?, cacheWrite: Int64?) -> Int? {
        guard let input, input >= 0 else { return nil }
        let read = max(cacheRead ?? 0, 0)
        let write = max(cacheWrite ?? 0, 0)
        let (partial, overflowA) = input.addingReportingOverflow(read)
        let (total, overflowB) = partial.addingReportingOverflow(write)
        guard !overflowA, !overflowB, total > 0, total <= Int64(Int32.max) else { return nil }
        return Int(total)
    }

    /// Merges OpenCode's cached catalogue with the user's config; the config
    /// wins per model. Either input may be absent or unreadable.
    public static func catalog(modelsJSON: Data?, configJSON: Data?) -> Catalog {
        var result: Catalog = [:]
        if let modelsJSON,
           let root = try? JSONSerialization.jsonObject(with: modelsJSON) as? [String: Any] {
            merge(providers: root, into: &result)
        }
        if let configJSON,
           let root = try? JSONSerialization.jsonObject(with: configJSON, options: [.json5Allowed]) as? [String: Any],
           let providers = root["provider"] as? [String: Any] {
            merge(providers: providers, into: &result)
        }
        return result
    }

    /// The limit for a canonical `provider/model` identity. The model part may
    /// itself contain slashes (`nous/z-ai/glm-5.3-flash`).
    public static func contextLimit(modelIdentity: String?, catalog: Catalog) -> Int? {
        guard let modelIdentity else { return nil }
        let parts = modelIdentity.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        return catalog[parts[0]]?[parts[1]]
    }

    private static func merge(providers: [String: Any], into result: inout Catalog) {
        for (providerID, value) in providers {
            guard let provider = value as? [String: Any],
                  let models = provider["models"] as? [String: Any] else { continue }
            for (modelID, modelValue) in models {
                guard let model = modelValue as? [String: Any],
                      let limit = model["limit"] as? [String: Any],
                      let context = limit["context"] as? NSNumber,
                      CFGetTypeID(context) != CFBooleanGetTypeID() else { continue }
                let value = context.int64Value
                guard value > 0, value <= Int64(Int32.max) else { continue }
                result[providerID, default: [:]][modelID] = Int(value)
            }
        }
    }
}
