import Foundation
import Observation
import ClaudeVisualizerCore

/// Runs the price-list checks (`PricingHealthRules`) on this Mac (s125).
///
/// Owned by `SessionScanner`, which hands it the models its sessions use after
/// a full scan. No AI and, by default, no network:
///
/// - **Unpriced models** — always offline: the models in use against the
///   registry's exact entries.
/// - **Catalogue drift** — the models.dev catalogue. By default the copy
///   OpenCode already keeps at `~/.cache/opencode/models.json` (read only when
///   it changes); optionally a download from models.dev at most every two
///   weeks, OFF by default because it is the one outgoing request.
///
/// Flags show in Settings › Diagnostics and in `visualizer pricing`, which
/// reads `snapshot` directly. Notifications are OFF by default (a user can
/// only act on a price flag by updating Visualizer).
@Observable
@MainActor
final class PricingHealthMonitor {
    enum CatalogSource: String, CaseIterable, Identifiable {
        case off
        case local
        case download

        var id: String { rawValue }
        var title: String {
            switch self {
            case .off: "Off"
            case .local: "OpenCode's copy"
            case .download: "Download"
            }
        }
    }

    enum Keys {
        static let checkUnpriced = "pricingCheckUnpriced"
        static let catalogSource = "pricingCatalogSource"
        static let notify = "pricingNotify"
        static let notifiedIDs = "pricingNotifiedIssueIDs"
    }

    struct Snapshot: Equatable {
        let flags: [PricingHealthRules.Issue]
        let checkedAt: Date
        let catalogSource: String?
        let catalogObservedAt: Date?
    }

    private(set) var issues: [PricingHealthRules.Issue] = []
    private(set) var checkedAt: Date?
    private(set) var catalogObservedAt: Date?
    private(set) var catalogError: String?
    private(set) var isDownloading = false
    private var lastDownloadFailure: String?

    private let defaults: UserDefaults
    private var lastRun: Date?
    private var lastModels: [String] = []
    private var catalog: [PricingHealthRules.CatalogModel] = []
    private var catalogStamp: String?
    private var loadingCatalog = false

    static let refreshInterval: TimeInterval = 10 * 60
    static let downloadInterval: TimeInterval = 14 * 24 * 3600
    nonisolated static let downloadURL = URL(string: "https://models.dev/api.json")!
    nonisolated static let maxCatalogBytes = 32 * 1024 * 1024

