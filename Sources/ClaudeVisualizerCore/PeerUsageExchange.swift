#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Compression)
import Compression
#else
import CZlib
#endif
import Foundation

// MARK: - Sharing usage with the other Mac (s128, F-121)

/// The document two paired Visualizers exchange so each Mac's usage reports and
/// web history chart cover BOTH Macs, live, over the existing "Other Mac" link.
///
/// Each Mac publishes its OWN usage-ledger facts — its pinned installation only,
/// never a fact it imported (`peer-import-v1:` / `peer-history-v1:`), so two Macs importing each other
/// cannot echo — as `peer-usage.bin` beside `state.json`; its peer listener
/// (:8078, `PeerServingRules`) serves that file at `route`; the other Mac fetches
/// it on a slow cadence and imports it through the same machine-import path as a
/// dropped folder (`UsageLedgerMachineImport.plan(peerDocument:…)`), which
/// replaces that Mac's previous import as a whole and never adds to it.
///
/// Wire format: JSON (sorted keys, no timestamps of its own, so an unchanged
/// ledger encodes to identical bytes and its ETag stays put), compressed with
/// raw zlib. Decoding inflates under a hard output bound, then decodes PER FACT:
/// a fact this build cannot read or validate is skipped and counted, never fatal
/// — the two Macs are hand-installed and drift between builds is normal.
public enum PeerUsageExchange {
    public static let shareNamesDefaultsKey = "peerShareNames"
    public static let format = "visualizer-peer-usage-v2"
    /// #205: the header value of `projectNames` a publisher writes when
    /// every project name in the document passed its name gate: a
    /// repository it confirmed on its own disk (`PeerUsageNameGate`). A
    /// document without it (an older build) names folders nobody checked.
    public static let verifiedProjectNames = "repositories"
    /// Beside `state.json` in `~/Library/Application Support/visualizer`.
    /// Stable domain-separated pseudonyms preserve cross-Mac duplicate detection.
    /// These are correlatable hashes, not encryption or anonymous aggregates.
    public static func pseudonym(_ kind: String, _ raw: String) -> String {
        "pu2-" + lowercaseHex(SHA256.hash(data: Data(("visualizer-peer-v2|" + kind + "|" + raw).utf8)))
    }
    /// Two lowercase hex digits per byte, the text `%02x` formats. #150: one
    /// `String(format:)` per byte was most of the wire encode.
    static func lowercaseHex<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        let digits = Array("0123456789abcdef".utf8)
        var text: [UInt8] = []
        text.reserveCapacity(64)
        for byte in bytes { text.append(digits[Int(byte >> 4)]); text.append(digits[Int(byte & 0x0f)]) }
        return String(decoding: text, as: UTF8.self)
    }
    /// Strict opt-in display-label allowlist; never accept paths or controls.
    public static func safeName(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.count <= 100,
              value == value.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.contains("/"), !value.contains("\\"), !value.contains("~"),
              !value.hasPrefix("pu2-"),
              value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && !CharacterSet.illegalCharacters.contains($0) }) else { return nil }
        return value
    }

    public static let fileName = "peer-usage.bin"
    /// The peer listener's route for it.
    public static let route = "/api/usage-facts"
    /// Bounds: the compressed body on the wire, and what it may inflate to.
    public static let maximumCompressedBytes = 32 * 1024 * 1024
    public static let maximumDocumentBytes = 192 * 1024 * 1024
    public static let maximumFacts = UsageLedgerMachineImport.maximumFacts

    public struct Document: Equatable, Sendable {
        public let shareNames: Bool
        public let installationID: String
        public let machineID: String
        public let machineName: String?
        public let ledgerSchema: Int
        /// The sender's recorded ledger zone: its facts' day and week keys
        /// are labels in that zone. Nil when the sender did not say (1.5.37
        /// and older); its facts are then checked in this Mac's zone.
        public let accountingZone: String?
        public let facts: [UsageLedgerFact]
        public var selfHostedPrices: [String: SelfHostedModels.Resolution] = [:]
        /// Facts in the received document this build could not read (decode only).
        public let skippedFacts: Int
        /// The publishing machine's checks for shared display names.
        public var nameGate: PeerUsageNameGate?
        /// CLI sessions with an explicit T3 launch marker. On the wire
        /// these are only child pseudonyms already present in this document.
        var t3Sessions = Set<String>()
        var hermesProjects: PeerHermesProjects.Wire = [:]
        /// #205: the sender says its project names are confirmed repositories.
        public var verifiedProjectNames = false

        public init(
            installationID: String,
            machineID: String,
            machineName: String?,
            ledgerSchema: Int,
            facts: [UsageLedgerFact],
            skippedFacts: Int = 0,
            shareNames: Bool = false,
            accountingZone: String? = nil
        ) {
            self.shareNames = shareNames
            self.installationID = installationID
            self.machineID = machineID
            self.machineName = machineName
            self.ledgerSchema = ledgerSchema
            self.accountingZone = accountingZone
            self.facts = facts
            self.skippedFacts = skippedFacts
        }
    }

    public enum ExchangeError: Error, Equatable, Sendable {
        /// This ledger has no pinned installation yet: nothing provably its own.
        case noPinnedInstallation
        case tooLarge
        case malformed(String)
    }

    // MARK: Publishing side

    /// This Mac's own facts, read from its ledger. Only the pinned installation,
    /// and never an imported fact.
    public static func document(store: UsageLedgerStore, machineName: String?, shareNames: Bool = UserDefaults.standard.bool(forKey: PeerUsageExchange.shareNamesDefaultsKey), defaults: UserDefaults = .standard,
                                nameGate: PeerUsageNameGate? = nil) throws -> Document {
        guard let pinned = try store.metadataValue(forKey: UsageLedgerStore.localInstallationKey),
              let machine = try store.installationMachineID(pinned) else {
            throw ExchangeError.noPinnedInstallation
        }
        let facts = try store.peerUsageFacts(installationID: pinned, limit: maximumFacts)
            .filter { !UsageLedgerMachineImport.isImportedEventID($0.sourceEventID) }
            .sorted { ($0.measurementSource, $0.periodGrain.rawValue, $0.sourceEventID)
                < ($1.measurementSource, $1.periodGrain.rawValue, $1.sourceEventID) }
        var document = Document(
            installationID: pinned,
            machineID: machine,
            machineName: machineName.flatMap(UsageLedgerMachineImport.cleanLabel),
            ledgerSchema: try store.schemaVersion(),
            facts: facts,
            shareNames: shareNames,
            accountingZone: try store.metadataValue(forKey: UsageLedgerSchema.accountingZoneKey)
        )
        document.nameGate = nameGate
        document.verifiedProjectNames = shareNames && nameGate != nil
        if shareNames, let nameGate {
            document.hermesProjects = try store.peerHermesProjects(installation: pinned, gate: nameGate,
                sessions: Set(facts.compactMap(PeerHermesProjects.Session.init)))
        }
        document.t3Sessions = try store.localT3Sessions(pinned).intersection(CLISessionLauncher.sessions(in: facts))
        for fact in facts where fact.billingClass == .localSelfHosted {
            guard let price = try selfHostedPrice(fact, store: store, defaults: defaults) else { continue }
            document.selfHostedPrices[priceKey(fact)] = price
        }
        return document
    }

    /// The key `selfHostedPrices` is kept under: (source, event), whatever
    /// the grain, so the price is attached to every fact with that key.
    static func priceKey(_ fact: UsageLedgerFact) -> String {
        fact.measurementSource + "|" + fact.sourceEventID
    }

    /// A self-hosted fact's price as `document()` resolves it: the recorded
    /// route host and the current configuration, nil when either is absent.
    static func selfHostedPrice(_ fact: UsageLedgerFact, store: UsageLedgerStore, defaults: UserDefaults) throws -> SelfHostedModels.Resolution? {
        let key = SelfHostedModels.routeKey(installation: fact.installationID, profile: fact.profileID ?? "", session: fact.childSessionID ?? "", model: fact.model)
        guard let host = try store.metadataValue(forKey: key), let config = SelfHostedModels.configuration(host: host, model: fact.model, defaults: defaults) else { return nil }
        return SelfHostedModels.resolve(detectedModel: fact.model, configuration: config, counts: fact.counts)
    }

    /// Compressed wire bytes. Equal documents encode to equal bytes.
    public static func encode(_ document: Document) throws -> Data {
        try encode(document, pseudonymize: true)
    }

    /// Network serving re-encodes a decoded document so added disk fields cannot
    /// bypass the wire allowlist. Already-pseudonymized identities stay stable.
    public static func projectedWire(_ body: Data) throws -> Data {
        let document = try decode(body)
        guard document.skippedFacts == 0 else { throw ExchangeError.malformed("unreadable_fact") }
        return try encode(document, pseudonymize: false)
    }

    private static func encode(_ document: Document, pseudonymize: Bool) throws -> Data {
        let object = wireObject(installationID: document.installationID, machineID: document.machineID,
                                ledgerSchema: document.ledgerSchema, accountingZone: document.accountingZone,
                                pseudonymize: pseudonymize, t3Sessions: document.t3Sessions,
                                hermesProjects: document.shareNames ? document.hermesProjects : [:],
                                verifiedProjectNames: document.shareNames && document.verifiedProjectNames, facts: document.facts.map { fact -> [String: Any] in
            wireFact(fact, price: document.selfHostedPrices[priceKey(fact)], pseudonymize: pseudonymize, shareNames: document.shareNames,
                     nameGate: document.nameGate)
        })
        return try compressedWire(try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
    }

    /// The top-level wire object around `facts`. #205: the frozen-days
    /// assembler encodes it with no facts and splices its parts in.
    static func wireObject(installationID: String, machineID: String, ledgerSchema: Int, accountingZone: String?,
                           pseudonymize: Bool, t3Sessions: Set<String> = [],
                           hermesProjects: PeerHermesProjects.Wire = [:], verifiedProjectNames: Bool = false,
                           facts: [[String: Any]]) -> [String: Any] {
        func identity(_ kind: String, _ value: String) -> String {
            pseudonymize ? pseudonym(kind, value) : value
        }
        var object: [String: Any] = [
            "format": format,
            "installationID": identity("installation", installationID),
            "machineID": identity("machine", machineID),
            // v5/v6 add attribution only. Keep the measurement schema readable by
            // v4 peers, whose decoder deliberately ignores unknown fact keys.
            "ledgerSchema": min(ledgerSchema, 4),
            "facts": facts,
        ]
        object["machineName"] = "Other Mac"
        // #257: the zone the facts' day/week labels were made in. Older
        // receivers ignore unknown header keys (lenient decode).
        if let accountingZone { object["accountingZone"] = accountingZone }
        if !hermesProjects.isEmpty { object["hermesProjects"] = hermesProjects }
        // #205: older receivers ignore unknown header keys (lenient decode).
        if verifiedProjectNames { object["projectNames"] = Self.verifiedProjectNames }
        if !t3Sessions.isEmpty {
            object["t3Sessions"] = t3Sessions.map { identity("session", $0) }.sorted()
        }
        return object
    }

    /// One fact's wire object with the price kept for its (source, event).
    static func wireFact(_ fact: UsageLedgerFact, price: SelfHostedModels.Resolution?, pseudonymize: Bool, shareNames: Bool,
                         nameGate: PeerUsageNameGate? = nil) -> [String: Any] {
        var object = factObject(fact, pseudonymize: pseudonymize, shareNames: shareNames, nameGate: nameGate)
        if let price, let value = wirePrice(price) {
            object["selfHostedPrice"] = value
        }
        return object
    }

    /// The `selfHostedPrice` value `wireFact` writes for `price`.
    static func wirePrice(_ price: SelfHostedModels.Resolution) -> Any? {
        guard let data = try? JSONEncoder().encode(price) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    /// #205: the exact JSON bytes `encode` writes for `price` inside a fact
    /// (the same `JSONSerialization` writer, sorted keys), or empty when it
    /// writes none. String equality is not byte equality (`"Caf\u{00e9}" ==
    /// "Cafe\u{0301}"`), so a frozen part's price is compared by these bytes.
    static func wirePriceBytes(_ price: SelfHostedModels.Resolution) -> Data {
        guard let value = wirePrice(price),
              let bytes = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return Data() }
        return bytes
    }

    /// The document's JSON, bounded and compressed as the wire carries it.
    static func compressedWire(_ json: Data) throws -> Data {
        guard json.count <= maximumDocumentBytes else { throw ExchangeError.tooLarge }
        let compressed = try (json as NSData).compressed(using: .zlib) as Data
        guard compressed.count <= maximumCompressedBytes else { throw ExchangeError.tooLarge }
        return compressed
    }

    /// The HTTP entity tag of one published body.
    public static func entityTag(_ body: Data) -> String {
        entityTag(digest: UsageLedgerMachineImport.dataDigest(body))
    }

    /// The same tag from the body's SHA-256 hex digest, already computed.
    static func entityTag(digest: String) -> String {
        "\"\(digest.prefix(32))\""
    }

    /// Raw-zlib deflate, as `encode` compresses (tests and benchmarks build
    /// altered files with it).
    public static func deflateForTesting(_ json: Data) throws -> Data {
        try (json as NSData).compressed(using: .zlib) as Data
    }

    // MARK: Receiving side

    public static func decode(_ body: Data) throws -> Document {
        try decode(body, canonical: false)
    }

    /// The keys `encode` writes, at the top level and per fact. A header
    /// key in `optionalDocumentKeys` is absent when its value is unknown.
    static let documentKeys: Set<String> = ["accountingZone", "facts", "format", "installationID", "ledgerSchema", "machineID", "machineName", "t3Sessions", "hermesProjects", "projectNames"]
    static let optionalDocumentKeys: Set<String> = ["accountingZone", "t3Sessions", "hermesProjects", "projectNames"]
    static let factKeys: Set<String> = [
        "source", "event", "revision", "harness", "provider", "model", "billing", "quality", "grain",
        "sourceAt", "observedAt", "profile", "project", "profileName", "projectName", "parent", "child",
        "day", "week", "counts", "money", "selfHostedPrice",
    ]
    private static let countKeys = Set(UsageLedgerCounts().columns.map(\.name))
    private static let priceKeys: Set<String> = ["micros", "name", "provenance", "tokens"]
    private static let optionalStringKeys = ["profile", "project", "profileName", "projectName", "parent", "child", "day", "week"]

    /// `canonical` (C5, `PeerUsageVerifiedBytes`): every check of the lenient
    /// decode still runs, and on top of it every value the lenient decode would
    /// drop, skip or rewrite is refused, so a body that passes re-encodes
    /// (`projectedWire`) to the same JSON. Validation only: nothing is re-encoded.
    static func decode(_ body: Data, canonical: Bool) throws -> Document {
        if canonical { SettledWork.shared.add(.peerCanonicalDecodes) }
        guard body.count <= maximumCompressedBytes else { throw ExchangeError.tooLarge }
        let json = try inflate(body, limit: maximumDocumentBytes)
        guard let object = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else {
            throw ExchangeError.malformed("not_json")
        }
        let (installation, machine, schema, zone, rawFacts) = try checkedHeader(object, canonical: canonical)
        var facts: [UsageLedgerFact] = []
        facts.reserveCapacity(rawFacts.count)
        var skipped = 0
        var prices: [String: SelfHostedModels.Resolution] = [:]
        // Canonical only: each fact's price key and the price it was sent with.
        var sentPrices: [(key: String, price: SelfHostedModels.Resolution?)] = []
        // #257: each fact's day/week key is checked against its instant in
        // the SENDER's zone (its own labels), never re-keyed to this Mac's.
        // `checkedHeader` already refused a zone this build cannot use.
        try AccountingCalendar.withRecordedZone(zone) {
            for raw in rawFacts {
                guard let checked = try checkedFact(raw, installation: installation, canonical: canonical) else {
                    skipped += 1
                    continue
                }
                if let kept = checked.kept { prices[checked.priceKey] = kept }
                if canonical { sentPrices.append((checked.priceKey, checked.sent)) }
                facts.append(checked.fact)
            }
        }
        // A re-encode attaches the price kept for a (source, event) to EVERY
        // fact with that key, whatever its billing; a price that was dropped
        // is attached to none. So each fact must have been sent exactly that.
        if canonical {
            for sent in sentPrices where sent.price != prices[sent.key] {
                throw ExchangeError.malformed("not_canonical_price")
            }
        }
        var document = Document(
            installationID: installation,
            machineID: machine,
            machineName: (object["machineName"] as? String).flatMap(UsageLedgerMachineImport.cleanLabel),
            ledgerSchema: schema,
            facts: facts,
            skippedFacts: skipped,
            shareNames: true,
            accountingZone: zone
        )
        document.selfHostedPrices = prices
        document.verifiedProjectNames = object["projectNames"] as? String == Self.verifiedProjectNames
        if let raw = object["hermesProjects"] {
            document.hermesProjects = try PeerHermesProjects.decoded(raw, facts: facts, canonical: canonical)
        }
        if let sent = object["t3Sessions"] as? [String], sent.count <= rawFacts.count {
            document.t3Sessions = CLISessionLauncher.sessions(in: facts).intersection(sent)
            if canonical, sent != document.t3Sessions.sorted() {
                throw ExchangeError.malformed("not_canonical_launchers")
            }
        } else if canonical, object["t3Sessions"] != nil {
            throw ExchangeError.malformed("not_canonical_launchers")
        }
        return document
    }

    /// A `pu2-` pseudonym: the only identity the wire may carry.
    static func isOpaque(_ value: String) -> Bool {
        value.hasPrefix("pu2-") && value.count == 68 && value.dropFirst(4).allSatisfy { "0123456789abcdef".contains($0) }
    }

    /// The header checks of `decode`, in its order. #205: the frozen-days
    /// assembler runs them on its own header on every publish.
    static func checkedHeader(_ object: [String: Any], canonical: Bool) throws
        -> (installation: String, machine: String, schema: Int, zone: String?, rawFacts: [Any]) {
        guard object["format"] as? String == format else { throw ExchangeError.malformed("format") }
        guard let installation = object["installationID"] as? String,
              let machine = object["machineID"] as? String,
              let schema = object["ledgerSchema"] as? Int,
              let rawFacts = object["facts"] as? [Any] else {
            throw ExchangeError.malformed("header")
        }
        guard isOpaque(installation), isOpaque(machine), object["machineName"] as? String == "Other Mac" else {
            throw ExchangeError.malformed("private_identity")
        }
        try UsageLedgerFact.validateIdentifier(installation, field: "installation_id", required: true)
        try UsageLedgerFact.validateIdentifier(machine, field: "machine_id", required: true)
        guard rawFacts.count <= maximumFacts else { throw ExchangeError.tooLarge }
        // #257: a zone this build cannot compute keys in refuses the whole
        // document (never a partial import); an absent one means "not said".
        var zone: String?
        if let raw = object["accountingZone"] {
            guard let value = raw as? String, AccountingCalendar.isKnownZone(value) else {
                throw ExchangeError.malformed("accounting_zone")
            }
            zone = value
        }
        if canonical {
            if let raw = object["projectNames"] {
                guard raw as? String == verifiedProjectNames else { throw ExchangeError.malformed("not_canonical_project_names") }
            }
            if let raw = object["t3Sessions"] {
                guard let ids = raw as? [String], !ids.isEmpty, ids.count <= maximumFacts, ids.allSatisfy(isOpaque) else {
                    throw ExchangeError.malformed("not_canonical_launchers")
                }
            }
            if let raw = object["hermesProjects"] {
                guard let wire = raw as? PeerHermesProjects.Wire, !wire.isEmpty, wire.count <= maximumFacts,
                      wire.allSatisfy({ key, names in
                          let ids = key.split(separator: ".", omittingEmptySubsequences: false)
                          return ids.count == 2 && ids.allSatisfy { isOpaque(String($0)) } && PeerHermesProjects.valid(names)
                      }) else { throw ExchangeError.malformed("not_canonical_hermes_projects") }
            }
            let keys = Set(object.keys)
            guard keys.isSubset(of: documentKeys), documentKeys.subtracting(optionalDocumentKeys).isSubset(of: keys),
                  schema <= 4 else { throw ExchangeError.malformed("not_canonical_header") }
        }
        return (installation, machine, schema, zone, rawFacts)
    }

    /// One fact that passed `checkedFact`.
    struct CheckedFact {
        let fact: UsageLedgerFact
        /// (wire source, wire event): what the cross-fact price rule compares.
        let priceKey: String
        /// The price the lenient decode keeps for `priceKey`, if any.
        let kept: SelfHostedModels.Resolution?
        /// Canonical only: the price the fact was sent with, if any.
        let sent: SelfHostedModels.Resolution?
    }

    /// The per-fact checks of `decode`, in its order; nil is a fact the
    /// lenient decode skips (canonical refuses it instead). #205: the
    /// frozen-days part build runs this same function on each fact's own
    /// JSON, so a part's verdict is the decoder's verdict for that fact.
    /// The cross-fact price rule needs every fact and runs on the whole.
    static func checkedFact(_ raw: Any, installation: String, canonical: Bool) throws -> CheckedFact? {
        guard let entry = raw as? [String: Any], let fact = fact(entry, installationID: installation) else {
            if canonical { throw ExchangeError.malformed("not_canonical_fact") }
            return nil
        }
        guard isOpaque(fact.sourceEventID),
              [fact.profileID, fact.projectID, fact.parentSessionID, fact.childSessionID].compactMap({ $0 }).allSatisfy(isOpaque),
              DashboardSafeLabel.allows(fact.measurementSource), DashboardSafeLabel.allows(fact.provider),
              DashboardSafeLabel.allows(fact.model), fact.pricingSnapshotID == nil else {
            throw ExchangeError.malformed("private_fact")
        }
        let priceKey = fact.measurementSource + "|" + fact.sourceEventID
        var kept: SelfHostedModels.Resolution?
        if fact.billingClass == .localSelfHosted, let raw = entry["selfHostedPrice"],
           let data = try? JSONSerialization.data(withJSONObject: raw),
           let price = try? JSONDecoder().decode(SelfHostedModels.Resolution.self, from: data),
           DashboardSafeLabel.allows(price.name), SelfHostedModels.safeModel(price.name),
           ["catalogue", "your price", "no price"].contains(price.provenance),
           price.micros >= 0, price.micros < 9_000_000_000_000_000, price.tokens >= 0,
           price.tokens == SelfHostedModels.canonicalTokens(fact.counts), (price.provenance != "no price" || price.micros == 0) {
            kept = price
        }
        var sent: SelfHostedModels.Resolution?
        if canonical {
            guard isCanonical(entry, fact: fact) else { throw ExchangeError.malformed("not_canonical_fact") }
            if let raw = entry["selfHostedPrice"] {
                guard let data = try? JSONSerialization.data(withJSONObject: raw),
                      let price = try? JSONDecoder().decode(SelfHostedModels.Resolution.self, from: data) else {
                    throw ExchangeError.malformed("not_canonical_price")
                }
                sent = price
            }
        }
        return CheckedFact(fact: fact, priceKey: priceKey, kept: kept, sent: sent)
    }

    // MARK: Fact wire shape

    /// Canonical decode only: `entry` is exactly what `factObject` writes for
    /// the decoded `fact` (plus its kept price). Only keys `encode` writes;
    /// every optional string was read as sent (`UsageLedgerFact.init` moves a
    /// non-Hermes `profile` to `project`, `fact(_:)` drops unsafe names and
    /// moves a non-Hermes `profileName`); every count and money entry was read;
    /// and a sent price has exactly the four keys `JSONEncoder` writes (which
    /// price each fact re-encodes with is checked after the loop).
    private static func isCanonical(_ entry: [String: Any], fact: UsageLedgerFact) -> Bool {
        guard Set(entry.keys).isSubset(of: factKeys) else { return false }
        for key in optionalStringKeys where entry[key] != nil {
            guard entry[key] as? String != nil else { return false }
        }
        guard entry["profile"] as? String == fact.profileID, entry["project"] as? String == fact.projectID,
              entry["parent"] as? String == fact.parentSessionID, entry["child"] as? String == fact.childSessionID,
              entry["day"] as? String == fact.dayKey, entry["week"] as? String == fact.weekKey,
              entry["profileName"] as? String == fact.profileName,
              entry["projectName"] as? String == fact.projectName else { return false }
        guard let counts = entry["counts"] as? [String: Any], Set(counts.keys).isSubset(of: countKeys),
              fact.counts.columns.filter({ $0.value != nil }).count == counts.count else { return false }
        if let raw = entry["money"] {
            guard let money = raw as? [String: Any], !money.isEmpty, money.count == fact.money.count else { return false }
        }
        if let raw = entry["selfHostedPrice"] {
            guard let price = raw as? [String: Any], Set(price.keys) == priceKeys else { return false }
        }
        return true
    }

    private static func factObject(_ fact: UsageLedgerFact, pseudonymize: Bool, shareNames: Bool,
                                   nameGate: PeerUsageNameGate?) -> [String: Any] {
        func identity(_ kind: String, _ value: String) -> String {
            pseudonymize ? pseudonym(kind, value) : value
        }
        var object: [String: Any] = [
            "source": DashboardSafeLabel.label(fact.measurementSource, dimension: "source"),
            "event": identity("event", fact.sourceEventID),
            "revision": fact.sourceRevision,
            "harness": fact.harness.rawValue,
            "provider": DashboardSafeLabel.label(fact.provider, dimension: "provider"),
            "model": DashboardSafeLabel.label(fact.model, dimension: "model"),
            "billing": fact.billingClass.rawValue,
            "quality": fact.quality.rawValue,
            "grain": fact.periodGrain.rawValue,
            "sourceAt": fact.sourceAtMs,
            "observedAt": fact.observedAtMs,
        ]
        if let value = fact.profileID { object["profile"] = identity("profile", value) }
        if let value = fact.projectID { object["project"] = identity("project", value) }
        if shareNames, let gate = nameGate {
            if let name = gate.profile(pseudonymize ? fact.profileID : fact.profileName, harness: fact.harness) { object["profileName"] = name }
            if let name = gate.project(pseudonymize ? fact.projectID : fact.projectName) { object["projectName"] = name }
        } else if shareNames {
            if let name = safeName(pseudonymize ? fact.profileID : fact.profileName) { object["profileName"] = name }
            if let name = safeName(pseudonymize ? fact.projectID : fact.projectName) { object["projectName"] = name }
        }
        if let value = fact.parentSessionID { object["parent"] = identity("session", value) }
        if let value = fact.childSessionID { object["child"] = identity("session", value) }
        if let value = fact.dayKey { object["day"] = value }
        if let value = fact.weekKey { object["week"] = value }
        // Pricing snapshot identities are local; attached amounts are sufficient.
        var counts: [String: Any] = [:]
        for column in fact.counts.columns {
            if let value = column.value { counts[column.name] = value }
        }
        object["counts"] = counts
        var money: [String: Any] = [:]
        for row in fact.money { money[row.kind.rawValue] = row.amount.value }
        if !money.isEmpty { object["money"] = money }
        return object
    }

    private static func fact(_ object: [String: Any], installationID: String) -> UsageLedgerFact? {
        func int(_ value: Any?) -> Int64? {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let double = number.doubleValue
            guard double.rounded() == double, abs(double) < 9.0e15 else { return nil }
            return number.int64Value
        }
        guard let source = object["source"] as? String,
              let event = object["event"] as? String,
              let revision = int(object["revision"]),
              let harness = (object["harness"] as? String).flatMap(UsageHarness.init(rawValue:)),
              let provider = object["provider"] as? String,
              let model = object["model"] as? String,
              let billing = (object["billing"] as? String).flatMap(BillingClass.init(rawValue:)),
              let quality = (object["quality"] as? String).flatMap(MeasurementQuality.init(rawValue:)),
              let grain = (object["grain"] as? String).flatMap(UsageLedgerPeriodGrain.init(rawValue:)),
              let sourceAt = int(object["sourceAt"]),
              let observedAt = int(object["observedAt"]) else { return nil }
        let rawCounts = object["counts"] as? [String: Any] ?? [:]
        let counts = UsageLedgerCounts(
            totalTokens: int(rawCounts["total_tokens"]),
            inputTokens: int(rawCounts["input_tokens"]),
            cacheReadTokens: int(rawCounts["cache_read_tokens"]),
            cacheWriteTokens: int(rawCounts["cache_write_tokens"]),
            outputTokens: int(rawCounts["output_tokens"]),
            reasoningTokens: int(rawCounts["reasoning_tokens"]),
            apiCallCount: int(rawCounts["api_call_count"]),
            toolCallCount: int(rawCounts["tool_call_count"]),
            activeMilliseconds: int(rawCounts["active_milliseconds"])
        )
        var money: [UsageLedgerMoneyAmount] = []
        for (key, value) in object["money"] as? [String: Any] ?? [:] {
            // An unknown money kind is a newer build's; the fact keeps the rest.
            guard let kind = MoneyKind(rawValue: key), MoneyKind.factAttachableKinds.contains(kind),
                  let micros = int(value), let amount = try? MicroUSD(micros) else { continue }
            money.append(UsageLedgerMoneyAmount(kind: kind, amount: amount))
        }
        var fact = UsageLedgerFact(
            installationID: installationID,
            measurementSource: source,
            sourceEventID: event,
            sourceRevision: revision,
            harness: harness,
            profileID: object["profile"] as? String,
            projectID: object["project"] as? String,
            parentSessionID: object["parent"] as? String,
            childSessionID: object["child"] as? String,
            provider: provider,
            model: model,
            billingClass: billing,
            quality: quality,
            periodGrain: grain,
            dayKey: object["day"] as? String,
            weekKey: object["week"] as? String,
            counts: counts,
            money: money.sorted { $0.kind.rawValue < $1.kind.rawValue },
            pricingSnapshotID: object["snapshot"] as? String,
            sourceAtMs: sourceAt,
            observedAtMs: observedAt
        )
        fact.profileName = harness == .hermes ? safeName(object["profileName"] as? String) : nil
        fact.projectName = safeName(object["projectName"] as? String)
            ?? (harness != .hermes ? safeName(object["profileName"] as? String) : nil)
        guard (try? fact.validate()) != nil else { return nil }
        return fact
    }

    // MARK: Bounded inflate

    /// The bounded inflate, for the regression runner.
    public static func inflateForTesting(_ data: Data, limit: Int) throws -> Data {
        try inflate(data, limit: limit)
    }

    /// Raw-zlib inflate that stops the moment the output would pass `limit`, so
    /// a small hostile body cannot expand into gigabytes.
    static func inflate(_ data: Data, limit: Int) throws -> Data {
        guard !data.isEmpty else { throw ExchangeError.malformed("empty") }
        #if !canImport(Compression)
        // Linux: the same raw-zlib inflate and the same bound, over system zlib.
        do {
            return try LinuxZlib.inflateRaw(data, limit: limit)
        } catch LinuxZlib.Failure.setup {
            throw ExchangeError.malformed("inflate_init")
        } catch LinuxZlib.Failure.tooLarge {
            throw ExchangeError.tooLarge
        } catch LinuxZlib.Failure.truncated {
            throw ExchangeError.malformed("truncated")
        } catch {
            throw ExchangeError.malformed("inflate")
        }
        #else
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw ExchangeError.malformed("inflate_init")
        }
        defer { compression_stream_destroy(stream) }
        let bufferSize = 256 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        var output = Data()
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { throw ExchangeError.malformed("empty") }
            stream.pointee.src_ptr = base
            stream.pointee.src_size = raw.count
            while true {
                stream.pointee.dst_ptr = buffer
                stream.pointee.dst_size = bufferSize
                let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = bufferSize - stream.pointee.dst_size
                if produced > 0 {
                    guard output.count + produced <= limit else { throw ExchangeError.tooLarge }
                    output.append(buffer, count: produced)
                }
                switch status {
                case COMPRESSION_STATUS_END:
                    return
                case COMPRESSION_STATUS_OK:
                    // No progress with no input left means a truncated stream.
                    if produced == 0 && stream.pointee.src_size == 0 { throw ExchangeError.malformed("truncated") }
                default:
                    throw ExchangeError.malformed("inflate")
                }
            }
        }
        return output
        #endif
    }
}

