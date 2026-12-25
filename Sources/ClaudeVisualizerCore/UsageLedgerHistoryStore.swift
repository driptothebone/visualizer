import Foundation
import SQLite3
#if canImport(IOKit)
import IOKit
#endif

/// The identity of one stored fact.
public struct UsageLedgerFactKey: Equatable, Hashable, Sendable {
    public let installationID: String
    public let measurementSource: String
    public let sourceEventID: String
    public let grain: UsageLedgerPeriodGrain

    public init(installationID: String, measurementSource: String, sourceEventID: String, grain: UsageLedgerPeriodGrain) {
        self.installationID = installationID
        self.measurementSource = measurementSource
        self.sourceEventID = sourceEventID
        self.grain = grain
    }

    public init(_ fact: UsageLedgerFact) {
        self.init(
            installationID: fact.installationID,
            measurementSource: fact.measurementSource,
            sourceEventID: fact.sourceEventID,
            grain: fact.periodGrain
        )
    }
}

/// One atomic rebuild step (s127). Everything in it commits in ONE transaction
/// or not at all, in this order: range deletes, fact deletes, fact upserts,
/// baseline upserts, coverage deletes, metadata.
public struct UsageLedgerRebuildBatch: Equatable, Sendable {
    /// Facts of one measurement source whose event id starts with the prefix.
    public var deleteEventIDRanges: [(measurementSource: String, eventIDPrefix: String)]
    public var deleteFacts: [UsageLedgerFactKey]
    public var facts: [UsageLedgerFact]
    public var cursors: [UsageLedgerCursorUpdate]
    /// Coverage notices of one source whose cursor id starts with the prefix.
    public var deleteCoverageCursorRanges: [(measurementSource: String, cursorIDPrefix: String)]
    public var metadata: [(key: String, value: String)]

    public init(
        deleteEventIDRanges: [(measurementSource: String, eventIDPrefix: String)] = [],
        deleteFacts: [UsageLedgerFactKey] = [],
        facts: [UsageLedgerFact] = [],
        cursors: [UsageLedgerCursorUpdate] = [],
        deleteCoverageCursorRanges: [(measurementSource: String, cursorIDPrefix: String)] = [],
        metadata: [(key: String, value: String)] = []
    ) {
        self.deleteEventIDRanges = deleteEventIDRanges
        self.deleteFacts = deleteFacts
        self.facts = facts
        self.cursors = cursors
        self.deleteCoverageCursorRanges = deleteCoverageCursorRanges
        self.metadata = metadata
    }

    public static func == (lhs: UsageLedgerRebuildBatch, rhs: UsageLedgerRebuildBatch) -> Bool {
        lhs.deleteEventIDRanges.map { [$0.measurementSource, $0.eventIDPrefix] }
            == rhs.deleteEventIDRanges.map { [$0.measurementSource, $0.eventIDPrefix] }
            && lhs.deleteFacts == rhs.deleteFacts
            && lhs.facts == rhs.facts
            && lhs.cursors == rhs.cursors
            && lhs.deleteCoverageCursorRanges.map { [$0.measurementSource, $0.cursorIDPrefix] }
                == rhs.deleteCoverageCursorRanges.map { [$0.measurementSource, $0.cursorIDPrefix] }
            && lhs.metadata.map { [$0.key, $0.value] } == rhs.metadata.map { [$0.key, $0.value] }
    }

    public var isEmpty: Bool {
        deleteEventIDRanges.isEmpty && deleteFacts.isEmpty && facts.isEmpty && cursors.isEmpty
            && deleteCoverageCursorRanges.isEmpty && metadata.isEmpty
    }
}

extension UsageLedgerStore {
    /// `ledger_metadata` key naming THE installation this ledger's live lanes
    /// write under (s127).
    public static let localInstallationKey = "local_installation_id"

