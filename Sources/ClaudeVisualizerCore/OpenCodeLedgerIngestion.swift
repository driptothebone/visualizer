#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// The OpenCode ledger lane's measurement source. One source: OpenCode's
/// message rows are timestamped and NON-cumulative, so a single deterministic
/// per-message source needs no reconciliation lane.
public enum OpenCodeLedgerMeasurementSource {
    /// One fact per assistant message: `opencode.message_usage.v1`.
    public static let messageUsage = "opencode.message_usage.v1"
    public static let all: [String] = [messageUsage]
}

/// The adapter id every event id, warning and fact of this lane is namespaced
/// under.
public enum OpenCodeLedgerAdapter {
    public static let id = "opencode-message"
}

/// The OpenCode provider routes the OWNER has confirmed are subscription
/// coding plans. These exact route ids — and ONLY these — classify a measured
/// row as `subscriptionIncluded`; every other route stays `.unknown` unless
/// separate evidence already proved metered API.
///
/// This is a routing-truth list, not an inference: no code path adds a route to
/// it, and a route name alone (without being on this list) still proves
/// nothing. The money kind is untouched by this classification — the `cost`
/// amount keeps its `sourceReportedUnknown` semantics everywhere.
public enum OpenCodeLedgerSubscriptionRoutes {
    public static let zaiCodingPlan = "zai-coding-plan"
    public static let kimiCodePlanGlobal = "kimi-code-plan-global"

    public static let all: Set<String> = [zaiCodingPlan, kimiCodePlanGlobal]

    /// Normalized form (trimmed, case-folded) — the same normalization the
    /// budget layer applies to provider routes, so a route spelled differently
    /// still matches exactly one truth.
    public static func isSubscriptionRoute(_ raw: String?) -> Bool {
        guard let raw else { return false }
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return all.contains(normalized)
    }
}

/// Money semantics for the OpenCode lane.
///
/// OpenCode's `cost` is the provider's own report. Nothing in `session` or
/// `message` proves an ACTUAL CHARGE, so every amount this lane writes is
/// `sourceReportedUnknown` and every surface that renders it must say
/// "reported". What the lane CAN establish (from the owner-confirmed route list
/// in `OpenCodeLedgerSubscriptionRoutes`) is which routes are subscription
/// covered: that is the billing class, never the money kind. A subscription
/// route's reported amount is still a source-reported unknown, and it is never
/// called a charge.
public enum OpenCodeLedgerMoney {
    public static let kind: MoneyKind = .sourceReportedUnknown
    public static let displayLabel = OpenCodeSessionRules.Money.displayLabel
    public static let sessionSuffix = OpenCodeSessionRules.Money.sessionSuffix
    /// The lane writes NO pricing snapshot: it never repricces a source-reported
    /// amount from the Visualizer registry, so a fact can never claim a rate it
    /// did not measure.
    public static let pricingSnapshotID: String? = nil
    /// Whether a reported amount is persisted as a money row. A reported ZERO is
    /// not a payment: persisting it would add an amount no aggregate could use
    /// and no reader could distinguish from "the source reported nothing".
    public static func shouldPersist(reportedMicroUSD: Int64?) -> Bool {
        guard let reportedMicroUSD else { return false }
        return reportedMicroUSD > 0
    }
}

/// Non-secret installation identity for the ledger.
///
/// The ledger's installation is the MACHINE, not the lane: this delegates to the
/// shared machine-derived identity so an OpenCode fact and a Hermes fact written
/// on the same Mac carry the same `installation_id` and can be grouped, while
/// `measurement_source` keeps the two lanes' rows separate. Derived through a
/// digest, so no user-visible machine label is stored.
public enum OpenCodeLedgerInstallationIdentity {
    public static func machineID(hostName: String) -> String {
        HermesLedgerInstallationIdentity.machineID(hostName: hostName)
    }

    public static func installationID(machineID: String) -> String {
        HermesLedgerInstallationIdentity.installationID(machineID: machineID)
    }
}

/// One `message` row, reduced to the ledger's allowed metadata: opaque ids, the
/// message's own timestamps, and the parse outcome. STRUCTURALLY PRIVATE — there
/// is no field for a prompt, a part, a summary, a path, a title, a project, an
/// agent, a mode or any raw payload.
public struct OpenCodeLedgerMessageObservation: Equatable, Sendable {
    public let sessionID: String
    public let messageID: String
    public let createdAtMs: Int64
    public let updatedAtMs: Int64?
    public let parse: OpenCodeMessageParse

    public init(
        sessionID: String,
        messageID: String,
        createdAtMs: Int64,
        updatedAtMs: Int64? = nil,
        parse: OpenCodeMessageParse
    ) {
        self.sessionID = sessionID
        self.messageID = messageID
        self.createdAtMs = createdAtMs
        self.updatedAtMs = updatedAtMs
        self.parse = parse
    }
}

/// One `session` row as the ledger lane sees it: the two relationship ids, the
/// raw stored model (for the reconstruction rule) and the archived stamp.
/// STRUCTURALLY PRIVATE — no title, raw directory or slug; only a project label.
public struct OpenCodeLedgerSessionObservation: Equatable, Sendable {
    public let projectID: String?
    public let sessionID: String
    public let parentSessionID: String?
    public let storedModel: String?
    public let archivedAtMs: Int64?

    public init(
        sessionID: String,
        parentSessionID: String? = nil,
        storedModel: String? = nil,
        archivedAtMs: Int64? = nil,
        projectID: String? = nil
    ) {
        self.sessionID = sessionID
        self.parentSessionID = parentSessionID
        self.storedModel = storedModel
        self.archivedAtMs = archivedAtMs
        self.projectID = projectID
    }

    /// Archiving is DISPLAY state: the lane still measures the history.
    public var isArchived: Bool { archivedAtMs != nil }
}

// MARK: - Diagnostics

