@testable import ClaudeVisualizerCore
@testable import VisualizerCollectorKit
import Foundation
import XCTest

// Named to sort AFTER LinuxCompatTests.swift (see LinuxIdleWorkRulesTests.swift).

/// What each path of the fake machine does in a round, and which paths a
/// round dialled. An actor, so the round's `@Sendable` attempt can call it.
private actor FakeMachine {
    enum Behaviour: Sendable {
        case answers
        case down
        case missingRoute
        case refuses(Int)
        case broken
        case cancelled
    }

    private var behaviour: [PeerPathRules.Path: Behaviour] = [:]
    private(set) var dialled: [PeerPathRules.Path] = []

    func set(_ path: PeerPathRules.Path, _ value: Behaviour) { behaviour[path] = value }
    func resetDialled() { dialled = [] }

    func attempt(_ path: PeerPathRules.Path) -> PeerPathRules.Attempt<[String]> {
        dialled.append(path)
        switch behaviour[path] ?? .down {
        case .answers: return .answered(["row-alpha", "row-beta"])
        case .down: return .unavailable("Could not connect to that machine.")
        case .missingRoute: return .unavailable("HTTP 404")
        case .refuses(let status): return .refused(status: status)
        case .broken: return .failed("HTTP 500")
        case .cancelled: return .cancelled
        }
    }
}

/// The client's bookkeeping across rounds, through the same Core calls
/// `PeerStateClient.fetchNow` makes, so a long run can be replayed here.
private struct ClientModel {
    let paths: [PeerPathRules.Path]
    var answered: PeerPathRules.Path?
    var successesOffPreferred = 0
    var note: String?
    var refused = false
    /// The rows on screen: kept until a round revokes them (a refusal).
    var rows: [String] = []
    var lastError: String?

    init(lan: String, tailscale: String) {
        paths = PeerPathRules.paths(lan: lan, tailscale: tailscale)
    }

    mutating func poll(_ machine: FakeMachine) async -> PeerPathRules.RoundResult<[String]> {
        let order = PeerPathRules.roundOrder(paths, lastAnswered: answered, successesOffPreferred: successesOffPreferred)
        let result = await PeerPathRules.runRound(order, alreadyRefused: refused) { path in await machine.attempt(path) }
        switch result {
        case .answered(let rows, let via, let misses):
            self.rows = rows
            lastError = nil
            refused = false
            successesOffPreferred = PeerPathRules.successesOffPreferred(after: via, order: order, paths: paths,
                                                                        previous: successesOffPreferred)
            answered = via
            note = PeerPathRules.fallbackNote(via: via, misses: misses, previous: note)
        case .refused(let status, _):
            rows = []
            answered = nil
            note = nil
            refused = true
            lastError = "HTTP \(status)"
        case .unreachable(let misses):
            if !refused { lastError = PeerPathRules.failureText(misses) }
        case .cancelled:
            break
        }
        return result
    }
}

final class LinuxPeerPathFallbackTests: XCTestCase {
    private let lan = "192.168.1.20"
    private let tailscale = "100.64.0.42"

    private var lanApp: PeerPathRules.Path { .init(address: lan, port: 8078, network: .lan, isPortFallback: false) }
    private var tailscaleApp: PeerPathRules.Path { .init(address: tailscale, port: 8078, network: .tailscale, isPortFallback: false) }
    private var lanLegacy: PeerPathRules.Path { .init(address: lan, port: 8077, network: .lan, isPortFallback: true) }
    private var tailscaleLegacy: PeerPathRules.Path { .init(address: tailscale, port: 8077, network: .tailscale, isPortFallback: true) }

    private func answeredVia<A>(_ result: PeerPathRules.RoundResult<A>) -> PeerPathRules.Path? {
        if case .answered(_, let via, _) = result { return via }
        return nil
    }

    // MARK: Order

