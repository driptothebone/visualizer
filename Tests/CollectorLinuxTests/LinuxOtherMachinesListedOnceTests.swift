import XCTest
import Foundation
@testable import ClaudeVisualizerCore

/// #222: Settings › Other machines never lists the same
/// machine twice. Saving a row's addresses is refused, with nothing saved,
/// when another row already has the address or (asked at Save) the new
/// address answers as a machine already listed. Core-only, so the rule and
/// the whole Save check run here; the app's wiring
/// (`PeerConnections.saveAddresses`) only feeds it. (Named to sort after
/// `LinuxCompat*`.)
final class LinuxOtherMachinesListedOnceTests: XCTestCase {
    private typealias Machine = PeerAddressSave.ListedMachine
    /// What the probes saw, and the list they may change (probes are
    /// `@Sendable`, so they can't mutate a captured local).
    @MainActor private final class Box {
        var asked: [String] = []
        var askedAddresses: [[String]] = []
        var list: [PeerAddressSave.ListedMachine] = []
    }
    private let studio = "pu2-" + String(repeating: "a", count: 64)
    private let laptop = "pu2-" + String(repeating: "b", count: 64)

    /// `installation`: remembered from the row's first address, at exactly
    /// these addresses (as a usage poll leaves it).
    private func machine(_ id: String, _ name: String, lan: String = "", tailscale: String = "", enabled: Bool = true,
                         installation: String? = nil) -> Machine {
        Machine(id: id, name: name, lanAddress: lan, tailscaleAddress: tailscale, enabled: enabled,
                identity: installation.map {
                    PeerAddressIdentity(answer($0, lan.isEmpty ? tailscale : lan), lanAddress: lan, tailscaleAddress: tailscale)
                })
    }

    private func answer(_ installation: String, _ address: String) -> PeerAddressIdentity.Answer {
        PeerAddressIdentity.Answer(installation: installation, address: address)
    }

    private func request(_ id: String, lan: String? = nil, tailscale: String? = nil,
                         currentLAN: String = "", currentTailscale: String = "") throws -> PeerAddressSave.Request {
        try XCTUnwrap(PeerAddressSave.request(connectionID: id, currentLAN: currentLAN, currentTailscale: currentTailscale,
                                              lan: lan, tailscale: tailscale))
    }

    // MARK: - Same address (no network)

    func testTheAddressKeyNormalisesCaseBracketsTrailingDotAndTheTwoDefaultPorts() {
        let key = PeerAddressSave.addressKey
        XCTAssertNotNil(key("100.64.0.42"))
        for spelling in ["100.64.0.42:8078", "100.64.0.42:8077", " http://100.64.0.42/ ", "HTTP://100.64.0.42:8078",
                         "100.64.0.42."] {
            XCTAssertEqual(key(spelling), key("100.64.0.42"), spelling)
        }
        XCTAssertNotEqual(key("100.64.0.42:9000"), key("100.64.0.42"), "any other explicit port is its own address")
        XCTAssertEqual(key("100.64.0.42:9000"), key("http://100.64.0.42:9000/"))
        XCTAssertNotEqual(key("100.64.0.42"), key("100.64.0.43"))

        let ipv6 = key("[fd7a:115c:a1e0::1]")
        XCTAssertNotNil(ipv6)
        for spelling in ["[FD7A:115C:A1E0::1]", "[fd7a:115c:a1e0:0:0:0:0:1]", "[fd7a:115c:a1e0:0000::0001]:8078",
                         "[fd7a:115c:a1e0::1]:8077", "http://[fd7a:115c:a1e0::0:1]/"] {
            XCTAssertEqual(key(spelling), ipv6, spelling)
        }
        XCTAssertNotEqual(key("[fd7a:115c:a1e0::2]"), ipv6)
        XCTAssertEqual(PeerAddressSave.canonicalIPv6("::ffff:192.168.1.20"), "0:0:0:0:0:ffff:c0a8:114",
                       "an IPv4 tail is two groups")
        XCTAssertNil(PeerAddressSave.canonicalIPv6("fd7a::1::2"))
        XCTAssertNil(PeerAddressSave.canonicalIPv6("1:2:3:4:5:6:7:8:9"))

        // Only an address the app would dial has a key.
        for undialled in ["", "   ", "studio.local", "8.8.8.8", "100.64.0.042", "100.64.0.42:0", "user@100.64.0.42"] {
            XCTAssertNil(key(undialled), undialled)
        }
        for address in ["fd7a:115c:a1e0::1", "[fd7a:115c:a1e0::1]", "192.168.1.20", "192.168.1.20:8078"] {
            XCTAssertEqual(key(address) != nil, PeerRules.stateURL(forPeerAddress: address) != nil,
                           "the key follows what the app dials: \(address)")
        }
    }

