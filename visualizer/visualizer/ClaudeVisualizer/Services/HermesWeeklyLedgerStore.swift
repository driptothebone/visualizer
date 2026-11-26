import Foundation
import ClaudeVisualizerCore

/// Load/save for the Hermes weekly delta ledger. IO only — the fold/rollover
/// semantics live in `HermesWeeklyLedger` (Core) so the regression runner can
/// reach them without touching the filesystem. The scanner gates `save` on an
/// in-memory equality check, so this writes unconditionally when called.
enum HermesWeeklyLedgerStore {
    static var filePath: String {
        VisualizerPaths.file("hermes-weekly-ledger.json").path
    }

    static func load() -> HermesWeeklyLedger {
        guard let data = FileManager.default.contents(atPath: filePath),
              var ledger = try? JSONDecoder().decode(HermesWeeklyLedger.self, from: data) else {
            return HermesWeeklyLedger(weekStart: WeeklyAccumulator.currentWeekStart())
        }
        ledger.weekStart = WeeklyCalendar.normalizeStoredWeekStart(ledger.weekStart)
        return ledger
    }

    @discardableResult
    static func save(_ ledger: HermesWeeklyLedger) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(ledger) else { return false }
        do {
            try SecureAtomicFileWriter.write(
                data,
                to: URL(fileURLWithPath: filePath),
                createPrivateParent: true
            )
            return true
        } catch { return false }
    }
}