/// Bounded diagnostic tokens.
///
/// A notice is a diagnostic surface of its own, so it must not become a second
/// retention path: an identifier that is too long to be a ledger identifier is
/// replaced by a digested placeholder rather than copied.
enum OpenCodeLedgerDiagnostics {
    static let maximumDiagnosticIdentifierLength = 64

    static func bounded(_ value: String) -> String {
        if value.count <= maximumDiagnosticIdentifierLength { return value }
        let digest = SHA256.hash(data: Data(value.utf8))
        return "id#" + digest.map { String(format: "%02x", $0) }.joined().prefix(16)
    }
}

/// Typed notices. Every case is a CODE plus bounded, non-payload detail: no
/// prompt, path, part, title or raw JSON can travel through a notice.
public enum OpenCodeLedgerWarning: Equatable, Sendable {
    /// The generation was refused before planning (cancelled, unavailable,
    /// schema drift or a retained copy).
    case notCommitEligible(origin: String)
    case unreadableSource
    case invalidDayWindow
    /// The read stopped before the table's end: at least this many sessions were
    /// never visited.
    case unvisitedSessions(remainingAtLeast: Int)
    /// A session's day window hit the message-row cap, so its window is
    /// provably incomplete.
    case messageRowCapExceeded(sessionID: String)
    /// Rows the reader could not trust (blank or unbounded ids, unreadable
    /// stamps). Counted, never silently blanked.
    case skippedMalformedRows(count: Int)
    case decodedByteCapExceeded
    case timedOut
    case cancelled
    /// The projection lost a column the schema no longer proves.
    case schemaDegraded(missing: [String])
    /// A usage row whose payload could not be attributed, with its typed reason.
    case rejectedRow(sessionID: String, messageID: String, reason: String)
    /// A row that parsed but could not become a fact (unusable stamp, unbounded
    /// identifier, no measurement evidence).
    case rejectedFact(sessionID: String, messageID: String, reason: String)
    /// The source-reported total explains neither documented relationship.
    case tokensTotalDisagrees(sessionID: String, messageID: String, reported: Int64, persisted: Int64)
    /// The message carried no identity and no honest reconstruction existed.
    case unknownModelIdentity(sessionID: String, messageID: String)
    /// The session's stored model reconstructed the identity.
    case sessionModelReconstruction(sessionID: String, messageID: String)
    /// A session had a stored model that could NOT honestly be applied.
    case sessionModelReconstructionRefused(sessionID: String)
    case archivedSessionIngested(sessionID: String)

    public var code: String {
        switch self {
        case .notCommitEligible: return "not_commit_eligible"
        case .unreadableSource: return "unreadable_source"
        case .invalidDayWindow: return "invalid_day_window"
        case .unvisitedSessions: return "unvisited_sessions"
        case .messageRowCapExceeded: return "message_row_cap_exceeded"
        case .skippedMalformedRows: return "skipped_malformed_rows"
        case .decodedByteCapExceeded: return "decoded_byte_cap_exceeded"
        case .timedOut: return "timed_out"
        case .cancelled: return "cancelled"
        case .schemaDegraded: return "schema_degraded"
        case .rejectedRow: return "rejected_row"
        case .rejectedFact: return "rejected_fact"
        case .tokensTotalDisagrees: return "tokens_total_disagrees"
        case .unknownModelIdentity: return "unknown_model_identity"
        case .sessionModelReconstruction: return "session_model_reconstruction"
        case .sessionModelReconstructionRefused: return "session_model_reconstruction_refused"
        case .archivedSessionIngested: return "archived_session_ingested"
        }
    }

    public var detail: String {
        switch self {
        case .notCommitEligible(let origin): return "origin=\(origin)"
        case .unreadableSource: return "the source could not be read or opened"
        case .invalidDayWindow: return "the requested day window is not a closed accounting range"
        case .unvisitedSessions(let remainingAtLeast): return "remaining_at_least=\(remainingAtLeast)"
        case .messageRowCapExceeded(let sessionID):
            return "session=\(OpenCodeLedgerDiagnostics.bounded(sessionID))"
        case .skippedMalformedRows(let count): return "count=\(count)"
        case .decodedByteCapExceeded: return "the decoded-byte cap stopped the read"
        case .timedOut: return "the wall-clock cap stopped the read"
        case .cancelled: return "the read was cancelled"
        case .schemaDegraded(let missing): return "missing=\(missing.joined(separator: ","))"
        case .rejectedRow(let sessionID, let messageID, let reason):
            return "session=\(OpenCodeLedgerDiagnostics.bounded(sessionID)) "
                + "message=\(OpenCodeLedgerDiagnostics.bounded(messageID)) reason=\(reason)"
        case .rejectedFact(let sessionID, let messageID, let reason):
            return "session=\(OpenCodeLedgerDiagnostics.bounded(sessionID)) "
                + "message=\(OpenCodeLedgerDiagnostics.bounded(messageID)) reason=\(reason)"
        case .tokensTotalDisagrees(let sessionID, let messageID, let reported, let persisted):
            return "session=\(OpenCodeLedgerDiagnostics.bounded(sessionID)) "
                + "message=\(OpenCodeLedgerDiagnostics.bounded(messageID)) "
                + "reported=\(reported) persisted=\(persisted)"
        case .unknownModelIdentity(let sessionID, let messageID):
            return "session=\(OpenCodeLedgerDiagnostics.bounded(sessionID)) "
                + "message=\(OpenCodeLedgerDiagnostics.bounded(messageID))"
        case .sessionModelReconstruction(let sessionID, let messageID):
            return "session=\(OpenCodeLedgerDiagnostics.bounded(sessionID)) "
                + "message=\(OpenCodeLedgerDiagnostics.bounded(messageID))"
        case .sessionModelReconstructionRefused(let sessionID):
            return "session=\(OpenCodeLedgerDiagnostics.bounded(sessionID))"
        case .archivedSessionIngested(let sessionID):
            return "session=\(OpenCodeLedgerDiagnostics.bounded(sessionID))"
        }
    }
}

