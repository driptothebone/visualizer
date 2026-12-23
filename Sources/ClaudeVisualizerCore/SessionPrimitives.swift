import Foundation

public enum SessionProvider: String, Codable, Sendable, CaseIterable {
    case claude
    case codex
    case hermes
    /// OpenCode (`~/.local/share/opencode/opencode.db`, SQLite). Durable
    /// sessions read read-only; no rate-limit/quota lane exists for it.
    case opencode
    /// Antigravity (`agy`), issue #11: T3 Code's Antigravity threads, whose
    /// lifecycle the Linux collector reads from T3's own database. Google is
    /// the model's provider, never this tool value; no rate-limit or context
    /// source reports anything for it, so those stay unknown.
    case antigravity
}

/// A completed model turn with its reported duration.
public struct TurnInfo: Equatable {
    public let startDate: Date
    public let durationMs: Int

    public init(startDate: Date, durationMs: Int) {
        self.startDate = startDate
        self.durationMs = durationMs
    }

    public var durationSeconds: TimeInterval {
        Double(durationMs) / 1000.0
    }
}

/// A hook block event parsed from `hook_log.txt`.
public struct HookBlockEntry: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let timestamp: Date
    public let cwd: String
    public let description: String

    public init(timestamp: Date, cwd: String, description: String) {
        self.timestamp = timestamp
        self.cwd = cwd
        self.description = description
    }

    /// Unified threshold for "recent" hook block indicators.
    public static let recentThreshold: TimeInterval = DomainTiming.RecentEvents.hookIndicatorWindow

    /// Session display name derived from cwd.
    public var sessionName: String {
        (cwd as NSString).lastPathComponent
    }

    /// Short description with the stored block prefix stripped and length capped.
    public var shortDescription: String {
        String(cleanDescription.prefix(80))
    }

    /// Human-scannable block reason before the first detail separator.
    public var displaySummary: String {
        guard let separator = cleanDescription.range(of: ": ") else {
            return cleanDescription
        }
        return String(cleanDescription[..<separator.lowerBound])
    }

    /// Path or command detail after the first reason separator.
    public var displayDetail: String? {
        guard let separator = cleanDescription.range(of: ": ") else {
            return nil
        }
        let detail = cleanDescription[separator.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return detail.isEmpty ? nil : detail
    }

    /// Full description normalized for compact UI surfaces and tooltips.
    public var cleanDescription: String {
        let desc = description.hasPrefix("BLOCKED: ")
            ? String(description.dropFirst(9))
            : description
        return desc
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    public var notificationKey: String {
        "\(Int(timestamp.timeIntervalSince1970))|\(cwd)|\(description)"
    }

    public var notificationIdentifier: String {
        Data(notificationKey.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// A child agent/process/worktree session displayed under a parent session.
///
/// Relabelling or re-describing a child MUTATES A COPY (`var copy = agent;
/// copy.displayName = …`) — never rebuild it field by field: the initializer's
/// defaulted parameters turn every forgotten field into silent data loss (the
/// s109 `effort`/`toolUseCount` bug).
public struct SubagentInfo: Identifiable, Equatable {
    public let id: String
    public var displayName: String
    public var description: String
    public var subagentType: String
    public let model: String
    public let tokenCount: Int
    public let estimatedCostUSD: Double
    public let unpricedTokens: Int
    /// False when no file recorded this child's token total (a Codex spawned
    /// agent without a rollout of its own): `tokenCount` and the cost are then
    /// unknown, never a measured 0 (#179).
    public let usageWasRead: Bool

    public func hasCompleteCost(provider: String) -> Bool {
        switch provider {
        case "claude", "codex":
            return unpricedTokens == 0 && ModelPricingRegistry.isPriced(provider: provider, model: model)
        default:
            return true
        }
    }

    public var isActive: Bool
    public var activeTools: [String]
    public let startDate: Date?
    public let lastActiveDate: Date?
    public var didComplete: Bool
    public let effort: String?
    public let toolUseCount: Int
    public var toolCounts: [String: Int] = [:]
    /// The child's latest call's prompt size and its model's context limit,
    /// when the provider records both (Hermes children). nil = no bar.
    public var contextWindowUsed: Int?
    public var contextWindowLimit: Int?
    public var contextCapacitySource: ContextCapacitySource?
    /// The route this child's calls took ("Nous Portal", "ChatGPT Codex
    /// (subscription)"), when the provider records one (Hermes children).
    public var route: String? = nil
    /// Primary vs fallback for this child's latest call (Hermes, s129).
    public var routing: HermesFallbackRules.Verdict? = nil

    public init(
        id: String,
        displayName: String,
        description: String,
        subagentType: String,
        model: String,
        tokenCount: Int,
        estimatedCostUSD: Double,
        unpricedTokens: Int = 0,
        isActive: Bool,
        activeTools: [String] = [],
        startDate: Date?,
        lastActiveDate: Date?,
        didComplete: Bool,
        effort: String? = nil,
        toolUseCount: Int = 0,
        contextWindowUsed: Int? = nil,
        contextWindowLimit: Int? = nil,
        contextCapacitySource: ContextCapacitySource? = nil,
        usageWasRead: Bool = true
    ) {
        self.id = id
        self.displayName = displayName
        self.description = description
        self.subagentType = subagentType
        self.model = model
        self.tokenCount = tokenCount
        self.estimatedCostUSD = estimatedCostUSD
        self.unpricedTokens = unpricedTokens
        self.isActive = isActive
        self.activeTools = activeTools
        self.startDate = startDate
        self.lastActiveDate = lastActiveDate
        self.didComplete = didComplete
        self.effort = effort
        self.toolUseCount = toolUseCount
        self.contextWindowUsed = contextWindowUsed
        self.contextWindowLimit = contextWindowLimit
        self.contextCapacitySource = contextCapacitySource
        self.usageWasRead = usageWasRead
    }

    /// The token total to show or send; nil when none was read.
    public var readTokenCount: Int? { usageWasRead ? tokenCount : nil }

    /// Used ÷ limit, only when both are real (0…1, clamped at the top).
    public var contextFraction: Double? {
        guard let used = contextWindowUsed, used > 0,
              let limit = contextWindowLimit, limit > 0 else { return nil }
        return min(Double(used) / Double(limit), 1)
    }

    /// Duration from first to last entry.
    public var duration: TimeInterval? {
        guard let start = startDate, let end = lastActiveDate else { return nil }
        return end.timeIntervalSince(start)
    }

    public var activeTool: String? {
        activeTools.first
    }
}
