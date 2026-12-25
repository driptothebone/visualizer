import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import SQLite3

// MARK: - Importing another Mac's Visualizer data (s127)

/// A one-time, idempotent import of ANOTHER Mac's `~/Library/Application Support/visualizer`
/// folder into this Mac's usage ledger, as a separate machine.
///
/// The owner copies the other Mac's whole data folder to
/// `~/Library/Application Support/visualizer/import/<name>/`; at launch the app imports every such
/// folder once. The folder is only ever READ — never modified, moved or
/// deleted — and the import is keyed by a digest of what it read, so an
/// unchanged folder is a no-op and an updated one SUPERSEDES the previous
/// import of that machine (never adds to it).
///
/// What is taken, per source (docs/USAGE-LEDGER.md "s127 — Importing another
/// Mac's data"):
///
/// * **Day facts from the folder's own usage ledger** (`usage-ledger.db`) for
///   the transcript, message, Hermes and Antigravity lanes. The Claude Code transcript lane has
///   counted each response once (`message.id`) since it was built, so those
///   facts need no correction. Only the ledger's PINNED local installation is
///   read (an older ledger without one may hold host-name duplicates and is
///   skipped), and anything that ledger itself imported is never re-imported,
///   so two Macs importing each other cannot echo.
/// * **Week facts re-derived from the weekly JSON archives** with THIS build's
///   rules: Claude Code corrected for the old per-line overcount
///   (`UsageLedgerLegacyCorrection`, `estimated`), Codex CLI `reconstructed`.
///   A week saved alongside the transcript ledger
///   (`CLILedgerLegacyWeeks.isWrittenAlongsideTranscriptLedger`) was counted
///   once per response, so it is never corrected and is `reconstructed` in
///   both lanes.
///   A report reads a machine's harness-week from its days OR its weekly total,
///   never both (`UsageLedgerWeekComposition` is per installation).
/// * **Not imported:** Hermes / OpenCode weekly archives (a Mac's Hermes and
///   OpenCode history comes from their databases, i.e. the ledger facts above —
///   this Mac never imports its own either), `weekly-stats.json`, rate-limit
///   snapshots and every other file.
///
/// Day facts copied from the other ledger are relabelled `reconstructed` (they
/// are a copy, not this Mac's own reading); lower-bound and estimated facts
/// keep their weaker label.
///
/// Nothing is double counted: facts land under the other Mac's own
/// installation (its pinned id, or a digest of its name), its facts are
/// replaced as a whole on re-import, a folder that is this Mac's own data is
/// refused, and any fact or archived week whose session this Mac's own ledger
/// or archive already holds is dropped.
public enum UsageLedgerMachineImport {
    public static let version = "machine-import-v1"
    /// `import_receipt.source_kind` of a machine import.
    public static let receiptSourceKind = "machine-import"
    /// Every imported fact's `source_event_id` starts with this marker, so no
    /// local lane (whose event ids have their own prefixes) can ever select,
    /// fold or delete one, and a ledger that exports its facts never re-imports
    /// what it imported itself.
    public static let eventIDPrefix = "peer-import-v1:"
    /// Every event-id namespace an imported machine's facts may live in: the
    /// machine import itself and its supplementary history
    /// (`UsageLedgerMachineHistory`, s128). A fact in any of them is another
    /// Mac's usage — never this Mac's own session, never re-exported.
    public static var importedEventIDPrefixes: [String] {
        [eventIDPrefix, UsageLedgerMachineHistory.eventIDPrefix]
    }

    /// True when `sourceEventID` belongs to an imported machine.
    public static func isImportedEventID(_ sourceEventID: String) -> Bool {
        importedEventIDPrefixes.contains { sourceEventID.hasPrefix($0) }
    }
    /// The name used when the folder names none.
    public static let defaultLabel = "Laptop"
    /// `~/Library/Application Support/visualizer/<importDirectoryName>/<name>/`.
    public static let importDirectoryName = "import"
    /// `ledger_metadata` key prefix holding an imported installation's name.
    static let labelMetadataPrefix = "machine_import.label."
    /// `ledger_metadata` key prefix marking an installation whose usage arrives
    /// live over the Other Mac link (s128). Its dropped folder is then skipped:
    /// the live copy is the newer one, and two sources for one machine would
    /// supersede each other on every launch.
    static let liveMetadataPrefix = "machine_import.live."
    /// #205: `PeerUsageExchange.verifiedProjectNames` for an installation
    /// whose live document says every project name it sends is a repository
    /// it confirmed on its own disk. Absent for a machine that does not say
    /// (an older build): its names are projects only when this Mac knows
    /// them as repositories itself.
    static let namesMetadataPrefix = "machine_import.names."
    /// #138 (PR #219 round 2): `<sourceMetadataPrefix><installation>` = which
    /// of this Mac's connections delivered that installation's live usage
    /// (`Source.rawValue`). A label is text, not identity: an unnamed added
    /// Mac is stored under the same wire label as the first machine, so only
    /// the import call, which knows its connection, can say whose rows they
    /// are. Outside `labelMetadataPrefix` on purpose: every key under that
    /// prefix is a machine name to an older build (`importedMachineNames`).
    static let sourceMetadataPrefix = "machine_import.source."
    /// #138: `<slotMetadataPrefix><Source.rawValue>` = the installation that
    /// connection delivered LAST. A connection re-paired to another Mac leaves
    /// the earlier installation's source marker in place; only the latest one
    /// belongs to the connection now (`importedMachines`).
    static let slotMetadataPrefix = "machine_import.slot."
    /// Version of the live-link import, part of its content digest.
    public static let liveVersion = "machine-import-live-v1"
    /// The name used when the other Mac names none.
    public static let liveDefaultLabel = "Other Mac"
    public static let maximumLabelLength = 64
    /// Bounds on what one import reads.
    public static let maximumLedgerBytes: Int64 = 1024 * 1024 * 1024
    public static let maximumFacts = 500_000
    public static let maximumStateBytes = 8 * 1024 * 1024

    /// The measurement sources whose DAY facts are copied from the other
    /// ledger.
    private static let sessionSources = CLILedgerMeasurementSource.all + OpenCodeLedgerMeasurementSource.all
        + HermesLedgerMeasurementSource.all
    public static let copiedDaySources = Set(sessionSources + AntigravityRoots.measurementSources)

    static func receiptIdentity(installationID: String) -> String {
        "\(receiptSourceKind):\(installationID)"
    }

    // MARK: Plan

    public struct Summary: Equatable, Sendable {
        /// Day facts copied, per measurement source.
        public var copiedDayFacts: [String: Int] = [:]
        /// Week facts, per measurement source (archive re-derivation or copy).
        public var weekFacts: [String: Int] = [:]
        public var archiveFilesPlanned = 0
        public var archiveFilesSkipped: [String] = []
        /// Facts not copied, by reason.
        public var skippedFacts: [String: Int] = [:]
        public var notes: [String] = []
        public init() {}
    }

    /// On the wire each event has been rekeyed with its source and grain.
    /// The digest covers the measurement and its money, but deliberately
    /// excludes mutable project attribution. Compare both on a refresh.
    struct PeerRow: Equatable, Sendable {
        let digest: String
        let project: String?

        // The receipt hashes UTF-8 and SQLite groups the stored bytes. Swift
        // String equality also accepts a different Unicode normalization.
        func matchesProject(_ stored: String?) -> Bool {
            switch (project, stored) {
            case let (incoming?, current?): return incoming.utf8.elementsEqual(current.utf8)
            case (nil, nil): return true
            default: return false
            }
        }
    }

    public struct Plan: Equatable, Sendable {
        public let installationID: String
        public let machineID: String
        public let label: String
        public let contentDigest: String
        public let facts: [UsageLedgerFact]
        public let summary: Summary
        /// #257: the source ledger's recorded zone, in which `facts` keep
        /// their day/week labels. Nil: the source did not say (checked in
        /// this Mac's zone, as before).
        public let accountingZone: String?
        fileprivate var peerRows: [String: PeerRow]?
        var t3Sessions: [String] = []
        var hermesProjects: [String: String] = [:]
        /// #205: whether the sender confirmed its project names (live only).
        var verifiedProjectNames: Bool?