/// Whole-generation read caps. The page caps are the reader's; these bound the
/// SWEEP, and every one of them is enforced by handing each page what is left
/// of the sweep's budget.
public struct OpenCodeLedgerSweepCaps: Equatable, Sendable {
    public let busyTimeoutMilliseconds: Int32
    public let maximumSessionsPerPage: Int
    public let maximumPages: Int
    public let maximumMessageRowsPerSession: Int
    public let maximumDecodedBytes: Int
    public let maximumDurationMilliseconds: Int

    public init(
        busyTimeoutMilliseconds: Int32 = DomainTiming.OpenCode.databaseBusyTimeoutMilliseconds,
        maximumSessionsPerPage: Int = DomainTiming.OpenCode.ledgerSessionPageLimit,
        maximumPages: Int = DomainTiming.OpenCode.ledgerMaximumPagesPerSweep,
        maximumMessageRowsPerSession: Int = DomainTiming.OpenCode.weeklyMessageRowLimit,
        maximumDecodedBytes: Int = DomainTiming.OpenCode.ledgerDecodedByteLimit,
        maximumDurationMilliseconds: Int = DomainTiming.OpenCode.ledgerSweepDurationMilliseconds
    ) {
        self.busyTimeoutMilliseconds = busyTimeoutMilliseconds
        self.maximumSessionsPerPage = maximumSessionsPerPage
        self.maximumPages = maximumPages
        self.maximumMessageRowsPerSession = maximumMessageRowsPerSession
        self.maximumDecodedBytes = maximumDecodedBytes
        self.maximumDurationMilliseconds = maximumDurationMilliseconds
    }

    public static let `default` = OpenCodeLedgerSweepCaps()
}

/// One bounded observation of the whole OpenCode message source for a closed
/// day window.
public struct OpenCodeLedgerSweep: Equatable, Sendable {
    /// Where this generation came from, which is also what makes it eligible.
    public enum Origin: String, Equatable, Sendable, CaseIterable {
        /// A complete read of this generation.
        case fresh
        /// A readable but PROVABLY INCOMPLETE generation: a cap was hit, rows
        /// were skipped, the projection degraded or sessions went unvisited.
        /// Its facts are lower bounds.
        case partial
        /// A copy of a generation the scan already read, relabelled so it can
        /// never be committed as fresh.
        case retainedLastGood
        /// The allowed projection could not be prepared.
        case schemaDrift
        /// The source could not be read at all.
        case unavailable
        case cancelled
    }

    public let origin: Origin
    public let observedAtMs: Int64
    /// An opaque token for the database generation this observation read, never
    /// a path and never the raw bytes.
    public let databaseFingerprint: String
    public let fromDayKey: String
    public let throughDayKey: String
    public let sessions: [OpenCodeLedgerSessionObservation]
    public let messages: [OpenCodeLedgerMessageObservation]
    /// A LOWER BOUND on sessions the read never visited.
    public let unvisitedSessionsAtLeast: Int
    public let cappedSessionIDs: [String]
    public let skippedMalformedRows: Int
    public let schemaDegraded: Bool
    public let byteCapExceeded: Bool
    public let timedOut: Bool
    public let pagesRead: Int
    public let elapsedMilliseconds: Int
    public let warnings: [OpenCodeLedgerWarning]

    public init(
        origin: Origin,
        observedAtMs: Int64,
        databaseFingerprint: String,
        fromDayKey: String,
        throughDayKey: String,
        sessions: [OpenCodeLedgerSessionObservation] = [],
        messages: [OpenCodeLedgerMessageObservation] = [],
        unvisitedSessionsAtLeast: Int = 0,
        cappedSessionIDs: [String] = [],
        skippedMalformedRows: Int = 0,
        schemaDegraded: Bool = false,
        byteCapExceeded: Bool = false,
        timedOut: Bool = false,
        pagesRead: Int = 0,
        elapsedMilliseconds: Int = 0,
        warnings: [OpenCodeLedgerWarning] = []
    ) {
        self.origin = origin
        self.observedAtMs = observedAtMs
        self.databaseFingerprint = databaseFingerprint
        self.fromDayKey = fromDayKey
        self.throughDayKey = throughDayKey
        self.sessions = sessions
        self.messages = messages
        self.unvisitedSessionsAtLeast = unvisitedSessionsAtLeast
        self.cappedSessionIDs = cappedSessionIDs
        self.skippedMalformedRows = skippedMalformedRows
        self.schemaDegraded = schemaDegraded
        self.byteCapExceeded = byteCapExceeded
        self.timedOut = timedOut
        self.pagesRead = pagesRead
        self.elapsedMilliseconds = elapsedMilliseconds
        self.warnings = warnings
    }

    /// Only a generation the lane can vouch for may commit. A partial generation
    /// IS eligible: its evidence is real, it is simply labelled as a lower
    /// bound. Everything else plans no fact at all.
    public var isCommitEligible: Bool {
        origin == .fresh || origin == .partial
    }

    /// A partial generation is degraded by construction, so any fact derived
    /// from one can never claim exactness.
    public var isDegraded: Bool { origin == .partial }

    public func withOrigin(_ origin: Origin) -> OpenCodeLedgerSweep {
        OpenCodeLedgerSweep(
            origin: origin,
            observedAtMs: observedAtMs,
            databaseFingerprint: databaseFingerprint,
            fromDayKey: fromDayKey,
            throughDayKey: throughDayKey,
            sessions: sessions,
            messages: messages,
            unvisitedSessionsAtLeast: unvisitedSessionsAtLeast,
            cappedSessionIDs: cappedSessionIDs,
            skippedMalformedRows: skippedMalformedRows,
            schemaDegraded: schemaDegraded,
            byteCapExceeded: byteCapExceeded,
            timedOut: timedOut,
            pagesRead: pagesRead,
            elapsedMilliseconds: elapsedMilliseconds,
            warnings: warnings
        )
    }
}