    func testPathsTryEachNetworksOwnListenerBeforeAnyLegacyPort() {
        XCTAssertEqual(PeerPathRules.paths(lan: lan, tailscale: tailscale), [lanApp, tailscaleApp, lanLegacy, tailscaleLegacy],
                       "LAN first, then Tailscale; the legacy dashboard only after both own listeners")
        XCTAssertEqual(PeerPathRules.paths(lan: "", tailscale: tailscale), [tailscaleApp, tailscaleLegacy])
        XCTAssertEqual(PeerPathRules.paths(lan: lan, tailscale: ""), [lanApp, lanLegacy])
        XCTAssertEqual(PeerPathRules.paths(lan: lan + ":9000", tailscale: tailscale + ":9001"),
                       [.init(address: lan + ":9000", port: 9000, network: .lan, isPortFallback: false),
                        .init(address: tailscale + ":9001", port: 9001, network: .tailscale, isPortFallback: false)],
                       "a typed port is that address's only port")
        XCTAssertEqual(PeerPathRules.paths(lan: tailscale, tailscale: lan), [],
                       "each field takes only an address of its own kind, as before")
        XCTAssertEqual(PeerPathRules.paths(lan: "", tailscale: ""), [])
    }

    // MARK: The issue's cases

    func testLANDownTailscaleUpIsConnectedViaTailscaleInTheFirstRoundWithNoError() async {
        let machine = FakeMachine()
        await machine.set(tailscaleApp, .answers)
        var client = ClientModel(lan: lan, tailscale: tailscale)
        let result = await client.poll(machine)
        XCTAssertEqual(answeredVia(result), tailscaleApp, "one round reaches Tailscale; no poll reads unreachable")
        let dialled = await machine.dialled
        XCTAssertEqual(dialled, [lanApp, tailscaleApp], "LAN tried first, then Tailscale, nothing else")
        XCTAssertNil(client.lastError, "no error while a path answers")
        XCTAssertEqual(client.rows, ["row-alpha", "row-beta"])
        XCTAssertEqual(client.note, "LAN: no answer, using Tailscale", "the skipped path is a quiet detail")
        XCTAssertEqual(PeerPathRules.connectedText(via: client.answered?.network), "Connected via Tailscale")
    }

    func testLANUpIsPreferredAndTailscaleIsNeverDialled() async {
        let machine = FakeMachine()
        await machine.set(lanApp, .answers)
        await machine.set(tailscaleApp, .answers)
        var client = ClientModel(lan: lan, tailscale: tailscale)
        for _ in 0..<20 { _ = await client.poll(machine) }
        let dialled = await machine.dialled
        XCTAssertEqual(Set(dialled), [lanApp], "LAN answers, so it is the only path used")
        XCTAssertEqual(dialled.count, 20, "one request per round")
        XCTAssertNil(client.note)
        XCTAssertEqual(PeerPathRules.connectedText(via: client.answered?.network), "Connected via LAN")
    }

    func testBothDownGivesOneClearError() async {
        let machine = FakeMachine()
        var client = ClientModel(lan: lan, tailscale: tailscale)
        let result = await client.poll(machine)
        guard case .unreachable(let misses) = result else { return XCTFail("expected one failed round, got \(result)") }
        let dialled = await machine.dialled
        XCTAssertEqual(dialled, [lanApp, tailscaleApp, lanLegacy, tailscaleLegacy], "every path, each once")
        XCTAssertEqual(misses.map(\.path), dialled)
        XCTAssertEqual(client.lastError, "Could not connect to that machine.", "one error, not one per path")
        XCTAssertNil(client.answered)
        XCTAssertTrue(client.rows.isEmpty)
    }

    func testDifferentFailuresNameEachNetworkInTheOneError() {
        let misses = [PeerPathRules.Miss(path: lanApp, kind: .unavailable, message: "Could not connect to that machine."),
                      PeerPathRules.Miss(path: tailscaleApp, kind: .failed, message: "HTTP 500")]
        XCTAssertEqual(PeerPathRules.failureText(misses), "LAN: Could not connect to that machine.; Tailscale: HTTP 500")
        XCTAssertNil(PeerPathRules.failureText([]))
    }

