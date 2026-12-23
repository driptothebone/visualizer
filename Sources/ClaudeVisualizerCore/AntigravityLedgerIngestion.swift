import Foundation

/// The source distinguishes where a call ran. Neither a T3 profile nor an
/// agy sign-in setting establishes the billing route of a historical call.
public enum AntigravityRoots {
    public static let t3MeasurementSource = "antigravity-t3-v1"
    public static let cliMeasurementSource = "antigravity-cli-v1"
    public static let measurementSources = [t3MeasurementSource, cliMeasurementSource]

    struct File: Equatable {
        let url: URL
        let source: String
        let generation: T3ThreadTitles.Generation
    }

    /// Only UUID databases under the CLI and T3's hashed profile folders.
    /// T3 profiles include conversations no longer bound to a live thread.
    static func conversations(home: URL) -> [String: [File]] {
        var result: [String: [File]] = [:]
        func names(_ directory: URL) -> [String] {
            (try? FileManager.default.contentsOfDirectory(atPath: directory.path))?.sorted() ?? []
        }
        func directory(_ root: URL, _ components: String) -> URL? {
            var url = root
            for part in components.split(separator: "/") {
                url.appendPathComponent(String(part), isDirectory: true)
                guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                      attributes[.type] as? FileAttributeType == .typeDirectory else { return nil }
            }
            return url
        }
        func collect(_ folder: URL, source: String) {
            for name in names(folder) {
                guard let id = AntigravityConversationReader.conversationID(fileName: name) else { continue }
                let url = folder.appendingPathComponent(name)
                let generation = T3ThreadTitles.Generation(url.path)
                guard case .regular = generation.database else { continue }
                // Keep every path in the stamp. SQLite sidecars belong to
                // the path, even when two names point to the same inode.
                result[id, default: []].append(File(url: url, source: source, generation: generation))
            }
        }
        if let profiles = directory(home, ".t3/userdata/providers/antigravity") {
            for key in names(profiles) where key.utf8.count == 64 && key.allSatisfy(\.isHexDigit) {
                if let folder = directory(profiles, "\(key)/antigravity-acp/conversations") {
                    collect(folder, source: t3MeasurementSource)
                }
            }
        }
        if let cli = directory(home, ".gemini/antigravity-cli/conversations") {
            collect(cli, source: cliMeasurementSource)
        }
        return result
    }
}

/// One instance per serial ledger lane. The skip cache contains only file
/// stamps, never conversation contents, and only acknowledges committed work.
public final class AntigravityLedgerIngestion {
    public struct Outcome {
        public var factsWritten = 0
        public var filesUnreadable = 0
        public var filesSkippedUnchanged = 0
        public var undatedCalls = 0
        public var projectsFilled = 0
        public var committed: Bool { factsWritten > 0 || projectsFilled > 0 }
    }

    private var ledger: T3ThreadTitles.FileState = .absent
    private var installation: String?
    private var settled: [String: [AntigravityRoots.File]] = [:]
    private var projects = T3AntigravityProjects()

    public init() {}

    public func run(home: URL, store: UsageLedgerStore, installationID: String,
                    isCancelled: () -> Bool = { false }) throws -> Outcome {
        let current = T3ThreadTitles.FileState(store.path)
        if installation != installationID || !ledger.sameFile(as: current) {
            settled.removeAll()
            projects = T3AntigravityProjects()
            installation = installationID
            ledger = current
        }
        var outcome = Outcome()
        let conversations = AntigravityRoots.conversations(home: home)
        settled = settled.filter { conversations[$0.key] == $0.value }
        for (id, files) in conversations {
            if isCancelled() { break }
            if settled[id] != nil {
                outcome.filesSkippedUnchanged += files.count
                continue
            }
            guard let calls = Self.readCopies(files) else {
                outcome.filesUnreadable += 1
                continue
            }
            var facts: [UsageLedgerFact] = []
            for (source, call) in calls {
                if isCancelled() { return outcome }
                guard let at = call.timestampMs else { outcome.undatedCalls += 1; continue }
                if let fact = try Self.plan(call, conversation: id, at: at, source: source,
                                            installationID: installationID, store: store) {
                    facts.append(fact)
                }
            }
            if isCancelled() { break }
            if !facts.isEmpty {
                let result = try store.apply(facts: facts, cursor: nil)
                outcome.factsWritten += result.outcomes.count
            }
            if store.isAutocommitting { settled[id] = files }
        }
        outcome.projectsFilled = try projects.fill(home: home, store: store, installation: installationID,
                                                    newFacts: outcome.factsWritten > 0, isCancelled: isCancelled)
        return outcome
    }

