import Foundation

/// #170: reads the history of ONE Analytics Tool, Profile and/or Project
/// choice when a person chooses it, for the native Analytics section and the
/// web dashboard's `/api/usage-history/filter/...` route. The published
/// history document only lists the choices (`filterChoices`).
///
/// Bounded work: at most one read for this Mac's own Analytics (`.app`,
/// which waits up to `waitLimit` for its turn) and one for web dashboard
/// readers (`.remote`, which never waits: a second remote caller gets `busy`
/// at once, so a burst of requests holds no listener slots and never delays
/// the app's own read). The last `cacheLimit` answers are kept for the same
/// ledger file, accounting hour and settings, so switching back and forth or
/// a page refresh reads nothing new. A remote read stops between ledger
/// chunks once its client has gone. Nothing runs unless a choice is made; an
/// idle app does no filter work at all.
public final class UsageHistoryFilterReader: @unchecked Sendable {
    public enum Failure: Error, Equatable {
        /// The key names no choice in this history.
        case unknownChoice
        /// Another choice is being read; try again shortly.
        case busy
        /// The ledger could not be read or the answer is over its bound.
        case unavailable
        /// The caller went away before the answer was ready.
        case cancelled
    }

    /// Who is asking: this Mac's own Analytics, or a web dashboard reader.
    public enum Caller: Sendable { case app, remote }

    public static let cacheLimit = 4
    public static let waitLimit: TimeInterval = 20

    public let ledgerURL: URL
    private let sources: [String]
    private let localMachineID: String?
    private let firstMachineName: () -> String?
    private let settings: () throws -> Data
    private let projectAssignments: [String: String]?
    private let projectGroups: [String: [String]]?
    private let appGate = NSLock()
    private let remoteGate = NSLock()
    private let cacheLock = NSLock()
    private var cache: [(key: String, data: Data)] = []
    private var builds = 0
    /// Ledger reads actually made (tests and measurements).
    public var buildCount: Int { cacheLock.lock(); defer { cacheLock.unlock() }; return builds }

    /// - Parameters:
    ///   - projectAssignments, projectGroups: fixed settings for tests; nil
    ///     reads the saved settings, like the publication.
    public init(ledgerURL: URL, sources: [String] = UsageHistoryPublication.sources,
                localMachineID: String? = nil,
                firstMachineName: @escaping () -> String? = { nil },
                settings: @escaping () throws -> Data = { try UsageReportLedgerSource.publicationSettings() },
                projectAssignments: [String: String]? = nil,
                projectGroups: [String: [String]]? = nil) {
        self.ledgerURL = ledgerURL
        self.sources = sources
        self.localMachineID = localMachineID
        self.firstMachineName = firstMachineName
        self.settings = settings
        self.projectAssignments = projectAssignments
        self.projectGroups = projectGroups
    }

    /// The choice's history document (JSON), same shape and day range as the
    /// published one. Safe from any thread. `isCancelled` is asked between
    /// ledger chunks; true stops the read with `.cancelled`.
    public func document(for choice: DesktopUsageAnalytics.FilterChoice, now: Date = Date(),
                         caller: Caller = .app, isCancelled: @escaping () -> Bool = { false }) throws -> Data {
        guard !choice.isEmpty, [choice.tool, choice.profile, choice.project].allSatisfy({ $0.map(Self.isValidKey) ?? true }) else {
            throw Failure.unknownChoice
        }
        let firstMachine = PeerMachineNaming.knownFirstMachineName(firstMachineName())
        let stamp: String
        do { stamp = try UsageHistoryPublication.ledgerStamp(ledgerURL) } catch { throw Failure.unavailable }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = AccountingCalendar.timeZone
        let hour = calendar.dateInterval(of: .hour, for: now)?.start.timeIntervalSince1970 ?? 0
        let settingsBytes = (try? settings())?.base64EncodedString() ?? UUID().uuidString
        let key = [stamp, String(hour), settingsBytes, firstMachine ?? "", choice.tool ?? "", choice.profile ?? "", choice.project ?? ""]
            .map { "\($0.utf8.count):\($0)" }.joined()
        if let hit = cached(key) { return hit }
        let gate = caller == .app ? appGate : remoteGate
        let entered = caller == .app ? gate.lock(before: Date().addingTimeInterval(Self.waitLimit)) : gate.try()
        guard entered else { throw Failure.busy }
        defer { gate.unlock() }
        if let hit = cached(key) { return hit }
        if isCancelled() { throw Failure.cancelled }
        let built: (document: [String: Any], json: Data)?
        do {
            let store = try UsageLedgerStore.openReadOnly(path: ledgerURL.path)
            defer { store.close() }
            try store.withStatement("BEGIN DEFERRED") { try store.stepToCompletion($0) }
            defer { try? store.withStatement("ROLLBACK") { try store.stepToCompletion($0) } }
            let imported = try UsageLedgerMachineImport.importedMachines(store: store)
            let names = PeerMachineNaming.importedNames(imported, firstMachineName: firstMachine)
            built = try UsageHistoryDocument.buildFiltered(
                store: store, measurementSources: sources, localMachineID: localMachineID,
                machineNames: names, machineSources: imported.sources, now: now,
                tool: choice.tool, profile: choice.profile, project: choice.project,
                projectAssignments: projectAssignments, projectGroups: projectGroups,
                checkpoint: { if isCancelled() { throw Failure.cancelled } })
            cacheLock.lock(); builds += 1; cacheLock.unlock()
        } catch Failure.cancelled {
            throw Failure.cancelled
        } catch {
            throw Failure.unavailable
        }
        guard let built else { throw Failure.unknownChoice }
        guard built.json.count <= UsageHistoryDocument.maximumBytes else { throw Failure.unavailable }
        remember(key, built.json)
        return built.json
    }

    /// The route's key spelling: a tool key or a pseudonym, nothing else.
    public static func isValidKey(_ key: String) -> Bool {
        !key.isEmpty && key.count <= 64 && key.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "_"
        }
    }

    /// Parses `/api/usage-history/filter/<kind>/<key>[/<kind>/<key>...]`:
    /// kinds `tool`, `profile`, `project`, each at most once. Nil otherwise.
    public static func choice(routePath path: String) -> DesktopUsageAnalytics.FilterChoice? {
        let prefix = "/api/usage-history/filter/"
        guard path.hasPrefix(prefix) else { return nil }
        let parts = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, parts.count % 2 == 0, parts.count <= 6 else { return nil }
        var choice = DesktopUsageAnalytics.FilterChoice()
        for index in stride(from: 0, to: parts.count, by: 2) {
            let kind = parts[index], key = parts[index + 1]
            guard isValidKey(key) else { return nil }
            switch kind {
            case "tool" where choice.tool == nil: choice.tool = key
            case "profile" where choice.profile == nil: choice.profile = key
            case "project" where choice.project == nil: choice.project = key
            default: return nil
            }
        }
        return choice
    }

    private func cached(_ key: String) -> Data? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        guard let index = cache.firstIndex(where: { $0.key == key }) else { return nil }
        let entry = cache.remove(at: index)
        cache.append(entry)
        return entry.data
    }

    private func remember(_ key: String, _ data: Data) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        cache.removeAll { $0.key == key }
        cache.append((key, data))
        if cache.count > Self.cacheLimit { cache.removeFirst(cache.count - Self.cacheLimit) }
    }
}