        public init(
            installationID: String,
            machineID: String,
            label: String,
            contentDigest: String,
            facts: [UsageLedgerFact],
            summary: Summary,
            accountingZone: String? = nil
        ) {
            self.installationID = installationID
            self.machineID = machineID
            self.label = label
            self.contentDigest = contentDigest
            self.facts = facts
            self.summary = summary
            self.accountingZone = accountingZone
        }
    }

    public enum Refusal: Error, Equatable, Sendable {
        /// The folder is this Mac's own data.
        case ownData
        /// The folder holds nothing this import reads.
        case nothingToImport
        /// The folder's ledger was written by a newer build.
        case newerLedgerSchema(Int)
        case unreadableLedger(String)
    }

    /// Plans the import of one dropped folder. Reads only.
    ///
    /// - `store`: this Mac's ledger (its pinned installation, its own sessions);
    /// - `localArchiveRoot`: this Mac's `~/Library/Application Support/visualizer`, for the
    ///   own-week guard (nil skips it);
    /// - `localMachineID`: this Mac's stable machine id.
    public static func plan(
        folder: URL,
        store: UsageLedgerStore,
        localArchiveRoot: URL?,
        localMachineID: String,
        nowMs: Int64
    ) throws -> Plan {
        var summary = Summary()
        var digestParts: [String] = [version, UsageLedgerLegacyCorrection.current.version]
        let localInstallation = try store.metadataValue(forKey: UsageLedgerStore.localInstallationKey)

        // The other ledger, if the folder carries one.
        let ledger = try readDroppedLedger(folder: folder)
        if let ledger {
            digestParts.append("ledger:\(ledger.digest)")
            if ledger.localInstallationID == localInstallation || ledger.machineID == localMachineID {
                throw Refusal.ownData
            }
        }

        let label = self.label(folder: folder)
        let installationID: String
        let machineID: String
        if let ledger, let id = ledger.localInstallationID, let machine = ledger.machineID {
            installationID = id
            machineID = machine
        } else {
            (installationID, machineID) = fallbackIdentity(label: label)
        }
        guard installationID != localInstallation, machineID != localMachineID else { throw Refusal.ownData }
        digestParts.append("label:\(label)")
        digestParts.append("installation:\(installationID)")

        var facts: [UsageLedgerFact] = []
        func rekeyed(_ fact: UsageLedgerFact) -> UsageLedgerFact {
            rekey(fact, installationID: installationID)
        }

        // Sessions this Mac's own ledger already holds (per source): a fact of
        // one of them is this Mac's usage echoed back, never the other Mac's.
        let localSessions = try store.localChildSessions(measurementSources: sessionSources)
        let knownSnapshots = try store.pricingSnapshotIDs()

        // Week facts re-derived from the archives, per lane, in the source
        // ledger's own zone (#257) like the facts copied from that ledger.
        var archivedWeeks: Set<String> = []  // "<measurement source>|<week>"
        try AccountingCalendar.withRecordedZone(ledger?.accountingZone) {
            for lane in CLILedgerLane.allCases {
                let directoryName = lane == .claudeCode ? "weekly-reports" : "codex-weekly-reports"
                let directory = folder.appendingPathComponent(directoryName, isDirectory: true)
                let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
                    .filter { $0.hasSuffix(".json") && AccountingCalendar.isValidWeekKey(String($0.dropLast(5))) }
                    .sorted()
                for name in names {
                    let url = directory.appendingPathComponent(name)
                    guard let data = boundedRead(url, maximum: UsageLedgerLimits.maximumFixtureBytes) else {
                        summary.archiveFilesSkipped.append("\(directoryName)/\(name):unreadable")
                        continue
                    }
                    digestParts.append("\(directoryName)/\(name):\(dataDigest(data))")
                    if let localRoot = localArchiveRoot,
                       let own = boundedRead(localRoot.appendingPathComponent(directoryName).appendingPathComponent(name),
                                             maximum: UsageLedgerLimits.maximumFixtureBytes),
                       !archiveSessionIDs(data).isDisjoint(with: archiveSessionIDs(own)) {
                        // This Mac archived a session of that week too: the file
                        // is (partly) this Mac's own week and is not imported.
                        summary.archiveFilesSkipped.append("\(directoryName)/\(name):shares_sessions_with_this_mac")
                        continue
                    }
                    let identity = UsageLedgerLegacySourceIdentity(
                        shape: .weeklySnapshot, lane: lane.legacyLane, sourceName: name
                    )
                    let plan: UsageLedgerLegacyImportPlan
                    do {
                        plan = try UsageLedgerLegacyImport.plan(
                            data: data, identity: identity, installationID: installationID,
                            importedAtMs: nowMs, options: CLILedgerLegacyWeeks.options(for: lane, archive: data)
                        )
                    } catch {
                        summary.archiveFilesSkipped.append("\(directoryName)/\(name):rejected")
                        continue
                    }
                    summary.archiveFilesPlanned += 1
                    archivedWeeks.insert("\(identity.measurementSource)|\(plan.weekKey)")
                    for fact in plan.facts where fact.periodGrain == .week {
                        facts.append(rekeyed(fact))
                        summary.weekFacts[fact.measurementSource, default: 0] += 1
                    }
                }
            }
        }

        // Day facts (and archive-less legacy weeks) copied from the ledger.
        if let ledger {
            let localCalls = try localAntigravityEvents(store, incoming: ledger.facts, wire: false)
            let copied = copiedLedgerFacts(
                ledger.facts, installationID: installationID, archivedWeeks: archivedWeeks,
                localSessions: localSessions, localCalls: localCalls, knownSnapshots: knownSnapshots, summary: &summary
            )
            facts += copied
            // A previously imported call can now be present locally.
            // Include this selection in the folder receipt.
            if ledger.facts.contains(where: { $0.harness == .antigravity }) {
                digestParts += copied.filter { $0.harness == .antigravity }.map(\.sourceEventID).sorted()
            }
            summary.notes += ledger.notes
        }

        guard !facts.isEmpty else { throw Refusal.nothingToImport }
        // Deterministic order, so equal inputs plan equal fact lists.
        facts.sort { ($0.measurementSource, $0.sourceEventID) < ($1.measurementSource, $1.sourceEventID) }
        return Plan(
            installationID: installationID,
            machineID: machineID,
            label: label,
            contentDigest: CLILedgerText.sha256Hex(digestParts.joined(separator: "\n")),
            facts: facts,
            summary: summary,
            accountingZone: ledger?.accountingZone
        )
    }

    /// The identity of a dropped folder whose ledger names no pinned
    /// installation (or that has no ledger): a digest of its name.
    static func fallbackIdentity(label: String) -> (installationID: String, machineID: String) {
        let seed = CLILedgerText.sha256Hex("machine-import-v1|\(label)").prefix(32)
        return ("visualizer-import-\(seed)", "mac-import-\(seed)")
    }

    /// The imported identity of one fact: this machine's installation, an event
    /// id in the import namespace, revision 0.
    static func rekey(_ fact: UsageLedgerFact, installationID: String) -> UsageLedgerFact {
        let namespace = String(CLILedgerText.sha256Hex("installation:\(installationID)").prefix(32))
        var copy = fact
        copy.installationID = installationID
        copy.sourceEventID = eventIDPrefix + namespace + ":"
            + CLILedgerText.sha256Hex("\(fact.measurementSource)|\(fact.periodGrain.rawValue)|\(fact.sourceEventID)")
        copy.sourceRevision = 0
        return copy
    }

    /// Antigravity's event digest already binds conversation UUID and
    /// response key. A session match alone would drop different responses,
    /// and matching the origin would miss the same call in a second root.
    /// Compare only against our own events, in the sender's identity form.
    private static func localAntigravityEvents(_ store: UsageLedgerStore, incoming: [UsageLedgerFact],
                                               wire: Bool) throws -> Set<String> {
        guard incoming.contains(where: { $0.harness == .antigravity }),
              let local = try store.metadataValue(forKey: UsageLedgerStore.localInstallationKey) else { return [] }
        return try store.withStatement("""
            SELECT source_event_id FROM usage_fact WHERE installation_id=? AND harness='antigravity'
              AND measurement_source IN (?,?) AND period_grain='day' AND source_event_id GLOB 'agy-*'
            """) { statement in
            try store.bind(statement, 1, local)
            try store.bind(statement, 2, AntigravityRoots.t3MeasurementSource)
            try store.bind(statement, 3, AntigravityRoots.cliMeasurementSource)
            var ids = Set<String>()
            while try store.stepRow(statement) {
                if let id = store.columnText(statement, 0) {
                    ids.insert(wire ? PeerUsageExchange.pseudonym("event", id) : id)
                }
            }
            return ids
        }
    }