/// One planned event identity, for the no-op report.
public struct OpenCodeLedgerEvent: Equatable, Sendable {
    public let eventID: String
    public let dayKey: String
    public let sessionID: String
    public let messageID: String

    public init(eventID: String, dayKey: String, sessionID: String, messageID: String) {
        self.eventID = eventID
        self.dayKey = dayKey
        self.sessionID = sessionID
        self.messageID = messageID
    }
}

/// What one generation plans: the facts that CHANGED, the events that did not,
/// and every typed notice.
public struct OpenCodeLedgerPlan: Equatable, Sendable {
    public let facts: [UsageLedgerFact]
    public let warnings: [OpenCodeLedgerWarning]
    public let unchangedEvents: [OpenCodeLedgerEvent]

    public init(
        facts: [UsageLedgerFact],
        warnings: [OpenCodeLedgerWarning],
        unchangedEvents: [OpenCodeLedgerEvent]
    ) {
        self.facts = facts
        self.warnings = warnings
        self.unchangedEvents = unchangedEvents
    }

    public var measurementSources: [String] { OpenCodeLedgerMeasurementSource.all }

    /// Nothing to write: an idle or unchanged generation opens no transaction.
    public var isNoOp: Bool { facts.isEmpty }
}

/// What one generation committed.
public struct OpenCodeLedgerIngestionReceipt: Equatable, Sendable {
    public let origin: OpenCodeLedgerSweep.Origin
    public let plan: OpenCodeLedgerPlan
    public let outcomes: [UsageLedgerFactOutcome]

    public init(
        origin: OpenCodeLedgerSweep.Origin,
        plan: OpenCodeLedgerPlan,
        outcomes: [UsageLedgerFactOutcome]
    ) {
        self.origin = origin
        self.plan = plan
        self.outcomes = outcomes
    }

    public var committed: Int { outcomes.filter(\.persisted).count }
    public var isNoOp: Bool { plan.isNoOp }
}

/// What one round committed.
public struct OpenCodeLedgerRoundOutcome: Equatable, Sendable {
    public let receipts: [OpenCodeLedgerIngestionReceipt]
    /// Generations refused before planning, by origin.
    public let skippedOrigins: [OpenCodeLedgerSweep.Origin]
    /// Generations whose commit failed at the storage boundary.
    public let failedFingerprints: [String]
    public let cancelled: Bool

    public init(
        receipts: [OpenCodeLedgerIngestionReceipt],
        skippedOrigins: [OpenCodeLedgerSweep.Origin],
        failedFingerprints: [String],
        cancelled: Bool
    ) {
        self.receipts = receipts
        self.skippedOrigins = skippedOrigins
        self.failedFingerprints = failedFingerprints
        self.cancelled = cancelled
    }

    public var committed: Int { receipts.reduce(0) { $0 + $1.committed } }
}

/// The bounded read-only sweep and the fact planner for the OpenCode message
/// lane.
public enum OpenCodeLedgerIngestion {
    public static let adapterID = OpenCodeLedgerAdapter.id

    /// A length-prefixed digest token. Used for event identities and generation
    /// fingerprints, so neither a raw id nor a path is ever a key's only
    /// content.
    enum Digest {
        static func token(prefix: String, components: [String]) -> String {
            var material = ""
            for (index, component) in components.enumerated() {
                material += "\(index)=\(component.count):\(component)\n"
            }
            let digest = SHA256.hash(data: Data(material.utf8))
            return prefix + digest.map { String(format: "%02x", $0) }.joined()
        }
    }

    /// The event identity of one message.
    ///
    /// INSTALLATION + SESSION + MESSAGE. OpenCode's own `message.id` is the
    /// table's primary key, so it is unique per installation today; composing
    /// the session in as well costs nothing (both halves are already read) and
    /// makes a future storage shape that scoped ids per session degrade to MORE
    /// distinct events instead of to rejected facts.
    public static func eventID(installationID: String, sessionID: String, messageID: String) -> String {
        Digest.token(prefix: "ocmsg-", components: [installationID, sessionID, messageID])
    }

    /// A bounded, opaque token for a database generation.
    public static func fingerprintToken(_ fingerprint: OpenCodeSessionReader.DatabaseFingerprint) -> String {
        Digest.token(prefix: "fp-", components: [
            String(fingerprint.databaseBytes),
            String(fingerprint.databaseModifiedAt.timeIntervalSince1970),
            String(fingerprint.walBytes),
            String(fingerprint.walModifiedAt.timeIntervalSince1970),
        ])
    }

