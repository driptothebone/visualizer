import Foundation

// Peripheral app/core dependencies only. The client, decoder, account matching,
// quota merge, privacy DTO/projection and credential cache are production sources.
public struct SubscriptionCapacityObservation {}
// Ordered capacity rows and the Nous Portal probe are not part of this peer-auth fixture.
public struct SubscriptionCapacityWindow: Equatable, Sendable {
    public var isAccountQuotaBucket: Bool { false }
    public func effectivePercentage(now: Date) -> Int { 0 }
}
public struct NousPortalBalanceObservation: Equatable, Sendable { public var usageWindow: NousUsageWindowObservation? }
public enum NousPortalProbeOutcome: Equatable, Sendable {
    case balance(NousPortalBalanceObservation), usageWindow(NousUsageWindowObservation), signedOut, signInExpired, unavailable
}
public enum SubscriptionCapacityRules {
    public static func compatibilityRateLimits(_ observation: SubscriptionCapacityObservation, now: Date) -> RateLimits? { nil }
}
public enum SubscriptionConnectorProviderID: String { case glm, kimi }
public enum HermesCodexQuotaFailure: String { case unavailable }
public enum SessionProvider: String { case claude, codex, hermes, opencode, antigravity }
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
public enum PeerUsageExchange {
    public static let route = "/api/usage-facts"
    public static let maximumCompressedBytes = 32 * 1024 * 1024
    // The fixture spies on the importer boundary, not ledger decoding/storage.
    public enum ImportResult: Equatable, Sendable {
        case imported(factCount: Int, label: String, skippedFacts: Int = 0)
        case unchanged(label: String)
        case refused(String)
    }
    public enum NameArrival: Equatable, Sendable { case received, partlyReceived, noneReceived }
    public struct ImportReceipt: Equatable, Sendable {
        public let result: ImportResult
        public let projectNames: NameArrival?, profileNames: NameArrival?
        public let skippedFacts: Int
        public init(result: ImportResult, projectNames: NameArrival? = nil, profileNames: NameArrival? = nil, skippedFacts: Int = 0) {
            self.result = result
            self.projectNames = projectNames
            self.profileNames = profileNames
            self.skippedFacts = skippedFacts
        }
    }
    // #222: the fixture's usage bodies are opaque; no identity is read from them.
    public static func installationIdentity(_ body: Data) -> String? { nil }
}
// The auth fixture does not exercise app resources.
public enum VisualizerCLIParser {
    // Fixture key names are fixed public labels, not parser-input tests.
    public static func looksLikeSecret(_ value: String, minimumRun: Int) -> Bool { false }
}
public enum VisualizerPaths {
    public static func file(_ name: String) -> URL { preconditionFailure("Fixture must inject isolated paths") }
}
public enum VisualizerLocalization {
    public static var bundle: Bundle { .main }
    public static func text(_ key: String, bundle: Bundle? = nil) -> String { key }
    // Same formatting as Core: the key is the format string (no catalog here), string arguments, current locale.
    public static func format(_ key: String, _ arguments: String...) -> String {
        String(format: text(key), locale: Locale.current, arguments: arguments)
    }
}
// The listener that owns the viewer-side name is not compiled; names are not under test here.
public enum PeerMachineName {
    public static let defaultsKey = "peerViewedMachineName"
    public static let maximumLength = 32
    public static func sanitized(_ raw: String?) -> String? { raw.flatMap { $0.isEmpty ? nil : $0 } }
    public static func migrated(_ defaults: UserDefaults) -> String? { sanitized(defaults.string(forKey: defaultsKey)) }
}

// OpenCode label selection is not part of this peer-auth fixture.
public enum OpenCodeSessionRules { public static let subagentType = "opencode_subagent" }

// One Analytics choice's history (#170) is read by the app's history reader,
// which this fixture does not build; DashboardLocalHTTP only names its types.
public enum DesktopUsageAnalytics {
    public struct FilterChoice: Hashable, Sendable {
        public var tool: String?, profile: String?, project: String?
    }
}
public final class UsageHistoryFilterReader {
    public enum Failure: Error, Equatable { case unknownChoice, busy, limited(retryAfter: Int), unavailable, cancelled }
    public static let busyRetrySeconds = 2
    public static func choice(routePath path: String) -> DesktopUsageAnalytics.FilterChoice? { nil }
}
