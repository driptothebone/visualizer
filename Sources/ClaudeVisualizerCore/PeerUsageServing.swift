import Foundation

// MARK: - Serving peer-usage.bin without re-projecting unchanged bytes (#177 C5)
//
// Before C5 the Other Mac listener ran `PeerUsageExchange.projectedWire`
// (bounded inflate, JSON, per-fact checks, re-encode, deflate) on every stat
// change of `peer-usage.bin`: ~1.5 s on the collector's ledger, ~3 s on the
// Mac. Most changes are a publisher writing bytes it already built, or the
// same bytes with a new modification time.
//
// One rule (docs/design/incremental-usage-model.md, 4.2): file bytes are served
// as they are ONLY when their SHA-256 is the hash of bytes known to equal a
// projection result. A hash of an INPUT never lets the input's bytes out: a
// file with the same bytes as an earlier input still holds whatever the
// projection removed, so a repeated input is answered with the remembered
// OUTPUT bytes.

extension PeerUsageExchange {
    /// `encode(document)` bytes, typed. Only `publishedWire(_:)` and the
    /// #205 frozen-days assembler (`PeerUsageFrozenDays`, byte-identical to
    /// it) make one, so a publisher can offer `PeerUsageVerifiedBytes`
    /// nothing else: not a file it read back, not bytes from another process.
    public struct PublishedWire: Equatable, Sendable {
        public let bytes: Data
        /// Facts in the document the bytes were encoded from.
        public let factCount: Int
        /// #205: how registration checks these bytes (see `Check`).
        let check: Check
        /// #205: spliced by `PeerUsageFrozenDays` from its parts (false:
        /// main's own encode of the whole document).
        let spliced: Bool

        /// #205: what `PeerUsageVerifiedBytes.register` runs on these bytes.
        enum Check: Equatable, Sendable {
            /// Main's rule: the canonical decode once per new digest; a known
            /// digest is answered without checking again.
            case perDigest
            /// The full canonical decode and compare, now, before any fast
            /// return (a known digest, an equal file on disk). The frozen
            /// days ask for it on the first splice after a full build (every
            /// launch, every new publisher) and on every re-check.
            case full
            /// Set only by `PeerUsageFrozenDays` when this process spliced
            /// the bytes from parts whose every fact passed the decoder's own
            /// per-fact check (`checkedFact`, canonical), and the header
            /// checks and the cross-fact price rule passed on the whole, after
            /// a full check of those parts. Registration then skips the
            /// inflate + full canonical decode (see the table).
            case prechecked
        }

        /// Registration skips the full canonical decode.
        var prechecked: Bool { check == .prechecked }
        /// Registration runs the full canonical decode before any fast return.
        public var requiresFullCheck: Bool { check == .full }

        fileprivate init(bytes: Data, factCount: Int) {
            self.bytes = bytes
            self.factCount = factCount
            self.check = .perDigest
            self.spliced = false
        }

        /// The frozen-days assembler's bytes. Not prechecked: the full check.
        init(spliced bytes: Data, factCount: Int, prechecked: Bool) {
            self.bytes = bytes
            self.factCount = factCount
            self.check = prechecked ? .prechecked : .full
            self.spliced = true
        }

        /// Main's bytes, registered by the full check (a re-check's oracle).
        func requiringFullCheck() -> PublishedWire {
            PublishedWire(bytes: bytes, factCount: factCount, check: .full, spliced: spliced)
        }

        private init(bytes: Data, factCount: Int, check: Check, spliced: Bool) {
            self.bytes = bytes
            self.factCount = factCount
            self.check = check
            self.spliced = spliced
        }
    }

    /// The publisher's bytes: exactly `encode(document)`, plus what
    /// registration needs to check them.
    public static func publishedWire(_ document: Document) throws -> PublishedWire {
        PublishedWire(bytes: try encode(document), factCount: document.facts.count)
    }
}