    /// Metadata keys a caller may write. The schema-owned keys
    /// (`schema_version`, `accounting_zone`, the pricing version) are never
    /// writable from outside the store.
    static func isCallerWritableMetadataKey(_ key: String) -> Bool {
        key == localInstallationKey || key.hasPrefix("history_rebuild")
            || key == "git_only_project_cutoff_v1" || key.hasPrefix("self_hosted_route.") || key.hasPrefix("self_hosted_peer.")
            || key.hasPrefix(CLISessionLauncher.localPrefix) || key.hasPrefix(CLISessionLauncher.progressPrefix)
            || key.hasPrefix(CLISessionLauncher.peerPrefix)
            || key.hasPrefix("session_attribution.") || key.hasPrefix("session_attribution_stamp.")
            || key == "legacy_project_max_fact_id" || key.hasPrefix("git_project.") || key.hasPrefix("git_resolution.")
            || key.hasPrefix(GitProjectNames.prefix) || key == "project_alias_version"
            || key.hasPrefix(GitProjectNames.verifiedPrefix) || key == UsageProjectNamesRepair.progressKey
            || key.hasPrefix(UsageLedgerMachineImport.namesMetadataPrefix)
            || key == CLILedgerProjectRepair.progressKey || key == CLILedgerProjectRepair.t3ProgressKey
            || key == CLILedgerProjectRepair.linksProgressKey
            || key.hasPrefix(HermesProjectRepair.progressPrefix)
            || key.hasPrefix(UsageLedgerMachineImport.labelMetadataPrefix)
            || key.hasPrefix(UsageLedgerMachineImport.liveMetadataPrefix)
            || key.hasPrefix(UsageLedgerMachineImport.sourceMetadataPrefix)
            || key.hasPrefix(UsageLedgerMachineImport.slotMetadataPrefix)
            || key.hasPrefix(UsageLedgerMachineHistory.inputsMetadataPrefix)
            || key.hasPrefix(HermesLedgerStalls.metadataPrefix)
    }

    /// Resolves the ONE installation id this ledger's lanes write under.
    ///
    /// The live lanes used to derive it from the network host name, which
    /// macOS changes with the network: the owner's ledger held THREE
    /// installations for one Mac, and the OpenCode lane re-ingested the same
    /// messages under each, counting them up to three times. The caller now
    /// proposes the STABLE id (`UsageLedgerMachineIdentity`), and the first
    /// resolution registers and pins it in `ledger_metadata`; every later call
    /// returns the pinned id whatever is proposed. The history rebuild folds
    /// the older host-name installations' facts into it.
    public func adoptLocalInstallation(
        proposedInstallationID: String,
        machineID: String,
        createdAtMs: Int64
    ) throws -> String {
        try UsageLedgerFact.validateIdentifier(proposedInstallationID, field: "installation_id", required: true)
        try UsageLedgerFact.validateIdentifier(machineID, field: "machine_id", required: true)
        guard createdAtMs >= 0 else { throw UsageLedgerError.negativeTimestamp(field: "created_at_ms") }
        _ = try requireOpen()
        if let pinned = try metadataValue(forKey: Self.localInstallationKey),
           try installationExists(pinned) {
            return pinned
        }
        try inTransaction {
            try withStatement(
                "INSERT INTO installation (installation_id, machine_id, created_at_ms) VALUES (?, ?, ?) "
                    + "ON CONFLICT(installation_id) DO NOTHING;"
            ) { statement in
                try self.bind(statement, 1, proposedInstallationID)
                try self.bind(statement, 2, machineID)
                try self.bindInt64(statement, 3, createdAtMs)
                try self.stepToCompletion(statement)
            }
            try writeMetadata(key: Self.localInstallationKey, value: proposedInstallationID)
        }
        try ensurePrivateArtifacts()
        return proposedInstallationID
    }

    func installationExists(_ installationID: String) throws -> Bool {
        try queryText("SELECT installation_id FROM installation WHERE installation_id = ?;") { statement in
            try self.bind(statement, 1, installationID)
        } != nil
    }

    /// Every registered installation id, ordered by registration.
    public func installationIDs() throws -> [String] {
        _ = try requireOpen()
        return try withStatement(
            "SELECT installation_id FROM installation ORDER BY created_at_ms, installation_id LIMIT 1000;"
        ) { statement -> [String] in
            var ids: [String] = []
            while try self.stepRow(statement) {
                if let id = self.columnText(statement, 0) { ids.append(id) }
            }
            return ids
        }
    }

    func writeMetadata(key: String, value: String) throws {
        guard Self.isCallerWritableMetadataKey(key) else {
            throw UsageLedgerError.invalidArgument("metadata key is not caller-writable: \(key)")
        }
        if isAutocommitting, weeklyMaterializationReady, key.hasPrefix("self_hosted_") {
            try inTransaction { try writeMetadata(key: key, value: value) }
            return
        }
        try withStatement("INSERT OR REPLACE INTO ledger_metadata (key, value) VALUES (?, ?);") { statement in
            try self.bind(statement, 1, key)
            try self.bind(statement, 2, value)
            try self.stepToCompletion(statement)
        }
    }