    /// Reads one bounded generation of the OpenCode message source.
    ///
    /// Pages the session keyset until the table ends or a cap stops it, applies
    /// the sweep's byte and wall-clock budget across the pages, and types every
    /// degradation. NEVER throws: an unreadable source is `.unavailable`.
    public static func sweep(
        databasePath: String,
        fromDayKey: String,
        throughDayKey: String,
        observedAtMs: Int64,
        caps: OpenCodeLedgerSweepCaps = .default,
        isCancelled: () -> Bool = { false }
    ) -> OpenCodeLedgerSweep {
        let fingerprint = OpenCodeSessionReader.databaseFingerprint(databasePath: databasePath)
            .map { fingerprintToken($0) } ?? "fp-absent"

        func terminal(_ origin: OpenCodeLedgerSweep.Origin, _ warnings: [OpenCodeLedgerWarning]) -> OpenCodeLedgerSweep {
            OpenCodeLedgerSweep(
                origin: origin,
                observedAtMs: observedAtMs,
                databaseFingerprint: fingerprint,
                fromDayKey: fromDayKey,
                throughDayKey: throughDayKey,
                pagesRead: 0,
                warnings: warnings
            )
        }

        guard OpenCodeSessionRules.ledgerWindowMilliseconds(
            fromDayKey: fromDayKey, throughDayKey: throughDayKey
        ) != nil else {
            return terminal(.unavailable, [.invalidDayWindow])
        }

        let started = Date()
        var sessions: [OpenCodeLedgerSessionObservation] = []
        var messages: [OpenCodeLedgerMessageObservation] = []
        var cappedSessionIDs: [String] = []
        var skippedMalformedRows = 0
        var schemaDegraded = false
        var byteCapExceeded = false
        var timedOut = false
        var remainingSessionsAtLeast = 0
        var nextSessionKey: String? = nil
        var pagesRead = 0
        var bytesSpent = 0
        var origin: OpenCodeLedgerSweep.Origin = .fresh

        while pagesRead < max(1, caps.maximumPages) {
            if isCancelled() {
                origin = .cancelled
                break
            }
            let remainingMs = caps.maximumDurationMilliseconds
                - Int((Date().timeIntervalSince(started) * 1000).rounded())
            if remainingMs <= 0 {
                timedOut = true
                break
            }
            let limits = OpenCodeSessionReader.LedgerPageLimits(
                busyTimeoutMilliseconds: caps.busyTimeoutMilliseconds,
                maximumSessions: caps.maximumSessionsPerPage,
                maximumMessageRowsPerSession: caps.maximumMessageRowsPerSession,
                maximumDecodedBytes: max(0, caps.maximumDecodedBytes - bytesSpent),
                maximumDurationMilliseconds: remainingMs
            )
            let outcome = OpenCodeSessionReader.readLedgerPage(
                databasePath: databasePath,
                afterSessionKey: nextSessionKey,
                fromDayKey: fromDayKey,
                throughDayKey: throughDayKey,
                limits: limits,
                isCancelled: isCancelled
            )
            pagesRead += 1
            switch outcome {
            case .missingDatabase, .unavailable:
                return terminal(.unavailable, [.unreadableSource])
            case .invalidWindow:
                return terminal(.unavailable, [.invalidDayWindow])
            case .cancelled:
                origin = .cancelled
                nextSessionKey = nil
                break
            case .schemaDrift(let missing):
                return terminal(.schemaDrift, [.schemaDegraded(missing: missing)])
            case .page(let page):
                sessions.append(contentsOf: page.sessions.map {
                    OpenCodeLedgerSessionObservation(
                        sessionID: $0.id,
                        parentSessionID: $0.parentSessionID,
                        storedModel: $0.storedModel,
                        archivedAtMs: $0.archivedAtMs,
                        projectID: $0.projectID
                    )
                })
                for session in page.sessions {
                    messages.append(contentsOf: page.messagesBySession[session.id] ?? [])
                }
                cappedSessionIDs.append(contentsOf: page.cappedSessionIDs)
                skippedMalformedRows += page.skippedMalformedRows
                schemaDegraded = schemaDegraded || page.schemaDegraded
                byteCapExceeded = byteCapExceeded || page.byteCapExceeded
                timedOut = timedOut || page.timedOut
                bytesSpent += page.decodedBytes
                remainingSessionsAtLeast = page.remainingSessionsAtLeast
                nextSessionKey = page.nextSessionKey
            }
            if origin == .cancelled { break }
            if nextSessionKey == nil { break }
        }

        let pausedMidTable = origin != .cancelled && nextSessionKey != nil
        if pausedMidTable {
            // The page cap stopped us with the table unfinished: at least one
            // more session exists.
            remainingSessionsAtLeast = max(remainingSessionsAtLeast, 1)
        }
        let degraded = byteCapExceeded || timedOut || schemaDegraded || skippedMalformedRows > 0
            || !cappedSessionIDs.isEmpty || remainingSessionsAtLeast > 0
        if origin == .fresh && degraded {
            origin = .partial
        }

        var warnings: [OpenCodeLedgerWarning] = []
        if schemaDegraded {
            warnings.append(.schemaDegraded(missing: ["message.time_updated"]))
        }
        if byteCapExceeded { warnings.append(.decodedByteCapExceeded) }
        if timedOut { warnings.append(.timedOut) }
        if origin == .cancelled { warnings.append(.cancelled) }
        if remainingSessionsAtLeast > 0 {
            warnings.append(.unvisitedSessions(remainingAtLeast: remainingSessionsAtLeast))
        }
        for sessionID in cappedSessionIDs.sorted() {
            warnings.append(.messageRowCapExceeded(sessionID: sessionID))
        }
        if skippedMalformedRows > 0 {
            warnings.append(.skippedMalformedRows(count: skippedMalformedRows))
        }

        return OpenCodeLedgerSweep(
            origin: origin,
            observedAtMs: observedAtMs,
            databaseFingerprint: fingerprint,
            fromDayKey: fromDayKey,
            throughDayKey: throughDayKey,
            sessions: sessions,
            messages: messages,
            unvisitedSessionsAtLeast: remainingSessionsAtLeast,
            cappedSessionIDs: cappedSessionIDs.sorted(),
            skippedMalformedRows: skippedMalformedRows,
            schemaDegraded: schemaDegraded,
            byteCapExceeded: byteCapExceeded,
            timedOut: timedOut,
            pagesRead: pagesRead,
            elapsedMilliseconds: Int((Date().timeIntervalSince(started) * 1000).rounded()),
            warnings: warnings
        )
    }

