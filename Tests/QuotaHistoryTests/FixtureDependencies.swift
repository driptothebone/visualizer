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
public enum HermesCodexQuotaFailure: String {
    case localSourceUnavailable = "local_source_unavailable"
    case signInRequired = "sign_in_required"
    case ambiguousAccount = "ambiguous_account"
    case timeout
    case cancelled
    case providerUnavailable = "provider_unavailable"
    case incompatiblePayload = "incompatible_payload"
}
public enum SessionProvider: String, Codable { case claude, codex, hermes, opencode, antigravity }
public enum SessionHealthPhase: String, Sendable {
    case unavailable = "Unavailable"
    case fresh = "Fresh"
    case warm = "Warm"
    case heavy = "Heavy"
    case critical = "Critical"
}
public enum ContextCapacitySource: String, Codable, Sendable { case observed, estimated, unavailable }
public enum HermesRosterRules {
    public static func isEngaged(hasActiveWork: Bool, isAlive: Bool, contextUsed: Int?, endedAt: Date?) -> Bool { hasActiveWork || (isAlive && (contextUsed ?? 0) > 0) }
}
// No portal probe, listener or session database is needed for synthetic history.
public struct NousPortalBalanceObservation: Equatable, Sendable {
    public var usageWindow: NousUsageWindowObservation?
}
public enum NousPortalProbeOutcome: Equatable, Sendable {
    case balance(NousPortalBalanceObservation)
    case usageWindow(NousUsageWindowObservation)
    case signedOut
    case signInExpired
    case unavailable
}
public enum PeerMachineName {
    public static func sanitized(_ raw: String?) -> String? { nil }
}
public enum T3ThreadTitles {
    public static func canName(provider: String, sessionID: String) -> Bool { false }
}
public enum OpenCodeSessionRules {
    public static let subagentType = "opencode-session"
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