// MARK: - Importing a received document

extension PeerUsageExchange {
    public enum ImportResult: Equatable, Sendable {
        /// The other Mac's usage replaced its previous import.
        /// `skippedFacts` (#257): facts in the document this Mac could not
        /// read or validate, so a smaller count never looks like plain success.
        case imported(factCount: Int, label: String, skippedFacts: Int = 0)
        /// Same content as the current import: nothing written.
        case unchanged(label: String)
        /// Not imported, with a short reason token.
        case refused(String)
    }

    /// Whether the names of one kind (projects or profiles) came with the
    /// usage that has an id of that kind. It says what arrived, never why: a
    /// missing name can be the sender's setting or its privacy checks.
    public enum NameArrival: Equatable, Sendable {
        case received, partlyReceived, noneReceived

        /// Nil when no usage has an id of this kind, so no name was expected.
        init?(named: Int, of total: Int) {
            guard total > 0 else { return nil }
            self = named == 0 ? .noneReceived : named == total ? .received : .partlyReceived
        }
    }

    /// One import's result plus what the validated document held, for the
    /// machine's page in Settings. Counts and states only: no name, id or
    /// address leaves the import.
    public struct ImportReceipt: Equatable, Sendable {
        public let result: ImportResult
        /// Nil when no usage names a project (or the import was refused).
        public let projectNames: NameArrival?
        /// Nil when no usage names a profile (or the import was refused).
        public let profileNames: NameArrival?
        /// Records this Mac could not read. Also set for an unchanged
        /// document, whose `ImportResult` has no count.
        public let skippedFacts: Int

