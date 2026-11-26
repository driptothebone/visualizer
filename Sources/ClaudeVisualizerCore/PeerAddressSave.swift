import Foundation

// MARK: - One machine, listed once (#222)

/// Settings › Other machines never lists the same machine twice (#222). Saving a machine's addresses — Settings' **Save**, the first
/// machine's address fields, `visualizer peer address [--machine]` and
/// `settings set network.other-mac.{lan,tailscale}-address` — goes through
/// `check`, and a refusal saves nothing.
///
/// Two rules, in this order:
/// 1. **Same address** (no network): a new address that another row already
///    has (`addressKey`: host and port normalised). Rows that are switched off
///    count, since they are still in the list.
/// 2. **Same machine under another address** (at Save only): the usage
///    document's wire `installationID`, a `pu2-` pseudonym that every address
///    of one machine serves alike. The new address is asked for it right away;
///    only switched-on rows take part: another row's comes from the identity
///    remembered from its current addresses, and a switched-on row with none
///    is asked by the Save itself, at that row's current addresses (a
///    background poll that is running changes nothing). A switched-off row is
///    neither asked nor matched by identity. A new address that can't be
///    reached, or serves no usage document (an older build, nothing published
///    yet, a key this Mac doesn't have), gives no identity: the save is kept,
///    since nothing says it is the same machine.
///
/// Every identity carries the address that answered (`PeerAddressIdentity`).
/// After all answers are in, the verdict is made on the list as it is then
/// (`verdict`, in the save owner's step that applies the save): an identity
/// counts only while that row is still switched on and the address that
/// answered is still one of its addresses. An answer that no longer matches
/// is thrown away, so that row is unknown, and unknown keeps the save. There
/// is no second network round.
///
/// Nothing runs after Save: no row is flagged on later contact, and a
/// duplicate saved before this rule existed is left as it is.
public enum PeerAddressSave {
    /// One machine already in the list, as the check sees it.
    public struct ListedMachine: Equatable, Sendable {
        /// Its connection id (`PeerConnectionList.primaryID` for the first).
        public let id: String
        /// Its name as this Mac shows it (`PeerStateClient.displayLabel`).
        public let name: String
        public let lanAddress: String
        public let tailscaleAddress: String
        /// Its **View this machine** switch (the first machine: Other machines).
        public let enabled: Bool
        /// The identity remembered for its current addresses in this run (a
        /// usage poll, or an earlier Save), nil when none was read yet.
        public var identity: PeerAddressIdentity?

        public init(id: String, name: String, lanAddress: String, tailscaleAddress: String, enabled: Bool,
                    identity: PeerAddressIdentity?) {
            self.id = id
            self.name = name
            self.lanAddress = lanAddress
            self.tailscaleAddress = tailscaleAddress
            self.enabled = enabled
            self.identity = identity
        }

        /// The addresses this machine is dialled at, LAN first.
        public var addresses: [String] { [lanAddress, tailscaleAddress] }

        /// Its remembered identity, while it still describes this row: read
        /// at exactly these addresses, from one of them.
        public var knownIdentity: PeerAddressIdentity? {
            identity?.remembered(lan: lanAddress, tailscale: tailscaleAddress).flatMap { counts($0, for: self) ? $0 : nil }
        }
    }

    /// What the Save's own requests gave, before the verdict.
    public struct Evidence: Equatable, Sendable {
        /// The new addresses' identity, nil when none answered with one.
        public var added: PeerAddressIdentity?
        /// What the Save asked of other rows (by connection id), each tagged
        /// with the address that answered and the row's addresses then.
        public var listed: [String: PeerAddressIdentity]

        public init(added: PeerAddressIdentity? = nil, listed: [String: PeerAddressIdentity] = [:]) {
            self.added = added
            self.listed = listed
        }
    }

    /// What one save would store.
    public struct Request: Equatable, Sendable {
        public let connectionID: String
        /// The row's addresses after the save (trimmed, as the client stores them).
        public let lanAddress: String
        public let tailscaleAddress: String
        /// The non-empty addresses the save adds (they differ from what the row
        /// has now), LAN first. Only these are checked: an address the row
        /// already had, or one being cleared, can't add a machine.
        public let added: [String]
    }

    public enum Verdict: Equatable, Sendable {
        /// Save it. `identity` is the new address's identity when it gave one,
        /// tagged with the address that answered and the row's new addresses.
        case save(identity: PeerAddressIdentity?)
        /// Nothing is saved: the machine is already in the list as `holderID`.
        case refused(holderID: String, message: String)
    }

    /// The save of `lan`/`tailscale` (nil keeps that address) on a row that
    /// has `currentLAN`/`currentTailscale` now; nil when it changes nothing.
    public static func request(connectionID: String, currentLAN: String, currentTailscale: String,
                               lan: String?, tailscale: String?) -> Request? {
        let newLAN = lan.map(trimmed) ?? currentLAN
        let newTailscale = tailscale.map(trimmed) ?? currentTailscale
        guard newLAN != currentLAN || newTailscale != currentTailscale else { return nil }
        let added = [(newLAN, currentLAN), (newTailscale, currentTailscale)]
            .filter { !$0.0.isEmpty && $0.0 != $0.1 }.map(\.0)
        return Request(connectionID: connectionID, lanAddress: newLAN, tailscaleAddress: newTailscale, added: added)
    }

