import Foundation

// MARK: - Finished days are frozen: the peer usage file (#205)
//
// Before #205 every changed publication read, encoded, pseudonymised and
// re-validated EVERY fact of this machine (`document` + `publishedWire` +
// `PeerUsageVerifiedBytes.register`), although only today's facts (and the
// rare late write to an older day) change. This builds each day's (and each
// legacy week's) wire part once and reuses it while that period's exact
// ledger revision is unchanged. The output bytes are byte-identical to
// `PeerUsageExchange.publishedWire(PeerUsageExchange.document(...))` for the
// same ledger snapshot and settings; that path stays verbatim as the fallback
// and as the oracle of the scheduled re-check.
//
// A part is keyed by everything its bytes read:
// - the ledger incarnation (`publicationContentRevision` without its counter:
//   process generation + companion identity, so a restored, replaced or
//   uncovered ledger never matches), `UsageLedgerRollups.format` and `epoch`;
// - the pinned installation and the name sharing choice;
// - the period's grain and key, and its C2 `local_rev`: the triggers bump it
//   in the writer's own transaction on every insert, update or delete of an
//   own-installation fact of that period (old and new period on an update)
//   and of its money rows, on local self-hosted price writes, and when Git
//   evidence changes whether a folder is a project. Peer imports and
//   session attribution never rebuild this machine's parts. Session
//   launchers and approved Hermes group evidence are read for the header
//   each cycle, independently of the cached measurement bytes. A period without a state row is
//   never cached: it is read every cycle;
// - the self-hosted price attached to each of its facts, resolved again every
//   cycle from the route metadata and the CURRENT settings exactly as
//   `document()` resolves it, so a price or configuration change rebuilds
//   exactly the parts whose bytes it changes.
// What the encode reads beyond that is fixed: pseudonyms are unsalted hashes
// of the fact's own values and `DashboardSafeLabel` has fixed rules.
//
// Every key is compared as BYTES, never by Swift `String` equality, which is
// canonical equivalence ("Caf\u{00e9}" == "Cafe\u{0301}") while the encoder
// writes each spelling's own UTF-8: the price as the exact JSON the encoder
// writes for it (`PeerUsageExchange.wirePriceBytes`), the incarnation and the
// installation as UTF-8, the period key as ASCII (any other byte: the cycle
// takes main's path). Fact strings are not keys: a part is read again
// whenever its period's revision moves, and the wire order and the price
// lookup use main's own comparisons on them (an order tie: main's path).
//
// No clock and no file stamp decides reuse. Midnight is not special: the new
// day simply has no part yet, and yesterday's part stays while its revision
// does. Day keys are the fixed accounting zone's, stored at write time, so
// the process time zone never enters a key.
//
// The cycle takes main's full path whenever the splice cannot be proven
// equal: no exact revision or rollups, no pinned installation, more rows than
// `maximumFacts`, an order tie between facts, a fact whose decoder verdict
// fails ("never splice a failed part"), a header of another shape, any error.
// Memory only: nothing is written to disk, and every launch builds every
// part once from the ledger.
//
// Registration (the C5 rule, as the #205 design check settled it): each fact's canonical
// verdict is computed once, when its part is built, by the decoder's own
// per-fact function (`PeerUsageExchange.checkedFact`) on that fact's own
// JSON bytes. Header checks, the cross-fact price rule, `factCount` and the
// byte/fact bounds run on every publish. The first spliced publish after a
// full build (every launch, every new instance) and every re-check still run
// the full canonical decode: their bytes carry `PublishedWire.Check.full`,
// and the publishers call `registerFullCheck` before any fast return (an
// equal file on disk, a digest already registered). A refusal there drops
// every part and publishes main's bytes.
//
// The scheduled re-check (`history.recheck`, weekly by default; `visualizer
// history recheck` runs one now) rebuilds every part without the cache and
// the full document with main's path, compares them byte for byte, logs
// counts only on a difference, drops the cache and publishes main's bytes.
//
// Access from the owner's serial lane only (requests and results are locked).
public final class PeerUsageFrozenDays: @unchecked Sendable {
    /// `history.recheck`: how often the full re-check runs.
    public enum Recheck: String, CaseIterable, Sendable {
        case weekly, daily, off
        public static let defaultsKey = "historyRecheck"
        public static let standard: Recheck = .weekly