    func testOnlyTheAddressesASaveAddsAreChecked() throws {
        XCTAssertNil(PeerAddressSave.request(connectionID: "primary", currentLAN: "192.168.1.20", currentTailscale: "",
                                             lan: " 192.168.1.20 ", tailscale: nil), "same values (trimmed): nothing to save")
        let cleared = try request("primary", lan: "", currentLAN: "192.168.1.20", currentTailscale: "100.64.0.42")
        XCTAssertEqual(cleared.added, [], "clearing an address adds no machine")
        XCTAssertEqual(cleared.tailscaleAddress, "100.64.0.42", "nil keeps the other address")
        let lanOnly = try request("m0123456789ab", lan: "192.168.1.30", currentLAN: "192.168.1.20", currentTailscale: "100.64.0.42")
        XCTAssertEqual(lanOnly.added, ["192.168.1.30"], "the address the row already had is not re-checked")
        XCTAssertEqual(try request("m0123456789ab", lan: "192.168.1.30", tailscale: "100.64.0.42").added,
                       ["192.168.1.30", "100.64.0.42"], "LAN first")
    }

    @MainActor
    func testTheSameAddressIsRefusedBeforeAnyNetworkEvenForASwitchedOffRow() async throws {
        let list = [machine("primary", "Studio", lan: "192.168.1.20"),
                    machine("m0123456789ab", "Laptop", tailscale: "100.64.0.42", enabled: false)]
        for (address, holder, message) in [("192.168.1.20:8078", "primary", "Studio is already in the list"),
                                           ("100.64.0.42.", "m0123456789ab", "Laptop is already in the list")] {
            let verdict = await PeerAddressSave.check(
                try request("m00000000000c", tailscale: address), list: { list },
                probeAdded: { _ in XCTFail("no network for the address rule"); return nil },
                probeListed: { _ in XCTFail("no network for the address rule"); return nil })
            XCTAssertEqual(verdict, .refused(holderID: holder, message: message), address)
        }
        // The row's own address never refuses its own save.
        let own = await PeerAddressSave.check(
            try request("primary", tailscale: "100.64.0.50", currentLAN: "192.168.1.20"), list: { list },
            probeAdded: { _ in nil }, probeListed: { _ in nil })
        XCTAssertEqual(own, .save(identity: nil))
        XCTAssertEqual(PeerMachineNaming.alreadyListedText(name: "Other Mac"), "Other machine is already in the list",
                       "an unnamed machine reads as Other machine, never the wire label")
    }

    // MARK: - Same machine under another address (asked at Save)

    @MainActor
    func testTheSameMachineUnderItsOtherAddressIsRefusedAtSave() async throws {
        let (studio, laptop) = (self.studio, self.laptop)
        let list = [machine("primary", "Studio", tailscale: "100.64.0.42", installation: studio),
                    machine("m0123456789ab", "Laptop", tailscale: "100.64.0.43", installation: laptop)]
        let box = Box()
        let studioAtLAN = answer(studio, "192.168.1.20")
        let verdict = await PeerAddressSave.check(
            try request("m00000000000c", lan: "192.168.1.20", tailscale: "100.64.0.44"), list: { list },
            probeAdded: { addresses in box.askedAddresses.append(addresses); return studioAtLAN },
            probeListed: { _ in XCTFail("every other row's identity is known"); return nil })
        XCTAssertEqual(verdict, .refused(holderID: "primary", message: "Studio is already in the list"))
        XCTAssertEqual(box.askedAddresses, [["192.168.1.20", "100.64.0.44"]], "the new addresses are asked once, LAN first")

        let another = answer("pu2-" + String(repeating: "c", count: 64), "192.168.1.21")
        let other = await PeerAddressSave.check(
            try request("m00000000000c", lan: "192.168.1.21"), list: { list },
            probeAdded: { _ in another }, probeListed: { _ in nil })
        XCTAssertEqual(other, .save(identity: PeerAddressIdentity(another, lanAddress: "192.168.1.21", tailscaleAddress: "")),
                       "another machine is saved, with the identity it gave and the addresses it gave it at")
    }

