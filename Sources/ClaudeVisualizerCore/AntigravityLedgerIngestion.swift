import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Antigravity usage into the ledger (issue #5): one fact per model call a
/// conversation database recorded, harness `antigravity`, the measurement
/// source saying where it ran (T3 Code or the CLI). The model is stored as
/// recorded for that call (`gemini-4-neon-high`); the provider is the billing
/// ROUTE the sign-in proves for the call's own time (`AntigravitySignIn.route`,
/// `AntigravityRoots.Root.signIn(forCallAt:)`), never guessed. Agy records no
/// cost, so facts carry no money: the read-time price resolution adds an API
/// estimate or equivalent only where the route has a verified list price.
///
/// Counted once:
/// - a fact's identity is the conversation id plus the call's response id
///   (or its generation row and retry index), hashed;
/// - a file reached from two roots (links) is read once, by its real path;
/// - a conversation id seen under a T3 profile is never read again from the
///   CLI root (T3 roots go first);
/// - processes are never a usage source, so a T3 thread and its `agy acp`
///   process cannot both count.
public enum AntigravityLedgerIngestion {
    public struct Outcome: Equatable, Sendable {
        public var factsWritten = 0
        public var filesRead = 0
        public var filesSkippedUnchanged = 0
        /// Files that exist but could not be read or decoded safely now.
        public var filesUnreadable = 0
        /// Calls with no timestamp anywhere in their file: no day to count on.
        public var undatedCalls = 0
        public var committed: Bool { factsWritten > 0 }
    }

    public static func run(home: URL, store: UsageLedgerStore, installationID: String, nowMs: Int64,
                           isCancelled: () -> Bool = { false }) throws -> Outcome {
        try run(roots: AntigravityRoots.roots(home: home), store: store, installationID: installationID,
                nowMs: nowMs, isCancelled: isCancelled)
    }

    public static func run(roots: [AntigravityRoots.Root], store: UsageLedgerStore, installationID: String,
                           nowMs: Int64, isCancelled: () -> Bool = { false }) throws -> Outcome {
        var outcome = Outcome()
        var seenPaths = Set<String>()
        var seenT3Conversations = Set<String>()
        let ledgerFile = ((try? FileManager.default.attributesOfItem(atPath: store.path))?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let ordered = roots.filter { $0.origin == .t3Code } + roots.filter { $0.origin == .cli }
        for root in ordered {
            for file in AntigravityRoots.conversationFiles(in: root.conversations) {
                guard !isCancelled() else { return outcome }
                let real = file.resolvingSymlinksInPath().path
                guard seenPaths.insert(real).inserted,
                      let id = AntigravityConversationReader.conversationID(fileName: file.lastPathComponent) else { continue }
                if root.origin == .t3Code { seenT3Conversations.insert(id) } else if seenT3Conversations.contains(id) { continue }
                let signature = SourceSignature.of(file.path)
                let skipKey = "antigravity\u{1F}" + store.path + "\u{1F}\(ledgerFile)\u{1F}" + installationID + "\u{1F}" + real
                    + "\u{1F}" + root.signIn.rawValue
                if let signature, UnchangedSources.shared.defers(skipKey, signature, nowMs: nowMs) {
                    outcome.filesSkippedUnchanged += 1
                    continue
                }
                let conversation: AntigravityConversation
                switch AntigravityConversationReader.read(fileURL: file) {
                case .conversation(let value): conversation = value
                case .notConversation: continue
                case .unreadable:
                    outcome.filesUnreadable += 1
                    if let signature { UnchangedSources.shared.retry(skipKey, signature, nowMs: nowMs) }
                    continue
                }
                outcome.filesRead += 1
                let planned = try plan(conversation: conversation, root: root, installationID: installationID) { source, event in
                    try? store.factState(installationID: installationID, measurementSource: source,
                                         sourceEventID: event, grain: .day)
                }
                outcome.undatedCalls += planned.undated
                if !planned.facts.isEmpty {
                    let result = try store.apply(facts: planned.facts, cursors: [], coverageEvents: [])
                    outcome.factsWritten += result.outcomes.count
                }
                if let signature, store.isAutocommitting, SourceSignature.of(file.path) == signature {
                    UnchangedSources.shared.record(skipKey, signature)
                }
            }
        }
        return outcome
    }

    /// The facts one conversation adds or changes, against what the ledger
    /// holds (an unchanged call plans nothing).
    ///
    /// Billing route (PR #8 review 1, finding 1): the route a stored fact was
    /// written with is kept; a new fact gets the sign-in the settings name
    /// now only when the call's OWN time is at or after the settings' last
    /// change (`Root.signIn(forCallAt:)`), else the unknown route. So
    /// editing T3's sign-in never re-bills a call already counted, and a call
    /// first read after such an edit is never billed by the new method.
    ///
    /// Model (finding 2): the name recorded for that call
    /// (`AntigravityConversationReader.records`), else unspecified; never
    /// another call's model.
    public static func plan(conversation: AntigravityConversation, root: AntigravityRoots.Root, installationID: String,
                            factLookup: (_ source: String, _ event: String) -> UsageLedgerStoredFactState?) throws
        -> (facts: [UsageLedgerFact], undated: Int) {
        let source = root.origin == .t3Code ? AntigravityRoots.t3MeasurementSource : AntigravityRoots.cliMeasurementSource
        let fallbackTime = conversation.lastActivityMs
        var facts: [UsageLedgerFact] = []
        var undated = 0
        for record in conversation.records {
            guard let at = record.timestampMs ?? fallbackTime else { undated += 1; continue }
            let event = eventID(conversation: conversation.id, key: record.key)
            let model = record.model.flatMap(ledgerModel) ?? HermesLedgerDimensions.unspecifiedModel
            let counts = UsageLedgerCounts(
                totalTokens: record.totalTokens, inputTokens: record.inputTokens,
                cacheReadTokens: record.cacheReadTokens, cacheWriteTokens: record.cacheWriteTokens,
                outputTokens: record.outputTokens, reasoningTokens: record.reasoningTokens, apiCallCount: 1)
            let stored = factLookup(source, event)
            let proven = root.signIn(forCallAt: record.timestampMs).route
            let route: (billingClass: BillingClass, providerID: String)
            if let provider = stored?.provider, let billing = stored?.billingClass {
                route = (billing, provider)
            } else {
                route = proven
            }
            func fact(_ revision: Int64) -> UsageLedgerFact {
                UsageLedgerFact(
                    installationID: installationID, measurementSource: source, sourceEventID: event,
                    sourceRevision: revision, harness: .antigravity, childSessionID: conversation.id,
                    provider: route.providerID, model: model, billingClass: route.billingClass,
                    quality: .exactSourceRecorded, periodGrain: .day, dayKey: AccountingCalendar.dayKey(forMs: at),
                    counts: counts, sourceAtMs: at, observedAtMs: at)
            }
            let candidate = fact(stored?.revision ?? 0)
            if let stored, stored.contentDigest == candidate.contentDigest { continue }
            let planned = stored == nil ? candidate : fact((stored?.revision ?? 0) + 1)
            try planned.validate()
            facts.append(planned)
        }
        return (facts, undated)
    }

    static func eventID(conversation: String, key: String) -> String {
        let digest = SHA256.hash(data: Data((conversation + "\u{1F}" + key).utf8))
        return "agy-" + digest.prefix(20).map { String(format: "%02x", $0) }.joined()
    }

    /// The recorded name, bounded; anything else counts as not recorded.
    static func ledgerModel(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 128,
              value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return value
    }
}