        public var interval: TimeInterval? {
            switch self {
            case .weekly: return 7 * 86_400
            case .daily: return 86_400
            case .off: return nil
            }
        }

        public static func current(defaults: UserDefaults = .standard) -> Recheck {
            defaults.string(forKey: defaultsKey).flatMap(Recheck.init(rawValue:)) ?? standard
        }
    }

    /// Work done so far (tests and benchmarks).
    public struct Counts: Equatable, Sendable {
        /// Calls of `publishedWire`.
        public var cycles = 0
        /// Cycles whose bytes were spliced from parts.
        public var splices = 0
        /// Cycles answered by main's full path, and why.
        public var fallbacks = 0
        public var fallbackReasons: [String: Int] = [:]
        /// Parts read and encoded from the ledger, and parts reused.
        public var partsBuilt = 0
        public var partsReused = 0
        /// Spliced publishes left to the full canonical decode at
        /// registration (first after a full build, every re-check).
        public var fullChecks = 0
        /// Spliced bytes the full check refused (parts dropped, main's
        /// bytes published instead).
        public var fullCheckRefusals = 0
        public var rechecks = 0
        public var recheckDifferences = 0
    }

    /// What the last re-check found.
    public struct RecheckResult: Equatable, Sendable {
        public var at: Date
        /// Days and weeks compared.
        public var parts: Int
        /// Cached parts whose rebuilt bytes or verdicts differed.
        public var differingParts: Int
        /// The spliced document differed from main's full path.
        public var documentDiffered: Bool
        /// Set when nothing could be compared (the cycle took main's full
        /// path anyway): the reason.
        public var fullPathReason: String?
        /// Set by `PeerUsageRefresh.recheckNow` when the publication of this
        /// cycle's bytes failed (the file does not hold them): the reason.
        public var publicationFailure: String? = nil
    }

    struct PartID: Hashable {
        let grain: UsageLedgerPeriodGrain
        /// ASCII only (`peerUsagePeriods`), so `String` equality is byte equality.
        let period: String
    }

    /// A fact's decoder verdict, kept only for facts sent with a price.
    struct PricedVerdict: Equatable {
        let wireKey: String
        let kept: SelfHostedModels.Resolution?
        let sent: SelfHostedModels.Resolution?

        /// Byte equality (the re-check's comparison of a cached part).
        static func == (a: PricedVerdict, b: PricedVerdict) -> Bool {
            func bytes(_ price: SelfHostedModels.Resolution?) -> Data? { price.map(PeerUsageExchange.wirePriceBytes) }
            return a.wireKey.utf8.elementsEqual(b.wireKey.utf8) && bytes(a.kept) == bytes(b.kept) && bytes(a.sent) == bytes(b.sent)
        }
    }

    struct Entry: Equatable {
        /// `document()`'s sort key, raw.
        let source: String
        let grain: String
        let event: String
        /// The fact's JSON bytes in its part's blob.
        let range: Range<Int>
        let price: PricedVerdict?

        /// Byte equality (the re-check's comparison of a cached part).
        static func == (a: Entry, b: Entry) -> Bool {
            a.source.utf8.elementsEqual(b.source.utf8) && a.grain.utf8.elementsEqual(b.grain.utf8)
                && a.event.utf8.elementsEqual(b.event.utf8) && a.range == b.range && a.price == b.price
        }
    }

    /// One (source, event)'s self-hosted price for this cycle, with the
    /// exact JSON bytes the encoder writes for it: the reuse key.
    struct WirePrice {
        let resolution: SelfHostedModels.Resolution
        let bytes: Data
        init(_ resolution: SelfHostedModels.Resolution) {
            self.resolution = resolution
            self.bytes = PeerUsageExchange.wirePriceBytes(resolution)
        }
    }