/// The output hashes this process may serve as they are: SHA-256 of bytes
/// known to equal a projection result. The last `capacity` entries, newest
/// kept. Entries come from two places only:
///
/// (a) a projection this process ran (`PeerUsageServing`): `projectedWire`
///     returned `out`, so `sha256(out)` is registered;
/// (b) an in-process publisher (the Mac's `UsageHistoryPublisher.publishPeerUsage`,
///     the collector's `CollectorUsageLedger.publish`), through `register(_:)`,
///     under the registration rule below.
///
/// Registration rule. `encode` alone is not the decoder's validation
/// contract, so a publisher's bytes are registered only when every check of
/// `PeerUsageExchange.decode` either holds by construction of `document()` +
/// `encode` or is run here. Checks without a construction guarantee are not
/// skipped: registration runs the decoder in canonical mode (validation only,
/// no re-encode) once per new publication, on the publisher's lane.
///
/// | `decode` check | Guarantee from `document()` + `encode` | Registration |
/// | --- | --- | --- |
/// | body ≤ 32 MiB | `encode` throws `tooLarge` above | byte bound re-checked here |
/// | inflate ≤ 192 MiB, valid raw zlib | `encode` throws above; compressor output | inflated again (canonical decode) |
/// | top level is a JSON object | `JSONSerialization` of a dictionary | runs |
/// | `format` is v2 | constant | runs |
/// | header types (ids `String`, `ledgerSchema` `Int`, `facts` array) | written with those types | runs; canonical also needs exactly `encode`'s keys and schema ≤ 4 |
/// | ids opaque (`pu2-` + 64 hex), `validateIdentifier` | `pseudonym()` | runs |
/// | `machineName == "Other Mac"` | constant | runs |
/// | facts ≤ `maximumFacts` | `document()` only (`allFacts(limit:)`); a built `Document` has no bound | `factCount` bound here, and runs |
/// | per fact: types, enums, integers below 9e15, `validate()`; else SKIPPED | enums by raw value only; `Int64` unbounded; `encode` never validates | canonical: a fact that would be skipped is refused |
/// | launcher and Hermes group headers | matched to published sessions, with group names behind the name gate | canonical: matching CLI sessions and named Hermes profiles only, sorted approved labels |
/// | event, profile, project, session ids opaque | `pseudonym()` | runs (throws) |
/// | source, provider, model allowed labels | `DashboardSafeLabel.label`; a model fallback label is not proven allowed | runs (throws) |
/// | no `snapshot` (pricing id) | `encode` never writes it | runs; canonical refuses the key |
/// | `selfHostedPrice` checks; else DROPPED | the name comes from settings, not proven safe | canonical: every fact carries exactly the price a re-encode attaches to its (source, event), the kept one or none, with its four keys |
/// | names through `safeName`; non-Hermes `profileName` MOVED to `projectName` | `encode` writes `safeName` values, but a non-Hermes fact's name is still moved | canonical: every optional string reads back as sent |
/// | counts: integers below 9e15; else read as unknown (DROPPED) | `Int64` unbounded | canonical: every count read |
/// | money: attachable kinds, valid amounts; else DROPPED | `Document` facts are not validated | canonical: every money entry read, never an empty object |
/// | unknown keys ignored (DROPPED) | `factObject` writes a fixed key set | canonical: only `encode`'s keys |
///
/// #205 (its design check): bytes the frozen-days assembler spliced
/// (`PublishedWire.prechecked`) skip the inflate and the full canonical
/// decode. Each of their facts already passed the decoder's own per-fact
/// function (`PeerUsageExchange.checkedFact`, canonical) on its own JSON
/// bytes when its part was built. The optional session headers are made
/// from the same parts' eligible session sets and current name gate;
/// the header checks (`checkedHeader`) and
/// the cross-fact price rule ran on this whole document; the byte and fact
/// bounds above run here every time; and "inflated again" holds by
/// construction (this process's deflate of JSON it spliced itself). A part
/// with a failed verdict is never spliced: that cycle publishes main's bytes,
/// registered through the full decode as before. The first splice after a
/// full build and every re-check are not prechecked either: they carry
/// `PublishedWire.Check.full`, which runs the full canonical decode and
/// compare before the known-digest return, and the publishers register them
/// before their equal-file return (`PeerUsageFrozenDays.registerFullCheck`).
///
/// What the decoder cannot see holds by construction: integers are written
/// as integers, keys sorted, the same `JSONSerialization` writes both sides,
/// and the same build's deflate turns equal JSON into equal bytes. So a body
/// that passes is byte-identical to `projectedWire(body)` (pinned by the
/// randomized property test in `PeerUsageVerifiedServingTests`).
public final class PeerUsageVerifiedBytes: @unchecked Sendable {
    public static let shared = PeerUsageVerifiedBytes()
    public static let capacity = 4

