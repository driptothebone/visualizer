import Foundation

/// Week-window secondary metrics used by the weekly archive and detail view.
public struct WeeklySecondaryMetrics: Equatable {
    public var hookBlocks: Int
    public var subagentsSpawned: Int
    public var cacheCreation: Int
    public var cacheRead: Int
    public var compactions: Int
    public var toolCounts: [String: Int]

    public init(
        hookBlocks: Int = 0,
        subagentsSpawned: Int = 0,
        cacheCreation: Int = 0,
        cacheRead: Int = 0,
        compactions: Int = 0,
        toolCounts: [String: Int] = [:]
    ) {
        self.hookBlocks = hookBlocks
        self.subagentsSpawned = subagentsSpawned
        self.cacheCreation = cacheCreation
        self.cacheRead = cacheRead
        self.compactions = compactions
        self.toolCounts = toolCounts
    }
}

public enum WeeklyMetricRules {
    /// Combines already week-scoped closed/live contributions. Hook events are
    /// supplied once from their authoritative log to avoid CWD/session-rotation
    /// duplication.
    public static func totals(
        closed: [WeeklySecondaryMetrics],
        live: [WeeklySecondaryMetrics],
        authoritativeHookBlocks: Int
    ) -> WeeklySecondaryMetrics {
        var total = WeeklySecondaryMetrics(hookBlocks: authoritativeHookBlocks)
        for contribution in closed + live {
            total.subagentsSpawned += contribution.subagentsSpawned
            total.cacheCreation += contribution.cacheCreation
            total.cacheRead += contribution.cacheRead
            total.compactions += contribution.compactions
            for (tool, count) in contribution.toolCounts {
                total.toolCounts[tool, default: 0] += count
            }
        }
        return total
    }
}