    /// Plans one generation against what the ledger already holds.
    public static func plan(
        sweep: OpenCodeLedgerSweep,
        installationID: String,
        factLookup: (_ measurementSource: String, _ sourceEventID: String) -> UsageLedgerStoredFactState?
    ) throws -> OpenCodeLedgerPlan {
        guard sweep.isCommitEligible else {
            return OpenCodeLedgerPlan(
                facts: [],
                warnings: sweep.warnings + [.notCommitEligible(origin: sweep.origin.rawValue)],
                unchangedEvents: []
            )
        }

        var warnings = sweep.warnings
        let baseQuality: MeasurementQuality = sweep.origin == .partial ? .lowerBound : .exactSourceRecorded

        var sessionIndex: [String: OpenCodeLedgerSessionObservation] = [:]
        for session in sweep.sessions {
            sessionIndex[session.sessionID] = session
            if session.isArchived {
                warnings.append(.archivedSessionIngested(sessionID: session.sessionID))
            }
        }

        // The identities this session's own messages established. Needed BEFORE
        // any row is planned: the reconstruction rule is a statement about the
        // session's whole observed population, not about one row.
        var observedIdentities: [String: [String]] = [:]
        for message in sweep.messages {
            guard let metadata = message.parse.metadata,
                  let identity = OpenCodeSessionRules.ledgerMessageIdentity(metadata: metadata) else { continue }
            observedIdentities[message.sessionID, default: []].append(identity)
        }

        for session in sweep.sessions {
            guard let storedModel = session.storedModel else { continue }
            guard OpenCodeSessionRules.modelIdentity(fromStoredValue: storedModel) != nil else { continue }
            let reconstructed = OpenCodeSessionRules.ledgerSessionFallbackIdentity(
                storedSessionModel: storedModel,
                observedMessageIdentities: observedIdentities[session.sessionID] ?? []
            )
            if reconstructed == nil {
                warnings.append(.sessionModelReconstructionRefused(sessionID: session.sessionID))
            }
        }

        let ordered = sweep.messages.sorted { lhs, rhs in
            if lhs.sessionID != rhs.sessionID { return lhs.sessionID < rhs.sessionID }
            if lhs.createdAtMs != rhs.createdAtMs { return lhs.createdAtMs < rhs.createdAtMs }
            return lhs.messageID < rhs.messageID
        }

        var facts: [UsageLedgerFact] = []
        var unchanged: [OpenCodeLedgerEvent] = []

        for message in ordered {
            let metadata: OpenCodeMessageMetadata
            switch message.parse {
            case .notUsage:
                continue
            case .rejected(let rejection):
                warnings.append(.rejectedRow(
                    sessionID: message.sessionID,
                    messageID: message.messageID,
                    reason: rejection.rawValue
                ))
                continue
            case .usage(let value):
                metadata = value
            }

            guard let childSessionID = OpenCodeSessionRules.ledgerIdentityComponent(message.sessionID),
                  OpenCodeSessionRules.ledgerIdentityComponent(message.messageID) != nil else {
                warnings.append(.rejectedFact(
                    sessionID: message.sessionID, messageID: message.messageID, reason: "unbounded_identifier"
                ))
                continue
            }
            guard OpenCodeSessionRules.ledgerTimestampIsUsable(
                message.createdAtMs, observedAtMs: sweep.observedAtMs
            ) else {
                warnings.append(.rejectedFact(
                    sessionID: message.sessionID, messageID: message.messageID, reason: "unusable_timestamp"
                ))
                continue
            }
            let dayKey = AccountingCalendar.dayKey(forMs: message.createdAtMs)

            var provider = OpenCodeSessionRules.unknownProvider
            var model = OpenCodeSessionRules.unspecifiedModel
            var quality = baseQuality
            if let identity = OpenCodeSessionRules.ledgerMessageIdentity(metadata: metadata) {
                let parts = identity.split(separator: "/", maxSplits: 1).map(String.init)
                provider = parts.first ?? OpenCodeSessionRules.unknownProvider
                model = parts.count > 1 ? parts[1] : OpenCodeSessionRules.unspecifiedModel
            } else if let storedModel = sessionIndex[message.sessionID]?.storedModel,
                      let reconstructed = OpenCodeSessionRules.ledgerSessionFallbackIdentity(
                          storedSessionModel: storedModel,
                          observedMessageIdentities: observedIdentities[message.sessionID] ?? []
                      ) {
                let parts = reconstructed.split(separator: "/", maxSplits: 1).map(String.init)
                provider = parts.first ?? OpenCodeSessionRules.unknownProvider
                model = parts.count > 1 ? parts[1] : OpenCodeSessionRules.unspecifiedModel
                if quality == .exactSourceRecorded { quality = .reconstructed }
                warnings.append(.sessionModelReconstruction(
                    sessionID: message.sessionID, messageID: message.messageID
                ))
            } else {
                warnings.append(.unknownModelIdentity(
                    sessionID: message.sessionID, messageID: message.messageID
                ))
            }

            var counts = UsageLedgerCounts()
            if metadata.hasTokens {
                let total = OpenCodeSessionRules.ledgerCanonicalTokenTotal(metadata: metadata)
                counts = UsageLedgerCounts(
                    totalTokens: total,
                    inputTokens: metadata.input,
                    cacheReadTokens: metadata.cacheRead,
                    cacheWriteTokens: metadata.cacheWrite,
                    outputTokens: metadata.output,
                    reasoningTokens: metadata.reasoning
                )
                if let reported = metadata.reportedTotal, let canonical = total {
                    let relationship = OpenCodeSessionRules.ledgerTotalRelationship(
                        reportedTotal: reported,
                        canonicalTotal: canonical,
                        reasoning: metadata.reasoning ?? 0
                    )
                    if relationship == .disagrees {
                        warnings.append(.tokensTotalDisagrees(
                            sessionID: message.sessionID, messageID: message.messageID,
                            reported: reported, persisted: canonical
                        ))
                    }
                }
            } else {
                // An assistant row that has not published its counters yet is a
                // REVISABLE partial measurement, never an exact zero — and never
                // a reconstructed one either: a missing counter set is a weaker
                // claim than an inferred model name, so `lowerBound` wins.
                quality = .lowerBound
            }

            // s127: the route decides the class; a metered route's reported
            // cost is an API-spend estimate, a subscription route's is an
            // API-price equivalent, and a subscription/local route with no
            // reported cost gets the published list-price equivalent.
            let route = UsageBillingRouteRules.route(provider: provider, baseURL: nil)
            var reported: [UsageLedgerMoneyAmount] = []
            if OpenCodeLedgerMoney.shouldPersist(reportedMicroUSD: metadata.costMicroUSD) {
                reported = [UsageLedgerMoneyAmount(
                    kind: UsageRouteMoney.reportedKind(
                        billingClass: route.billingClass,
                        sourceKind: OpenCodeLedgerMoney.kind
                    ),
                    amount: try MicroUSD(metadata.costMicroUSD ?? 0)
                )]
            }
            let estimate = UsageRouteMoney.estimate(route: route, model: model, counts: counts, on: .day(dayKey))
            let (money, estimateApplied) = UsageRouteMoney.combine(source: reported, estimate: estimate)
            let pricingSnapshotID = estimateApplied ? PricingProvenance.current.snapshotID : nil
            guard counts.hasAnyValue || !money.isEmpty else {
                warnings.append(.rejectedFact(
                    sessionID: message.sessionID, messageID: message.messageID, reason: "no_measurement_evidence"
                ))
                continue
            }

            let eventID = eventID(
                installationID: installationID, sessionID: message.sessionID, messageID: message.messageID
            )
            let source = OpenCodeLedgerMeasurementSource.messageUsage
            let stored = factLookup(source, eventID)
            // The digest covers the revision, so the ONLY comparison that means
            // "nothing changed" is a comparison at the STORED revision.
            let revision = stored?.revision ?? 0
            let parentSessionID = sessionIndex[message.sessionID]?.parentSessionID
                .flatMap { OpenCodeSessionRules.ledgerIdentityComponent($0) }
            // `observed_at_ms` is stamped with the SOURCE instant, deliberately.
            // An OpenCode message row is immutable and non-cumulative, so the
            // scan instant adds no evidence the source stamp does not already
            // carry — and stamping it would change the content digest on every
            // three-second tick, turning each scan into a revision bump and an
            // idle ledger into a disk-write engine. The source instant is the
            // only deterministic choice, and it is what makes "an unchanged
            // generation is a provable no-op" true.
            let candidate = try makeFact(
                installationID: installationID,
                source: source,
                eventID: eventID,
                revision: revision,
                parentSessionID: parentSessionID,
                childSessionID: childSessionID,
                provider: provider,
                model: model,
                quality: quality,
                dayKey: dayKey,
                counts: counts,
                money: money,
                pricingSnapshotID: pricingSnapshotID,
                sourceAtMs: message.createdAtMs,
                observedAtMs: message.createdAtMs
            )
            if let stored, stored.contentDigest == candidate.contentDigest {
                unchanged.append(OpenCodeLedgerEvent(
                    eventID: eventID, dayKey: dayKey,
                    sessionID: childSessionID, messageID: message.messageID
                ))
                continue
            }
            guard stored != nil else {
                facts.append(candidate)
                continue
            }
            facts.append(try makeFact(
                installationID: installationID,
                source: source,
                eventID: eventID,
                revision: revision + 1,
                parentSessionID: parentSessionID,
                childSessionID: childSessionID,
                provider: provider,
                model: model,
                quality: quality,
                dayKey: dayKey,
                counts: counts,
                money: money,
                pricingSnapshotID: pricingSnapshotID,
                sourceAtMs: message.createdAtMs,
                observedAtMs: message.createdAtMs
            ))
        }

        for index in facts.indices {
            if let id = facts[index].childSessionID { facts[index].projectID = sessionIndex[id]?.projectID }
        }
        facts.sort { lhs, rhs in
            if lhs.periodKey != rhs.periodKey { return lhs.periodKey < rhs.periodKey }
            return lhs.sourceEventID < rhs.sourceEventID
        }
        return OpenCodeLedgerPlan(facts: facts, warnings: warnings, unchangedEvents: unchanged)
    }