    /// Every DAY fact of the given sources whose event id starts with
    /// `eventIDPrefix`, across all installations, money included. Bounded:
    /// more than `limit` facts is a typed error rather than a truncated read.
    public func dayFacts(
        measurementSources: [String],
        eventIDPrefix: String,
        limit: Int = 500_000
    ) throws -> [UsageLedgerFact] {
        _ = try requireOpen()
        guard limit > 0, limit <= 2_000_000 else { throw UsageLedgerError.invalidLimit(limit) }
        let upper = try Self.cursorIDPrefixUpperBound(eventIDPrefix)
        var facts: [UsageLedgerFact] = []
        var factIDs: [Int64] = []
        for source in measurementSources {
            try withStatement(
                "SELECT fact_id, installation_id, source_event_id, source_revision, harness, profile_id, "
                    + "parent_session_id, child_session_id, provider, model, billing_class, quality, day_key, "
                    + "total_tokens, input_tokens, cache_read_tokens, cache_write_tokens, output_tokens, "
                    + "reasoning_tokens, api_call_count, tool_call_count, active_milliseconds, source_at_ms, "
                    + "observed_at_ms, pricing_snapshot_id, project_id FROM usage_fact WHERE measurement_source = ? "
                    + "AND period_grain = 'day' AND source_event_id >= ? AND source_event_id < ? "
                    + "ORDER BY fact_id LIMIT ?;"
            ) { statement in
                try self.bind(statement, 1, source)
                try self.bind(statement, 2, eventIDPrefix)
                try self.bind(statement, 3, upper)
                try self.bindInt64(statement, 4, Int64(limit + 1))
                while try self.stepRow(statement) {
                    guard let factID = self.columnInt64(statement, 0),
                          let installation = self.columnText(statement, 1),
                          let eventID = self.columnText(statement, 2),
                          let revision = self.columnInt64(statement, 3),
                          let harness = self.columnText(statement, 4).flatMap(UsageHarness.init(rawValue:)),
                          let provider = self.columnText(statement, 8),
                          let model = self.columnText(statement, 9),
                          let billing = self.columnText(statement, 10).flatMap(BillingClass.init(rawValue:)),
                          let quality = self.columnText(statement, 11).flatMap(MeasurementQuality.init(rawValue:)),
                          let day = self.columnText(statement, 12),
                          let sourceAt = self.columnInt64(statement, 22),
                          let observedAt = self.columnInt64(statement, 23) else { continue }
                    factIDs.append(factID)
                    facts.append(UsageLedgerFact(
                        installationID: installation,
                        measurementSource: source,
                        sourceEventID: eventID,
                        sourceRevision: revision,
                        harness: harness,
                        profileID: self.columnText(statement, 5),
                        projectID: self.columnText(statement, 25),
                        parentSessionID: self.columnText(statement, 6),
                        childSessionID: self.columnText(statement, 7),
                        provider: provider,
                        model: model,
                        billingClass: billing,
                        quality: quality,
                        periodGrain: .day,
                        dayKey: day,
                        counts: UsageLedgerCounts(
                            totalTokens: self.columnInt64(statement, 13),
                            inputTokens: self.columnInt64(statement, 14),
                            cacheReadTokens: self.columnInt64(statement, 15),
                            cacheWriteTokens: self.columnInt64(statement, 16),
                            outputTokens: self.columnInt64(statement, 17),
                            reasoningTokens: self.columnInt64(statement, 18),
                            apiCallCount: self.columnInt64(statement, 19),
                            toolCallCount: self.columnInt64(statement, 20),
                            activeMilliseconds: self.columnInt64(statement, 21)
                        ),
                        money: [],
                        pricingSnapshotID: self.columnText(statement, 24),
                        sourceAtMs: sourceAt,
                        observedAtMs: observedAt
                    ))
                }
            }
            guard facts.count <= limit else { throw UsageLedgerError.limitTooLarge(facts.count) }
        }

        var moneyByFact: [Int64: [UsageLedgerMoneyAmount]] = [:]
        for source in measurementSources {
            try withStatement(
                "SELECT m.fact_id, m.kind, m.amount_micro_usd FROM usage_money AS m "
                    + "JOIN usage_fact AS f ON f.fact_id = m.fact_id WHERE f.measurement_source = ? "
                    + "AND f.period_grain = 'day' AND f.source_event_id >= ? AND f.source_event_id < ?;"
            ) { statement in
                try self.bind(statement, 1, source)
                try self.bind(statement, 2, eventIDPrefix)
                try self.bind(statement, 3, upper)
                while try self.stepRow(statement) {
                    guard let factID = self.columnInt64(statement, 0),
                          let kind = self.columnText(statement, 1).flatMap(MoneyKind.init(rawValue:)),
                          kind != .unsupported,
                          let amount = self.columnInt64(statement, 2) else { continue }
                    moneyByFact[factID, default: []].append(
                        UsageLedgerMoneyAmount(kind: kind, amount: try MicroUSD(amount))
                    )
                }
            }
        }
        for index in facts.indices {
            facts[index].money = (moneyByFact[factIDs[index]] ?? []).sorted { $0.kind.rawValue < $1.kind.rawValue }
        }
        return facts
    }