    public enum Registration: Equatable, Sendable {
        case registered
        /// Already an output hash; nothing was checked again.
        case alreadyRegistered
        /// Not registered, with the reason token. The listener then projects
        /// the file as before.
        case refused(String)
    }

    private let lock = NSLock()
    /// Oldest first.
    private var digests: [String] = []
    let maximumBytes: Int
    let maximumFacts: Int

    public convenience init() {
        self.init(maximumBytes: PeerUsageExchange.maximumCompressedBytes, maximumFacts: PeerUsageExchange.maximumFacts)
    }

    /// Smaller bounds, for the bound tests.
    init(maximumBytes: Int, maximumFacts: Int) {
        self.maximumBytes = maximumBytes
        self.maximumFacts = maximumFacts
    }

    /// Whether `digest` (SHA-256 hex) is a verified output hash.
    public func contains(_ digest: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return digests.contains(digest)
    }

    /// The publisher's path (b). Call it before writing the bytes, on the
    /// publisher's lane: the canonical decode runs here, once per new body.
    @discardableResult
    public func register(_ wire: PeerUsageExchange.PublishedWire) -> Registration {
        let digest = UsageLedgerMachineImport.dataDigest(wire.bytes)
        // #205: the full check is read first. It runs even when the digest
        // is already known, and a refusal also forgets the digest.
        let full = wire.check == .full
        if !full, contains(digest) { return .alreadyRegistered }
        func refused(_ reason: String) -> Registration {
            if full { remove(digest) }
            return .refused(reason)
        }
        guard wire.bytes.count <= maximumBytes, wire.factCount <= maximumFacts else { return refused("too_large") }
        // #205: every decoder check already ran on these bytes' parts and
        // header (`PeerUsageFrozenDays`); the bounds above run every time.
        if wire.check == .prechecked {
            SettledWork.shared.add(.peerRegistrationPrechecks)
            insert(digest)
            return .registered
        }
        SettledWork.shared.add(.peerRegistrationChecks)
        let document: PeerUsageExchange.Document
        do {
            document = try PeerUsageExchange.decode(wire.bytes, canonical: true)
        } catch PeerUsageExchange.ExchangeError.malformed(let reason) {
            return refused(reason)
        } catch PeerUsageExchange.ExchangeError.tooLarge {
            return refused("too_large")
        } catch {
            return refused("invalid")
        }
        guard document.facts.count == wire.factCount, document.skippedFacts == 0 else { return refused("not_canonical_fact") }
        insert(digest)
        return .registered
    }

    private func remove(_ digest: String) {
        lock.lock(); defer { lock.unlock() }
        digests.removeAll { $0 == digest }
    }

    /// Path (a): `digest` is the hash of bytes `projectedWire` returned in
    /// this process. Only `PeerUsageServing` calls it.
    func registerProjection(digest: String) {
        insert(digest)
    }

