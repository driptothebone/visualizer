import Foundation

/// #244 — why one Hermes profile's usage is not reaching the usage ledger.
///
/// A profile whose read is rejected (a cap, a changed schema, an unreadable
/// database) is rejected whole, every round. Before this record existed
/// that state was only an entry in a round's `failedSources`, which nothing
/// showed: a busy profile went unread for nine days and the reports simply
/// came out smaller. Missing data keeps its reason: the reason and the time
/// of the last successful read are stored in the ledger, and every place a
/// person reads usage (and `visualizer doctor`) says so.
public enum HermesLedgerStallReason: String, CaseIterable, Sendable {
    /// More session or per-model rows than one pass reads.
    case tooManyRows = "too_many_rows"
    /// More decoded data than one pass holds.
    case tooLarge = "too_large"
    /// The Hermes version stores usage in a form this version cannot read.
    case schemaChanged = "schema_changed"
    /// The database could not be opened or queried.
    case unreadable = "unreadable"
    /// The read ran out of time.
    case timedOut = "timed_out"
    /// The read worked; writing its result to the ledger failed.
    case writeFailed = "write_failed"
    /// The profile's one-time history rebuild has not finished.
    case historyPending = "history_pending"

    /// A reason that cannot clear by trying again. It is recorded on its
    /// first round; the others only once they have lasted
    /// `HermesLedgerStalls.transientGraceMilliseconds`, so one busy moment is
    /// never reported as missing usage.
    public var isLasting: Bool {
        switch self {
        case .tooManyRows, .tooLarge, .schemaChanged: return true
        case .unreadable, .timedOut, .writeFailed, .historyPending: return false
        }
    }

    /// The reason in plain words, as the end of a sentence about a profile.
    public var phrase: String {
        switch self {
        case .tooManyRows: return "it holds more sessions than visualizer reads in one pass"
        case .tooLarge: return "it holds more usage rows than visualizer reads in one pass"
        case .schemaChanged: return "this Hermes version stores usage in a form this visualizer cannot read"
        case .unreadable: return "its database could not be opened"
        case .timedOut: return "reading its database keeps running out of time"
        case .writeFailed: return "its usage could not be written to the usage history"
        case .historyPending: return "its earlier history has not finished importing"
        }
    }

    /// What a failed sweep says about itself. `nil` when it says nothing
    /// about the source (cancelled, or a retained generation).
    public static func of(_ sweep: HermesLedgerSweep) -> HermesLedgerStallReason? {
        switch sweep.origin {
        case .fresh, .retainedLastGood, .cancelled: return nil
        case .timedOut: return .timedOut
        case .schemaDrift: return .schemaChanged
        case .partial:
            for warning in sweep.warnings {
                switch warning {
                case .rowCapExceeded: return .tooManyRows
                case .byteCapExceeded: return .tooLarge
                default: continue
                }
            }
            return .unreadable
        }
    }
}

/// One profile whose usage is not being read. It names no profile: `token`
/// is the profile's baseline namespace, a digest.
public struct HermesLedgerStall: Equatable, Sendable {
    public let token: String
    public let reason: HermesLedgerStallReason
    /// The last time the profile's usage was read into the ledger (its newest
    /// baseline), or the first failed round when it never was. Usage after
    /// this instant is what is missing.
    public let sinceMs: Int64

    public init(token: String, reason: HermesLedgerStallReason, sinceMs: Int64) {
        self.token = token
        self.reason = reason
        self.sinceMs = sinceMs
    }

    public var sinceDayKey: String { AccountingCalendar.dayKey(forMs: sinceMs) }

    var metadataValue: String { "\(reason.rawValue)|\(sinceMs)" }

    init?(token: String, metadataValue: String) {
        let parts = metadataValue.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 2, let reason = HermesLedgerStallReason(rawValue: String(parts[0])),
              let since = Int64(parts[1]), since >= 0 else { return nil }
        self.init(token: token, reason: reason, sinceMs: since)
    }
}