    /// #18: the visible line says both routes were tried when there are two,
    /// in both languages, and never names an address.
    func testNoResponseSaysWhichRoutesWereTried() throws {
        let both = PeerPathRules.noResponseText(paths: PeerPathRules.paths(lan: lan, tailscale: tailscale))
        let one = PeerPathRules.noResponseText(paths: PeerPathRules.paths(lan: "", tailscale: tailscale))
        XCTAssertTrue(both.hasPrefix("No response from this machine over LAN or Tailscale."), both)
        XCTAssertTrue(one.hasPrefix("No response from this machine. "), one)
        let french = try XCTUnwrap(VisualizerLocalization.bundle.path(forResource: "fr", ofType: "lproj").flatMap(Bundle.init(path:)))
        for text in [both, one] {
            XCTAssertFalse(text.contains(lan) || text.contains(tailscale), text)
            XCTAssertNotEqual(VisualizerLocalization.text(text, bundle: french), text, "translated")
        }
    }

    /// LAN goes down while the machine is shown, comes back later. Every
    /// round answers, so the rows never leave the screen (#137), the
    /// identity lists use never changes, and LAN is used again once back.
    func testSwitchingPathsNeverDropsTheMachinesRows() async {
        let machine = FakeMachine()
        await machine.set(lanApp, .answers)
        await machine.set(tailscaleApp, .answers)
        var client = ClientModel(lan: lan, tailscale: tailscale)
        let identity = PeerPathRules.machineIdentity(lan: lan, tailscale: tailscale)
        var vias: [PeerPathRules.Path?] = []
        for round in 0..<60 {
            if round == 5 { await machine.set(lanApp, .down) }
            if round == 30 { await machine.set(lanApp, .answers) }
            let result = await client.poll(machine)
            vias.append(answeredVia(result))
            XCTAssertEqual(client.rows, ["row-alpha", "row-beta"], "round \(round): rows stay on screen")
            XCTAssertNil(client.lastError, "round \(round): no error while one path answers")
            XCTAssertEqual(PeerPathRules.machineIdentity(lan: lan, tailscale: tailscale), identity)
        }
        XCTAssertTrue(vias.allSatisfy { $0 != nil }, "no round without an answer")
        XCTAssertEqual(vias[4], lanApp)
        XCTAssertEqual(vias[5], tailscaleApp, "LAN down: Tailscale answers in that same round")
        XCTAssertEqual(Set(vias[5..<30].compactMap { $0 }), [tailscaleApp])
        let backOnLAN = vias[30...].firstIndex(of: lanApp)
        XCTAssertNotNil(backOnLAN)
        XCTAssertLessThanOrEqual((backOnLAN ?? 99) - 30, PeerPathRules.preferredRetryAfterSuccesses,
                                 "LAN is preferred again within the retry window")
        XCTAssertEqual(Set(vias[(backOnLAN ?? 59)...].compactMap { $0 }), [lanApp], "and stays preferred")
        XCTAssertNil(client.note, "the detail line goes once LAN answers again")
    }

    func testStickyFallbackRetriesLANInsideTheSameRoundAfterTwelveAnswers() async {
        let machine = FakeMachine()
        await machine.set(tailscaleApp, .answers)
        var client = ClientModel(lan: lan, tailscale: tailscale)
        _ = await client.poll(machine) // LAN, then Tailscale
        await machine.resetDialled()
        for _ in 0..<(PeerPathRules.preferredRetryAfterSuccesses - 1) { _ = await client.poll(machine) }
        var dialled = await machine.dialled
        XCTAssertEqual(Set(dialled), [tailscaleApp], "sticky: rounds start on the path that answered")
        XCTAssertEqual(client.note, "LAN: no answer, using Tailscale", "the note stays while LAN is not re-tried")
        await machine.resetDialled()
        let retry = await client.poll(machine)
        dialled = await machine.dialled
        XCTAssertEqual(dialled, [lanApp, tailscaleApp], "the 13th round tries LAN first, then Tailscale")
        XCTAssertEqual(answeredVia(retry), tailscaleApp, "and still answers in that round")
        XCTAssertEqual(client.successesOffPreferred, 1, "the count starts again")
    }