    /// Commits one rebuild step atomically (see `UsageLedgerRebuildBatch`).
    ///
    /// Fact upserts keep the store's monotonic-revision rule: the caller
    /// supplies `stored + 1` for a rewrite and `0` for a new identity.
    @discardableResult
    public func commitRebuild(_ batch: UsageLedgerRebuildBatch) throws -> [UsageLedgerFactOutcome] {
        _ = try requireOpen()
        for fact in batch.facts { try fact.validate() }
        for cursor in batch.cursors { try cursor.validate() }
        for entry in batch.metadata where !Self.isCallerWritableMetadataKey(entry.key) {
            throw UsageLedgerError.invalidArgument("metadata key is not caller-writable: \(entry.key)")
        }
        for installationID in Set(batch.facts.map(\.installationID)).sorted() {
            guard try installationExists(installationID) else {
                throw UsageLedgerError.unknownInstallation(installationID)
            }
        }
        let eventRanges = try batch.deleteEventIDRanges.map {
            (source: $0.measurementSource, lower: $0.eventIDPrefix, upper: try Self.cursorIDPrefixUpperBound($0.eventIDPrefix))
        }
        let coverageRanges = try batch.deleteCoverageCursorRanges.map {
            (source: $0.measurementSource, lower: $0.cursorIDPrefix, upper: try Self.cursorIDPrefixUpperBound($0.cursorIDPrefix))
        }
        var outcomes: [UsageLedgerFactOutcome] = []
        try inTransaction {
            for range in eventRanges {
                try withStatement(
                    "DELETE FROM usage_fact WHERE measurement_source = ? AND source_event_id >= ? "
                        + "AND source_event_id < ?;"
                ) { statement in
                    try self.bind(statement, 1, range.source)
                    try self.bind(statement, 2, range.lower)
                    try self.bind(statement, 3, range.upper)
                    try self.stepToCompletion(statement)
                }
            }
            for key in batch.deleteFacts {
                try withStatement(
                    "DELETE FROM usage_fact WHERE installation_id = ? AND measurement_source = ? "
                        + "AND source_event_id = ? AND period_grain = ?;"
                ) { statement in
                    try self.bind(statement, 1, key.installationID)
                    try self.bind(statement, 2, key.measurementSource)
                    try self.bind(statement, 3, key.sourceEventID)
                    try self.bind(statement, 4, key.grain.rawValue)
                    try self.stepToCompletion(statement)
                }
            }
            outcomes = try applyFactsInOpenTransaction(batch.facts)
            for cursor in batch.cursors {
                _ = try upsert(cursor)
            }
            for range in coverageRanges {
                try withStatement(
                    "DELETE FROM coverage_event WHERE measurement_source = ? AND cursor_id >= ? AND cursor_id < ?;"
                ) { statement in
                    try self.bind(statement, 1, range.source)
                    try self.bind(statement, 2, range.lower)
                    try self.bind(statement, 3, range.upper)
                    try self.stepToCompletion(statement)
                }
            }
            for entry in batch.metadata {
                try writeMetadata(key: entry.key, value: entry.value)
            }
            if batch.metadata.contains(where: { $0.key.hasPrefix("git_resolution.") || $0.key.hasPrefix("git_project.") }) {
                try reconcileProjectAliases()
            }
        }
        try ensurePrivateArtifacts()
        return outcomes
    }
}

/// A stable, privacy-clean machine identity for the ledger (s127).
///
/// The ledger's installation used to be a digest of the network host name,
/// which macOS changes with the network; one Mac registered as three
/// installations. The hardware platform UUID never changes, so the machine id
/// is now a digest of it. Only the digest is ever stored — never the UUID.
public enum UsageLedgerMachineIdentity {
    public static func stableMachineID(hostNameFallback: String) -> String {
        guard let uuid = platformUUID() else {
            return HermesLedgerInstallationIdentity.machineID(hostName: hostNameFallback)
        }
        return machineID(platformUUID: uuid)
    }

    public static func machineID(platformUUID: String) -> String {
        let seed = platformUUID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "mac-" + String(HermesLedgerCursorKey.digest("visualizer-machine-v2:\(seed)").prefix(32))
    }

    static func platformUUID() -> String? {
        #if os(Linux)
        // No IOPlatformUUID: systemd's machine ID, only ever used hashed.
        return LinuxCompat.machineIdentifier()
        #else
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let value = IORegistryEntryCreateCFProperty(
            service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? String, !value.isEmpty else { return nil }
        return value
        #endif
    }
}