public enum HermesLedgerStalls {
    /// `ledger_metadata` key prefix; the tail is the profile's namespace.
    public static let metadataPrefix = "hermes_ingest_stall."
    /// How long a reason that may clear by itself has to last before it is
    /// recorded.
    public static let transientGraceMilliseconds: Int64 = 10 * 60 * 1000
    /// The coverage reason of a usage answer that lacks a stalled profile.
    public static let coverageReason = "hermes_profile_usage_not_read"
    /// The report warning token kind: `hermes_not_read:hermes:<since day>|<profiles>|<reasons>`.
    public static let warningKind = "hermes_not_read"

    /// What one round learned about one profile.
    public enum Observation: Equatable, Sendable {
        /// Read and written (or nothing new to write).
        case read
        case failed(HermesLedgerStallReason)
    }

    /// The stalls recorded in this ledger. Best effort: a ledger that cannot
    /// be read states nothing.
    public static func current(store: UsageLedgerStore) -> [HermesLedgerStall] {
        ((try? store.metadataValues(withPrefix: metadataPrefix, limit: 1000)) ?? []).compactMap {
            HermesLedgerStall(token: $0.0, metadataValue: $0.1)
        }
    }

    /// Brings the recorded stalls in line with this round.
    ///
    /// - A profile that was read loses its record.
    /// - A profile that failed gets one (a lasting reason at once, any other
    ///   after the grace time), keeping the time of an existing record.
    /// - A profile the round did not look at (unchanged, or waiting to be
    ///   retried) keeps what it has.
    /// - A record of a profile that no longer exists is removed, unless
    ///   `profilesAreComplete` is false (the caller could not list every
    ///   profile this round, so an absent one proves nothing).
    ///
    /// It writes only when a record changes, so a quiet round and a round
    /// that repeats a known stall write nothing.
    @discardableResult
    public static func reconcile(
        store: UsageLedgerStore,
        profileIDs: [String],
        observed: [String: Observation],
        scope: String,
        nowMs: Int64,
        profilesAreComplete: Bool = true,
        tracker: HermesLedgerStallTracker = .shared
    ) throws -> [HermesLedgerStall] {
        var recorded: [String: HermesLedgerStall] = [:]
        for stall in current(store: store) { recorded[stall.token] = stall }
        var live: Set<String> = []
        for profileID in profileIDs {
            let token = HermesLedgerCursorKey.profileNamespace(profileID: profileID)
            live.insert(token)
            let trackerKey = scope + "\u{1F}" + token
            switch observed[profileID] {
            case .none:
                continue
            case .read?:
                tracker.clear(trackerKey)
                if recorded[token] != nil {
                    try store.removeHermesStall(token: token)
                    recorded[token] = nil
                }
            case .failed(let reason)?:
                let firstFailureMs = tracker.firstFailure(trackerKey, nowMs: nowMs)
                if let existing = recorded[token] {
                    guard existing.reason != reason else { continue }
                    let updated = HermesLedgerStall(token: token, reason: reason, sinceMs: existing.sinceMs)
                    try store.writeHermesStall(updated)
                    recorded[token] = updated
                    continue
                }
                guard reason.isLasting || nowMs - firstFailureMs >= transientGraceMilliseconds else { continue }
                let since = try store.newestHermesBaselineMs(profileID: profileID) ?? firstFailureMs
                let stall = HermesLedgerStall(token: token, reason: reason, sinceMs: min(since, nowMs))
                try store.writeHermesStall(stall)
                recorded[token] = stall
            }
        }
        for token in recorded.keys where profilesAreComplete && !live.contains(token) {
            try store.removeHermesStall(token: token)
            recorded[token] = nil
        }
        return recorded.values.sorted { ($0.sinceMs, $0.token) < ($1.sinceMs, $1.token) }
    }

    // MARK: - Where a person reads it