    /// Plans one generation against a ledger.
    public static func plan(
        sweep: OpenCodeLedgerSweep,
        installationID: String,
        store: UsageLedgerStore
    ) throws -> OpenCodeLedgerPlan {
        try plan(sweep: sweep, installationID: installationID) { source, eventID in
            try? store.factState(
                installationID: installationID,
                measurementSource: source,
                sourceEventID: eventID,
                grain: .day
            )
        }
    }

    /// Plans AND commits one generation. A no-op plan touches no SQLite.
    public static func ingest(
        sweep: OpenCodeLedgerSweep,
        installationID: String,
        store: UsageLedgerStore
    ) throws -> OpenCodeLedgerIngestionReceipt {
        let plan = try plan(sweep: sweep, installationID: installationID, store: store)
        if sweep.isCommitEligible {
            for message in sweep.messages {
                guard case .usage(let metadata) = message.parse,
                      let identity = OpenCodeSessionRules.ledgerMessageIdentity(metadata: metadata) else { continue }
                let parts = identity.split(separator: "/", maxSplits: 1).map(String.init)
                guard parts.count == 2,
                      UsageBillingRouteRules.route(provider: parts[0], baseURL: nil).billingClass == .localSelfHosted,
                      parts[0].contains(".") else { continue }
                try store.recordSelfHostedRoute(installation: installationID, profile: "", session: message.sessionID,
                    model: parts[1], endpoint: parts[0])
                SelfHostedModels.observe(endpoint: parts[0], model: parts[1], tokens: OpenCodeSessionRules.ledgerCanonicalTokenTotal(metadata: metadata) ?? 0, identity: message.messageID)
            }
        }
        guard !plan.isNoOp else {
            return OpenCodeLedgerIngestionReceipt(origin: sweep.origin, plan: plan, outcomes: [])
        }
        let result = try store.apply(facts: plan.facts, cursors: [], coverageEvents: [])
        return OpenCodeLedgerIngestionReceipt(
            origin: sweep.origin, plan: plan, outcomes: result.outcomes
        )
    }