        public init(result: ImportResult, projectNames: NameArrival? = nil, profileNames: NameArrival? = nil,
                    skippedFacts: Int = 0) {
            self.result = result
            self.projectNames = projectNames
            self.profileNames = profileNames
            self.skippedFacts = skippedFacts
        }

        init(result: ImportResult, document: Document) {
            let groups = document.hermesProjects.count
            var projects = (named: groups, total: groups), profiles = (named: 0, total: 0)
            for fact in document.facts {
                if fact.projectID != nil {
                    projects.total += 1
                    if fact.projectName != nil { projects.named += 1 }
                }
                if fact.profileID != nil {
                    profiles.total += 1
                    if fact.profileName != nil { profiles.named += 1 }
                }
            }
            self.init(result: result,
                      projectNames: NameArrival(named: projects.named, of: projects.total),
                      profileNames: NameArrival(named: profiles.named, of: profiles.total),
                      skippedFacts: document.skippedFacts)
        }

        public static func refused(_ reason: String) -> ImportReceipt { ImportReceipt(result: .refused(reason)) }
    }

    /// `importReceipt` for callers that need only the result.
    public static func importDocument(
        body: Data,
        store: UsageLedgerStore,
        localMachineID: String,
        nowMs: Int64,
        machineLabel: String? = nil,
        source: UsageLedgerMachineImport.Source? = nil
    ) -> ImportResult {
        importReceipt(body: body, store: store, localMachineID: localMachineID, nowMs: nowMs,
                      machineLabel: machineLabel, source: source).result
    }