    /// The other ledger's facts this Mac takes, rekeyed — the rules shared by a
    /// dropped folder and the live link: never a fact that ledger imported
    /// itself, day facts only from the copied sources and never of a session
    /// this Mac already holds (relabelled `reconstructed` when exact), week
    /// facts only for the legacy lanes and only where no archive file was
    /// re-derived, and an unknown pricing snapshot dropped.
    static func copiedLedgerFacts(
        _ source: [UsageLedgerFact],
        installationID: String,
        archivedWeeks: Set<String>,
        localSessions: [String: Set<String>],
        localCalls: Set<String>,
        knownSnapshots: Set<String>,
        summary: inout Summary
    ) -> [UsageLedgerFact] {
        let legacySources = Set(CLILedgerLane.allCases.map { $0.legacyLane.measurementSource })
        var facts: [UsageLedgerFact] = []
        for fact in source {
            if isImportedEventID(fact.sourceEventID) {
                summary.skippedFacts["imported_by_that_mac", default: 0] += 1
                continue
            }
            var copy = fact
            switch fact.periodGrain {
            case .day:
                guard copiedDaySources.contains(fact.measurementSource) else {
                    summary.skippedFacts["source_not_imported", default: 0] += 1
                    continue
                }
                if fact.harness == .antigravity, localCalls.contains(fact.sourceEventID) {
                    summary.skippedFacts["call_known_to_this_mac", default: 0] += 1
                    continue
                }
                if let session = fact.childSessionID,
                   localSessions[fact.measurementSource]?.contains(session) == true {
                    summary.skippedFacts["session_known_to_this_mac", default: 0] += 1
                    continue
                }
                if copy.quality == .exactSourceRecorded { copy.quality = .reconstructed }
                summary.copiedDayFacts[fact.measurementSource, default: 0] += 1
            case .week:
                // The archive file, re-derived above, wins; a week whose
                // file is not in the folder keeps the ledger's own copy.
                guard legacySources.contains(fact.measurementSource), let week = fact.weekKey,
                      !archivedWeeks.contains("\(fact.measurementSource)|\(week)") else {
                    summary.skippedFacts["week_from_archive_file", default: 0] += 1
                    continue
                }
                summary.weekFacts[fact.measurementSource, default: 0] += 1
            }
            if let snapshot = copy.pricingSnapshotID, !knownSnapshots.contains(snapshot) {
                copy.pricingSnapshotID = nil
            }
            facts.append(rekey(copy, installationID: installationID))
        }
        return facts
    }

    /// Plans the import of the other Mac's usage as it arrived over the live
    /// link (s128, F-121). Same rules as a dropped folder's ledger; there are no
    /// archive files, because that Mac's own ledger already holds its archived
    /// weeks as week facts. Reads only.
    ///
    /// `machineLabel` (#94): the name this Mac gave that machine, used instead
    /// of the document's own name when set, so two read machines are told
    /// apart in reports. Nil keeps the document's name (the first machine).
    public static func plan(
        peerDocument document: PeerUsageExchange.Document,
        store: UsageLedgerStore,
        localMachineID: String,
        machineLabel: String? = nil
    ) throws -> Plan {
        guard document.ledgerSchema <= UsageLedgerStore.currentSchemaVersion else {
            throw Refusal.newerLedgerSchema(document.ledgerSchema)
        }
        let localInstallation = try store.metadataValue(forKey: UsageLedgerStore.localInstallationKey)
        guard document.installationID != localInstallation,
              document.installationID != localInstallation.map({ PeerUsageExchange.pseudonym("installation", $0) }),
              document.machineID != localMachineID,
              document.machineID != PeerUsageExchange.pseudonym("machine", localMachineID) else {
            throw Refusal.ownData
        }
        // Retain the local import identity on upgrade: replace the prior v1 or
        // dropped-folder import instead of counting the same Mac twice.
        let known = try store.metadataValues(withPrefix: labelMetadataPrefix)
        let installation = known.map { $0.0 }.first { PeerUsageExchange.pseudonym("installation", $0) == document.installationID } ?? document.installationID
        let machine = try store.installationMachineID(installation) ?? document.machineID
        var summary = Summary()
        let localSessions = try store.localChildSessions(measurementSources: sessionSources)
            .mapValues { Set($0.flatMap { [$0, PeerUsageExchange.pseudonym("session", $0)] }) }
        var facts = copiedLedgerFacts(
            document.facts.map { source in
                var fact = source
                // A private display fallback is NOT an identity: retaining the
                // pseudonym keeps separate remote profiles in separate buckets.
                fact.profileID = source.harness == .hermes
                    ? (PeerUsageExchange.safeName(source.profileName) ?? source.profileID) : nil
                fact.projectID = PeerUsageExchange.safeName(source.projectName)
                    ?? (source.projectID == nil ? nil : "Other Mac project")
                return fact
            }, installationID: installation, archivedWeeks: [],
            localSessions: localSessions, localCalls: try localAntigravityEvents(store, incoming: document.facts, wire: true),
            knownSnapshots: try store.pricingSnapshotIDs(), summary: &summary
        )
        if document.skippedFacts > 0 {
            summary.skippedFacts["unreadable_on_the_wire", default: 0] += document.skippedFacts
        }
        guard !facts.isEmpty else { throw Refusal.nothingToImport }
        facts.sort { ($0.measurementSource, $0.sourceEventID) < ($1.measurementSource, $1.sourceEventID) }
        let label = machineLabel.flatMap(cleanLabel) ?? document.machineName.flatMap(cleanLabel) ?? liveDefaultLabel
        let t3Sessions = document.t3Sessions.intersection(CLISessionLauncher.sessions(in: facts)).sorted()
        var rows: [String: PeerRow] = [:]
        var digestParts = [liveVersion, "label:\(label)", "installation:\(document.installationID)"]
        for fact in facts {
            let row = PeerRow(digest: fact.contentDigest, project: fact.projectID)
            rows[fact.sourceEventID] = row
            digestParts.append(row.digest + "|project:" + (row.project ?? "-"))
        }
        digestParts += t3Sessions.map { "t3:" + $0 }
        if document.verifiedProjectNames { digestParts.append("names:" + PeerUsageExchange.verifiedProjectNames) }
        let groups = try PeerHermesProjects.metadata(document.hermesProjects, installation: installation, facts: facts)
        digestParts += groups.values.sorted().map { "hermes:" + $0 }
        var plan = Plan(
            installationID: installation,
            machineID: machine,
            label: label,
            contentDigest: CLILedgerText.sha256Hex(digestParts.joined(separator: "\n")),
            facts: facts,
            summary: summary,
            accountingZone: document.accountingZone
        )
        // Ambiguous event IDs retain the original full replacement path.
        if rows.count == facts.count { plan.peerRows = rows }
        plan.t3Sessions = t3Sessions
        plan.hermesProjects = groups
        plan.verifiedProjectNames = document.verifiedProjectNames
        return plan
    }

    /// Whether `installationID`'s usage arrives over the live link.
    public static func isLiveMachine(installationID: String, store: UsageLedgerStore) throws -> Bool {
        try liveInstallationID(for: installationID, store: store) != nil
    }

    /// The installation the live link stores `installationID`'s usage under:
    /// the raw id when a dropped folder came first (the live import adopts its
    /// identity), the wire pseudonym when the live link came first. Nil when
    /// that Mac does not share live.
    static func liveInstallationID(for installationID: String, store: UsageLedgerStore) throws -> String? {
        if try store.metadataValue(forKey: liveMetadataPrefix + installationID) != nil { return installationID }
        let pseudonym = PeerUsageExchange.pseudonym("installation", installationID)
        return try store.metadataValue(forKey: liveMetadataPrefix + pseudonym) != nil ? pseudonym : nil
    }