    /// The stalls that leave a gap in an answer about usage through
    /// `lastDayKey`: Hermes has to be part of the question, and the day has
    /// to be on or after the last successful read.
    public static func affecting(
        _ stalls: [HermesLedgerStall],
        harness: UsageHarness?,
        measurementSources: [String],
        lastDayKey: String
    ) -> [HermesLedgerStall] {
        guard !stalls.isEmpty, harness == nil || harness == .hermes else { return [] }
        guard measurementSources.isEmpty
                || measurementSources.contains(where: HermesLedgerMeasurementSource.all.contains) else { return [] }
        return stalls.filter { $0.sinceDayKey <= lastDayKey }
    }

    /// The last day a period key of this grain covers (`2026-W51` → its
    /// Sunday). `nil` for a key that is neither a day nor a week.
    public static func lastDayKey(ofPeriod key: String, grain: UsageLedgerPeriodGrain) -> String? {
        switch grain {
        case .day: return AccountingCalendar.date(fromDayKey: key) == nil ? nil : key
        case .week: return UsageLedgerWeekSpan(weekKey: key)?.lastDayKey
        }
    }

    /// The report warning token for these stalls, or `nil` for none.
    public static func warningToken(_ stalls: [HermesLedgerStall]) -> String? {
        guard let first = stalls.map(\.sinceDayKey).min() else { return nil }
        let reasons = Set(stalls.map(\.reason.rawValue)).sorted().joined(separator: ",")
        return "\(warningKind):hermes:\(first)|\(stalls.count)|\(reasons)"
    }

    /// The plain-language note for a report warning token's value
    /// (`<since day>|<profiles>|<reasons>`), or `nil` when it is not one.
    public static func note(forWarningValue value: String, shortDay: (String) -> String) -> String? {
        let parts = value.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, let count = Int(parts[1]), count > 0 else { return nil }
        let reasons = parts[2].split(separator: ",").compactMap { HermesLedgerStallReason(rawValue: String($0)) }
        guard !reasons.isEmpty else { return nil }
        let profiles = count == 1 ? "1 profile" : "\(count) profiles"
        return "Hermes: usage of \(profiles) since \(shortDay(parts[0])) is missing here: "
            + reasons.map(\.phrase).joined(separator: "; ")
            + ". It is added once the profile is read again; visualizer doctor shows the state."
    }

    /// #244: whether every Hermes profile's usage reaches the usage history.
    /// `nil` when there is no Hermes profile and nothing recorded, or when
    /// the ledger cannot be opened (the app's own line covers that). The
    /// ledger is opened read only; the answer is counts, a reason and a day.
    public static func doctorCheck(registry: SourceRegistry, ledgerPath: String) -> DoctorCheck? {
        let profiles = registry.all(.hermes).filter {
            FileManager.default.fileExists(atPath: $0.root.appendingPathComponent("state.db").path)
        }.count
        guard FileManager.default.fileExists(atPath: ledgerPath),
              let store = try? UsageLedgerStore.openReadOnly(path: ledgerPath) else { return nil }
        defer { store.close() }
        let stalls = HermesLedgerStalls.current(store: store)
        guard profiles > 0 || !stalls.isEmpty else { return nil }
        return HermesLedgerStalls.doctorCheck(stalls: stalls, profileCount: profiles)
    }

    /// The Hermes line of `visualizer doctor`: counts, a reason and a day,
    /// never a profile name or a path.
    public static func doctorCheck(stalls: [HermesLedgerStall], profileCount: Int) -> DoctorCheck {
        let id = "sources.hermes"
        guard !stalls.isEmpty else {
            let summary: String
            switch profileCount {
            case 0: summary = "Hermes: no profile with usage found."
            case 1: summary = "Hermes: the usage of its 1 profile is read into the usage history."
            default: summary = "Hermes: the usage of all \(profileCount) profiles is read into the usage history."
            }
            return DoctorCheck(id: id, area: "sources", status: "ok", summary: summary)
        }
        let since = stalls.map(\.sinceDayKey).min() ?? ""
        let reasons = orderedReasons(stalls)
        let count = stalls.count
        let subject = count == 1 ? "1 profile" : "\(count) profiles"
        let total = max(profileCount, count)
        let summary = "Hermes: the usage of \(subject) (of \(total)) has not been read into the usage history since \(since): "
            + reasons.map(\.phrase).joined(separator: "; ")
            + ". Usage reports and Analytics lack that usage until the profile is read again; Hermes's own records are untouched."
        return DoctorCheck(id: id, area: "sources", status: "warning", summary: summary,
                           humanStep: humanStep(reasons))
    }