    // MARK: Refusals and the legacy dashboard port

    func testLANRefusesTheKeyTailscaleAnswersWithoutAKey() async {
        let machine = FakeMachine()
        await machine.set(lanApp, .refuses(403))
        await machine.set(tailscaleApp, .answers)
        var client = ClientModel(lan: lan, tailscale: tailscale)
        let result = await client.poll(machine)
        XCTAssertEqual(answeredVia(result), tailscaleApp, "a refusal on LAN still lets Tailscale answer")
        XCTAssertFalse(client.refused)
        XCTAssertEqual(client.note, "LAN: key refused, using Tailscale")
    }

    func testARefusalNeverDowngradesToTheLegacyDashboard() async {
        let machine = FakeMachine()
        await machine.set(lanApp, .refuses(403))
        await machine.set(lanLegacy, .answers)
        await machine.set(tailscaleLegacy, .answers)
        var client = ClientModel(lan: lan, tailscale: tailscale)
        let result = await client.poll(machine)
        guard case .refused(let status, _) = result else { return XCTFail("expected a refusal, got \(result)") }
        XCTAssertEqual(status, 403)
        var dialled = await machine.dialled
        XCTAssertEqual(dialled, [lanApp, tailscaleApp], "no legacy port after a refusal in the round")
        XCTAssertTrue(client.refused)
        XCTAssertTrue(client.rows.isEmpty, "a refusal with no answer revokes the rows")
        // Packet loss on the next round cannot reopen the dashboard either.
        await machine.set(lanApp, .down)
        await machine.resetDialled()
        _ = await client.poll(machine)
        dialled = await machine.dialled
        XCTAssertEqual(dialled, [lanApp, tailscaleApp])
        XCTAssertTrue(client.refused, "only an answer clears the refusal")
        XCTAssertEqual(client.lastError, "HTTP 403", "the refusal stays the error")
    }

    func testLegacyPortOnlyStandsInForAnAddressWhoseListenerIsMissing() async {
        let machine = FakeMachine()
        await machine.set(lanApp, .broken)
        await machine.set(tailscaleApp, .missingRoute)
        await machine.set(lanLegacy, .answers)
        await machine.set(tailscaleLegacy, .answers)
        var client = ClientModel(lan: lan, tailscale: tailscale)
        let result = await client.poll(machine)
        XCTAssertEqual(answeredVia(result), tailscaleLegacy,
                       "an HTTP 500 is no reason to downgrade LAN; Tailscale's missing route is")
        let dialled = await machine.dialled
        XCTAssertEqual(dialled, [lanApp, tailscaleApp, tailscaleLegacy])
    }

    func testAStickyLegacyAnswerLeadsTheNextRoundAndReturnsToTheListenerAfterTwelve() async {
        let machine = FakeMachine()
        await machine.set(tailscaleApp, .down)
        await machine.set(tailscaleLegacy, .answers)
        var client = ClientModel(lan: "", tailscale: tailscale)
        _ = await client.poll(machine)
        XCTAssertEqual(client.answered, tailscaleLegacy)
        await machine.set(tailscaleApp, .answers)
        await machine.resetDialled()
        var vias: [PeerPathRules.Path?] = []
        for _ in 0..<PeerPathRules.preferredRetryAfterSuccesses { vias.append(answeredVia(await client.poll(machine))) }
        XCTAssertEqual(vias.dropLast(), Array(repeating: tailscaleLegacy, count: PeerPathRules.preferredRetryAfterSuccesses - 1))
        XCTAssertEqual(vias.last, tailscaleApp, "the account-proving listener is tried again and kept")
        XCTAssertNil(client.note, "a port switch on one network is no network note")
    }