    /// One period's facts on the wire, as `encode` writes each of them.
    final class Part {
        let id: PartID
        /// The period's `local_rev` and row count when it was read; nil:
        /// no state row, never reused.
        let revision: Int64?
        let rows: Int
        let blob: Data
        /// In `document()` order.
        let entries: [Entry]
        /// Its localSelfHosted facts, for the cycle's price resolution.
        let selfHosted: [UsageLedgerFact]
        /// The launcher header can change after the part was frozen.
        let cliSessions: Set<String>
        let groupCandidates: Set<PeerHermesProjects.Session>
        /// (entry index, price) of every entry built with a price.
        let attached: [Attachment]
        /// The decoder refused one of its facts (that reason).
        let failure: String?

        init(id: PartID, revision: Int64?, rows: Int, blob: Data, entries: [Entry], selfHosted: [UsageLedgerFact],
             attached: [Attachment], failure: String?, cliSessions: Set<String>, groupCandidates: Set<PeerHermesProjects.Session>) {
            self.groupCandidates = groupCandidates
            self.cliSessions = cliSessions
            self.id = id; self.revision = revision; self.rows = rows; self.blob = blob; self.entries = entries
            self.selfHosted = selfHosted; self.attached = attached; self.failure = failure
        }

        func sameContent(_ other: Part) -> Bool {
            cliSessions == other.cliSessions && groupCandidates == other.groupCandidates
                && blob == other.blob && entries == other.entries && attached == other.attached && failure == other.failure
        }
    }

    /// An entry encoded with a price: the price's exact wire bytes, never
    /// its `String`-equality view (#205 review pass 1, finding 1).
    struct Attachment: Equatable {
        let index: Int
        let bytes: Data
    }

    /// Byte keys: UTF-8 of the incarnation, format, epoch and installation.
    struct Context: Equatable {
        let incarnation: Data
        let format: Data
        let epoch: Data
        let installation: Data
        let shareNames: Bool
        /// A changed gate (a newly confirmed repository) re-encodes every part.
        let nameGate: PeerUsageNameGate?
    }

    /// Why a cycle took main's full path. `dropsParts`: the parts can no
    /// longer be trusted (or will never match again).
    struct Fallback: Error {
        let reason: String
        let dropsParts: Bool
    }

    struct Assembly {
        let bytes: Data
        let factCount: Int
        let parts: [PartID: Part]
        let built: Int
        let reused: Int
    }

    /// Counts, requests, results and the schedule's last full check.
    private let lock = NSLock()
    private var work = Counts()
    private var forced = false
    private var lastResult: RecheckResult?
    /// Results recorded so far: a re-check that ran records a new one even
    /// when it equals the last.
    private var resultSerial = 0
    private var lastFullCheck: Date?
    /// One cycle at a time, whoever calls (the owners call from one lane).
    private let cycleLock = NSLock()

    private var context: Context?
    private var parts: [PartID: Part] = [:]
    /// The next splice registers through the full canonical decode.
    private var needsFullCheck = true
    private let recheck: () -> Recheck
    private let log: (String) -> Void

    public init(recheck: @escaping () -> Recheck = { Recheck.current() },
                log: @escaping (String) -> Void = { NSLog("%@", $0) }) {
        self.recheck = recheck
        self.log = log
    }

    public var counts: Counts {
        lock.lock(); defer { lock.unlock() }
        return work
    }

    /// The last re-check's result, if one ran.
    public var lastRecheck: RecheckResult? {
        lock.lock(); defer { lock.unlock() }
        return lastResult
    }

    /// How many re-check results were recorded (each re-check that ran).
    public var recheckSerial: Int {
        lock.lock(); defer { lock.unlock() }
        return resultSerial
    }

    /// #205: the publisher's registration of one cycle's bytes, called
    /// BEFORE any of its fast returns (an equal file on disk, a digest
    /// already registered). Bytes that need the full check (the first splice
    /// after a full build, every re-check) run the full canonical decode and
    /// compare now; if spliced bytes are refused, every part is dropped and
    /// main's bytes (`fullPath`) are returned instead, registered by main's
    /// rule. `registered`: the registration ran (the publisher must not
    /// register again). Other bytes are returned untouched for the
    /// publisher's own registration before its write, as before.
    public func registerFullCheck(_ wire: PeerUsageExchange.PublishedWire, in registry: PeerUsageVerifiedBytes,
                                  fullPath: () throws -> PeerUsageExchange.PublishedWire) rethrows
        -> (wire: PeerUsageExchange.PublishedWire, registered: Bool) {
        guard wire.requiresFullCheck else { return (wire, false) }
        guard case .refused(let reason) = registry.register(wire), wire.spliced else { return (wire, true) }
        cycleLock.lock()
        parts = [:]; context = nil; needsFullCheck = true
        cycleLock.unlock()
        count { $0.fullCheckRefusals += 1 }
        log("Usage history: the full check refused the spliced peer usage file (\(reason)); rebuilt from the ledger")
        let main = try fullPath()
        registry.register(main)
        return (main, true)
    }