    @MainActor
    func testARowWithNoKnownIdentityIsAskedOnceAndASwitchedOffRowNever() async throws {
        let (studio, laptop) = (self.studio, self.laptop)
        let list = [machine("primary", "Studio", tailscale: "100.64.0.42"),
                    machine("m0123456789ab", "Laptop", tailscale: "100.64.0.43", enabled: false),
                    machine("m0123456789ac", "Box")]
        let box = Box()
        let (studioAtLAN, studioListed) = (answer(studio, "192.168.1.20"), answer(studio, "100.64.0.42"))
        let verdict = await PeerAddressSave.check(
            try request("m00000000000c", lan: "192.168.1.20"), list: { list },
            probeAdded: { _ in studioAtLAN },
            probeListed: { machine in box.asked.append(machine.id); return machine.id == "primary" ? studioListed : nil })
        XCTAssertEqual(verdict, .refused(holderID: "primary", message: "Studio is already in the list"))
        XCTAssertEqual(box.asked, ["primary"], "an off row and a row without an address are not dialled")

        // PR #226 round 2: an off row whose identity is known from earlier is
        // not used either (only the same-address rule counts off rows).
        let offKnown = [machine("m0123456789ab", "Laptop", tailscale: "100.64.0.43", enabled: false, installation: laptop)]
        XCTAssertNotNil(offKnown[0].knownIdentity, "remembered for its current addresses")
        let laptopAtLAN = answer(laptop, "192.168.1.20")
        let saved = await PeerAddressSave.check(
            try request("m00000000000c", lan: "192.168.1.20"), list: { offKnown },
            probeAdded: { _ in laptopAtLAN }, probeListed: { _ in XCTFail("an off row is not dialled"); return nil })
        XCTAssertEqual(saved, .save(identity: PeerAddressIdentity(laptopAtLAN, lanAddress: "192.168.1.20", tailscaleAddress: "")))
    }

    @MainActor
    func testAnUnreachableAddressOrOneWithNoIdentityKeepsTheSave() async throws {
        let list = [machine("primary", "Studio", tailscale: "100.64.0.42")]
        let box = Box()
        let studioListed = answer(studio, "100.64.0.42")
        let verdict = await PeerAddressSave.check(
            try request("m00000000000c", lan: "192.168.1.20"), list: { list },
            probeAdded: { _ in nil }, probeListed: { machine in box.asked.append(machine.id); return studioListed })
        XCTAssertEqual(verdict, .save(identity: nil), "we can't know it is the same machine: the save is kept")
        XCTAssertEqual(box.asked, [], "no identity from the new address: nobody else is dialled")
    }

    // MARK: - Identities tied to the addresses that gave them (PR #226 round 1)

    /// The reviewer's repro 1, at the rule: a listed row with nothing
    /// remembered for its current addresses (its first poll still running,
    /// or memory from addresses it had before) is asked by the Save itself,
    /// and its answer refuses.
    @MainActor
    func testARowWithNothingRememberedForItsCurrentAddressesIsAskedAndRefuses() async throws {
        let studio = self.studio
        // Remembered while the row had another Tailscale address: not its identity now.
        let stale = PeerAddressIdentity(answer(studio, "100.64.0.40"), lanAddress: "", tailscaleAddress: "100.64.0.40")
        for remembered in [nil, stale] {
            let list = [Machine(id: "primary", name: "Studio", lanAddress: "", tailscaleAddress: "100.64.0.42",
                                enabled: true, identity: remembered)]
            XCTAssertNil(list[0].knownIdentity)
            let box = Box()
            let (studioAtLAN, studioListed) = (answer(studio, "192.168.1.20"), answer(studio, "100.64.0.42"))
            let verdict = await PeerAddressSave.check(
                try request("m00000000000c", lan: "192.168.1.20"), list: { list },
                probeAdded: { _ in studioAtLAN },
                probeListed: { machine in
                    box.asked.append(machine.id)
                    box.askedAddresses.append(machine.addresses)
                    return studioListed
                })
            XCTAssertEqual(verdict, .refused(holderID: "primary", message: "Studio is already in the list"))
            XCTAssertEqual(box.asked, ["primary"], "the Save asks the row itself")
            XCTAssertEqual(box.askedAddresses, [["", "100.64.0.42"]], "at its current addresses")
        }
    }