    private static var localCatalogURL: URL {
        SourceRegistry.current.cacheHome.appendingPathComponent("opencode/models.json")
    }
    private static var downloadedCatalogURL: URL {
        VisualizerPaths.file("models-catalog.json")
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            Keys.checkUnpriced: true,
            Keys.catalogSource: CatalogSource.local.rawValue,
            Keys.notify: false,
        ])
    }

    var checkUnpriced: Bool {
        get { defaults.bool(forKey: Keys.checkUnpriced) }
        set { defaults.set(newValue, forKey: Keys.checkUnpriced); settingsChanged() }
    }
    var catalogSource: CatalogSource {
        get { CatalogSource(rawValue: defaults.string(forKey: Keys.catalogSource) ?? "") ?? .local }
        set { defaults.set(newValue.rawValue, forKey: Keys.catalogSource); catalogStamp = nil; catalog = []; settingsChanged() }
    }
    var notify: Bool {
        get { defaults.bool(forKey: Keys.notify) }
        set { defaults.set(newValue, forKey: Keys.notify); settingsChanged() }
    }
    /// Called by the scanner after each full scan; does real work at most every
    /// `refreshInterval` unless forced.
    func observe(models: [String], now: Date = Date()) {
        // #177 D: every three-second scan hands the same list; only a new list
        // is written to this observed property.
        ObservedAssignment.assignIfChanged(self, \.lastModels, models)
        if let lastRun, now.timeIntervalSince(lastRun) < Self.refreshInterval { return }
        run(now: now)
    }

    func refreshNow() {
        run(now: Date())
    }

    private func settingsChanged() {
        run(now: Date())
    }

    private func run(now: Date) {
        lastRun = now
        let source = catalogSource
        if source != .off { loadCatalogIfChanged(source: source, now: now) }
        var next: [PricingHealthRules.Issue] = []
        if checkUnpriced {
            next += PricingHealthRules.unpricedIssues(observedModels: lastModels)
        }
        if source != .off, !catalog.isEmpty {
            next += PricingHealthRules.catalogIssues(catalog: catalog, now: now)
        }
        next.sort { $0.id < $1.id }
        issues = next
        checkedAt = now
        if notify { deliverNotifications(for: next) }
    }

    // MARK: - Catalogue

    private func loadCatalogIfChanged(source: CatalogSource, now: Date) {
        if source == .download { downloadIfDue(now: now) }
        let url = source == .download ? Self.downloadedCatalogURL : Self.localCatalogURL
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? Int, size <= Self.maxCatalogBytes,
              let modified = attributes[.modificationDate] as? Date else {
            catalog = []
            catalogObservedAt = nil
            catalogError = source == .local
                ? "OpenCode's catalogue copy was not found on this Mac."
                : (lastDownloadFailure ?? "No downloaded catalogue yet.")
            return
        }
        let stamp = "\(url.path)|\(size)|\(modified.timeIntervalSince1970)"
        guard stamp != catalogStamp, !loadingCatalog else { return }
        loadingCatalog = true
        Task.detached(priority: .utility) {
            let data = try? Data(contentsOf: url, options: .mappedIfSafe)
            let models = data.map(PricingHealthRules.catalogModels(modelsJSON:)) ?? []
            await MainActor.run {
                self.loadingCatalog = false
                self.catalogStamp = stamp
                self.catalog = models
                self.catalogObservedAt = modified
                self.catalogError = models.isEmpty ? "The catalogue could not be read." : nil
                self.run(now: Date())
            }
        }
    }

    private func downloadIfDue(now: Date) {
        let url = Self.downloadedCatalogURL
        let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        if let modified, now.timeIntervalSince(modified) < Self.downloadInterval { return }
        let lastAttempt = defaults.object(forKey: "pricingCatalogLastAttempt") as? Date
        let failures = defaults.integer(forKey: "pricingCatalogFailures")
        guard !isDownloading, PricingCatalogRetry.due(now: now, lastAttempt: lastAttempt, failures: failures) else { return }
        defaults.set(now, forKey: "pricingCatalogLastAttempt")
        isDownloading = true
        Task.detached(priority: .utility) {
            var failure: String?
            do {
                let data = try await PricingCatalogDownload().fetch(Self.downloadURL)
                if PricingHealthRules.catalogModels(modelsJSON: data).isEmpty {
                    failure = "The downloaded catalogue was not usable."
                } else {
                    try SecureAtomicFileWriter.write(data, to: url, createPrivateParent: true)
                }
            } catch {
                failure = "The models.dev download failed."
            }
            let message = failure
            await MainActor.run {
                self.isDownloading = false
                self.defaults.set(message == nil ? 0 : min(9, failures + 1), forKey: "pricingCatalogFailures")
                self.lastDownloadFailure = message
                self.catalogStamp = nil
                self.run(now: Date())
            }
        }
    }

    // MARK: - Delivery

    private func deliverNotifications(for issues: [PricingHealthRules.Issue]) {
        var notified = Set(defaults.stringArray(forKey: Keys.notifiedIDs) ?? [])
        let fresh = issues.filter { !notified.contains($0.id) }
        guard !fresh.isEmpty else { return }
        for issue in fresh {
            NotificationManager.shared.deliverPricingFlag(id: issue.id, summary: issue.summary)
            notified.insert(issue.id)
        }
        // Forget ids that no longer flag, so a flag that returns later notifies again.
        let live = Set(issues.map(\.id))
        defaults.set(Array(notified.intersection(live)).sorted(), forKey: Keys.notifiedIDs)
    }

    var snapshot: Snapshot? {
        guard let checkedAt else { return nil }
        let source: String? = switch catalogSource {
        case .off: nil
        case .local: catalog.isEmpty ? nil : "opencode-cache"
        case .download: catalog.isEmpty ? nil : "models.dev"
        }
        return Snapshot(flags: issues, checkedAt: checkedAt, catalogSource: source, catalogObservedAt: catalogObservedAt)
    }
}