    /// The next cycle is a full re-check (`visualizer history recheck`).
    public func requestRecheck() {
        lock.lock(); forced = true; lock.unlock()
    }

    /// A re-check was asked for or is due by the schedule: a publisher's
    /// content gate must let the next cycle run.
    public func recheckDue(now: Date) -> Bool {
        lock.lock(); let asked = forced, last = lastFullCheck; lock.unlock()
        if asked { return true }
        guard let last, let interval = recheck().interval else { return false }
        let elapsed = now.timeIntervalSince(last)
        return elapsed >= interval || elapsed < 0
    }

    /// Parts held (tests, benchmarks).
    var partCount: Int { parts.count }

    private func count(_ change: (inout Counts) -> Void) {
        lock.lock(); change(&work); lock.unlock()
    }

    /// The bytes `PeerUsageExchange.publishedWire(PeerUsageExchange.document(store:...))`
    /// returns for the store's current snapshot, with changed periods only
    /// read and encoded again. Throws exactly what that path throws.
    public func publishedWire(store: UsageLedgerStore, machineName: String?, shareNames: Bool,
                              defaults: UserDefaults = .standard, now: Date = Date(),
                              nameGate: PeerUsageNameGate? = nil) throws -> PeerUsageExchange.PublishedWire {
        cycleLock.lock(); defer { cycleLock.unlock() }
        let ownsSnapshot = store.isAutocommitting
        if ownsSnapshot { try store.withStatement("BEGIN DEFERRED") { try store.stepToCompletion($0) } }
        defer { if ownsSnapshot { try? store.withStatement("ROLLBACK") { try store.stepToCompletion($0) } } }
        count { $0.cycles += 1 }
        func fullPath() throws -> PeerUsageExchange.PublishedWire {
            try PeerUsageExchange.publishedWire(
                PeerUsageExchange.document(store: store, machineName: machineName, shareNames: shareNames, defaults: defaults,
                                           nameGate: nameGate))
        }
        lock.lock(); let asked = forced; forced = false; lock.unlock()
        let due = asked || recheckDue(now: now)
        // The launch's full build starts the schedule.
        lock.lock(); if lastFullCheck == nil { lastFullCheck = now }; lock.unlock()

        let assembly: Assembly
        do {
            assembly = try assemble(store: store, shareNames: shareNames, nameGate: nameGate, defaults: defaults, reuse: true)
        } catch {
            let fallback = error as? Fallback ?? Fallback(reason: "part_error", dropsParts: true)
            if fallback.dropsParts { parts = [:]; context = nil; needsFullCheck = true }
            count { $0.fallbacks += 1; $0.fallbackReasons[fallback.reason, default: 0] += 1 }
            guard due else { return try fullPath() }
            // Nothing cached was used: main's full path, fully checked, is
            // the re-check. Its result is recorded only once it was built.
            lock.lock(); lastFullCheck = now; lock.unlock()
            let wire = try fullPath()
            setResult(RecheckResult(at: now, parts: 0, differingParts: 0, documentDiffered: false, fullPathReason: fallback.reason))
            return wire.requiringFullCheck()
        }
        parts = assembly.parts.filter { $0.value.revision != nil }
        count { $0.partsBuilt += assembly.built; $0.partsReused += assembly.reused }

        if due {
            count { $0.rechecks += 1 }
            lock.lock(); lastFullCheck = now; lock.unlock()
            let oracle = try fullPath()
            let fresh = try? assemble(store: store, shareNames: shareNames, nameGate: nameGate, defaults: defaults, reuse: false)
            var differing = 0
            for (id, part) in assembly.parts {
                if let rebuilt = fresh?.parts[id], rebuilt.sameContent(part) { continue }
                differing += 1
            }
            let documentDiffered = assembly.bytes != oracle.bytes || fresh?.bytes != oracle.bytes
            setResult(RecheckResult(at: now, parts: assembly.parts.count, differingParts: differing,
                                    documentDiffered: documentDiffered, fullPathReason: nil))
            if differing > 0 || documentDiffered {
                count { $0.recheckDifferences += 1 }
                log("Usage history re-check: \(differing) of \(assembly.parts.count) peer usage parts differed"
                    + (documentDiffered ? ", and the document differed" : "") + "; rebuilt from the ledger")
                // Keep only parts proven by this very comparison.
                parts = (fresh?.bytes == oracle.bytes ? fresh?.parts ?? [:] : [:]).filter { $0.value.revision != nil }
                needsFullCheck = true
                return oracle.requiringFullCheck()
            }
            count { $0.splices += 1; $0.fullChecks += 1 }
            needsFullCheck = false
            return PeerUsageExchange.PublishedWire(spliced: assembly.bytes, factCount: assembly.factCount, prechecked: false)
        }
        count { $0.splices += 1 }
        if needsFullCheck {
            needsFullCheck = false
            count { $0.fullChecks += 1 }
            return PeerUsageExchange.PublishedWire(spliced: assembly.bytes, factCount: assembly.factCount, prechecked: false)
        }
        return PeerUsageExchange.PublishedWire(spliced: assembly.bytes, factCount: assembly.factCount, prechecked: true)
    }