    /// The reviewer's repro 2, at the rule: while the Save's request to row A
    /// is pending, A's addresses are cleared or changed. The answer came from
    /// an address A no longer has: thrown away, A is unknown, the save is kept.
    @MainActor
    func testAnAnswerFromAddressesTheRowNoLongerHasIsThrownAway() async throws {
        let studio = self.studio
        let studioListed = answer(studio, "100.64.0.42")
        let studioAtLAN = answer(studio, "192.168.1.20")
        for (label, changed) in [("cleared", machine("primary", "Studio", enabled: true)),
                                 ("changed", machine("primary", "Studio", tailscale: "100.64.0.60")),
                                 ("removed", nil)] {
            let box = Box()
            box.list = [machine("primary", "Studio", tailscale: "100.64.0.42")]
            let verdict = await PeerAddressSave.check(
                try request("m00000000000c", lan: "192.168.1.20"), list: { box.list },
                probeAdded: { _ in studioAtLAN },
                probeListed: { _ in
                    // Meanwhile row A was saved again (or removed).
                    box.list = changed.map { [$0] } ?? []
                    return studioListed
                })
            XCTAssertEqual(verdict, .save(identity: PeerAddressIdentity(studioAtLAN, lanAddress: "192.168.1.20",
                                                                        tailscaleAddress: "")), label)
        }

        // Control: the row's OTHER address changed, the one that answered is
        // still its own (any spelling of it): the answer still counts.
        let box = Box()
        box.list = [machine("primary", "Studio", tailscale: "100.64.0.42")]
        let otherAddressMoved = machine("primary", "Studio", lan: "192.168.1.30", tailscale: "100.64.0.42:8078")
        let verdict = await PeerAddressSave.check(
            try request("m00000000000c", lan: "192.168.1.20"), list: { box.list },
            probeAdded: { _ in studioAtLAN },
            probeListed: { _ in
                box.list = [otherAddressMoved]
                return studioListed
            })
        XCTAssertEqual(verdict, .refused(holderID: "primary", message: "Studio is already in the list"))
    }

    /// Control: an identity remembered from an address the row still has
    /// refuses with no request to that row. One remembered at other
    /// addresses, or from an address the row doesn't have, is not used.
    @MainActor
    func testARememberedIdentityCountsOnlyForTheAddressesItWasReadAt() async throws {
        let studio = self.studio
        let current = PeerAddressIdentity(answer(studio, "100.64.0.42"), lanAddress: "192.168.1.30", tailscaleAddress: "100.64.0.42")
        let row = Machine(id: "primary", name: "Studio", lanAddress: "192.168.1.30", tailscaleAddress: "100.64.0.42",
                          enabled: true, identity: current)
        XCTAssertEqual(row.knownIdentity, current)
        let studioAtLAN = answer(studio, "192.168.1.20")
        let refused = await PeerAddressSave.check(
            try request("m00000000000c", lan: "192.168.1.20"), list: { [row] },
            probeAdded: { _ in studioAtLAN }, probeListed: { _ in XCTFail("known: no new request"); return nil })
        XCTAssertEqual(refused, .refused(holderID: "primary", message: "Studio is already in the list"))

        XCTAssertNil(current.remembered(lan: "", tailscale: "100.64.0.42"), "a changed address set drops it")
        XCTAssertEqual(current.remembered(lan: "192.168.1.30", tailscale: "100.64.0.42"), current)
        let foreign = PeerAddressIdentity(answer(studio, "100.64.0.99"), lanAddress: "192.168.1.30", tailscaleAddress: "100.64.0.42")
        XCTAssertNil(Machine(id: "primary", name: "Studio", lanAddress: "192.168.1.30", tailscaleAddress: "100.64.0.42",
                             enabled: true, identity: foreign).knownIdentity, "an answer from an address the row lacks")
        XCTAssertTrue(PeerAddressSave.counts(PeerAddressIdentity(answer(studio, "100.64.0.42:8077"), lanAddress: "",
                                                                 tailscaleAddress: "100.64.0.42"), for: row),
                      "the address that answered is compared normalised")
    }