    /// Decodes, plans and commits one received body in this Mac's ledger —
    /// the same replace-never-add machine import as a dropped folder, marked
    /// live so that machine's dropped folder is skipped from then on.
    ///
    /// `machineLabel` (#94): this Mac's name for the sending machine, if any
    /// (see `UsageLedgerMachineImport.plan(peerDocument:…)`).
    ///
    /// `source` (#138, PR #219 round 2): which of this Mac's connections
    /// delivered the body (the first machine or an added one). It is recorded
    /// with the import, on every successful import (also an unchanged one),
    /// and names the first machine's rows (`PeerMachineNaming.importedNames`).
    /// A refused or failed import records nothing; nil records nothing (the
    /// app always says which connection it is).
    public static func importReceipt(
        body: Data,
        store: UsageLedgerStore,
        localMachineID: String,
        nowMs: Int64,
        machineLabel: String? = nil,
        source: UsageLedgerMachineImport.Source? = nil
    ) -> ImportReceipt {
        let document: Document
        do {
            document = try decode(body)
        } catch ExchangeError.malformed("format") {
            return .refused("peer_version_mismatch_update_both_macs")
        } catch ExchangeError.malformed("accounting_zone") {
            NSLog("Usage sharing: refused that machine's usage: it names a time zone this Mac cannot use")
            return .refused("peer_accounting_zone_unknown")
        } catch ExchangeError.tooLarge {
            return .refused("too_large")
        } catch {
            return .refused("unreadable")
        }
        do {
            let plan = try UsageLedgerMachineImport.plan(
                peerDocument: document, store: store, localMachineID: localMachineID, machineLabel: machineLabel
            )
            let result = try store.importMachinePlan(plan, importedAtMs: nowMs, live: true, source: source)
            var metadata: [(String, String)] = []
            var priced: [UsageLedgerFact] = []
            for fact in document.facts where fact.billingClass == .localSelfHosted {
                let imported = UsageLedgerMachineImport.rekey(fact, installationID: plan.installationID)
                let key = SelfHostedModels.peerKey(installation: imported.installationID, source: imported.measurementSource, event: imported.sourceEventID)
                let price = document.selfHostedPrices[fact.measurementSource + "|" + fact.sourceEventID]
                let value = try price.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) } ?? "{}"
                if try store.metadataValue(forKey: key) != value { metadata.append((key, value)); priced.append(imported) }
            }
            if !metadata.isEmpty {
                // #177 C2: each imported price moves exactly its fact's day
                // or week, in the same transaction, and is then explained.
                try store.inTransaction {
                    try store.explainSelfHostedWrites {
                        try store.commitRebuild(.init(metadata: metadata))
                        for fact in priced {
                            try store.markFacts(installation: fact.installationID, source: fact.measurementSource, event: fact.sourceEventID)
                        }
                    }
                }
            }
            if document.skippedFacts > 0 {
                NSLog("Usage sharing: %ld of that machine's usage entries could not be read or validated and were not imported",
                      document.skippedFacts)
            }
            switch result {
            case .unchanged:
                if !metadata.isEmpty {
                    return ImportReceipt(result: .imported(factCount: plan.facts.count, label: plan.label,
                                                           skippedFacts: document.skippedFacts), document: document)
                }
                return ImportReceipt(result: .unchanged(label: plan.label), document: document)
            case .imported(_, _, let count):
                return ImportReceipt(result: .imported(factCount: count, label: plan.label,
                                                       skippedFacts: document.skippedFacts), document: document)
            }
        } catch let refusal as UsageLedgerMachineImport.Refusal {
            return .refused(UsageLedgerMachineImport.token(refusal))
        } catch {
            return .refused("import_failed")
        }
    }
}