    private func setResult(_ result: RecheckResult) {
        lock.lock(); lastResult = result; resultSerial += 1; lock.unlock()
    }

    // MARK: Assembly

    private func assemble(store: UsageLedgerStore, shareNames: Bool, nameGate: PeerUsageNameGate?, defaults: UserDefaults, reuse: Bool) throws -> Assembly {
        guard store.rollupsReadable(), let revision = try store.publicationContentRevision() else {
            throw Fallback(reason: "no_exact_revision", dropsParts: true)
        }
        guard let pinned = try store.metadataValue(forKey: UsageLedgerStore.localInstallationKey),
              let machine = try store.installationMachineID(pinned) else {
            throw Fallback(reason: "no_pinned_installation", dropsParts: true)
        }
        let schema = try store.schemaVersion()
        let current = Context(incarnation: Data(revision.split(separator: ":").dropLast().joined(separator: ":").utf8),
                              format: Data(UsageLedgerRollups.format.utf8), epoch: Data(UsageLedgerRollups.epoch.utf8),
                              installation: Data(pinned.utf8), shareNames: shareNames, nameGate: nameGate)
        let cache: [PartID: Part] = reuse && current == context ? parts : [:]
        if reuse, current != context {
            parts = [:]; context = current; needsFullCheck = true
        }
        let listing = try store.peerUsagePeriods(installationID: pinned)
        guard listing.reduce(0, { $0 + $1.rows }) <= PeerUsageExchange.maximumFacts else {
            throw Fallback(reason: "too_many_facts", dropsParts: false)
        }

        var kept: [PartID: Part] = [:]
        var read: [PartID: (facts: [UsageLedgerFact], revision: Int64?, rows: Int)] = [:]
        func load(_ id: PartID, revision: Int64?, rows: Int) throws {
            let facts = try store.peerUsageFacts(installationID: pinned, limit: PeerUsageExchange.maximumFacts,
                                                 period: (id.grain, id.period))
                .filter { !UsageLedgerMachineImport.isImportedEventID($0.sourceEventID) }
                .sorted { ($0.measurementSource, $0.periodGrain.rawValue, $0.sourceEventID)
                    < ($1.measurementSource, $1.periodGrain.rawValue, $1.sourceEventID) }
            read[id] = (facts, revision, rows)
        }
        for item in listing {
            if let part = cache[item.id], let revision = item.revision, part.revision == revision, part.rows == item.rows {
                kept[item.id] = part
            } else {
                try load(item.id, revision: item.revision, rows: item.rows)
            }
        }

        // Self-hosted prices, as `document()` resolves them: in wire order,
        // the last price for a (source, event) is the one kept.
        var selfHosted = kept.values.flatMap(\.selfHosted)
            + read.values.flatMap { $0.facts.filter { $0.billingClass == .localSelfHosted } }
        selfHosted.sort { ($0.measurementSource, $0.periodGrain.rawValue, $0.sourceEventID)
            < ($1.measurementSource, $1.periodGrain.rawValue, $1.sourceEventID) }
        var prices: [String: WirePrice] = [:]
        for fact in selfHosted {
            guard let price = try PeerUsageExchange.selfHostedPrice(fact, store: store, defaults: defaults) else { continue }
            prices[PeerUsageExchange.priceKey(fact)] = WirePrice(price)
        }
        // A kept part whose attached prices moved, byte for byte as the
        // encoder writes them, is read and encoded again.
        for (id, part) in kept where Self.attachments(part.entries, prices) != part.attached {
            kept[id] = nil
            try load(id, revision: part.revision, rows: part.rows)
        }

        let installationWire = PeerUsageExchange.pseudonym("installation", pinned)
        var all = kept
        for (id, item) in read {
            all[id] = try Self.build(id, item.facts, revision: item.revision, rows: item.rows, prices: prices,
                                     shareNames: shareNames, nameGate: nameGate, installation: installationWire)
        }
        SettledWork.shared.add(.peerUsagePartBuilds, read.count)

        // Wire order across parts, exactly `document()`'s sort. Equal keys
        // would leave main's order to its sort algorithm: never spliced.
        let list = Array(all.values)
        var order: [(part: Int, entry: Int)] = []
        order.reserveCapacity(list.reduce(0) { $0 + $1.entries.count })
        for (p, part) in list.enumerated() { for e in part.entries.indices { order.append((p, e)) } }
        func key(_ item: (part: Int, entry: Int)) -> (String, String, String) {
            let entry = list[item.part].entries[item.entry]
            return (entry.source, entry.grain, entry.event)
        }
        order.sort { key($0) < key($1) }
        for index in order.indices.dropFirst() where !(key(order[index - 1]) < key(order[index])) {
            throw Fallback(reason: "order_tie", dropsParts: false)
        }
        if let failed = list.first(where: { $0.failure != nil }) {
            throw Fallback(reason: "verdict_" + (failed.failure ?? "invalid"), dropsParts: false)
        }
        try Self.checkPriceRule(order.map { list[$0.part].entries[$0.entry] })

        // The header, encoded with no facts, checked as the decoder checks it.
        let zone = try store.metadataValue(forKey: UsageLedgerSchema.accountingZoneKey)
        let known = try store.localT3Sessions(pinned)
        var t3Sessions = Set<String>()
        if !known.isEmpty {
            for part in list { t3Sessions.formUnion(part.cliSessions.intersection(known)) }
        }
        var hermesProjects: PeerHermesProjects.Wire = [:]
        if shareNames, let nameGate {
            var eligible = Set<PeerHermesProjects.Session>()
            for part in list { eligible.formUnion(part.groupCandidates) }
            hermesProjects = try store.peerHermesProjects(installation: pinned, gate: nameGate, sessions: eligible)
        }
        let object = PeerUsageExchange.wireObject(installationID: pinned, machineID: machine, ledgerSchema: schema,
                                                  accountingZone: zone, pseudonymize: true, t3Sessions: t3Sessions,
                                                  hermesProjects: hermesProjects,
                                                  verifiedProjectNames: shareNames && nameGate != nil, facts: [])
        let header = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        // Sorted keys: `accountingZone` (#257) precedes `facts`. The empty
        // array is spliced where it is, once, as an object key.
        let marker = Data("\"facts\":[]".utf8)
        guard let slot = header.range(of: marker), slot.lowerBound > header.startIndex,
              [UInt8(ascii: "{"), UInt8(ascii: ",")].contains(header[header.index(before: slot.lowerBound)]),
              header.range(of: marker, in: slot.upperBound..<header.endIndex) == nil,
              let parsed = (try? JSONSerialization.jsonObject(with: header)) as? [String: Any] else {
            throw Fallback(reason: "header_shape", dropsParts: false)
        }
        do {
            _ = try PeerUsageExchange.checkedHeader(parsed, canonical: true)
        } catch {
            throw Fallback(reason: "verdict_header", dropsParts: false)
        }
        var json = Data()
        json.reserveCapacity(header.count + list.reduce(0) { $0 + $1.blob.count + $1.entries.count })
        json.append(header[..<slot.lowerBound])
        json.append(contentsOf: Data("\"facts\":[".utf8))
        for (index, item) in order.enumerated() {
            if index > 0 { json.append(UInt8(ascii: ",")) }
            let part = list[item.part]
            json.append(part.blob[part.entries[item.entry].range])
        }
        json.append(UInt8(ascii: "]"))
        json.append(header[slot.upperBound...])
        let bytes: Data
        do {
            bytes = try PeerUsageExchange.compressedWire(json)
        } catch {
            throw Fallback(reason: "too_large", dropsParts: false)
        }
        return Assembly(bytes: bytes, factCount: order.count, parts: all, built: read.count, reused: kept.count)
    }

