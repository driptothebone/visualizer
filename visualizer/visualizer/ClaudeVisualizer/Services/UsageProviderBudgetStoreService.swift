import ClaudeVisualizerCore
import Foundation

/// The app-side owner of the API-provider budget settings file.
///
/// This is the ONLY place the live budget path is resolved. Core never expands
/// a home directory: it receives an injected URL, so every Core test runs
/// against a temp path and nothing in the suite can reach real state. The file
/// lands in the same private directory as the ledger and
/// the report archive, `~/Library/Application Support/visualizer/`, and is written through
/// `SecureAtomicFileWriter` (parent 0700, file 0600).
///
/// Defaults are EMPTY and OFF: the store never creates the file on its own, so
/// a build that never touched budgets leaves no new state behind. The file
/// holds provider route ids and integer USD limits only — no secrets, no
/// account ids, no model families.
final class UsageProviderBudgetStoreService {
    /// `~/Library/Application Support/visualizer/api-provider-budgets.json`.
    static var liveStateURL: URL {
        VisualizerPaths.liveDirectory
            .appendingPathComponent(UsageProviderBudgetStore.fileName)
    }

    let stateURL: URL
    /// False whenever a caller injected its own path — the injection is what
    /// keeps this store testable without touching live state.
    let isLiveURL: Bool

    init(stateURL: URL? = nil) {
        if let stateURL {
            self.stateURL = stateURL
            self.isLiveURL = false
        } else {
            self.stateURL = Self.liveStateURL
            self.isLiveURL = true
        }
    }

    var exists: Bool {
        FileManager.default.fileExists(atPath: stateURL.path)
    }

    func load() -> UsageProviderBudgetStore.LoadOutcome {
        UsageProviderBudgetStore.load(from: stateURL)
    }

    /// The settings to operate on: the stored ones, or empty defaults when no
    /// file exists yet. An UNREADABLE file is NOT silently replaced by empty —
    /// callers surface the reason and the edit is refused until the owner
    /// resolves the file, so a hostile or corrupt file can never be quietly
    /// cleared by opening Settings.
    var settingsOrEmpty: UsageProviderBudgetSettings? {
        switch load() {
        case .absent: return (try? UsageProviderBudgetSettings(budgets: [])) ?? nil
        case .loaded(let settings): return settings
        case .unreadable: return nil
        }
    }

    func save(_ settings: UsageProviderBudgetSettings) throws {
        try UsageProviderBudgetStore.write(settings, to: stateURL)
    }

    var displayDirectory: String {
        stateURL.deletingLastPathComponent().path
    }
}