    /// A main file can have several names. Read it once, through the
    /// only name with a complete WAL pair. Anything ambiguous, changing
    /// or unreadable leaves this conversation's last good facts untouched.
    private static func readCopies(_ files: [AntigravityRoots.File]) -> [(String, AntigravityUsageRecord)]? {
        var remaining = files
        var calls: [(String, AntigravityUsageRecord)] = []
        while let first = remaining.first {
            let aliases = remaining.filter { first.generation.database.sameFile(as: $0.generation.database) }
            remaining.removeAll { first.generation.database.sameFile(as: $0.generation.database) }
            var live: AntigravityRoots.File?
            for alias in aliases {
                guard alias.generation.journal == .absent else { return nil }
                switch (alias.generation.wal, alias.generation.shm) {
                case (.absent, .absent): break
                case (.regular, .present) where live == nil: live = alias
                default: return nil
                }
            }
            let path = (live ?? first).url
            guard case .conversation(let conversation) = AntigravityConversationReader.read(fileURL: path) else { return nil }
            for record in conversation.records {
                calls.append((first.source, record))
            }
        }
        guard files.allSatisfy({ $0.generation == T3ThreadTitles.Generation($0.url.path) }) else { return nil }
        // T3 wins origin ties. Merge the evidence before planning a write:
        // an older copy may lack a model or the final token counts.
        return AntigravityUsageRecord.reconcile(calls)
    }

    private static func plan(_ call: AntigravityUsageRecord, conversation: String, at: Int64, source: String,
                             installationID: String, store: UsageLedgerStore) throws -> UsageLedgerFact? {
        // Retain the stored identity when another root carries a different
        // primary key and a shared response alias. The ledger unique key
        // includes measurement_source, so check both origins.
        guard let first = call.keys.first else { return nil }
        func eventID(_ key: String) -> String {
            "agy-" + CLILedgerText.sha256Hex(conversation + "\u{1F}" + key)
        }
        var event = eventID(first)
        var origin = source
        var stored: UsageLedgerStoredFactState?
        lookup: for key in call.keys {
            let id = eventID(key)
            for candidate in AntigravityRoots.measurementSources {
                if let existing = try store.factState(installationID: installationID, measurementSource: candidate,
                                                      sourceEventID: id, grain: .day) {
                    event = id
                    origin = candidate
                    stored = existing
                    break lookup
                }
            }
        }
        let model = call.model ?? HermesLedgerDimensions.unspecifiedModel
        let google = GeminiModelID.isGemini(model)
        let day = AccountingCalendar.dayKey(forMs: at)
        let counts = UsageLedgerCounts(totalTokens: call.totalTokens, inputTokens: call.inputTokens,
            cacheReadTokens: call.cacheReadTokens, cacheWriteTokens: call.cacheWriteTokens,
            outputTokens: call.outputTokens, reasoningTokens: call.reasoningTokens, apiCallCount: 1)
        var fact = UsageLedgerFact(installationID: installationID, measurementSource: origin, sourceEventID: event,
            sourceRevision: stored?.revision ?? 0, harness: .antigravity, projectID: stored?.projectID,
            childSessionID: conversation,
            provider: google ? "google" : "unknown", model: model, billingClass: .unknown,
            quality: .exactSourceRecorded, periodGrain: .day, dayKey: day, counts: counts,
            money: stored?.money ?? [], pricingSnapshotID: stored?.pricingSnapshotID, sourceAtMs: at, observedAtMs: at)
        // Preserve a recorded estimate and its snapshot on unchanged calls.
        if let stored, stored.contentDigest == fact.contentDigest { return nil }
        if let stored {
            // A removed or offline copy may leave only a stale snapshot.
            // Never replace a confirmed response with weaker evidence.
            guard (stored.counts.inputTokens ?? 0) <= call.inputTokens,
                  (stored.counts.outputTokens ?? 0) <= call.outputTokens,
                  (stored.counts.cacheReadTokens ?? 0) <= call.cacheReadTokens,
                  (stored.counts.cacheWriteTokens ?? 0) <= call.cacheWriteTokens,
                  (stored.counts.reasoningTokens ?? 0) <= call.reasoningTokens else { return nil }
            if call.model == nil {
                let previous = try store.queryText("""
                    SELECT model FROM usage_fact WHERE installation_id=? AND measurement_source=?
                    AND source_event_id=? AND period_grain='day'
                    """) { statement in
                    try store.bind(statement, 1, installationID)
                    try store.bind(statement, 2, origin)
                    try store.bind(statement, 3, event)
                }
                if previous != HermesLedgerDimensions.unspecifiedModel { return nil }
            }
            guard stored.revision < Int64.max else { throw UsageLedgerError.invalidArgument("Antigravity revision exhausted") }
            fact.sourceRevision += 1
        }
        fact.money = []
        fact.pricingSnapshotID = nil
        if google, let equivalent = UsageRouteMoney.estimate(
            route: UsageBillingRoute(billingClass: .unknown, providerID: "google", pricingLane: UsageBillingRouteRules.googlePricingLane),
            model: model, counts: counts, on: .day(day)) {
            fact.money = [UsageLedgerMoneyAmount(kind: .subscriptionAPIEquivalent, amount: equivalent.amount)]
            fact.pricingSnapshotID = PricingProvenance.current.snapshotID
        }
        return fact
    }
}