    /// The machine name: the folder's `state.json` `machineName`, else the
    /// folder's own name (unless it is just the data folder's name), else
    /// "Laptop". Bounded, trimmed, no control characters.
    public static func label(folder: URL) -> String {
        if let data = boundedRead(folder.appendingPathComponent("state.json"), maximum: maximumStateBytes),
           let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let name = (object["machineName"] as? String).flatMap(cleanLabel) {
            return name
        }
        let folderName = folder.lastPathComponent
        if folderName.lowercased() != "visualizer", let name = cleanLabel(folderName) { return name }
        return defaultLabel
    }

    static func cleanLabel(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maximumLabelLength,
              trimmed.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              !trimmed.contains("/"), !trimmed.contains("\\") else { return nil }
        return trimmed
    }

    static func dataDigest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func boundedRead(_ url: URL, maximum: Int) -> Data? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attributes[.type] as? FileAttributeType) == .typeRegular,
              let size = attributes[.size] as? Int, size <= maximum else { return nil }
        return try? Data(contentsOf: url)
    }

    /// The session ids of one weekly archive (`sessionSummaries[].id`).
    static func archiveSessionIDs(_ data: Data) -> Set<String> {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let sessions = object["sessionSummaries"] as? [[String: Any]] else { return [] }
        return Set(sessions.compactMap { $0["id"] as? String })
    }

    // MARK: The other Mac's ledger

    struct DroppedLedger {
        var digest: String
        var localInstallationID: String?
        var machineID: String?
        /// The zone that ledger recorded (#257); its facts' keys are labels in it.
        var accountingZone: String?
        var facts: [UsageLedgerFact]
        var notes: [String]
    }

    /// Reads `usage-ledger.db` from a PRIVATE COPY (a read-only SQLite open of
    /// a WAL database may still touch its `-shm`, and the dropped folder is
    /// never modified). Only the pinned local installation's facts are read.
    static func readDroppedLedger(folder: URL, includeFacts: Bool = true) throws -> DroppedLedger? {
        let source = folder.appendingPathComponent("usage-ledger.db")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: source.path),
              (attributes[.type] as? FileAttributeType) == .typeRegular else { return nil }
        let size = (attributes[.size] as? Int64) ?? Int64((attributes[.size] as? Int) ?? 0)
        guard size > 0, size <= maximumLedgerBytes else { throw Refusal.unreadableLedger("ledger_size") }

        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("visualizer-machine-import-\(UUID().uuidString)")
        try SecureAtomicFileWriter.ensurePrivateDirectory(at: scratch)
        defer { try? fm.removeItem(at: scratch) }
        let copy = scratch.appendingPathComponent("ledger.db")
        var digestInput = Data()
        do {
            let bytes = try Data(contentsOf: source)
            digestInput.append(Data(dataDigest(bytes).utf8))
            try bytes.write(to: copy)
            let wal = folder.appendingPathComponent("usage-ledger.db-wal")
            if let walBytes = try? Data(contentsOf: wal), !walBytes.isEmpty {
                guard Int64(walBytes.count) <= maximumLedgerBytes else { throw Refusal.unreadableLedger("wal_size") }
                digestInput.append(Data(dataDigest(walBytes).utf8))
                try walBytes.write(to: URL(fileURLWithPath: copy.path + "-wal"))
                chmod(copy.path + "-wal", 0o600)
            }
            chmod(copy.path, 0o600)
        } catch let refusal as Refusal {
            throw refusal
        } catch {
            throw Refusal.unreadableLedger("copy_failed")
        }

        return try AccountingCalendar.$isolatedConfiguration.withValue(.init()) {
            try readDroppedLedgerCopy(path: copy.path, digestInput: digestInput, includeFacts: includeFacts)
        }
    }

    private static func readDroppedLedgerCopy(path: String, digestInput: Data, includeFacts: Bool) throws -> DroppedLedger {
        let store: UsageLedgerStore
        do {
            store = try UsageLedgerStore.openReadOnly(path: path)
        } catch UsageLedgerError.invalidArgument(AccountingCalendar.Configuration.missingOrInvalidZone) {
            // #257: no zone to read its period keys in (never guessed).
            NSLog("Usage import: refused a machine folder: its ledger names no time zone this Mac can use")
            throw Refusal.unreadableLedger("accounting_zone")
        } catch {
            throw Refusal.unreadableLedger("open_failed")
        }
        defer { store.close() }
        let schema = try store.schemaVersion()
        guard schema <= UsageLedgerStore.currentSchemaVersion else { throw Refusal.newerLedgerSchema(schema) }
        var result = DroppedLedger(
            digest: dataDigest(digestInput),
            localInstallationID: nil, machineID: nil,
            accountingZone: try store.metadataValue(forKey: UsageLedgerSchema.accountingZoneKey),
            facts: [], notes: []
        )
        guard let pinned = try store.metadataValue(forKey: UsageLedgerStore.localInstallationKey) else {
            // A ledger from before the pinned installation (s127) may hold the
            // same messages under several host-name installations: its facts
            // are not provably single-counted, so only the archives are used.
            result.notes.append("ledger_without_pinned_installation")
            return result
        }
        result.localInstallationID = pinned
        result.machineID = try store.installationMachineID(pinned)
        if includeFacts {
            result.facts = try store.allFacts(installationID: pinned, limit: maximumFacts)
        }
        return result
    }

    // MARK: Driving it

    public enum FolderResult: Equatable, Sendable {
        case imported(sequence: Int, factCount: Int)
        case unchanged
        case skipped(String)
    }

    public struct FolderOutcome: Equatable, Sendable {
        public let folderName: String
        public let label: String?
        public let installationID: String?
        public let result: FolderResult
        public let summary: Summary?
        /// The folder's `history/` supplement (s128), when it has one.
        public var history: UsageLedgerMachineHistory.Outcome?

        init(folderName: String, label: String?, installationID: String?, result: FolderResult, summary: Summary?,
             history: UsageLedgerMachineHistory.Outcome? = nil) {
            self.folderName = folderName
            self.label = label
            self.installationID = installationID
            self.result = result
            self.summary = summary
            self.history = history
        }
    }

    /// Imports every folder under `importRoot` (one level, hidden entries
    /// skipped). Two folders of the same machine: the first by name wins and
    /// the other is skipped, so launches never ping-pong between them.
    ///
    /// s128: after a folder's machine import, its `history/` subfolder (if
    /// any) is imported as that SAME machine's history
    /// (`UsageLedgerMachineHistory`) — also when the machine's usage arrives
    /// over the live link (`live_peer_sync`), because the history holds what
    /// that Mac's own ledger never had.
    public static func importDroppedFolders(
        importRoot: URL,
        store: UsageLedgerStore,
        localArchiveRoot: URL?,
        localMachineID: String,
        nowMs: Int64,
        isCancelled: () -> Bool = { false }
    ) -> [FolderOutcome] {
        var outcomes = importMachineFolders(
            importRoot: importRoot, store: store, localArchiveRoot: localArchiveRoot,
            localMachineID: localMachineID, nowMs: nowMs, isCancelled: isCancelled
        )
        for index in outcomes.indices {
            if isCancelled() { break }
            let folder = importRoot.appendingPathComponent(outcomes[index].folderName, isDirectory: true)
            let historyFolder = folder.appendingPathComponent(UsageLedgerMachineHistory.directoryName, isDirectory: true)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: historyFolder.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { continue }
            outcomes[index].history = autoreleasepool {
                importHistory(
                    folder: folder, historyFolder: historyFolder, outcome: outcomes[index],
                    store: store, localMachineID: localMachineID, nowMs: nowMs
                )
            }
        }
        return outcomes
    }

    /// The history of one dropped folder, under the identity its machine
    /// import resolved. A folder whose machine import was refused for safety
    /// (this Mac's own data, a duplicate or unreadable ledger) imports no
    /// history either.
    static func importHistory(
        folder: URL,
        historyFolder: URL,
        outcome: FolderOutcome,
        store: UsageLedgerStore,
        localMachineID: String,
        nowMs: Int64
    ) -> UsageLedgerMachineHistory.Outcome {
        let identity: (installationID: String, machineID: String, label: String)
        do {
            switch outcome.result {
            case .imported, .unchanged, .skipped("live_peer_sync"):
                // Issue #4: a Mac whose live link came BEFORE its folder holds
                // its live usage under the wire pseudonym. The history must
                // join that installation, or its dedup index (built per
                // installation) is empty and every session-day the live link
                // already counted is counted again.
                guard let outcomeInstallation = outcome.installationID else { return .skipped("no_identity") }
                let installationID = outcome.result == .skipped("live_peer_sync")
                    ? try liveInstallationID(for: outcomeInstallation, store: store) ?? outcomeInstallation
                    : outcomeInstallation
                guard let machineID = try store.installationMachineID(installationID) ?? droppedIdentity(folder: folder)?.1
                else { return .skipped("no_identity") }
                identity = (installationID, machineID, outcome.label ?? label(folder: folder))
            case .skipped("nothing_to_import"):
                // A folder holding only its history: the identity its ledger
                // pins, else the same name digest the machine import uses.
                let name = label(folder: folder)
                if let pinned = try droppedIdentity(folder: folder) {
                    identity = (pinned.0, pinned.1, name)
                } else {
                    let fallback = fallbackIdentity(label: name)
                    identity = (fallback.installationID, fallback.machineID, name)
                }
            default:
                return .skipped("machine_import_refused")
            }
            guard identity.machineID != localMachineID else { return .skipped("own_data") }
            return try UsageLedgerMachineHistory.importFolder(
                historyFolder, installationID: identity.installationID, machineID: identity.machineID,
                label: identity.label, store: store, nowMs: nowMs
            )
        } catch let refusal as Refusal {
            return .skipped(token(refusal))
        } catch {
            return .skipped("history_import_failed")
        }
    }

    /// The pinned (installation, machine) of a dropped folder's ledger, if any.
    static func droppedIdentity(folder: URL) throws -> (String, String)? {
        guard let ledger = try readDroppedLedger(folder: folder, includeFacts: false),
              let installationID = ledger.localInstallationID, let machineID = ledger.machineID else { return nil }
        return (installationID, machineID)
    }

    static func importMachineFolders(
        importRoot: URL,
        store: UsageLedgerStore,
        localArchiveRoot: URL?,
        localMachineID: String,
        nowMs: Int64,
        isCancelled: () -> Bool = { false }
    ) -> [FolderOutcome] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: importRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return [] }
        var outcomes: [FolderOutcome] = []
        var seenInstallations: Set<String> = []
        for folder in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            if isCancelled() { break }
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
            let name = folder.lastPathComponent
            let outcome: FolderOutcome = autoreleasepool {
                do {
                    let plan = try plan(
                        folder: folder, store: store, localArchiveRoot: localArchiveRoot,
                        localMachineID: localMachineID, nowMs: nowMs
                    )
                    guard seenInstallations.insert(plan.installationID).inserted else {
                        return FolderOutcome(folderName: name, label: plan.label, installationID: plan.installationID,
                                             result: .skipped("duplicate_machine"), summary: plan.summary)
                    }
                    if try isLiveMachine(installationID: plan.installationID, store: store) {
                        return FolderOutcome(folderName: name, label: plan.label, installationID: plan.installationID,
                                             result: .skipped("live_peer_sync"), summary: plan.summary)
                    }
                    // #257: a fact whose key contradicts its instant even in its
                    // own ledger's zone fails the whole folder, with that reason.
                    switch try store.importMachinePlan(plan, importedAtMs: nowMs) {
                    case .unchanged:
                        return FolderOutcome(folderName: name, label: plan.label, installationID: plan.installationID,
                                             result: .unchanged, summary: plan.summary)
                    case .imported(let sequence, _, let count):
                        return FolderOutcome(folderName: name, label: plan.label, installationID: plan.installationID,
                                             result: .imported(sequence: sequence, factCount: count), summary: plan.summary)
                    }
                } catch let refusal as Refusal {
                    return FolderOutcome(folderName: name, label: nil, installationID: nil,
                                         result: .skipped(Self.token(refusal)), summary: nil)
                } catch UsageLedgerError.periodKeyMismatch(let field) {
                    NSLog("Usage import: refused a machine folder: a %@ contradicts its instant in that ledger's time zone", field)
                    return FolderOutcome(folderName: name, label: nil, installationID: nil,
                                         result: .skipped("period_key_mismatch"), summary: nil)
                } catch {
                    return FolderOutcome(folderName: name, label: nil, installationID: nil,
                                         result: .skipped("import_failed"), summary: nil)
                }
            }
            outcomes.append(outcome)
        }
        return outcomes
    }

    static func token(_ refusal: Refusal) -> String {
        switch refusal {
        case .ownData: return "own_data"
        case .nothingToImport: return "nothing_to_import"
        case .newerLedgerSchema: return "newer_ledger_schema"
        case .unreadableLedger(let reason): return "unreadable_ledger_\(reason)"
        }
    }

    /// Names of the imported machines, keyed by ledger MACHINE id (the key the
    /// reports' and the history chart's machine breakdown group by).
    public static func importedMachineNames(store: UsageLedgerStore) throws -> [String: String] {
        var names: [String: String] = [:]
        for (installationID, label) in try store.metadataValues(withPrefix: labelMetadataPrefix) {
            guard let machine = try store.installationMachineID(installationID) else { continue }
            names[machine] = label
        }
        return names
    }

    /// The same, opening the ledger read-only (nil path or no ledger → empty).
    public static func importedMachineNames(ledgerPath: String) -> [String: String] {
        guard FileManager.default.fileExists(atPath: ledgerPath),
              let store = try? UsageLedgerStore.openReadOnly(path: ledgerPath) else { return [:] }
        defer { store.close() }
        return (try? importedMachineNames(store: store)) ?? [:]
    }

    // MARK: Which connection delivered a machine (#138, PR #219 round 2)

    /// The connection of THIS Mac that delivered an installation's live
    /// usage: the first machine (the app's one legacy peer connection) or an
    /// added machine (`PeerConnectionList` id). Only the import call knows
    /// it; the caller says which connection it is. Spelled by
    /// `PeerConnectionList.usageSource`: "first", "added:<id>".
    public struct Source: Hashable, Sendable {
        public let rawValue: String
        private init(checked rawValue: String) { self.rawValue = rawValue }

        /// The connection `connectionID` (`PeerConnectionList.primaryID` or
        /// an added machine's id); nil for an id the list would never use
        /// (nothing is then recorded).
        public init?(connectionID: String) {
            guard let raw = PeerConnectionList.usageSource(connectionID: connectionID) else { return nil }
            self.init(checked: raw)
        }
        public static let first = Source(connectionID: PeerConnectionList.primaryID)!
        /// An added machine's connection; nil for any other id.
        public static func added(_ connectionID: String) -> Source? {
            connectionID == PeerConnectionList.primaryID ? nil : Source(connectionID: connectionID)
        }
        public init?(rawValue: String) {
            if rawValue == Self.first.rawValue { self = .first; return }
            guard rawValue.hasPrefix("added:"), let added = Self.added(String(rawValue.dropFirst("added:".count))) else { return nil }
            self = added
        }
    }

    /// What `importedMachines` shows for a machine whose connection has
    /// delivered ANOTHER installation since (it was re-paired): it belongs
    /// to no connection now, so it is never named and never selected for one.
    public static let replacedSource = "replaced"

    /// The imported machines as stored, read in ONE snapshot of the ledger.
    public struct ImportedMachines: Equatable, Sendable {
        /// Stored import labels by ledger machine id (`importedMachineNames`).
        public var labels: [String: String]
        /// By ledger machine id: the connection that delivered it last
        /// (`Source.rawValue`), or `replacedSource`. Absent for a machine with
        /// no source marker: rows imported before this build, a dropped
        /// folder, the supplementary history. Those stay unnamed until the
        /// machine's next live import says whose they are (fail closed).
        public var sources: [String: String]

        public init(labels: [String: String] = [:], sources: [String: String] = [:]) {
            self.labels = labels
            self.sources = sources
        }

        /// The machine the first connection delivered last; nil when none
        /// carries the marker.
        public var firstMachine: String? {
            sources.first { $0.value == Source.first.rawValue }?.key
        }
    }

    /// Labels and source markers in one read transaction, so an import
    /// committing between the two reads can never pair one machine's label
    /// with another's source.
    public static func importedMachines(store: UsageLedgerStore) throws -> ImportedMachines {
        // A read snapshot, also on a read-only store (as `completedPeriodKey`).
        let ownsSnapshot = store.isAutocommitting
        if ownsSnapshot { try store.withStatement("BEGIN DEFERRED") { try store.stepToCompletion($0) } }
        defer { if ownsSnapshot { try? store.withStatement("ROLLBACK") { try store.stepToCompletion($0) } } }
        let labels = try importedMachineNames(store: store)
        var slots: [String: String] = [:]
        for (source, installation) in try store.metadataValues(withPrefix: slotMetadataPrefix) { slots[source] = installation }
        var sources: [String: String] = [:]
        var conflicting: Set<String> = []
        for (installation, raw) in try store.metadataValues(withPrefix: sourceMetadataPrefix) {
            guard let source = Source(rawValue: raw), let machine = try store.installationMachineID(installation) else { continue }
            let current = slots[source.rawValue] == installation ? source.rawValue : replacedSource
            if let earlier = sources[machine], earlier != current { conflicting.insert(machine) }
            sources[machine] = current
        }
        // Two installations of one machine that disagree: whose it is stays unknown.
        for machine in conflicting { sources[machine] = replacedSource }
        return ImportedMachines(labels: labels, sources: sources)
    }

    /// The same, opening the ledger read-only (no ledger, or unreadable → empty).
    public static func importedMachines(ledgerPath: String) -> ImportedMachines {
        guard FileManager.default.fileExists(atPath: ledgerPath),
              let store = try? UsageLedgerStore.openReadOnly(path: ledgerPath) else { return ImportedMachines() }
        defer { store.close() }
        return (try? importedMachines(store: store)) ?? ImportedMachines()
    }
}