    /// The verdict itself is a plain function of the list it is given: the
    /// app calls it in the step that applies the save.
    func testTheVerdictReadsOnlyTheListItIsGiven() {
        let studioAtLAN = PeerAddressIdentity(answer(studio, "192.168.1.20"), lanAddress: "192.168.1.20", tailscaleAddress: "")
        let asked = PeerAddressIdentity(answer(studio, "100.64.0.42"), lanAddress: "", tailscaleAddress: "100.64.0.42")
        let request = PeerAddressSave.request(connectionID: "m00000000000c", currentLAN: "", currentTailscale: "",
                                              lan: "192.168.1.20", tailscale: nil)!
        let evidence = PeerAddressSave.Evidence(added: studioAtLAN, listed: ["primary": asked])
        let listed = [machine("primary", "Studio", tailscale: "100.64.0.42")]
        XCTAssertEqual(PeerAddressSave.verdict(request, evidence: evidence, list: listed),
                       .refused(holderID: "primary", message: "Studio is already in the list"))
        XCTAssertEqual(PeerAddressSave.verdict(request, evidence: evidence, list: [machine("primary", "Studio")]),
                       .save(identity: studioAtLAN), "row cleared since: unknown keeps the save")
        XCTAssertEqual(PeerAddressSave.verdict(request, evidence: evidence,
                                               list: [machine("primary", "Studio", tailscale: "100.64.0.42", enabled: false)]),
                       .save(identity: studioAtLAN),
                       "switched off since: its identity is not used (only the same-address rule counts off rows)")
        XCTAssertEqual(PeerAddressSave.verdict(request, evidence: PeerAddressSave.Evidence(), list: listed),
                       .save(identity: nil))
    }

    @MainActor
    func testTheVerdictUsesTheListAsItIsAfterTheNetwork() async throws {
        let box = Box()
        box.list = [machine("primary", "Studio", tailscale: "100.64.0.42")]
        let late = machine("m0123456789ab", "Laptop", lan: "192.168.1.20")
        let verdict = await PeerAddressSave.check(
            try request("m00000000000c", lan: "192.168.1.20"), list: { box.list },
            probeAdded: { _ in
                // Meanwhile another row was saved with this address.
                box.list.append(late)
                return nil
            }, probeListed: { _ in nil })
        XCTAssertEqual(verdict, .refused(holderID: "m0123456789ab", message: "Laptop is already in the list"))
    }

    // MARK: - Only rows still switched on count by identity (PR #226 round 2)

    /// The reviewer's pass-2 repro, at the rule: the Save's request to
    /// Studio's Tailscale address is pending when Studio's View switch is
    /// turned off. Its answer is not used: the save is kept.
    @MainActor
    func testARowSwitchedOffDuringTheSaveIsNotMatchedByIdentity() async throws {
        let studio = self.studio
        let studioListed = answer(studio, "100.64.0.42")
        let studioAtLAN = answer(studio, "192.168.1.20")
        let box = Box()
        box.list = [machine("primary", "Studio", tailscale: "100.64.0.42")]
        let switchedOff = machine("primary", "Studio", tailscale: "100.64.0.42", enabled: false)
        let verdict = await PeerAddressSave.check(
            try request("m00000000000c", lan: "192.168.1.20"), list: { box.list },
            probeAdded: { _ in studioAtLAN },
            probeListed: { machine in
                box.asked.append(machine.id)
                // Meanwhile Studio's View switch is turned off; its addresses stay.
                box.list = [switchedOff]
                return studioListed
            })
        XCTAssertEqual(box.asked, ["primary"], "it was switched on when the Save asked it")
        XCTAssertEqual(verdict, .save(identity: PeerAddressIdentity(studioAtLAN, lanAddress: "192.168.1.20", tailscaleAddress: "")))

        // The same answer while the row stays on refuses (the round-1 rule).
        box.list = [machine("primary", "Studio", tailscale: "100.64.0.42")]
        let stillOn = await PeerAddressSave.check(
            try request("m00000000000c", lan: "192.168.1.20"), list: { box.list },
            probeAdded: { _ in studioAtLAN }, probeListed: { _ in studioListed })
        XCTAssertEqual(stillOn, .refused(holderID: "primary", message: "Studio is already in the list"))
    }