    /// Same trim as `PeerStateClient.setAddress`/`setLANAddress`.
    static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The text a refused save shows, in Settings and from the CLI.
    public static func refusalMessage(_ holder: ListedMachine) -> String {
        PeerMachineNaming.alreadyListedText(name: holder.name)
    }

    /// Rule 1: the first OTHER row (list order) that already has one of the
    /// request's new addresses.
    public static func addressHolder(_ request: Request, in list: [ListedMachine]) -> ListedMachine? {
        let wanted = Set(request.added.compactMap(addressKey))
        guard !wanted.isEmpty else { return nil }
        return list.first { machine in
            machine.id != request.connectionID && machine.addresses.contains { addressKey($0).map(wanted.contains) ?? false }
        }
    }

    /// An identity counts for `machine` only while the address that answered
    /// is still one of the row's addresses (normalised as `addressKey`).
    public static func counts(_ identity: PeerAddressIdentity, for machine: ListedMachine) -> Bool {
        guard let answered = addressKey(identity.answeredAddress) else { return false }
        return machine.addresses.contains { addressKey($0) == answered }
    }

    /// Rule 2: the first OTHER row (list order) known to be `installation`:
    /// by the identity remembered for its current addresses, or by what the
    /// Save asked of it (`listed`), each only while it still counts for that
    /// row. Only a row that is switched on in `list` counts (PR #226 round 2):
    /// a row switched off before or during the Save is not dialled and its
    /// identity, remembered or just read, is not used. The off-row exception
    /// is rule 1's alone (`addressHolder`). A row that left the list counts
    /// for nothing.
    public static func identityHolder(_ installation: String, excluding connectionID: String,
                                      in list: [ListedMachine],
                                      listed: [String: PeerAddressIdentity] = [:]) -> ListedMachine? {
        list.first { machine in
            guard machine.id != connectionID, machine.enabled else { return false }
            let answers = [machine.knownIdentity, listed[machine.id].flatMap { counts($0, for: machine) ? $0 : nil }]
            return answers.contains { $0?.installation == installation }
        }
    }

    /// The network part of the Save check: the new addresses' identity, then
    /// (only when they gave one) every other switched-on row with no
    /// remembered identity, asked at its current addresses, all at once.
    /// Nothing is decided here: the verdict is `verdict`, on the list as it
    /// is after these answers. A same-address refusal asks nothing.
    /// `probeAdded` asks the new addresses (in order); `probeListed` asks one
    /// listed row at the addresses it is given with. A switched-off row is
    /// never dialled.
    @MainActor
    public static func gather(
        _ request: Request,
        list: () -> [ListedMachine],
        probeAdded: @escaping @MainActor @Sendable ([String]) async -> PeerAddressIdentity.Answer?,
        probeListed: @escaping @MainActor @Sendable (ListedMachine) async -> PeerAddressIdentity.Answer?
    ) async -> Evidence {
        guard addressHolder(request, in: list()) == nil, !request.added.isEmpty,
              let answer = await probeAdded(request.added) else { return Evidence() }
        let added = PeerAddressIdentity(answer, lanAddress: request.lanAddress, tailscaleAddress: request.tailscaleAddress)
        // Rows whose identity is not known for their current addresses,
        // switched on, with an address to dial. A poll of theirs that is
        // running is not waited for and not a reason to skip them.
        let unknown = list().filter {
            $0.id != request.connectionID && $0.knownIdentity == nil && $0.enabled
                && !PeerRules.addressCandidates(lan: $0.lanAddress, tailscale: $0.tailscaleAddress).isEmpty
        }
        var listed: [String: PeerAddressIdentity] = [:]
        await withTaskGroup(of: (ListedMachine, PeerAddressIdentity.Answer?).self) { group in
            for machine in unknown {
                group.addTask { (machine, await probeListed(machine)) }
            }
            for await (machine, answer) in group {
                if let answer {
                    listed[machine.id] = PeerAddressIdentity(answer, lanAddress: machine.lanAddress,
                                                             tailscaleAddress: machine.tailscaleAddress)
                }
            }
        }
        return Evidence(added: added, listed: listed)
    }

    /// The verdict, on `list` as it is NOW: call it in the same step that
    /// applies the save (after every network answer), never on a list read
    /// before the network. Same address first; then the new address's
    /// identity against every other row's, an answer counting only while the
    /// address that gave it is still one of that row's addresses.
    public static func verdict(_ request: Request, evidence: Evidence, list: [ListedMachine]) -> Verdict {
        if let holder = addressHolder(request, in: list) {
            return .refused(holderID: holder.id, message: refusalMessage(holder))
        }
        guard let added = evidence.added else { return .save(identity: nil) }
        if let holder = identityHolder(added.installation, excluding: request.connectionID, in: list,
                                       listed: evidence.listed) {
            return .refused(holderID: holder.id, message: refusalMessage(holder))
        }
        return .save(identity: added)
    }