    /// The prices a part's entries are encoded with under `prices`, as the
    /// exact bytes the encoder writes for each.
    static func attachments(_ entries: [Entry], _ prices: [String: WirePrice]) -> [Attachment] {
        guard !prices.isEmpty else { return [] }
        var out: [Attachment] = []
        for (index, entry) in entries.enumerated() {
            if let price = prices[entry.source + "|" + entry.event] { out.append(Attachment(index: index, bytes: price.bytes)) }
        }
        return out
    }

    /// One period's part: each fact encoded alone exactly as `encode`
    /// encodes it inside the array, and checked by the decoder's own
    /// per-fact function on those very bytes.
    static func build(_ id: PartID, _ facts: [UsageLedgerFact], revision: Int64?, rows: Int,
                      prices: [String: WirePrice], shareNames: Bool, nameGate: PeerUsageNameGate? = nil,
                      installation: String) throws -> Part {
        var blob = Data()
        var entries: [Entry] = []
        entries.reserveCapacity(facts.count)
        var attached: [Attachment] = []
        var failure: String?
        for fact in facts {
            let price = prices[PeerUsageExchange.priceKey(fact)]
            if let price { attached.append(Attachment(index: entries.count, bytes: price.bytes)) }
            let object = PeerUsageExchange.wireFact(fact, price: price?.resolution, pseudonymize: true, shareNames: shareNames,
                                                    nameGate: nameGate)
            let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            var verdict: PricedVerdict?
            do {
                if let checked = try PeerUsageExchange.checkedFact(try JSONSerialization.jsonObject(with: bytes),
                                                                   installation: installation, canonical: true) {
                    if checked.kept != nil || checked.sent != nil {
                        verdict = PricedVerdict(wireKey: checked.priceKey, kept: checked.kept, sent: checked.sent)
                    }
                } else {
                    failure = failure ?? "not_canonical_fact"
                }
            } catch PeerUsageExchange.ExchangeError.malformed(let reason) {
                failure = failure ?? reason
            } catch {
                failure = failure ?? "invalid"
            }
            let start = blob.count
            blob.append(bytes)
            entries.append(Entry(source: fact.measurementSource, grain: fact.periodGrain.rawValue, event: fact.sourceEventID,
                                 range: start..<blob.count, price: verdict))
        }
        return Part(id: id, revision: revision, rows: rows, blob: blob, entries: entries,
                    selfHosted: facts.filter { $0.billingClass == .localSelfHosted }, attached: attached, failure: failure,
                    cliSessions: CLISessionLauncher.sessions(in: facts),
                    groupCandidates: shareNames && nameGate != nil ? Set(facts.compactMap(PeerHermesProjects.Session.init)) : [])
    }

