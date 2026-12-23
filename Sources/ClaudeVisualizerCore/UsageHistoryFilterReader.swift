import Foundation

/// #170: reads the history of ONE Analytics Tool, Profile and/or Project
/// choice when a person chooses it, for the native Analytics section and the
/// web dashboard's `/api/usage-history/filter/...` route. The published
/// history document only lists the choices (`filterChoices`).
///
/// Bounded work: at most three reads at once, one per line:
/// - this Mac's own Analytics (`.app`), which waits up to `waitLimit`;
/// - a browser on this Mac (`.thisMac`: a loopback peer on the loopback
///   listener, decided by the listener, never by a header);
/// - every other web reader together (`.remote(address)`).
/// A web caller never waits: while its line is in use it gets `busy` at once,
/// so a burst of requests holds no listener slots. Each remote address also
/// has a budget of read time: `remoteBudgetSeconds` at once, refilled at
/// `remoteShare` of a second per second. Every read it starts spends its
/// duration (at least `minimumCharge`); with nothing left it gets `limited`,
/// so one client can use at most about a fifth of one core, however fast or
/// slow a read is. An IPv6 address counts by its /64 (one device rotating
/// addresses shares one budget), as the sign-in back-off does; IPv4 and
/// Tailscale addresses count by themselves. Only an address that has read is
/// remembered, at most `trackedAddresses` of them. At most `trackedAddresses` addresses are remembered, in
/// memory only. The last `cacheLimit` answers are kept for the same ledger
/// file, accounting hour and settings, so switching back and forth or a page
/// refresh reads nothing new, and a cached answer costs no read. A web read
/// stops between ledger chunks once its client has gone. Nothing runs unless
/// a choice is made; an idle app does no filter work at all.
public final class UsageHistoryFilterReader: @unchecked Sendable {
    public enum Failure: Error, Equatable {
        /// The key names no choice in this history.
        case unknownChoice
        /// Another choice is being read on this caller's line; try again
        /// in `busyRetrySeconds`.
        case busy
        /// This address started its share of reads; try again after the
        /// given number of seconds.
        case limited(retryAfter: Int)
        /// The ledger could not be read or the answer is over its bound.
        case unavailable
        /// The caller went away before the answer was ready.
        case cancelled
    }

    /// Who is asking: this Mac's own Analytics, a browser on this Mac, or
    /// another web reader (by its network address).
    public enum Caller: Sendable, Equatable { case app, thisMac, remote(String) }

    public static let cacheLimit = 4
    public static let waitLimit: TimeInterval = 20
    public static let busyRetrySeconds = 2
    public static let remoteBudgetSeconds = 6.0
    public static let remoteShare = 0.2
    public static let minimumCharge = 1.0
    public static let trackedAddresses = 64