    private static func makeFact(
        installationID: String,
        source: String,
        eventID: String,
        revision: Int64,
        parentSessionID: String?,
        childSessionID: String,
        provider: String,
        model: String,
        quality: MeasurementQuality,
        dayKey: String,
        counts: UsageLedgerCounts,
        money: [UsageLedgerMoneyAmount],
        pricingSnapshotID: String?,
        sourceAtMs: Int64,
        observedAtMs: Int64
    ) throws -> UsageLedgerFact {
        let fact = UsageLedgerFact(
            installationID: installationID,
            measurementSource: source,
            sourceEventID: eventID,
            sourceRevision: revision,
            harness: .opencode,
            profileID: nil,
            parentSessionID: parentSessionID,
            childSessionID: childSessionID,
            provider: UsageBillingRouteRules.route(provider: provider, baseURL: nil).providerID,
            model: model,
            billingClass: OpenCodeSessionRules.ledgerBillingClass(provider: provider),
            quality: quality,
            periodGrain: .day,
            dayKey: dayKey,
            weekKey: nil,
            counts: counts,
            money: money,
            pricingSnapshotID: pricingSnapshotID,
            sourceAtMs: sourceAtMs,
            observedAtMs: observedAtMs
        )
        try fact.validate()
        return fact
    }
}

/// Collapses a fanned-out generation into ONE most-authoritative copy per
/// database fingerprint, so a round can never commit (or re-derive) the same
/// generation twice.
public enum OpenCodeLedgerSweepSelection {
    /// Lower is more authoritative. A retained copy is the least authoritative
    /// of all: it is evidence about a generation someone else already read.
    static func authorityRank(_ origin: OpenCodeLedgerSweep.Origin) -> Int {
        switch origin {
        case .fresh: return 0
        case .partial: return 1
        case .schemaDrift: return 2
        case .unavailable: return 3
        case .cancelled: return 4
        case .retainedLastGood: return 5
        }
    }

    public static func perFingerprint(_ sweeps: [OpenCodeLedgerSweep]) -> [OpenCodeLedgerSweep] {
        var order: [String] = []
        var best: [String: OpenCodeLedgerSweep] = [:]
        for sweep in sweeps {
            let key = sweep.databaseFingerprint
            if let existing = best[key] {
                if authorityRank(sweep.origin) < authorityRank(existing.origin) {
                    best[key] = sweep
                }
                continue
            }
            order.append(key)
            best[key] = sweep
        }
        return order.compactMap { best[$0] }
    }
}

/// One round of the OpenCode lane: the app's only commit entry point.
public enum OpenCodeLedgerIngestionRound {
    public static func commit(
        sweeps: [OpenCodeLedgerSweep],
        installationID: String,
        store: UsageLedgerStore,
        isCancelled: () -> Bool
    ) -> OpenCodeLedgerRoundOutcome {
        var receipts: [OpenCodeLedgerIngestionReceipt] = []
        var skippedOrigins: [OpenCodeLedgerSweep.Origin] = []
        var failedFingerprints: [String] = []
        var cancelled = false

        for sweep in OpenCodeLedgerSweepSelection.perFingerprint(sweeps) {
            // Cancellation is checked BEFORE anything is planned or written, and
            // again at the storage boundary: a cancelled round leaves no fact
            // behind, while an already-committed generation keeps its atomic
            // commit.
            if isCancelled() {
                cancelled = true
                break
            }
            guard sweep.isCommitEligible else {
                skippedOrigins.append(sweep.origin)
                continue
            }
            if isCancelled() {
                cancelled = true
                break
            }
            do {
                receipts.append(try OpenCodeLedgerIngestion.ingest(
                    sweep: sweep,
                    installationID: installationID,
                    store: store
                ))
            } catch {
                // A ledger that cannot be written publishes nothing: the lane
                // degrades to no rows rather than to invented ones.
                failedFingerprints.append(sweep.databaseFingerprint)
            }
        }

        return OpenCodeLedgerRoundOutcome(
            receipts: receipts,
            skippedOrigins: skippedOrigins,
            failedFingerprints: failedFingerprints,
            cancelled: cancelled
        )
    }
}

/// One planned measurement, for a one-machine reconciliation report.
public struct OpenCodeLedgerMeasurementRow: Equatable, Sendable {
    public let eventID: String
    public let dayKey: String
    public let sessionID: String
    public let parentSessionID: String?
    public let provider: String
    public let model: String
    public let quality: MeasurementQuality
    public let counts: UsageLedgerCounts
    public let reportedMicroUSD: Int64?

    public init(
        eventID: String,
        dayKey: String,
        sessionID: String,
        parentSessionID: String?,
        provider: String,
        model: String,
        quality: MeasurementQuality,
        counts: UsageLedgerCounts,
        reportedMicroUSD: Int64?
    ) {
        self.eventID = eventID
        self.dayKey = dayKey
        self.sessionID = sessionID
        self.parentSessionID = parentSessionID
        self.provider = provider
        self.model = model
        self.quality = quality
        self.counts = counts
        self.reportedMicroUSD = reportedMicroUSD
    }
}

/// A pure view of what a plan measured, so a fixture report can be reconciled
/// against the source WITHOUT re-reading either of them.
public enum OpenCodeLedgerReconciliation {
    public static func planTotals(_ plan: OpenCodeLedgerPlan) -> [OpenCodeLedgerMeasurementRow] {
        plan.facts.map { fact in
            OpenCodeLedgerMeasurementRow(
                eventID: fact.sourceEventID,
                dayKey: fact.dayKey ?? "",
                sessionID: fact.childSessionID ?? "",
                parentSessionID: fact.parentSessionID,
                provider: fact.provider,
                model: fact.model,
                quality: fact.quality,
                counts: fact.counts,
                reportedMicroUSD: fact.money
                    .first { $0.kind == OpenCodeLedgerMoney.kind }?
                    .amount.value
            )
        }
    }

    public static func totalTokens(_ rows: [OpenCodeLedgerMeasurementRow]) -> Int64 {
        rows.reduce(0) { $0 + ($1.counts.totalTokens ?? 0) }
    }
}