    /// The decoder's cross-fact price rule over the whole document: every
    /// fact was sent exactly the price a re-encode attaches to its wire
    /// (source, event), the kept one or none. Only facts whose event is a
    /// priced fact's event can share its wire key.
    static func checkPriceRule(_ entries: [Entry]) throws {
        let priced = entries.compactMap(\.price)
        guard !priced.isEmpty else { return }
        var kept: [String: SelfHostedModels.Resolution] = [:]
        for verdict in priced { if let price = verdict.kept { kept[verdict.wireKey] = price } }
        let events = Set(entries.filter { $0.price != nil }.map(\.event))
        for entry in entries where events.contains(entry.event) {
            let wireKey = entry.price?.wireKey
                ?? DashboardSafeLabel.label(entry.source, dimension: "source") + "|" + PeerUsageExchange.pseudonym("event", entry.event)
            guard entry.price?.sent == kept[wireKey] else {
                throw Fallback(reason: "verdict_not_canonical_price", dropsParts: false)
            }
        }
    }

    // MARK: Test seams

    /// Replaces one held part's bytes (tests of the re-check only).
    func plantForTesting(period: String, _ change: (Data) -> Data) {
        guard let (id, part) = parts.first(where: { $0.key.period == period }) else { return }
        parts[id] = Part(id: part.id, revision: part.revision, rows: part.rows, blob: change(part.blob), entries: part.entries,
                         selfHosted: part.selfHosted, attached: part.attached, failure: part.failure,
                         cliSessions: part.cliSessions, groupCandidates: part.groupCandidates)
    }

