import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Where Antigravity keeps conversations on this machine (issue #12): T3
/// Code's per-instance Antigravity profiles and the Antigravity CLI's own
/// folder, nothing else (no IDE roots). Only `conversations/<uuid>.db` files
/// are opened. No settings, token, history or brain file is ever read: the
/// sign-in in particular is not, because the billing route stays unknown
/// (the owner's decision on #12).
public enum AntigravityRoots {
    /// The provider stored on every Antigravity fact. No source records the
    /// billing route of an Antigravity call, so the class is `unknown` and
    /// this id names only the tool's route (no route rule prices it).
    public static let providerID = "antigravity"
    /// Measurement sources: WHERE it ran, kept apart from provider and model.
    public static let t3MeasurementSource = "antigravity-t3-v1"
    public static let cliMeasurementSource = "antigravity-cli-v1"
    /// Both, for the read allowlists (reports, history, queries): the ledger
    /// never reads an implicit source set, so a lane missing from them would
    /// be written but never shown.
    public static let measurementSources = [t3MeasurementSource, cliMeasurementSource]

    public enum Origin: String, Sendable { case t3Code, cli }

    public struct Root: Equatable, Sendable {
        public let origin: Origin
        /// The `conversations` folder.
        public let conversations: URL

        public init(origin: Origin, conversations: URL) {
            self.origin = origin
            self.conversations = conversations
        }

        public var measurementSource: String {
            origin == .t3Code ? AntigravityRoots.t3MeasurementSource : AntigravityRoots.cliMeasurementSource
        }
    }

    /// T3 runs `agy acp` per provider instance with its own profile:
    /// `<T3 state>/providers/antigravity/<sha256(instanceId)>/antigravity-acp`.
    public static func t3ProfileKey(instanceID: String) -> String {
        SHA256.hash(data: Data(instanceID.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The CLI's own folder (`~/.gemini/antigravity-cli/conversations`).
    public static func cliConversations(home: URL) -> URL {
        home.appendingPathComponent(".gemini/antigravity-cli/conversations", isDirectory: true)
    }

    /// Every root that exists, T3 profiles first. Every profile folder named
    /// like T3's (64 hex digits) is T3, whichever instance it belongs to: a
    /// thread can bind several conversations over its life, so a file need
    /// not be bound to a T3 thread to have run in T3.
    public static func roots(home: URL, fileManager: FileManager = .default) -> [Root] {
        var result: [Root] = []
        let profiles = T3AntigravityInstances.stateDirectory(home: home)
            .appendingPathComponent("providers/antigravity", isDirectory: true)
        let names = (try? fileManager.contentsOfDirectory(atPath: profiles.path)) ?? []
        for name in names.sorted() where name.utf8.count == 64 && name.allSatisfy(\.isHexDigit) {
            let conversations = profiles.appendingPathComponent(name, isDirectory: true)
                .appendingPathComponent("antigravity-acp/conversations", isDirectory: true)
            guard isDirectory(conversations) else { continue }
            result.append(Root(origin: .t3Code, conversations: conversations))
        }
        let cli = cliConversations(home: home)
        if isDirectory(cli) { result.append(Root(origin: .cli, conversations: cli)) }
        return result
    }

    /// The `<uuid>.db` files in one conversations folder (names only; the
    /// sidecars and agy's summary index are left out).
    public static func conversationFiles(in folder: URL, fileManager: FileManager = .default) -> [URL] {
        let names = (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.sorted().compactMap { name in
            AntigravityConversationReader.conversationID(fileName: name) == nil ? nil : folder.appendingPathComponent(name)
        }
    }

    static func isDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }
}

/// Antigravity usage into the ledger (issue #12): one fact per model call a
/// conversation database recorded, tool `antigravity`, the measurement source
/// saying where it ran (T3 Code or the CLI). The model is stored as recorded
/// for that call (`gemini-4-neon-high`), else unspecified.
///
/// Billing stays unknown (owner's decision on #12): every fact is stored with
/// billing class `unknown` and provider `antigravity`, whatever T3's or agy's
/// sign-in setting says today. That setting is editable and says nothing
/// about when a call ran. Agy records no cost, so facts carry no money.
///
/// Time: a call is stored at its OWN recorded time, so its day and hour are
/// its own. A call with no recorded time is not stored (its usage stays
/// unknown, counted in `Outcome.undatedCalls`): it never borrows another
/// call's time, day or hour.
///
/// Counted once:
/// - a fact's identity is the conversation id plus the call's response id
///   (or its generation row and retry index), hashed;
/// - a file reached from two roots (links) is read once, by its real path;
/// - a conversation id seen under a T3 profile is never read again from the
///   CLI root (T3 roots go first);
/// - processes and T3's own database are never a usage source.
public enum AntigravityLedgerIngestion {
    public struct Outcome: Equatable, Sendable {
        public var factsWritten = 0
        public var filesRead = 0
        public var filesSkippedUnchanged = 0
        /// Files that exist but could not be read or decoded safely now.
        public var filesUnreadable = 0
        /// Calls with no recorded time: not stored, usage unknown.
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
                let skipKey = "antigravity\u{1F}" + store.path + "\u{1F}\(ledgerFile)\u{1F}" + installationID
                    + "\u{1F}" + root.origin.rawValue + "\u{1F}" + real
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
                let planned = try plan(conversation: conversation, measurementSource: root.measurementSource,
                                       installationID: installationID) { source, event in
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
    /// holds (an unchanged call plans nothing). Billing class `unknown` and
    /// provider `AntigravityRoots.providerID` for every call; the model is
    /// the name recorded for that call (`AntigravityConversationReader.records`),
    /// else unspecified, never another call's model.
    public static func plan(conversation: AntigravityConversation, measurementSource source: String, installationID: String,
                            factLookup: (_ source: String, _ event: String) -> UsageLedgerStoredFactState?) throws
        -> (facts: [UsageLedgerFact], undated: Int) {
        var facts: [UsageLedgerFact] = []
        var undated = 0
        for record in conversation.records {
            guard let at = record.timestampMs else { undated += 1; continue }
            let event = eventID(conversation: conversation.id, key: record.key)
            let model = record.model.flatMap(ledgerModel) ?? HermesLedgerDimensions.unspecifiedModel
            let counts = UsageLedgerCounts(
                totalTokens: record.totalTokens, inputTokens: record.inputTokens,
                cacheReadTokens: record.cacheReadTokens, cacheWriteTokens: record.cacheWriteTokens,
                outputTokens: record.outputTokens, reasoningTokens: record.reasoningTokens, apiCallCount: 1)
            let stored = factLookup(source, event)
            func fact(_ revision: Int64) -> UsageLedgerFact {
                UsageLedgerFact(
                    installationID: installationID, measurementSource: source, sourceEventID: event,
                    sourceRevision: revision, harness: .antigravity, childSessionID: conversation.id,
                    provider: AntigravityRoots.providerID, model: model, billingClass: .unknown,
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