    /// One sentence for a status line that already lists other notes (the
    /// Linux collector's `doctor`).
    public static func collectorNote(_ stalls: [HermesLedgerStall]) -> String? {
        guard !stalls.isEmpty else { return nil }
        let since = stalls.map(\.sinceDayKey).min() ?? ""
        let count = stalls.count
        return "Hermes: the usage of \(count == 1 ? "1 profile" : "\(count) profiles") has not been read since \(since): "
            + orderedReasons(stalls).map(\.phrase).joined(separator: "; ") + "."
    }

    static func orderedReasons(_ stalls: [HermesLedgerStall]) -> [HermesLedgerStallReason] {
        let present = Set(stalls.map(\.reason))
        return HermesLedgerStallReason.allCases.filter(present.contains)
    }

    static func humanStep(_ reasons: [HermesLedgerStallReason]) -> String {
        if reasons.contains(where: { $0 == .tooManyRows || $0 == .tooLarge || $0 == .schemaChanged }) {
            return "Update visualizer. If this is the newest version, report it with the output of: visualizer doctor --json"
        }
        if reasons.contains(.unreadable) {
            return "Check that you can read the Hermes data folder (Settings › Sources shows which one). If you can, quit and reopen visualizer."
        }
        return "Quit and reopen visualizer. If the line stays after ten minutes, report it with the output of: visualizer doctor --json"
    }
}

/// When each profile first failed in this run, so a reason that may clear by
/// itself is recorded only after it has lasted. In memory only: a restart
/// starts the grace time again, and a record already written stays.
public final class HermesLedgerStallTracker: @unchecked Sendable {
    public static let shared = HermesLedgerStallTracker()
    private let lock = NSLock()
    private var firstFailures: [String: Int64] = [:]
    public init() {}

    func firstFailure(_ key: String, nowMs: Int64) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        if let known = firstFailures[key], known <= nowMs { return known }
        if firstFailures.count >= 1024 { firstFailures.removeAll() }
        firstFailures[key] = nowMs
        return nowMs
    }

    func clear(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        firstFailures[key] = nil
    }
}

extension UsageLedgerStore {
    func writeHermesStall(_ stall: HermesLedgerStall) throws {
        try writeMetadata(key: HermesLedgerStalls.metadataPrefix + stall.token, value: stall.metadataValue)
    }

    func removeHermesStall(token: String) throws {
        try withStatement("DELETE FROM ledger_metadata WHERE key = ?;") { statement in
            try self.bind(statement, 1, HermesLedgerStalls.metadataPrefix + token)
            try self.stepToCompletion(statement)
        }
    }

    /// The newest baseline of one profile: the last time any of its rows was
    /// read into the ledger.
    func newestHermesBaselineMs(profileID: String) throws -> Int64? {
        var newest: Int64?
        for prefix in HermesLedgerCursorKey.cursorPrefixes(profileID: profileID) {
            let upper = try Self.cursorIDPrefixUpperBound(prefix)
            let value: Int64? = try withStatement(
                "SELECT MAX(observed_at_ms) FROM source_cursor WHERE adapter_id = ? AND cursor_id >= ? AND cursor_id < ?;"
            ) { statement in
                try self.bind(statement, 1, HermesLedgerCursorKey.adapterID)
                try self.bind(statement, 2, prefix)
                try self.bind(statement, 3, upper)
                return try self.stepRow(statement) ? self.columnInt64(statement, 0) : nil
            }
            if let value { newest = max(newest ?? value, value) }
        }
        return newest
    }
}