    /// Forgets every part, as a new process would.
    func dropForTesting() {
        parts = [:]; context = nil; needsFullCheck = true
    }

    /// Keeps the parts, but the next splice needs the full check (tests of
    /// a refused full check only).
    func requireFullCheckForTesting() {
        needsFullCheck = true
    }
}

extension HistoryRecheckResult {
    /// What `visualizer history recheck` answers for one re-check request:
    /// nil when the publication never reached the usage history.
    /// `published`: the shared file holds this re-check's bytes (written, or
    /// already equal); false when the history was unavailable or the
    /// publication failed. `reason`: why nothing was compared, else why the
    /// file could not be published, else nil.
    public init(_ result: PeerUsageFrozenDays.RecheckResult?) {
        guard let result else {
            self.init(checked: false, parts: 0, differingParts: 0, documentDiffered: false, published: false,
                      reason: "history_unavailable")
            return
        }
        let compared = result.fullPathReason == nil
        self.init(checked: compared, parts: result.parts, differingParts: result.differingParts,
                  documentDiffered: result.documentDiffered, published: result.publicationFailure == nil,
                  reason: compared ? result.publicationFailure : result.fullPathReason)
    }
}

extension UsageLedgerStore {
    /// #205: every period with facts of `installationID`, its row count and
    /// its C2 `local_rev` (nil without a state row), in the caller's snapshot.
    func peerUsagePeriods(installationID: String) throws
        -> [(id: PeerUsageFrozenDays.PartID, rows: Int, revision: Int64?)] {
        try withStatement(
            "SELECT g.grain, g.period, g.n, CASE g.grain WHEN 'day' THEN (SELECT s.local_rev FROM usage_day_state s WHERE s.day_key = g.period) "
                + "ELSE (SELECT s.local_rev FROM usage_week_state s WHERE s.week_key = g.period) END "
                + "FROM (SELECT period_grain AS grain, CASE period_grain WHEN 'day' THEN day_key ELSE week_key END AS period, count(*) AS n "
                + "FROM usage_fact WHERE installation_id = ? GROUP BY 1, 2) g ORDER BY 1, 2"
        ) { statement in
            try bind(statement, 1, installationID)
            var out: [(id: PeerUsageFrozenDays.PartID, rows: Int, revision: Int64?)] = []
            while try stepRow(statement) {
                guard let grain = columnText(statement, 0).flatMap(UsageLedgerPeriodGrain.init(rawValue:)),
                      let period = columnText(statement, 1), let rows = columnInt64(statement, 2) else {
                    throw PeerUsageFrozenDays.Fallback(reason: "unreadable_period", dropsParts: true)
                }
                // A part is keyed by its period's `String`: only ASCII keys
                // (every accounting-zone day and week key), whose `String`
                // equality is byte equality.
                guard period.utf8.allSatisfy({ $0 < 0x80 }) else {
                    throw PeerUsageFrozenDays.Fallback(reason: "unreadable_period", dropsParts: true)
                }
                out.append((PeerUsageFrozenDays.PartID(grain: grain, period: period), Int(rows), columnInt64(statement, 3)))
            }
            return out
        }
    }
}
