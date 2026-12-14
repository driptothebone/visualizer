import Foundation

// Peripheral dependencies only; history, peer decoder/rules, connector models,
// lane bookkeeping, network projection and dashboard privacy DTOs are real sources.
public enum UsageCapacityProvider { case codex, glm, kimi }
public enum PeerUsageExchange { public static let route = "/api/usage-facts" }
public enum VisualizerCLIParser {
    public static func looksLikeSecret(_ value: String, minimumRun: Int) -> Bool { false }
}
public enum VisualizerPaths {
    public static func file(_ name: String) -> URL { preconditionFailure("Inject fixture paths") }
}
public enum VisualizerLocalization {
    public static var bundle: Bundle { .main }
    public static func text(_ key: String, bundle: Bundle? = nil) -> String { key }
    // Same formatting as Core: the key is the format string (no catalog here), string arguments, current locale.
    public static func format(_ key: String, _ arguments: String...) -> String {
        String(format: text(key), locale: Locale.current, arguments: arguments)
    }
}

// Credit arithmetic is outside this percentage-history fixture.
public struct SubscriptionCreditTotals: Sendable, Equatable {
    public let total: Int64
    public let used: Int64
    public let remaining: Int64
}
public enum HermesCodexQuotaFailure: String { case unavailable }
public enum SessionProvider: String { case claude, codex, hermes, opencode }
public enum SessionHealthPhase: String { case fresh = "Fresh", warm = "Warm", heavy = "Heavy", critical = "Critical" }
public enum ContextCapacitySource: String, Codable, Sendable { case unknown }
public enum HermesRosterRules {
    public static func isEngaged(hasActiveWork: Bool, isAlive: Bool, contextUsed: Int?, endedAt: Date?) -> Bool { hasActiveWork || (isAlive && (contextUsed ?? 0) > 0) }
}
public enum BlobWorldLiveBudget {
    public struct Selection { public let children: [Int]; public let tasks: [Int] }
    public static func selection(childLive: [Bool], taskLive: [Bool], childIsWorking: (Int) -> Bool) -> Selection {
        Selection(children: Array(childLive.indices), tasks: Array(taskLive.indices))
    }
}
public enum ReadOnlyPseudonym {
    public static func safeModelLabel(_ raw: String) -> String { "fixture-model" }
    public static func make(_ dimension: String, raw: String) -> String { dimension }
}
public struct ProviderOrder {
    public var exportKeys: [String] { [] }
    public static func fromExport(_ raw: Any?) -> ProviderOrder? { nil }
}
public enum ReadOnlyQueryPrivacy {
    public static let forbiddenWords: Set<String> = []
    public static func valueRule(_ value: String, key: String, exemptIdentifiers: Bool) -> String? { nil }
}
public enum ReadOnlyPrivacyRules {
    public static let forbiddenValueFragments: [String] = []
    public static func words(ofField key: String) -> [String] { [key] }
}