// MARK: - Store seams

extension UsageLedgerStore {
    /// Commits one machine import (see `UsageLedgerMachineImport`). ONE
    /// transaction covers the installation, its complete replacement fact
    /// set, its name and the receipt. Live refreshes retain identical rows
    /// so only changes invalidate weekly totals and historical rollups.
    ///
    /// `live` (s128): the plan came over the Other Mac link. The installation
    /// is then marked live in the same transaction, and its dropped folder is
    /// skipped from then on.
    ///
    /// `source` (#138, PR #219 round 2): the connection of this Mac that
    /// delivered the plan, recorded in the same transaction as the name
    /// (`recordSource`). Nil records nothing.
    public func importMachinePlan(
        _ plan: UsageLedgerMachineImport.Plan,
        importedAtMs: Int64,
        live: Bool = false,
        source: UsageLedgerMachineImport.Source? = nil
    ) throws -> UsageLedgerImportOutcome {
        try commitImportedMachine(
            installationID: plan.installationID,
            machineID: plan.machineID,
            label: plan.label,
            contentDigest: plan.contentDigest,
            facts: plan.facts,
            accountingZone: plan.accountingZone,
            eventIDPrefix: UsageLedgerMachineImport.eventIDPrefix,
            receiptSourceKind: UsageLedgerMachineImport.receiptSourceKind,
            receiptIdentity: UsageLedgerMachineImport.receiptIdentity(installationID: plan.installationID),
            labelIsAuthoritative: true,
            peerRows: live ? plan.peerRows : nil,
            t3Sessions: plan.t3Sessions,
            hermesProjects: plan.hermesProjects,
            verifiedProjectNames: live ? plan.verifiedProjectNames : nil,
            live: live,
            source: source,
            importedAtMs: importedAtMs
        )
    }