    func testACancelledRoundStopsAtOnce() async {
        let machine = FakeMachine()
        await machine.set(lanApp, .cancelled)
        await machine.set(tailscaleApp, .answers)
        let result = await PeerPathRules.runRound(PeerPathRules.paths(lan: lan, tailscale: tailscale), alreadyRefused: false) {
            await machine.attempt($0)
        }
        guard case .cancelled = result else { return XCTFail("expected cancelled, got \(result)") }
        let dialled = await machine.dialled
        XCTAssertEqual(dialled, [lanApp])
    }

    // MARK: The Mac client's call shape (Swift 6), compiled here

    /// `PeerStateClient.fetchNow` calls `runRound` from a main-actor task
    /// with a `@Sendable` closure over Sendable values, and a private
    /// Sendable answer type. The same shape compiles and runs here.
    @MainActor
    func testMainActorCallShapeOfTheMacClient() async {
        struct Fetched: Sendable { let rows: [String] }
        let session = "fixture-session"
        let token: String? = "fixture-token"
        let order = PeerPathRules.paths(lan: lan, tailscale: tailscale)
        let answered = tailscaleApp
        let task = Task { () -> PeerPathRules.Path? in
            let result = await PeerPathRules.runRound(order, alreadyRefused: false) {
                (path: PeerPathRules.Path) async -> PeerPathRules.Attempt<Fetched> in
                guard let token, !token.isEmpty, !session.isEmpty else { return .failed("no key") }
                return path == answered ? .answered(Fetched(rows: ["row-alpha"])) : .unavailable("down")
            }
            if case .answered(let fetched, let via, _) = result, fetched.rows == ["row-alpha"] { return via }
            return nil
        }
        let via = await task.value
        XCTAssertEqual(via, tailscaleApp)
    }

    // MARK: Words

    func testConnectedWordsNameThePath() {
        XCTAssertEqual(PeerPathRules.connectedText(via: .lan), "Connected via LAN")
        XCTAssertEqual(PeerPathRules.connectedText(via: .tailscale), "Connected via Tailscale")
        XCTAssertEqual(PeerPathRules.connectedText(via: nil), "Connected")
    }

    func testCollectorSaysHowToOpenAKeyClosedNetwork() {
        XCTAssertEqual(CollectorClosedWords.reason("no_key", network: "lan"),
                       "create a key first, or turn off \"Require approved device/key on LAN\" (visualizer network other-machines lan-require-key off)")
        XCTAssertEqual(CollectorClosedWords.noKey(network: "tailscale", sentence: true),
                       "Create a key first, or turn off \"Require approved device/key on Tailscale\" (visualizer network other-machines tailscale-require-key off).")
        XCTAssertEqual(CollectorClosedWords.reason("switch_off", network: "lan"), "switched off", "other reasons keep their words")
        XCTAssertEqual(CollectorClosedWords.reason(nil, network: "lan"), "the listener is off")
        // The named command is a real one, and the named title is that setting's.
        for setting in ["lan-require-key", "tailscale-require-key"] {
            XCTAssertNotNil(SettingsCatalog.spec("network.other-mac." + setting))
            // #138: the named spelling is `other-machines`; `other-mac` stays its alias.
            XCTAssertTrue(VisualizerCommands.all.contains { $0.words == ["network", "other-machines", setting]
                                                              && $0.aliases.contains(["network", "other-mac", setting])
                                                              && $0.fixedArgs["id"] == "network.other-mac." + setting },
                          "visualizer network other-machines \(setting) is a command")
        }
    }
}
