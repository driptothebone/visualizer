import Foundation
import ClaudeVisualizerCore

enum WeeklyArchiveLoader {
    static func load(from url: URL) async -> WeeklySnapshot? {
        await load(from: url, provider: .claude)
    }

    /// Loads an archived week. OpenCode and Hermes weeks are re-read against
    /// their own durable stores where the archive is known to be incomplete
    /// (s127) — read-only, and the archive file itself is never rewritten.
    static func load(from url: URL, provider: SessionProvider) async -> WeeklySnapshot? {
        await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: url),
                  let archived = WeeklySnapshot.fromArchive(data: data) else { return nil }
            return enriched(archived, provider: provider)
        }.value
    }

    nonisolated private static func enriched(_ archived: WeeklySnapshot, provider: SessionProvider) -> WeeklySnapshot {
        switch provider {
        case .opencode:
            guard let week = OpenCodeProviderScanService.readWeekFromDisk(weekStart: archived.weekStart) else {
                return archived
            }
            return archived.replacingOpenCodeFacts(with: week)
        case .hermes:
            let prefix = "hermes-"
            let profiles = archived.sessionSummaries
                .filter { $0.turnCount == 0 && $0.id.hasPrefix(prefix) }
                .map { String($0.id.dropFirst(prefix.count)) }
            guard !profiles.isEmpty else { return archived }
            let weekEnd = WeeklyCalendar.mondayWeekStart(containing: archived.weekStart.addingTimeInterval(8 * 86_400))
            let turns = HermesProviderScanService.archivedWeekTurnCounts(
                profileNames: profiles,
                weekStart: archived.weekStart,
                weekEnd: weekEnd
            )
            return archived.fillingHermesTurns(turns)
        case .claude, .codex, .antigravity:
            return archived
        }
    }
}