    /// #138 (PR #219 round 2): records which connection delivered
    /// `installationID` (`machine_import.source.<installation>`) and that it
    /// is now that connection's latest installation
    /// (`machine_import.slot.<source>`). Call inside the import's
    /// transaction. Writes only what differs: an equal value is no change,
    /// so it never moves the ledger's content revision.
    func recordSource(_ source: UsageLedgerMachineImport.Source, installationID: String) throws {
        let sourceKey = UsageLedgerMachineImport.sourceMetadataPrefix + installationID
        if try metadataValue(forKey: sourceKey) != source.rawValue {
            try writeMetadata(key: sourceKey, value: source.rawValue)
        }
        let slotKey = UsageLedgerMachineImport.slotMetadataPrefix + source.rawValue
        if try metadataValue(forKey: slotKey) != installationID {
            try writeMetadata(key: slotKey, value: installationID)
        }
    }

    /// Whether `recordSource` would write anything.
    func sourceIsRecorded(_ source: UsageLedgerMachineImport.Source, installationID: String) throws -> Bool {
        try metadataValue(forKey: UsageLedgerMachineImport.sourceMetadataPrefix + installationID) == source.rawValue
            && metadataValue(forKey: UsageLedgerMachineImport.slotMetadataPrefix + source.rawValue) == installationID
    }