    /// `gather`, then `verdict` on the list read again right after it.
    @MainActor
    public static func check(
        _ request: Request,
        list: () -> [ListedMachine],
        probeAdded: @escaping @MainActor @Sendable ([String]) async -> PeerAddressIdentity.Answer?,
        probeListed: @escaping @MainActor @Sendable (ListedMachine) async -> PeerAddressIdentity.Answer?
    ) async -> Verdict {
        let evidence = await gather(request, list: list, probeAdded: probeAdded, probeListed: probeListed)
        return verdict(request, evidence: evidence, list: list())
    }

    // MARK: Address key

    /// One address as the same-address rule compares it, nil for an address
    /// the app would not dial (empty or invalid). Host lowercased, `[]` and a
    /// trailing dot stripped, IPv6 in one canonical form. Port: a bare
    /// address, `:8078` and `:8077` are the same (a bare address dials those
    /// two, `PeerRules.portCandidates`); any other explicit port is its own.
    public static func addressKey(_ raw: String) -> String? {
        var text = trimmed(raw).lowercased()
        if text.hasPrefix("http://") { text.removeFirst("http://".count) }
        if text.hasSuffix("/") { text.removeLast() }
        var host: String
        var port: String?
        let bracketed = text.hasPrefix("[")
        if bracketed {
            guard let close = text.firstIndex(of: "]") else { return nil }
            host = String(text[text.index(after: text.startIndex)..<close])
            let rest = text[text.index(after: close)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":") else { return nil }
                port = String(rest.dropFirst())
            }
        } else if text.filter({ $0 == ":" }).count == 1, let colon = text.firstIndex(of: ":") {
            host = String(text[..<colon])
            port = String(text[text.index(after: colon)...])
        } else {
            host = text
        }
        host = host.removingPercentEncoding ?? host
        if host.hasSuffix(".") { host.removeLast() }
        let isIPv6 = host.contains(":")
        // Only an address the app would dial has a key (same spelling, less
        // a trailing dot): an unbracketed IPv6 address is not dialled.
        let dialled = (bracketed ? "[" + host + "]" : host) + (port.map { ":" + $0 } ?? "")
        guard PeerRules.stateURL(forPeerAddress: dialled) != nil else { return nil }
        let portNumber = port.flatMap { Int($0) }
        if port != nil && portNumber == nil { return nil }
        let portPart = portNumber.map { [PeerRules.appStatePort, PeerRules.legacyDashboardPort].contains($0) ? "" : ":\($0)" } ?? ""
        if isIPv6 {
            guard let canonical = canonicalIPv6(host) else { return nil }
            return "[" + canonical + "]" + portPart
        }
        return host + portPart
    }

    /// Eight hex groups without leading zeros, plus a zone if any
    /// (`fd7a:0:0:0:0:0:0:1`), from any spelling `::`, leading zeros or an
    /// IPv4 tail produce.
    static func canonicalIPv6(_ text: String) -> String? {
        var address = text
        var zone = ""
        if let percent = address.firstIndex(of: "%") {
            zone = String(address[percent...])
            address = String(address[..<percent])
        }
        let halves = address.components(separatedBy: "::")
        guard halves.count <= 2 else { return nil }
        func groups(_ part: String, last: Bool) -> [UInt16]? {
            guard !part.isEmpty else { return [] }
            let pieces = part.split(separator: ":", omittingEmptySubsequences: false)
            var out: [UInt16] = []
            for (index, piece) in pieces.enumerated() {
                if last, index == pieces.count - 1, piece.contains(".") {
                    let octets = piece.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
                    guard octets.count == 4 else { return nil }
                    out.append(UInt16(octets[0]) << 8 | UInt16(octets[1]))
                    out.append(UInt16(octets[2]) << 8 | UInt16(octets[3]))
                    continue
                }
                guard (1...4).contains(piece.count), let value = UInt16(piece, radix: 16) else { return nil }
                out.append(value)
            }
            return out
        }
        guard let head = groups(halves[0], last: halves.count == 1) else { return nil }
        var all = head
        if halves.count == 2 {
            guard let tail = groups(halves[1], last: true), head.count + tail.count <= 7 else { return nil }
            all = head + Array(repeating: 0, count: 8 - head.count - tail.count) + tail
        }
        guard all.count == 8 else { return nil }
        return all.map { String($0, radix: 16) }.joined(separator: ":") + zone
    }
}

// MARK: - The identity a usage document carries (#222)

extension PeerUsageExchange {
    /// The wire `installationID` of one usage document as it arrives (the
    /// bytes a peer serves at `route`), nil when the body is not one this Mac
    /// would import. The header is checked exactly as the import checks it
    /// (`checkedHeader`); no fact is read and nothing is written.
    public static func installationIdentity(_ body: Data) -> String? {
        guard body.count <= maximumCompressedBytes,
              let json = try? inflate(body, limit: maximumDocumentBytes),
              let object = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any],
              let header = try? checkedHeader(object, canonical: false) else { return nil }
        return header.installation
    }
}