    private func insert(_ digest: String) {
        lock.lock(); defer { lock.unlock() }
        digests.removeAll { $0 == digest }
        digests.append(digest)
        if digests.count > Self.capacity { digests.removeFirst(digests.count - Self.capacity) }
    }
}

/// What the Other Mac listener serves for one read of `peer-usage.bin`. On
/// each stat change the listener reads the file and calls `prepare`:
///
/// 1. `sha256(file)` is a verified output hash: the file IS projection
///    output; its bytes are served.
/// 2. `sha256(file)` is a remembered input: the remembered output bytes and
///    ETag are served, never the file's bytes (it may be an unprojected input).
/// 3. Otherwise (launch, bytes this process did not produce, an evicted
///    entry): `projectedWire` runs once; its output is served, remembered
///    for this input, and registered as an output hash.
///
/// The ETag is always `entityTag(served bytes)`, so a repeated input gets the
/// first response's bytes and ETag. An input that cannot be projected is
/// remembered too (the last one), so a stat-only change of a bad file does
/// not project it again; the listener keeps serving its last good copy.
public final class PeerUsageServing: @unchecked Sendable {
    public static let memoCapacity = 2

    public enum Source: String, Equatable, Sendable {
        case verifiedFile, rememberedInput, projection
    }

    public struct Prepared: Equatable, Sendable {
        public let wire: Data
        public let tag: String
        public let source: Source
        /// SHA-256 hex of the file bytes this answer is for.
        public let inputDigest: String
    }

    /// Work done so far (tests and benchmarks).
    public struct Counts: Equatable, Sendable {
        public var projections = 0
        public var verifiedFiles = 0
        public var rememberedInputs = 0
        public var failedProjections = 0
        public var rememberedFailures = 0
    }

    public let verifiedBytes: PeerUsageVerifiedBytes
    private let lock = NSLock()
    /// input digest → output, oldest first.
    private var memo: [(input: String, wire: Data, tag: String)] = []
    private var failedInput: String?
    private var work = Counts()

    public init(verifiedBytes: PeerUsageVerifiedBytes = .shared) {
        self.verifiedBytes = verifiedBytes
    }

    public var counts: Counts {
        lock.lock(); defer { lock.unlock() }
        return work
    }

    /// The bytes and ETag to serve for `raw`, or nil when `raw` cannot be
    /// projected (the caller keeps what it serves now).
    public func prepare(_ raw: Data) -> Prepared? {
        let digest = UsageLedgerMachineImport.dataDigest(raw)
        if verifiedBytes.contains(digest) {
            lock.lock(); work.verifiedFiles += 1; lock.unlock()
            return Prepared(wire: raw, tag: PeerUsageExchange.entityTag(digest: digest), source: .verifiedFile, inputDigest: digest)
        }
        lock.lock()
        if let index = memo.firstIndex(where: { $0.input == digest }) {
            let hit = memo.remove(at: index)
            memo.append(hit)
            work.rememberedInputs += 1
            lock.unlock()
            return Prepared(wire: hit.wire, tag: hit.tag, source: .rememberedInput, inputDigest: digest)
        }
        if failedInput == digest {
            work.rememberedFailures += 1
            lock.unlock()
            return nil
        }
        work.projections += 1
        lock.unlock()
        SettledWork.shared.add(.usageProjections)
        guard let out = try? PeerUsageExchange.projectedWire(raw) else {
            lock.lock(); failedInput = digest; work.failedProjections += 1; lock.unlock()
            return nil
        }
        let outDigest = UsageLedgerMachineImport.dataDigest(out)
        let tag = PeerUsageExchange.entityTag(digest: outDigest)
        verifiedBytes.registerProjection(digest: outDigest)
        lock.lock()
        memo.removeAll { $0.input == digest }
        memo.append((digest, out, tag))
        if memo.count > Self.memoCapacity { memo.removeFirst(memo.count - Self.memoCapacity) }
        lock.unlock()
        return Prepared(wire: out, tag: tag, source: .projection, inputDigest: digest)
    }
}