    /// The one commit path of an imported machine's facts, shared by the
    /// machine import (`peer-import-v1:`) and its supplementary history
    /// (`peer-history-v1:`, s128). Each namespace has its OWN receipt and
    /// replaces only its OWN facts, so a live-sync import never deletes the
    /// history and the history never deletes the live copy. ONE transaction.
    func commitImportedMachine(
        installationID: String,
        machineID: String,
        label: String,
        contentDigest: String,
        facts: [UsageLedgerFact],
        accountingZone: String? = nil,
        eventIDPrefix: String,
        receiptSourceKind kind: String,
        receiptIdentity identity: String,
        labelIsAuthoritative: Bool,
        peerRows: [String: UsageLedgerMachineImport.PeerRow]? = nil,
        t3Sessions: [String]? = nil,
        hermesProjects: [String: String]? = nil,
        verifiedProjectNames: Bool? = nil,
        live: Bool,
        source: UsageLedgerMachineImport.Source? = nil,
        importedAtMs: Int64
    ) throws -> UsageLedgerImportOutcome {
        _ = try requireOpen()
        guard importedAtMs >= 0 else { throw UsageLedgerError.negativeTimestamp(field: "imported_at_ms") }
        guard UsageLedgerMachineImport.importedEventIDPrefixes.contains(eventIDPrefix) else {
            throw UsageLedgerError.invalidArgument("not an imported-machine namespace")
        }
        try UsageLedgerFact.validateIdentifier(installationID, field: "installation_id", required: true)
        try UsageLedgerFact.validateIdentifier(machineID, field: "machine_id", required: true)
        guard UsageLedgerMachineImport.cleanLabel(label) == label else {
            throw UsageLedgerError.invalidArgument("imported machine name is not a bounded label")
        }
        // #257: an imported machine's facts keep its own period labels, so
        // each key is checked against its instant in THAT ledger's zone
        // (nil: the source did not say; this Mac's zone). Only this check is
        // scoped; the facts are stored as they came.
        try AccountingCalendar.withRecordedZone(accountingZone) {
            for fact in facts {
                guard fact.installationID == installationID, fact.sourceEventID.hasPrefix(eventIDPrefix) else {
                    throw UsageLedgerError.invalidArgument("machine import fact outside its installation namespace")
                }
                try fact.validate()
            }
        }
        // Never this Mac, never an installation a local lane writes to.
        if let local = try metadataValue(forKey: Self.localInstallationKey), local == installationID {
            throw UsageLedgerMachineImport.Refusal.ownData
        }
        if try hasFactsOutsideImportNamespace(installationID: installationID) {
            throw UsageLedgerMachineImport.Refusal.ownData
        }
        if let current = try currentImportReceipt(sourceKind: kind, sourceIdentity: identity),
           current.contentDigest == contentDigest {
            if live, try !UsageLedgerMachineImport.isLiveMachine(installationID: installationID, store: self) {
                try writeMetadata(key: UsageLedgerMachineImport.liveMetadataPrefix + installationID, value: "1")
            }
            // #138: an unchanged import is still a successful one from that
            // connection. Rows imported before the source marker existed get
            // it here, on their machine's next import, even when that
            // machine's usage has not changed since.
            if let source, try !sourceIsRecorded(source, installationID: installationID) {
                try inTransaction { try recordSource(source, installationID: installationID) }
            }
            return .unchanged(sequence: current.importSequence)
        }
        let upper = try Self.cursorIDPrefixUpperBound(eventIDPrefix)
        var outcome: UsageLedgerImportOutcome = .unchanged(sequence: 0)
        try inTransaction {
            try withStatement(
                "INSERT INTO installation (installation_id, machine_id, created_at_ms) VALUES (?, ?, ?) "
                    + "ON CONFLICT(installation_id) DO NOTHING;"
            ) { statement in
                try self.bind(statement, 1, installationID)
                try self.bind(statement, 2, machineID)
                try self.bindInt64(statement, 3, importedAtMs)
                try self.stepToCompletion(statement)
            }
            guard try installationMachineID(installationID) == machineID else {
                throw UsageLedgerError.revisionConflict(identity: installationID)
            }
            let current = try currentImportReceipt(sourceKind: kind, sourceIdentity: identity)
            let sequence = (current?.importSequence ?? 0) + 1
            if let current {
                try withStatement(
                    "UPDATE import_receipt SET result = 'superseded', superseded_at_ms = ? "
                        + "WHERE source_kind = ? AND source_identity = ? AND content_digest = ?;"
                ) { statement in
                    try self.bindInt64(statement, 1, importedAtMs)
                    try self.bind(statement, 2, kind)
                    try self.bind(statement, 3, identity)
                    try self.bind(statement, 4, current.contentDigest)
                    try self.stepToCompletion(statement)
                }
            }
            // A digest that comes BACK (A → B → A) already has a superseded
            // row under the receipt's primary key; the older copy of that
            // provenance row gives way to the new current one.
            try withStatement(
                "DELETE FROM import_receipt WHERE source_kind = ? AND source_identity = ? AND content_digest = ? "
                    + "AND superseded_at_ms IS NOT NULL;"
            ) { statement in
                try self.bind(statement, 1, kind)
                try self.bind(statement, 2, identity)
                try self.bind(statement, 3, contentDigest)
                try self.stepToCompletion(statement)
            }
            // The whole previous import of this namespace goes, at every grain
            // and in every source: one current fact set, never a union.
            let changed: [UsageLedgerFact]
            if let peerRows {
                let kept = try retainPeerRows(peerRows, installation: installationID, prefix: eventIDPrefix, upper: upper)
                changed = facts.filter { !kept.contains($0.sourceEventID) }
            } else {
                try withStatement(
                    "DELETE FROM usage_fact WHERE installation_id = ? AND source_event_id >= ? AND source_event_id < ?;"
                ) { statement in
                    try bind(statement, 1, installationID)
                    try bind(statement, 2, eventIDPrefix)
                    try bind(statement, 3, upper)
                    try stepToCompletion(statement)
                }
                changed = facts
            }
            if let hermesProjects { try replacePeerHermesProjects(installation: installationID, values: hermesProjects) }
            _ = try applyFactsInOpenTransaction(changed, newPeerRows: peerRows)
            if let t3Sessions {
                let key = CLISessionLauncher.peerPrefix + installationID
                let value = t3Sessions.joined(separator: "\n")
                if try metadataValue(forKey: key) ?? "" != value { try writeMetadata(key: key, value: value) }
            }
            if let verifiedProjectNames {
                let key = UsageLedgerMachineImport.namesMetadataPrefix + installationID
                let stored = try metadataValue(forKey: key)
                if verifiedProjectNames, stored != PeerUsageExchange.verifiedProjectNames {
                    try writeMetadata(key: key, value: PeerUsageExchange.verifiedProjectNames)
                } else if !verifiedProjectNames, stored != nil {
                    try withStatement("DELETE FROM ledger_metadata WHERE key = ?;") { statement in
                        try self.bind(statement, 1, key)
                        try self.stepToCompletion(statement)
                    }
                }
            }
            let labelKey = UsageLedgerMachineImport.labelMetadataPrefix + installationID
            let existingLabel = try metadataValue(forKey: labelKey)
            if labelIsAuthoritative || existingLabel == nil {
                try writeMetadata(key: labelKey, value: label)
            }
            if live {
                try writeMetadata(key: UsageLedgerMachineImport.liveMetadataPrefix + installationID, value: "1")
            }
            if let source { try recordSource(source, installationID: installationID) }
            try withStatement(
                "INSERT INTO import_receipt (source_kind, source_identity, content_digest, import_sequence, "
                    + "supersedes_digest, imported_at_ms, result, fact_count, source_week_id, week_key, "
                    + "superseded_at_ms) VALUES (?, ?, ?, ?, ?, ?, 'imported', ?, NULL, NULL, NULL);"
            ) { statement in
                try self.bind(statement, 1, kind)
                try self.bind(statement, 2, identity)
                try self.bind(statement, 3, contentDigest)
                try self.bindInt64(statement, 4, Int64(sequence))
                try self.bind(statement, 5, current?.contentDigest)
                try self.bindInt64(statement, 6, importedAtMs)
                try self.bindInt64(statement, 7, Int64(facts.count))
                try self.stepToCompletion(statement)
            }
            outcome = .imported(sequence: sequence, supersededDigest: current?.contentDigest, factCount: facts.count)
        }
        try ensurePrivateArtifacts()
        return outcome
    }

    /// #220. Under the receipt's write lock, remove obsolete events and the
    /// previous versions of changed events. Import revisions are always zero,
    /// so an ordinary upsert alone cannot replace a corrected event. Keep all
    /// names and totals in the same transaction, including a return to an
    /// earlier snapshot. Never delete while walking the source cursor.
    private func retainPeerRows(
        _ rows: [String: UsageLedgerMachineImport.PeerRow], installation: String, prefix: String, upper: String
    ) throws -> Set<String> {
        var kept = Set<String>()
        var remove: [Int64] = []
        try withStatement("""
            SELECT fact_id, source_event_id, content_digest, project_id FROM usage_fact
            WHERE installation_id = ? AND source_event_id >= ? AND source_event_id < ?
            """) { s in
            try bind(s, 1, installation)
            try bind(s, 2, prefix)
            try bind(s, 3, upper)
            while try stepRow(s) {
                if let event = columnText(s, 1), let incoming = rows[event],
                   incoming.digest == columnText(s, 2), incoming.matchesProject(columnText(s, 3)) {
                    kept.insert(event)
                } else if let id = columnInt64(s, 0) {
                    remove.append(id)
                }
            }
        }
        if !remove.isEmpty {
            try withStatement("DELETE FROM usage_fact WHERE fact_id = ?") { s in
                for id in remove {
                    try bindInt64(s, 1, id)
                    try stepToCompletion(s)
                    sqlite3_reset(s)
                }
            }
        }
        return kept
    }

    func installationMachineID(_ installationID: String) throws -> String? {
        try queryText("SELECT machine_id FROM installation WHERE installation_id = ?;") { statement in
            try self.bind(statement, 1, installationID)
        }
    }

    /// True when `installationID` holds a fact outside EVERY imported-machine
    /// namespace — i.e. a local lane writes to it.
    func hasFactsOutsideImportNamespace(installationID: String) throws -> Bool {
        let (clause, ranges) = try Self.outsideImportedNamespacesClause()
        return try queryText(
            "SELECT source_event_id FROM usage_fact WHERE installation_id = ? AND \(clause) LIMIT 1;"
        ) { statement in
            try self.bind(statement, 1, installationID)
            var index: Int32 = 2
            for value in ranges {
                try self.bind(statement, index, value)
                index += 1
            }
        } != nil
    }

    /// `(source_event_id < ? OR source_event_id >= ?) AND …` over every
    /// imported-machine namespace, with its bound range values in order.
    static func outsideImportedNamespacesClause() throws -> (String, [String]) {
        var clauses: [String] = []
        var values: [String] = []
        for prefix in UsageLedgerMachineImport.importedEventIDPrefixes {
            clauses.append("(source_event_id < ? OR source_event_id >= ?)")
            values.append(prefix)
            values.append(try cursorIDPrefixUpperBound(prefix))
        }
        return (clauses.joined(separator: " AND "), values)
    }