    /// A row switched off before the Save, with an identity remembered for
    /// its current addresses: not dialled, not matched, the save is kept.
    /// Control: the same row switched on refuses with no new request.
    @MainActor
    func testARowSwitchedOffBeforeTheSaveIsNeitherAskedNorMatched() async throws {
        let studio = self.studio
        let studioAtLAN = answer(studio, "192.168.1.20")
        let off = machine("primary", "Studio", tailscale: "100.64.0.42", enabled: false, installation: studio)
        XCTAssertNotNil(off.knownIdentity)
        let box = Box()
        let saved = await PeerAddressSave.check(
            try request("m00000000000c", lan: "192.168.1.20"), list: { [off] },
            probeAdded: { _ in studioAtLAN },
            probeListed: { machine in box.asked.append(machine.id); return nil })
        XCTAssertEqual(saved, .save(identity: PeerAddressIdentity(studioAtLAN, lanAddress: "192.168.1.20", tailscaleAddress: "")))
        XCTAssertEqual(box.asked, [], "a switched-off row is never dialled")
        XCTAssertNil(PeerAddressSave.identityHolder(studio, excluding: "m00000000000c", in: [off],
                                                    listed: ["primary": off.identity!]),
                     "neither its remembered identity nor a Save answer counts while it is off")

        // Control: the same row switched on refuses with no new request.
        let on = machine("primary", "Studio", tailscale: "100.64.0.42", installation: studio)
        let refused = await PeerAddressSave.check(
            try request("m00000000000c", lan: "192.168.1.20"), list: { [on] },
            probeAdded: { _ in studioAtLAN },
            probeListed: { _ in XCTFail("known: no new request"); return nil })
        XCTAssertEqual(refused, .refused(holderID: "primary", message: "Studio is already in the list"))
    }

    /// Control: the same-address rule still counts a switched-off row, with
    /// no network, even when its identity would not count.
    @MainActor
    func testASwitchedOffRowWithTheSameAddressStillRefuses() async throws {
        let off = machine("primary", "Studio", lan: "192.168.1.20", tailscale: "100.64.0.42", enabled: false,
                          installation: studio)
        for address in ["192.168.1.20", "100.64.0.42:8077"] {
            let verdict = await PeerAddressSave.check(
                try request("m00000000000c", tailscale: address), list: { [off] },
                probeAdded: { _ in XCTFail("no network for the address rule"); return nil },
                probeListed: { _ in XCTFail("no network for the address rule"); return nil })
            XCTAssertEqual(verdict, .refused(holderID: "primary", message: "Studio is already in the list"), address)
        }
    }

    // MARK: - The identity a usage document carries

    func testTheIdentityIsTheWireInstallationIDOfAUsageDocument() throws {
        let document = try MacFixtureInputs.peerUsageDocument()
        let wanted = PeerUsageExchange.pseudonym("installation", "fixture-installation")
        XCTAssertEqual(PeerUsageExchange.installationIdentity(try PeerUsageExchange.encode(document)), wanted)
        let empty = PeerUsageExchange.Document(installationID: "fixture-installation", machineID: "fixture-machine",
                                               machineName: nil, ledgerSchema: document.ledgerSchema, facts: [])
        XCTAssertEqual(PeerUsageExchange.installationIdentity(try PeerUsageExchange.encode(empty)), wanted,
                       "every document of one installation answers the same, whatever its facts")
        XCTAssertNil(PeerUsageExchange.installationIdentity(Data("not a usage document".utf8)))
        XCTAssertNil(PeerUsageExchange.installationIdentity(Data()))
        let raw = try JSONSerialization.data(withJSONObject: [
            "format": PeerUsageExchange.format, "installationID": "fixture-installation",
            "machineID": PeerUsageExchange.pseudonym("machine", "fixture-machine"), "machineName": "Other Mac",
            "ledgerSchema": 4, "facts": [Any](),
        ], options: [.sortedKeys])
        XCTAssertNil(PeerUsageExchange.installationIdentity(try PeerUsageExchange.deflateForTesting(raw)),
                     "a header the import refuses (not a pseudonym) gives no identity")
    }
}