    public let ledgerURL: URL
    private let sources: [String]
    private let localMachineID: String?
    private let firstMachineName: () -> String?
    private let settings: () throws -> Data
    private let projectAssignments: [String: String]?
    private let projectGroups: [String: [String]]?
    private let appGate = NSLock()
    private let thisMacGate = NSLock()
    private let remoteGate = NSLock()
    private let clock: () -> Date
    /// Read time left per remote address (seconds; negative after a long
    /// read) and when it was last counted.
    private var allowance: [String: (seconds: Double, at: Date)] = [:]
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
                projectGroups: [String: [String]]? = nil,
                clock: @escaping () -> Date = Date.init) {
        self.clock = clock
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
        guard !choice.isEmpty, [choice.tool, choice.profile, choice.project].allSatisfy({ $0.map(Self.isValidKey) ?? true }),
              choice.model.map(Self.isValidModelKey) ?? true else {
            throw Failure.unknownChoice
        }
        let firstMachine = PeerMachineNaming.knownFirstMachineName(firstMachineName())
        let stamp: String
        do { stamp = try UsageHistoryPublication.ledgerStamp(ledgerURL) } catch { throw Failure.unavailable }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = AccountingCalendar.timeZone
        let hour = calendar.dateInterval(of: .hour, for: now)?.start.timeIntervalSince1970 ?? 0
        let settingsBytes = (try? settings())?.base64EncodedString() ?? UUID().uuidString
        let key = [stamp, String(hour), settingsBytes, firstMachine ?? "", choice.tool ?? "", choice.profile ?? "", choice.project ?? "",
                   choice.model ?? ""]
            .map { "\($0.utf8.count):\($0)" }.joined()
        if let hit = cached(key) { return hit }
        let gate: NSLock
        let entered: Bool
        switch caller {
        case .app: gate = appGate; entered = gate.lock(before: Date().addingTimeInterval(Self.waitLimit))
        case .thisMac: gate = thisMacGate; entered = gate.try()
        case .remote(let address):
            if let wait = waitBeforeRead(Self.budgetKey(address)) { throw Failure.limited(retryAfter: wait) }
            gate = remoteGate; entered = gate.try()
        }
        guard entered else { throw Failure.busy }
        defer { gate.unlock() }
        if let hit = cached(key) { return hit }
        if isCancelled() { throw Failure.cancelled }
        beforeBuild?()
        if case .remote(let address) = caller {
            // The read's time is charged to its address, even when it fails
            // or its client hangs up.
            let budget = Self.budgetKey(address)
            if let wait = waitBeforeRead(budget) { throw Failure.limited(retryAfter: wait) }
            let started = clock()
            defer { charge(budget, Swift.max(Self.minimumCharge, clock().timeIntervalSince(started))) }
            return try build(choice, key: key, now: now, firstMachine: firstMachine, isCancelled: isCancelled)
        }
        return try build(choice, key: key, now: now, firstMachine: firstMachine, isCancelled: isCancelled)
    }

    private func build(_ choice: DesktopUsageAnalytics.FilterChoice, key: String, now: Date, firstMachine: String?,
                       isCancelled: @escaping () -> Bool) throws -> Data {
        let built: (document: [String: Any], json: Data)?
        do {
            let store = try UsageLedgerStore.openReadOnly(path: ledgerURL.path)
            defer { store.close() }
            try store.withStatement("BEGIN DEFERRED") { try store.stepToCompletion($0) }
            defer { try? store.withStatement("ROLLBACK") { try store.stepToCompletion($0) } }
            let imported = try UsageLedgerMachineImport.importedMachines(store: store)
            let names = PeerMachineNaming.importedNames(imported, firstMachineName: firstMachine)
            built = try store.withInterrupt(when: isCancelled) { try UsageHistoryDocument.buildFiltered(
                store: store, measurementSources: sources, localMachineID: localMachineID,
                machineNames: names, machineSources: imported.sources, now: now,
                tool: choice.tool, profile: choice.profile, project: choice.project, model: choice.model,
                projectAssignments: projectAssignments, projectGroups: projectGroups,
                checkpoint: { if isCancelled() { throw Failure.cancelled } }) }
            cacheLock.lock(); builds += 1; cacheLock.unlock()
        } catch {
            // An interrupted statement throws its own error: a reader that
            // has gone is a cancellation, never "unavailable".
            if error as? Failure == .cancelled || isCancelled() { throw Failure.cancelled }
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

    /// #210: a model series key: a key spelling, or a model label the
    /// history shows (`UsageHistoryLabels.safeLabel`).
    public static func isValidModelKey(_ key: String) -> Bool {
        isValidKey(key) || UsageHistoryLabels.safeLabel(key) == key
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

    /// Remote addresses with a counted budget (tests).
    var trackedAddressCount: Int { cacheLock.lock(); defer { cacheLock.unlock() }; return allowance.count }

    /// Tests only: runs once a caller holds its line, before its read.
    var beforeBuild: (() -> Void)?

    /// The budget an address reads from: an IPv6 address's /64, otherwise
    /// the address itself, in one canonical spelling.
    static func budgetKey(_ address: String) -> String {
        DashboardLoginBackoff.subnetKey(address) ?? DashboardLoginBackoff.clientKey(address)
    }

    /// Seconds `address` must wait before it may start a read, or nil when it
    /// may. Asking stores nothing: an address that has not read has its full
    /// budget, so only `charge` adds to the list.
    private func waitBeforeRead(_ address: String) -> Int? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        let entry = refilled(address)
        guard entry.seconds <= 0 else { return nil }
        return Swift.max(1, Int(((-entry.seconds + 0.001) / Self.remoteShare - 1e-9).rounded(.up)))
    }

    private func charge(_ address: String, _ seconds: Double) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        var entry = refilled(address)
        entry.seconds -= seconds
        allowance[address] = entry
        // An address whose budget has refilled is the same as one never seen.
        if allowance.count > Self.trackedAddresses {
            let now = clock()
            allowance = allowance.filter { key, value in
                key == address || value.seconds + Swift.max(0, now.timeIntervalSince(value.at)) * Self.remoteShare < Self.remoteBudgetSeconds
            }
        }
        // Still too many: forget the addresses counted longest ago.
        while allowance.count > Self.trackedAddresses,
              let oldest = allowance.filter({ $0.key != address }).min(by: { $0.value.at < $1.value.at })?.key {
            allowance[oldest] = nil
        }
    }

    /// `address`'s budget as of now (caller holds `cacheLock`).
    private func refilled(_ address: String) -> (seconds: Double, at: Date) {
        let now = clock()
        guard let entry = allowance[address] else { return (Self.remoteBudgetSeconds, now) }
        let gained = Swift.max(0, now.timeIntervalSince(entry.at)) * Self.remoteShare
        return (Swift.min(Self.remoteBudgetSeconds, entry.seconds + gained), now)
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