    /// `ledger_metadata` rows whose key starts with `prefix` (key tail → value),
    /// at most `limit` of them in key order.
    /// `limit: nil` reads every row under the prefix (SQLite `LIMIT -1`).
    func metadataValues(withPrefix prefix: String, limit: Int? = 1000) throws -> [(String, String)] {
        let upper = try Self.cursorIDPrefixUpperBound(prefix)
        return try withStatement(
            "SELECT key, value FROM ledger_metadata WHERE key >= ? AND key < ? ORDER BY key LIMIT ?;"
        ) { statement in
            try self.bind(statement, 1, prefix)
            try self.bind(statement, 2, upper)
            try self.bindInt64(statement, 3, limit.map(Int64.init) ?? -1)
            var rows: [(String, String)] = []
            while try self.stepRow(statement) {
                if let key = self.columnText(statement, 0), let value = self.columnText(statement, 1) {
                    rows.append((String(key.dropFirst(prefix.count)), value))
                }
            }
            return rows
        }
    }

    func pricingSnapshotIDs() throws -> Set<String> {
        try withStatement("SELECT snapshot_id FROM pricing_snapshot_header LIMIT 10000;") { statement in
            var ids: Set<String> = []
            while try self.stepRow(statement) {
                if let id = self.columnText(statement, 0) { ids.insert(id) }
            }
            return ids
        }
    }

    /// Distinct `child_session_id`s per source among this ledger's OWN facts
    /// (every fact outside the imported-machine namespaces — the machine
    /// import AND its history, s128: another Mac's history is never "this
    /// Mac's session").
    func localChildSessions(measurementSources: [String]) throws -> [String: Set<String>] {
        let (clause, ranges) = try Self.outsideImportedNamespacesClause()
        var result: [String: Set<String>] = [:]
        for source in measurementSources {
            try withStatement(
                "SELECT DISTINCT child_session_id FROM usage_fact WHERE measurement_source = ? "
                    + "AND child_session_id IS NOT NULL AND \(clause) LIMIT 1000000;"
            ) { statement in
                try self.bind(statement, 1, source)
                var index: Int32 = 2
                for value in ranges {
                    try self.bind(statement, index, value)
                    index += 1
                }
                var sessions: Set<String> = []
                while try self.stepRow(statement) {
                    if let id = self.columnText(statement, 0) { sessions.insert(id) }
                }
                result[source] = sessions
            }
        }
        return result
    }

    /// Every fact of one installation, both grains, money included. Bounded:
    /// more than `limit` is a typed error, never a truncated read.
    func allFacts(installationID: String, limit: Int) throws -> [UsageLedgerFact] {
        try facts(installationID: installationID, limit: limit, period: nil, forPeer: false)
    }

    /// Both publication paths exclude unverified working folders. The local
    /// importer keeps the originals so a later repair can recover a project.
    func peerUsageFacts(installationID: String, limit: Int,
                        period: (grain: UsageLedgerPeriodGrain, key: String)? = nil) throws -> [UsageLedgerFact] {
        try facts(installationID: installationID, limit: limit, period: period, forPeer: true)
    }

    private func facts(installationID: String, limit: Int,
                       period: (grain: UsageLedgerPeriodGrain, key: String)?, forPeer: Bool) throws -> [UsageLedgerFact] {
        _ = try requireOpen()
        var facts: [UsageLedgerFact] = []
        var factIDs: [Int64] = []
        let projectColumn: String
        if try queryText("SELECT name FROM pragma_table_info('usage_fact') WHERE name = 'project_id';") == nil {
            projectColumn = "NULL"
        } else if forPeer {
            // Keep the original spelling for the name gate, which must
            // approve both it and any alias before sending a name.
            projectColumn = "CASE WHEN \(UsageLedgerLift.projectHintOnlySQL) THEN NULL ELSE f.project_id END"
        } else {
            projectColumn = "f.project_id"
        }
        func periodSQL(_ table: String) -> String {
            guard let period else { return "" }
            return period.grain == .day ? " AND \(table)period_grain = 'day' AND \(table)day_key = ?"
                : " AND \(table)period_grain = 'week' AND \(table)week_key = ?"
        }
        try withStatement(
            "SELECT fact_id, measurement_source, source_event_id, source_revision, period_grain, day_key, week_key, "
                + "harness, profile_id, parent_session_id, child_session_id, provider, model, billing_class, quality, "
                + "total_tokens, input_tokens, cache_read_tokens, cache_write_tokens, output_tokens, reasoning_tokens, "
                + "api_call_count, tool_call_count, active_milliseconds, source_at_ms, observed_at_ms, "
                + "pricing_snapshot_id, \(projectColumn) FROM usage_fact f WHERE installation_id = ?\(periodSQL("")) ORDER BY fact_id LIMIT ?;"
        ) { statement in
            try self.bind(statement, 1, installationID)
            if let period { try self.bind(statement, 2, period.key) }
            try self.bindInt64(statement, period == nil ? 2 : 3, Int64(limit + 1))
            while try self.stepRow(statement) {
                guard let factID = self.columnInt64(statement, 0),
                      let source = self.columnText(statement, 1),
                      let eventID = self.columnText(statement, 2),
                      let revision = self.columnInt64(statement, 3),
                      let grain = self.columnText(statement, 4).flatMap(UsageLedgerPeriodGrain.init(rawValue:)),
                      let harness = self.columnText(statement, 7).flatMap(UsageHarness.init(rawValue:)),
                      let provider = self.columnText(statement, 11),
                      let model = self.columnText(statement, 12),
                      let billing = self.columnText(statement, 13).flatMap(BillingClass.init(rawValue:)),
                      let quality = self.columnText(statement, 14).flatMap(MeasurementQuality.init(rawValue:)),
                      let sourceAt = self.columnInt64(statement, 24),
                      let observedAt = self.columnInt64(statement, 25) else { continue }
                factIDs.append(factID)
                facts.append(UsageLedgerFact(
                    installationID: installationID,
                    measurementSource: source,
                    sourceEventID: eventID,
                    sourceRevision: revision,
                    harness: harness,
                    profileID: self.columnText(statement, 8),
                    projectID: self.columnText(statement, 27),
                    parentSessionID: self.columnText(statement, 9),
                    childSessionID: self.columnText(statement, 10),
                    provider: provider,
                    model: model,
                    billingClass: billing,
                    quality: quality,
                    periodGrain: grain,
                    dayKey: self.columnText(statement, 5),
                    weekKey: self.columnText(statement, 6),
                    counts: UsageLedgerCounts(
                        totalTokens: self.columnInt64(statement, 15),
                        inputTokens: self.columnInt64(statement, 16),
                        cacheReadTokens: self.columnInt64(statement, 17),
                        cacheWriteTokens: self.columnInt64(statement, 18),
                        outputTokens: self.columnInt64(statement, 19),
                        reasoningTokens: self.columnInt64(statement, 20),
                        apiCallCount: self.columnInt64(statement, 21),
                        toolCallCount: self.columnInt64(statement, 22),
                        activeMilliseconds: self.columnInt64(statement, 23)
                    ),
                    money: [],
                    pricingSnapshotID: self.columnText(statement, 26),
                    sourceAtMs: sourceAt,
                    observedAtMs: observedAt
                ))
            }
        }
        guard facts.count <= limit else { throw UsageLedgerError.limitTooLarge(facts.count) }
        var moneyByFact: [Int64: [UsageLedgerMoneyAmount]] = [:]
        let amount = forPeer ? UsagePricingResolution.peerMoneyAmountSQL : "m.amount_micro_usd"
        try withStatement(
            "SELECT m.fact_id, m.kind, \(amount) FROM usage_money AS m "
                + "JOIN usage_fact AS f ON f.fact_id = m.fact_id WHERE f.installation_id = ?\(periodSQL("f."));"
        ) { statement in
            try self.bind(statement, 1, installationID)
            if let period { try self.bind(statement, 2, period.key) }
            while try self.stepRow(statement) {
                guard let factID = self.columnInt64(statement, 0),
                      let kind = self.columnText(statement, 1).flatMap(MoneyKind.init(rawValue:)),
                      MoneyKind.factAttachableKinds.contains(kind),
                      let amount = self.columnInt64(statement, 2) else { continue }
                moneyByFact[factID, default: []].append(UsageLedgerMoneyAmount(kind: kind, amount: try MicroUSD(amount)))
            }
        }
        for index in facts.indices {
            facts[index].money = (moneyByFact[factIDs[index]] ?? []).sorted { $0.kind.rawValue < $1.kind.rawValue }
        }
        return facts
    }
}
