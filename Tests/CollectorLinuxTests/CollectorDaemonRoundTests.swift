import ClaudeVisualizerCore
import Foundation
import Glibc
@testable import VisualizerCollectorKit
import XCTest

private let agentHarness = UsageHarness(rawValue: "hermes")!
private let claudeHarness = UsageHarness(rawValue: "claudeCode")!

/// P7: a running daemon reads sessions with the P3 and P4 readers and
/// publishes usage facts from the P5 ledger. Everything runs in a private
/// temporary folder: fixture tool homes built here, a temporary data folder,
/// a kernel-chosen loopback port, injected interface literals, a fixed
/// process table. Nothing reads a real home, data folder or port.
final class CollectorDaemonRoundTests: XCTestCase {
    static let machineID = UsageLedgerMachineIdentity.machineID(platformUUID: "linux-collector-p7")
    static let installationID = HermesLedgerInstallationIdentity.installationID(machineID: machineID)

    private var harnesses: [DaemonHarness] = []

    override func tearDown() {
        harnesses.forEach { $0.close() }
        harnesses = []
        super.tearDown()
    }

    // MARK: Fixture homes for all four tools

    /// One live session per tool, at the real clock (the readers' activity
    /// windows use it), and usage for the ledger in each tool's own files.
    struct FourToolHome {
        static let transcriptPID: Int32 = 4242
        static let codexPID: Int32 = 5001
        static let transcriptSession = "11111111-aaaa-4bbb-8ccc-0000000000a7"
        static let openCodeSession = "ses_fixtureAlpha123"

        let usage: UsageFixtureHome
        let work: URL
        var home: URL { usage.home }
        var now: Date { usage.now }
        var agentDatabase: URL { usage.profileDatabase(profile: "alpha") }
        var openCodeDatabase: URL { usage.openCodeDatabase }
        /// `CLAUDE_CONFIG_DIR` and `HERMES_HOME` into the fixture; Codex and
        /// OpenCode at their usual places under the fixture home.
        var environment: [String: String] { usage.environment }

        init() throws {
            usage = try UsageFixtureHome(now: Date()) // Real-clock liveness, unlike fixed ledger-only fixtures (#167).
            work = usage.root.appendingPathComponent("work/alpha-project", isDirectory: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            try writeTranscript()
            try usage.writeCodex()
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-30)],
                                                  ofItemAtPath: usage.codexRollout.path)
            try writeCodexExecutable()
            try writeHermes()
            try writeOpenCode()
        }

        var sessionTranscript: URL {
            usage.transcriptHome.appendingPathComponent("projects")
                .appendingPathComponent(PathFormatting.claudeProjectDirName(from: work.path))
                .appendingPathComponent("\(Self.transcriptSession).jsonl")
        }

        /// `sessions/<pid>.json` and the session's transcript, as Claude Code
        /// writes them.
        func writeTranscript(extraOutput: Int = 0) throws {
            let started = now.addingTimeInterval(-900)
            let session: [String: Any] = ["pid": Int(Self.transcriptPID), "sessionId": Self.transcriptSession, "cwd": work.path,
                                          "startedAt": started.timeIntervalSince1970 * 1000, "entrypoint": "cli",
                                          "status": "idle", "updatedAt": now.addingTimeInterval(-60).timeIntervalSince1970 * 1000]
            try usage.write(UsageFixtureHome.jsonLine(session),
                            to: usage.transcriptHome.appendingPathComponent("sessions/\(Self.transcriptPID).json"))
            func line(_ id: String, at: Date, input: Int, output: Int) -> [String: Any] {
                var line = UsageFixtureHome.assistantLine(id: id, model: "claude-opus-5-5", at: at, input: input,
                                                          cacheWrite: 0, cacheRead: 0, output: output,
                                                          session: Self.transcriptSession)
                line["cwd"] = work.path
                return line
            }
            var lines = [
                ["type": "user", "timestamp": UsageFixtureHome.iso(started), "cwd": work.path, "sessionId": Self.transcriptSession,
                 "message": ["role": "user", "content": "fixture prompt"]] as [String: Any],
                line("msg_p7_1", at: now.addingTimeInterval(-600), input: 1_200, output: 450),
            ]
            if extraOutput > 0 { lines.append(line("msg_p7_2", at: now.addingTimeInterval(-30), input: 300, output: extraOutput)) }
            try usage.write(try lines.map(UsageFixtureHome.jsonLine).joined(separator: "\n") + "\n", to: sessionTranscript)
        }

        /// Hermes profile `alpha`, rollback journal: the stock session tables
        /// the session reader reads, and the per-model usage the ledger reads.
        func writeHermes() throws {
            let fixture = HermesFixture(now: now)
            let start = now.timeIntervalSince1970 - 1_800, last = now.timeIntervalSince1970 - 300
            var sql = Array(HermesFixture.schema.prefix(3))
            sql += [
                "ALTER TABLE sessions ADD COLUMN actual_cost_usd REAL;",
                "ALTER TABLE sessions ADD COLUMN cost_status TEXT;",
                "ALTER TABLE sessions ADD COLUMN cost_source TEXT;",
                """
                CREATE TABLE session_model_usage (session_id TEXT NOT NULL, model TEXT NOT NULL,
                  billing_provider TEXT NOT NULL DEFAULT '', billing_base_url TEXT NOT NULL DEFAULT '',
                  billing_mode TEXT NOT NULL DEFAULT '', task TEXT NOT NULL DEFAULT '',
                  api_call_count INTEGER NOT NULL DEFAULT 0, input_tokens INTEGER NOT NULL DEFAULT 0,
                  output_tokens INTEGER NOT NULL DEFAULT 0, cache_read_tokens INTEGER NOT NULL DEFAULT 0,
                  cache_write_tokens INTEGER NOT NULL DEFAULT 0, reasoning_tokens INTEGER NOT NULL DEFAULT 0,
                  estimated_cost_usd REAL NOT NULL DEFAULT 0, actual_cost_usd REAL NOT NULL DEFAULT 0,
                  cost_status TEXT, cost_source TEXT, first_seen REAL, last_seen REAL,
                  PRIMARY KEY (session_id, model, billing_provider, billing_base_url, billing_mode, task));
                """,
                "CREATE TABLE probe (v INTEGER);",
            ]
            sql += fixture.statements(sessions: [
                .init(id: "linux-h-1", title: "Fixture chat", startedAgo: 1_800, lastActivityAgo: 20, model: "deepseek-chat",
                      billingProvider: "openrouter", billingBaseURL: "https://openrouter.ai/api/v1",
                      input: 3_000, output: 400, messages: 4),
            ]).dropFirst(HermesFixture.schema.count)
            sql.append("""
            INSERT INTO session_model_usage (session_id, model, billing_provider, billing_base_url, billing_mode, api_call_count,
              input_tokens, output_tokens, actual_cost_usd, cost_status, cost_source, first_seen, last_seen) VALUES
              ('linux-h-1', 'deepseek-chat', 'openrouter', 'https://openrouter.ai/api/v1', '', 2, 3000, 400, 0.0125, 'actual',
               'provider', \(start), \(last));
            """)
            try FileManager.default.createDirectory(at: agentDatabase.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FixtureDatabases.create(agentDatabase, wal: false, sql)
            try FixtureDatabases.touch(agentDatabase, now.addingTimeInterval(-60))
        }

        /// OpenCode's database, rollback journal, in the shape both its
        /// session reader and its ledger lane read.
        func writeOpenCode() throws {
            let ms = Int64(now.timeIntervalSince1970 * 1000)
            let model = "{\"id\": \"gpt-5.2-codex\", \"providerID\": \"openai\", \"variant\": null}"
            let data = #"{"id":"oc-m-1","role":"assistant","providerID":"openai","modelID":"gpt-5.2-codex","cost":0,"tokens":{"input":2200,"output":210,"reasoning":0,"cache":{"read":0,"write":0}}}"#
            try FileManager.default.createDirectory(at: openCodeDatabase.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FixtureDatabases.create(openCodeDatabase, wal: false, [
                """
                CREATE TABLE session (
                    id TEXT PRIMARY KEY, project_id TEXT, parent_id TEXT, directory TEXT NOT NULL, title TEXT NOT NULL,
                    agent TEXT, model TEXT, cost REAL, tokens_input INTEGER, tokens_output INTEGER,
                    tokens_reasoning INTEGER, tokens_cache_read INTEGER, tokens_cache_write INTEGER,
                    time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, time_archived INTEGER
                );
                """,
                """
                CREATE TABLE message (
                    id TEXT PRIMARY KEY, session_id TEXT NOT NULL, time_created INTEGER NOT NULL,
                    time_updated INTEGER, data TEXT NOT NULL
                );
                """,
                "CREATE TABLE probe (v INTEGER);",
                """
                INSERT INTO session VALUES ('\(Self.openCodeSession)', 'fixture-project', NULL, '/fixture/project', 'Fixture session',
                    'build', \(FixtureDatabases.text(model)), 0, 2200, 210, 0, 0, 0, \(ms - 3_600_000), \(ms - 60_000), NULL);
                """,
                "INSERT INTO message VALUES ('oc-m-1', '\(Self.openCodeSession)', \(ms - 120_000), \(ms - 120_000), \(FixtureDatabases.text(data)));",
            ])
        }

        /// `~/.local/bin/codex`, a stand-in (never run), so the Codex reader
        /// trusts the fixture process that has the rollout open.
        var codexExecutable: URL { home.appendingPathComponent(".local/bin/codex") }

        func writeCodexExecutable() throws {
            try FileManager.default.createDirectory(at: codexExecutable.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Data("#!/bin/sh\nexit 1\n".utf8).write(to: codexExecutable)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codexExecutable.path)
        }

        /// This test process (so the table reads as readable), Claude's
        /// session process, a trusted Codex process holding its rollout and a
        /// running OpenCode.
        func processes() -> FixedProcessTable {
            FixedProcessTable([
                CollectorProcess(pid: ProcessInfo.processInfo.processIdentifier, executablePath: "/usr/bin/fixture-collector"),
                CollectorProcess(pid: Self.transcriptPID, parentPID: 100, startedAt: now.addingTimeInterval(-901)),
                CollectorProcess(pid: Self.codexPID, executablePath: codexExecutable.path),
                CollectorProcess(pid: 31_337, executablePath: "/usr/local/lib/opencode/bin/opencode"),
            ], openFiles: [Self.codexPID: [usage.codexRollout.path]])
        }

        func readers() -> [SessionCollector] {
            CollectorReaders.standard(environment: environment, homeURL: home, machineID: CollectorDaemonRoundTests.machineID,
                                      timeZone: TimeZone(identifier: "UTC")!)
        }

        func ledger() -> CollectorUsageLedger.Configuration {
            CollectorUsageLedger.Configuration(dataDirectory: usage.dataDirectory, environment: environment, homeURL: home,
                                               machineID: CollectorDaemonRoundTests.machineID,
                                               proposedInstallationID: CollectorDaemonRoundTests.installationID,
                                               machineName: "linux-fixture")
        }
    }

    private func start(_ home: FourToolHome, collectors: [SessionCollector]? = nil,
                       ledger: CollectorUsageLedger.Configuration? = nil) throws -> DaemonHarness {
        let harness = try DaemonHarness(collectors: collectors ?? home.readers(), processes: home.processes(),
                                        usageLedger: ledger ?? home.ledger(), folder: home.usage.root)
        harnesses.append(harness)
        return harness
    }

    private func stateDocument(_ harness: DaemonHarness) throws -> [String: Any] {
        let data = try Data(contentsOf: harness.dataFolder.appendingPathComponent(CollectorDataFolder.stateFileName))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func providers(_ document: [String: Any]) -> Set<String> {
        Set((document["sessions"] as? [[String: Any]] ?? []).compactMap { $0["provider"] as? String })
    }

    private func usageFactsFile(_ harness: DaemonHarness) -> URL {
        harness.dataFolder.appendingPathComponent(PeerUsageExchange.fileName)
    }

    /// The listener's ETag for a file's bytes (it re-projects before serving).
    private func servedTag(_ body: Data) throws -> String {
        PeerUsageExchange.entityTag(try PeerUsageExchange.projectedWire(body))
    }

    /// Inode, size and modification time: equal means the file was not rewritten.
    private func fileStamp(_ url: URL) -> String {
        UsageFixtureHome.stamp(url.deletingLastPathComponent())[url.lastPathComponent] ?? "missing"
    }

    private func check(_ harness: DaemonHarness, _ id: String) -> [String: Any]? {
        let doctor = harness.cli(["doctor"])
        return (doctor.result["checks"] as? [[String: Any]] ?? []).first { $0["id"] as? String == id }
    }

    func testT3TitlesFromStandardReadersThroughPeerListenerAndCLI() throws {
        let home = try FourToolHome()
        let t3 = home.home.appendingPathComponent(".t3/userdata/statev2.sqlite")
        try FileManager.default.createDirectory(at: t3.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/t3-thread-titles/matching.sql")
        let sql = try String(contentsOf: fixture, encoding: .utf8)
            .replacingOccurrences(of: "12345678-abcd-4234-8234-123456789001", with: FourToolHome.transcriptSession)
        try FixtureDatabases.create(t3, wal: false, [sql,
            "UPDATE orchestration_v2_projection_provider_threads SET payload_json=json_set(payload_json, '$.nativeThreadRef.nativeId', '22222222-aaaa-4bbb-8ccc-000000000002') WHERE thread_id='codex'",
        ])
        let before = UsageFixtureHome.stamp(home.home)
        let harness = try start(home)
        let expected = ["claude": "  Fixture Claude thread  ", "codex": "Fixture Codex thread",
                        "opencode": "Fixture OpenCode thread"]
        let document = try stateDocument(harness)
        let written = try XCTUnwrap(document["sessions"] as? [[String: Any]])
        for (provider, title) in expected {
            let row = try XCTUnwrap(written.first { $0["provider"] as? String == provider })
            XCTAssertEqual(row["displayName"] as? String, title)
            XCTAssertEqual(row["displayNameSource"] as? String, "t3")
        }

        func readPeer() throws -> PeerState {
            let response = try XCTUnwrap(harness.get())
            XCTAssertEqual(response.status, 200)
            let text = String(decoding: response.body, as: UTF8.self)
            XCTAssertFalse(text.contains(FourToolHome.transcriptSession))
            XCTAssertFalse(text.contains("fixture-private-payload"))
            let wire = try PeerState.decode(response.body)
            XCTAssertEqual(wire.platform, "linux")
            return wire
        }
        let off = try readPeer()
        XCTAssertFalse(off.sessions.contains(where: \.hasExactT3Title))
        XCTAssertEqual(harness.cli(["settings", "set", "network.other-mac.share-session-names", "on"]).exit, .ok)
        let on = try readPeer()
        for (provider, title) in expected {
            let row = try XCTUnwrap(on.sessions.first { $0.provider == provider })
            let hidden = try XCTUnwrap(off.sessions.first { $0.provider == provider })
            XCTAssertEqual(row.name, title)
            XCTAssertTrue(row.hasExactT3Title)
            XCTAssertEqual(hidden.id, row.id)
            XCTAssertNotEqual(hidden.name, row.name)
        }
        XCTAssertFalse(on.sessions.first { $0.provider == "hermes" }?.hasExactT3Title ?? true)
        XCTAssertEqual(harness.cli(["settings", "set", "network.other-mac.share-session-names", "off"]).exit, .ok)
        XCTAssertEqual(try readPeer().sessions, off.sessions)
        XCTAssertEqual(UsageFixtureHome.stamp(home.home), before)
    }

    // MARK: Profile and project names in usage (#169)

    /// The published document's text (inflated) and its decoded form.
    private func published(_ harness: DaemonHarness) throws -> (body: Data, text: String, document: PeerUsageExchange.Document) {
        let body = try Data(contentsOf: usageFactsFile(harness))
        let json = try PeerUsageExchange.inflateForTesting(body, limit: PeerUsageExchange.maximumDocumentBytes)
        return (body, String(decoding: json, as: UTF8.self), try PeerUsageExchange.decode(body))
    }

    /// The document as the listener serves it now.
    private func served(_ harness: DaemonHarness) throws -> Data {
        XCTAssertTrue(harness.daemon.peerServer.waitForPreparedUsageFacts())
        harness.daemon.peerServer.prepareUsageFactsIfChanged()
        XCTAssertTrue(harness.daemon.peerServer.waitForPreparedUsageFacts())
        let response = try XCTUnwrap(harness.get(PeerUsageExchange.route))
        XCTAssertEqual(response.status, 200)
        return response.body
    }

    private func names(_ document: PeerUsageExchange.Document) -> [String: Set<String>] {
        var names: [String: Set<String>] = [:]
        for fact in document.facts {
            if let name = fact.projectName { names["project", default: []].insert(name) }
            if let name = fact.profileName { names["profile", default: []].insert(name) }
        }
        return names
    }

    /// Codex's rollout, with its working folder set to `cwd`.
    private func writeCodex(_ home: FourToolHome, cwd: String) throws {
        let lines: [[String: Any]] = [
            ["timestamp": UsageFixtureHome.iso(home.now.addingTimeInterval(-1_200)), "type": "session_meta",
             "payload": ["id": "22222222-aaaa-4bbb-8ccc-000000000002", "model": "gpt-5.2-codex", "cwd": cwd]],
            ["timestamp": UsageFixtureHome.iso(home.now.addingTimeInterval(-1_100)), "type": "event_msg",
             "payload": ["type": "token_count",
                         "info": ["total_token_usage": ["input_tokens": 2_000, "cached_input_tokens": 500,
                                                        "output_tokens": 300, "total_tokens": 2_300]]]],
        ]
        try home.usage.write(lines.map(UsageFixtureHome.jsonLine).joined(separator: "\n") + "\n", to: home.usage.codexRollout)
    }

    /// A Git repository (a `.git` folder) in the fixture, Codex working in it.
    @discardableResult
    private func writeCodexInRepository(_ home: FourToolHome, named name: String, at parent: URL? = nil) throws -> URL {
        let repository = (parent ?? home.usage.root.appendingPathComponent("repos", isDirectory: true))
            .appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: repository.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
        let work = repository.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try writeCodex(home, cwd: work.path)
        return repository
    }

    /// `peer.share-names` on the collector: off by default (no names on the
    /// wire), turned on with `visualizer settings set` while the daemon runs
    /// (the next publication carries the confirmed repository's name and the
    /// Hermes profile name, the identities stay pseudonyms, no network or key
    /// requirement moves), off again without a restart (the exact earlier
    /// bytes, on disk and as served), and kept across a restart.
    func testShareNamesSettingNamesTheNextPublicationWithoutARestart() throws {
        let home = try FourToolHome()
        try writeCodexInRepository(home, named: "fixture-repo")
        let harness = try start(home)
        XCTAssertTrue(harness.waitForLedgerRound())

        // Off by default: listed, off, and no name on the wire.
        let list = harness.cli(["settings", "list"])
        XCTAssertEqual(list.exit, .ok)
        let row = try XCTUnwrap((list.result["settings"] as? [[String: Any]])?.first { $0["id"] as? String == "peer.share-names" })
        XCTAssertEqual(row["value"] as? Bool, false)
        XCTAssertEqual(row["default"] as? Bool, false)
        XCTAssertEqual(harness.setting("peer.share-names"), false)
        let off = try published(harness)
        let offServed = try served(harness)
        XCTAssertEqual(names(off.document), [:])
        XCTAssertFalse(off.text.contains("\"projectName\"") || off.text.contains("\"profileName\""), "off: no name keys at all")
        // Off publishes exactly what a collector without the setting published.
        let lane = try XCTUnwrap(harness.daemon.ledger)
        let defaults = lane.ledger.configuration.selfHostedDefaults
        let store = try UsageLedgerStore.openReadOnly(path: lane.ledger.ledgerURL.path, selfHostedDefaults: defaults)
        let oracle = try PeerUsageExchange.publishedWire(PeerUsageExchange.document(
            store: store, machineName: "linux-fixture", shareNames: false, defaults: defaults))
        store.close()
        XCTAssertEqual(off.body, oracle.bytes, "off: byte-identical to the document with names off")

        let networksBefore = harness.networks()
        let keysBefore = harness.cli(["keys", "list"]).result["keys"] as? [[String: Any]] ?? []

        // On, while running: the next round names the repository and the profile.
        let set = harness.cli(["settings", "set", "peer.share-names", "on"])
        XCTAssertEqual(set.exit, .ok)
        XCTAssertEqual(set.result["changed"] as? Bool, true)
        XCTAssertEqual(harness.setting("peer.share-names"), true)
        guard case .written? = harness.daemon.runLedgerRoundNow()?.publication else {
            return XCTFail("turning names on writes a new document")
        }
        let on = try published(harness)
        let shared = names(on.document)
        XCTAssertEqual(shared["project"], ["fixture-repo"], "only the confirmed repository: \(shared)")
        XCTAssertEqual(shared["profile"], ["alpha"], "Hermes' profile by name")
        XCTAssertEqual(on.document.facts.count, off.document.facts.count, "the same facts, only named")
        for raw in [FourToolHome.transcriptSession, FourToolHome.openCodeSession, "22222222-aaaa-4bbb-8ccc-000000000002",
                    "linux-h-1", Self.installationID, Self.machineID, "linux-fixture", "msg_p7_1", "alpha-project"] {
            XCTAssertFalse(on.text.contains(raw), "\(raw) stays pseudonymized or unnamed")
        }
        XCTAssertEqual(on.document.installationID, off.document.installationID)
        XCTAssertEqual(on.document.machineID, off.document.machineID)
        XCTAssertEqual(Set(on.document.facts.map(\.sourceEventID)), Set(off.document.facts.map(\.sourceEventID)))
        // No listener, network switch or key requirement moved.
        let networksAfter = harness.networks()
        for network in ["lan", "tailscale"] {
            for field in ["wanted", "open", "closedReason"] {
                XCTAssertEqual("\(networksAfter[network]?[field] ?? "-")", "\(networksBefore[network]?[field] ?? "-")",
                               "\(network) \(field) unchanged")
            }
        }
        XCTAssertEqual((harness.cli(["keys", "list"]).result["keys"] as? [[String: Any]] ?? []).count, keysBefore.count)
        for id in CollectorSettings.ids where id != "peer.share-names" {
            XCTAssertEqual(harness.setting(id), CollectorSettings().flag(id), "\(id) unchanged")
        }
        XCTAssertEqual(names(try PeerUsageExchange.decode(try served(harness))), shared, "served as published")

        // Off again, no restart: the exact off bytes, on disk and as served.
        XCTAssertEqual(harness.cli(["settings", "set", "peer.share-names", "off"]).exit, .ok)
        guard case .written? = harness.daemon.runLedgerRoundNow()?.publication else {
            return XCTFail("turning names off writes a new document")
        }
        XCTAssertEqual(try published(harness).body, off.body, "off again: the very bytes on disk")
        XCTAssertEqual(try served(harness), offServed, "off again: the very bytes served")

        // On again; a restart keeps the owner's choice.
        XCTAssertEqual(harness.cli(["settings", "set", "peer.share-names", "on"]).exit, .ok)
        try harness.restart()
        XCTAssertEqual(harness.setting("peer.share-names"), true)
    }

    /// The reviewer's cases. With names on, a working folder's name goes out
    /// only when it is a confirmed repository: never the home folder under
    /// `/home/<user>`, a worktree-style hash folder, or a key-shaped folder,
    /// not even when such a folder is itself a repository. What stays back is
    /// published exactly as with names off (a pseudonymous project, no name).
    func testShareNamesPublishesOnlyConfirmedRepositoryNames() throws {
        let homeName = "probeuser"
        let keyShaped = "sk-ant-api03-abcdefABCDEF0123456789"
        let worktree = "c948261b-fd8eb9a714e6f10d"
        enum Folder { case path(String), repository(String, inHome: Bool) }
        let cases: [(String, Folder, String?)] = [
            ("home folder", .path("/home/\(homeName)"), nil),
            ("worktree hash folder", .path("/home/\(homeName)/.t3/worktrees/visualizer/\(worktree)"), nil),
            ("key-shaped folder", .path("/home/\(homeName)/\(keyShaped)"), nil),
            ("key-shaped repository", .repository(keyShaped, inHome: false), nil),
            ("worktree-hash repository", .repository(worktree, inHome: false), nil),
            ("home folder that is a repository", .repository("", inHome: true), nil),
            ("confirmed repository", .repository("fixture-repo", inHome: false), "fixture-repo"),
        ]
        for (label, folder, expected) in cases {
            let home = try FourToolHome()
            switch folder {
            case .path(let path): try writeCodex(home, cwd: path)
            case .repository(let name, let inHome):
                if inHome {
                    try FileManager.default.createDirectory(at: home.home.appendingPathComponent(".git/objects"),
                                                            withIntermediateDirectories: true)
                    try writeCodex(home, cwd: home.home.path)
                } else {
                    try writeCodexInRepository(home, named: name)
                }
            }
            let harness = try start(home)
            XCTAssertEqual(harness.cli(["settings", "set", "peer.share-names", "on"]).exit, .ok)
            XCTAssertTrue(harness.waitForLedgerRound())
            harness.daemon.runLedgerRoundNow()
            let now = try published(harness)
            let codex = now.document.facts.filter { $0.harness == .codexCLI }
            XCTAssertFalse(codex.isEmpty, "\(label): Codex's usage is still published")
            XCTAssertEqual(Set(codex.map(\.projectName)), [expected], "\(label)")
            XCTAssertEqual(names(now.document)["project"], expected.map { [$0] }, "\(label): no other project name")
            for word in [homeName, keyShaped, worktree, home.home.lastPathComponent] where word != expected {
                XCTAssertFalse(now.text.contains(word), "\(label): \(word.prefix(12)) is nowhere on the wire")
            }
            XCTAssertEqual(names(now.document)["profile"], ["alpha"], "\(label): the Hermes profile name still goes")
            harness.close()
        }
    }

    /// Hermes' own record of the repository a session ran in
    /// (`sessions.git_repo_root`), set on the fixture's Hermes profile.
    private func recordHermesRepositoryRoot(_ home: FourToolHome, _ root: String) throws {
        let writer = try FixtureDatabases.Writer(home.agentDatabase)
        defer { writer.close() }
        let quoted = root.replacingOccurrences(of: "'", with: "''")
        try writer.execute(["ALTER TABLE sessions ADD COLUMN git_repo_root TEXT;",
                            "UPDATE sessions SET git_repo_root = '\(quoted)';"])
    }

    /// The second review's cases. Hermes records a session's repository root
    /// itself; that path is only a claim. Its folder name goes out only when
    /// a real `.git` is found there on disk: never for a worktree's own
    /// folder, a folder with no `.git`, or the home folder.
    func testShareNamesTrustsAHermesRepositoryRootOnlyWithAGitFolderOnDisk() throws {
        let worktree = "t3-ed072be0-b2fc24503f269e59"
        enum Root { case path(String), repository(String) }
        let cases: [(String, Root, String?)] = [
            ("worktree-style root", .path("/home/probeuser/.t3/worktrees/visualizer/\(worktree)"), nil),
            ("root with no .git", .path("/home/probeuser/notarepo-scratch"), nil),
            ("the home folder as root", .path("/home/probeuser"), nil),
            ("root that is a repository on disk", .repository("hermes-repo"), "hermes-repo"),
        ]
        for (label, root, expected) in cases {
            let home = try FourToolHome()
            switch root {
            case .path(let path): try recordHermesRepositoryRoot(home, path)
            case .repository(let name):
                let repository = home.usage.root.appendingPathComponent("repos/\(name)", isDirectory: true)
                try FileManager.default.createDirectory(at: repository.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
                try recordHermesRepositoryRoot(home, repository.path)
            }
            let harness = try start(home)
            XCTAssertEqual(harness.cli(["settings", "set", "peer.share-names", "on"]).exit, .ok)
            XCTAssertTrue(harness.waitForLedgerRound())
            harness.daemon.runLedgerRoundNow()
            let now = try published(harness)
            let hermes = now.document.facts.filter { $0.harness == agentHarness }
            XCTAssertFalse(hermes.isEmpty, "\(label): Hermes' usage is still published")
            if expected == nil {
                XCTAssertTrue(hermes.allSatisfy { $0.projectID != nil }, "\(label): the ledger holds the claimed project")
            }
            XCTAssertEqual(Set(hermes.map(\.projectName)), [expected], "\(label)")
            for word in [worktree, "notarepo-scratch", "probeuser"] {
                XCTAssertFalse(now.text.contains(word), "\(label): \(word) is nowhere on the wire")
            }
            XCTAssertEqual(names(now.document)["profile"], ["alpha"], "\(label): the profile name still goes")
            harness.close()
        }
    }

    /// A name that fails the Mac's own validation (too long, a home-relative
    /// or backslash path, a pseudonym look-alike, a control character) never
    /// goes out, even as a repository folder's name.
    func testShareNamesLeavesOutANameThatFailsValidation() throws {
        for bad in [String(repeating: "p", count: 120), "~beta", "pu2-lookalike", "beta\u{07}bell"] {
            XCTAssertNil(PeerUsageExchange.safeName(bad), "the Mac's own rule refuses it")
            let home = try FourToolHome()
            try writeCodexInRepository(home, named: bad)
            let harness = try start(home)
            XCTAssertEqual(harness.cli(["settings", "set", "peer.share-names", "on"]).exit, .ok)
            XCTAssertTrue(harness.waitForLedgerRound())
            harness.daemon.runLedgerRoundNow()
            let now = try published(harness)
            let codex = now.document.facts.filter { $0.harness == .codexCLI }
            XCTAssertFalse(codex.isEmpty, "\(bad.prefix(8)): Codex's usage is still published")
            XCTAssertTrue(codex.allSatisfy { $0.projectName == nil }, "\(bad.prefix(8)): no name sent")
            XCTAssertFalse(now.text.contains(bad), "\(bad.prefix(8)): nowhere on the wire")
            XCTAssertEqual(names(now.document)["profile"], ["alpha"], "\(bad.prefix(8)): other names still go")
            harness.close()
        }
    }

    /// The gate on its own: confirmed repository names only; the home and
    /// account names and key-shaped names never; profile names on Hermes
    /// facts only.
    func testNameGateRules() {
        let gate = PeerUsageNameGate(projects: ["Fixture-Repo", "probeuser", "sk-ant-api03-abcdefABCDEF0123456789"],
                                     refused: ["probeuser", ""])
        XCTAssertEqual(gate.project("fixture-repo"), "fixture-repo", "confirmed, case-insensitively")
        XCTAssertNil(gate.project("other-folder"), "not a confirmed repository")
        XCTAssertNil(gate.project("probeuser"), "the home folder's name, even when confirmed")
        XCTAssertNil(gate.project("sk-ant-api03-abcdefABCDEF0123456789"), "key-shaped, even when confirmed")
        XCTAssertNil(gate.project(nil))
        let hashes = PeerUsageNameGate(projects: ["c948261b-fd8eb9a714e6f10d", "deadbeef", "2026", "cafe"], refused: [])
        XCTAssertNil(hashes.project("c948261b-fd8eb9a714e6f10d"), "a checkout hash, even when confirmed")
        XCTAssertNil(hashes.project("deadbeef"), "eight hex digits look generated")
        XCTAssertEqual(hashes.project("2026"), "2026", "a short number is a chosen name")
        XCTAssertEqual(hashes.project("cafe"), "cafe")
        XCTAssertEqual(gate.profile("alpha", harness: .hermes), "alpha")
        XCTAssertNil(gate.profile("alpha", harness: .codexCLI), "a profile name only on a Hermes fact")
        XCTAssertNil(gate.profile("probeuser", harness: .hermes))
        XCTAssertNil(gate.profile("sk-proj-0123456789abcdef", harness: .hermes))
        XCTAssertNil(gate.profile("/srv/alpha", harness: .hermes))
    }

    /// The reading side: a Mac importing a document published with names on
    /// stores the collector's facts under those project and profile names.
    func testMacImportKeepsTheSharedNames() throws {
        let home = try FourToolHome()
        try writeCodexInRepository(home, named: "fixture-repo")
        let harness = try start(home)
        XCTAssertTrue(harness.waitForLedgerRound())
        let off = try published(harness)
        XCTAssertEqual(harness.cli(["settings", "set", "peer.share-names", "on"]).exit, .ok)
        harness.daemon.runLedgerRoundNow()
        let on = try published(harness)

        let macFolder = home.usage.root.appendingPathComponent("mac-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: macFolder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let mac = try UsageLedgerStore(path: macFolder.appendingPathComponent("usage-ledger.db").path)
        defer { mac.close() }
        let macMachine = UsageLedgerMachineIdentity.machineID(platformUUID: "the-office-mac")
        _ = try mac.adoptLocalInstallation(proposedInstallationID: HermesLedgerInstallationIdentity.installationID(machineID: macMachine),
                                           machineID: macMachine, createdAtMs: 1_000)
        // The unverified Claude folder is a repair hint. Neither publication
        // counts it as a project. Only the confirmed Codex repository can
        // contribute to the project-name receipt.
        for doc in [off.document, on.document] {
            let claude = doc.facts.filter { $0.harness == .claudeCode }
            XCTAssertFalse(claude.isEmpty)
            XCTAssertTrue(claude.allSatisfy { $0.projectID == nil && $0.projectName == nil })
            XCTAssertTrue(doc.facts.contains { $0.harness == .codexCLI && $0.projectID != nil })
        }
        let withoutNames = PeerUsageExchange.importReceipt(body: off.body, store: mac, localMachineID: macMachine, nowMs: 1_500)
        guard case .imported = withoutNames.result else { return XCTFail("the Mac imports the document") }
        XCTAssertEqual(withoutNames.projectNames, .noneReceived)
        XCTAssertEqual(withoutNames.profileNames, .noneReceived)
        let receipt = PeerUsageExchange.importReceipt(body: on.body, store: mac, localMachineID: macMachine, nowMs: 2_000)
        guard case .imported = receipt.result else { return XCTFail("the Mac imports the document") }
        XCTAssertEqual(receipt.projectNames, .received)
        XCTAssertEqual(receipt.profileNames, .received)
        XCTAssertEqual(receipt.skippedFacts, 0)
        let imported = try mac.dayFacts(measurementSources: CollectorUsageLedgerTests.measurementSources + CLILedgerMeasurementSource.all,
                                        eventIDPrefix: UsageLedgerMachineImport.eventIDPrefix)
            .filter { $0.installationID == on.document.installationID }
        XCTAssertFalse(imported.isEmpty)
        // The Mac keeps a shared name as the imported fact's project (and a
        // Hermes profile name as its profile); without one it is the generic
        // "Other Mac project" (shown as Other machine project).
        let codex = imported.filter { $0.harness == .codexCLI }
        XCTAssertFalse(codex.isEmpty)
        XCTAssertTrue(codex.allSatisfy { $0.projectID == "fixture-repo" },
                      "Codex's usage under its repository name: \(codex.map { $0.projectID ?? "-" })")
        XCTAssertTrue(imported.contains { $0.harness == agentHarness && $0.profileID == "alpha" }, "Hermes' usage under its profile name")
        let claude = imported.filter { $0.harness == .claudeCode }
        XCTAssertFalse(claude.isEmpty)
        XCTAssertTrue(claude.allSatisfy { $0.projectID == nil }, "the Mac also reports No project")
    }

    // MARK: Registration

    func testTheStandardReadersAreTheFiveTools() {
        let readers = CollectorReaders.standard(environment: [:], homeURL: URL(fileURLWithPath: "/srv/accounts/nobody"),
                                                machineID: Self.machineID)
        XCTAssertEqual(readers.map(\.provider), ["claude", "codex", "hermes", "opencode", "antigravity"])
        XCTAssertEqual(readers.map(\.provider), CollectorReaders.providers)
    }

    /// The tools find their folders from `$HOME`; so does the collector (on
    /// Linux, Foundation's own home lookups ignore it).
    func testHomeFollowsTheHOMEVariable() {
        XCTAssertEqual(CollectorReaders.homeURL(environment: ["HOME": "/srv/accounts/fixture"]).path, "/srv/accounts/fixture")
        XCTAssertEqual(CollectorReaders.homeURL(environment: ["HOME": "/srv/accounts/fixture/"]).path, "/srv/accounts/fixture")
        let account = FileManager.default.homeDirectoryForCurrentUser.path
        XCTAssertEqual(CollectorReaders.homeURL(environment: [:]).path, account, "no HOME: the user database")
        XCTAssertEqual(CollectorReaders.homeURL(environment: ["HOME": "relative/home"]).path, account,
                       "a relative HOME is not a home")
        let ledger = CollectorUsageLedger.Configuration(dataDirectory: URL(fileURLWithPath: "/srv/accounts/data"),
                                                        machineID: Self.machineID,
                                                        proposedInstallationID: Self.installationID)
        XCTAssertEqual(ledger.homeURL.path, CollectorReaders.homeURL().path, "the ledger reads the same home")
    }

    // MARK: One daemon round

    /// A running daemon over fixture homes writes `state.json` with a session
    /// from each tool and publishes a `peer-usage.bin` the Mac decodes,
    /// served at `/api/usage-facts` under the file's own ETag. `doctor`
    /// reports both. The tool homes are left exactly as they were.
    func testDaemonRoundPublishesSessionsFromEveryToolAndUsageFacts() throws {
        let home = try FourToolHome()
        let before = UsageFixtureHome.stamp(home.home)
        let harness = try start(home)
        XCTAssertTrue(harness.waitForLedgerRound(), "the first ledger round finishes")

        // state.json: written at start, every tool read.
        let state = try stateDocument(harness)
        XCTAssertNil(state["unreadProviders"], "every reader read: \(state["unreadProviders"] ?? "")")
        XCTAssertEqual(providers(state), ["claude", "codex", "hermes", "opencode"])

        // The ledger round.
        let outcome = try XCTUnwrap(harness.daemon.ledger?.status.outcome)
        XCTAssertNil(outcome.ledgerFailure)
        XCTAssertNil(outcome.historyFailure)
        let historyURL = usageFactsFile(harness).deletingLastPathComponent().appendingPathComponent(UsageHistoryDocument.fileName)
        let history = try DesktopUsageAnalytics(data: Data(contentsOf: historyURL))
        XCTAssertEqual(history.lastDay, AccountingCalendar.dayKey(for: home.now))
        XCTAssertGreaterThan(history.present(.init(), now: home.now).rangeTotal, 0)
        XCTAssertEqual(outcome.installationID, Self.installationID)
        XCTAssertEqual(outcome.failedSources, [])
        XCTAssertEqual(outcome.deferredSources, [])
        XCTAssertEqual(outcome.readySources, ["hermes:alpha", "opencode"])
        XCTAssertEqual(outcome.cliFailedFiles, 0)
        guard case .written(let tag) = outcome.publication else {
            return XCTFail("the first round writes the document: \(outcome.publication)")
        }

        // peer-usage.bin: in the data folder, owner-only, decodable, every tool.
        let body = try Data(contentsOf: usageFactsFile(harness))
        XCTAssertEqual(DaemonHarness.mode(usageFactsFile(harness)), 0o600)
        XCTAssertEqual(tag, PeerUsageExchange.entityTag(body))
        let document = try PeerUsageExchange.decode(body)
        XCTAssertEqual(document.skippedFacts, 0)
        XCTAssertEqual(document.installationID, PeerUsageExchange.pseudonym("installation", Self.installationID))
        XCTAssertEqual(Set(document.facts.map(\.harness)), [agentHarness, .opencode, .codexCLI, claudeHarness])

        // Served on the existing peer endpoint, same bytes, the file's ETag.
        XCTAssertTrue(harness.daemon.peerServer.waitForPreparedUsageFacts())
        let served = try XCTUnwrap(harness.get(PeerUsageExchange.route))
        XCTAssertEqual(served.status, 200)
        XCTAssertEqual(served.headers["etag"], try servedTag(body))
        XCTAssertEqual(try PeerUsageExchange.decode(served.body).facts.count, document.facts.count)
        // And the sessions on /api/state, through the projection.
        let projected = try XCTUnwrap(harness.get())
        XCTAssertEqual(projected.status, 200)
        let projectedState = try XCTUnwrap(try JSONSerialization.jsonObject(with: projected.body) as? [String: Any])
        XCTAssertEqual(providers(projectedState), ["claude", "codex", "hermes", "opencode"])

        // doctor reports the readers and the ledger.
        XCTAssertEqual(check(harness, "collector.readers")?["status"] as? String, "ok")
        let ledgerCheck = try XCTUnwrap(check(harness, "collector.usage-ledger"))
        XCTAssertEqual(ledgerCheck["status"] as? String, "ok", "\(ledgerCheck)")
        XCTAssertTrue((ledgerCheck["summary"] as? String ?? "").hasPrefix("Usage facts published for the Mac"))

        // Read-only: nothing in the tool homes was added, removed or changed.
        XCTAssertEqual(UsageFixtureHome.stamp(home.home), before)
    }

    /// Unchanged inputs: the next round, and a restarted daemon's first
    /// round, leave the same file (same bytes, not rewritten) and the same
    /// ETag; a matching If-None-Match gets 304. New usage changes both.
    func testUnchangedInputsGiveIdenticalBytesAndETag() throws {
        let home = try FourToolHome()
        let harness = try start(home)
        XCTAssertTrue(harness.waitForLedgerRound())
        let url = usageFactsFile(harness)
        let body = try Data(contentsOf: url)
        let stamp = fileStamp(url)
        XCTAssertTrue(harness.daemon.peerServer.waitForPreparedUsageFacts())
        let tag = try XCTUnwrap(harness.get(PeerUsageExchange.route)?.headers["etag"])
        XCTAssertEqual(tag, try servedTag(body))

        let again = try XCTUnwrap(harness.daemon.runLedgerRoundNow())
        XCTAssertFalse(again.committed)
        XCTAssertEqual(again.publication, .unchanged(entityTag: PeerUsageExchange.entityTag(body)))
        XCTAssertEqual(try Data(contentsOf: url), body)
        XCTAssertEqual(fileStamp(url), stamp, "an unchanged document is not rewritten")
        XCTAssertTrue(harness.daemon.peerServer.waitForPreparedUsageFacts())
        XCTAssertEqual(harness.get(PeerUsageExchange.route)?.headers["etag"], tag)
        let notModified = try XCTUnwrap(harness.get(PeerUsageExchange.route, ifNoneMatch: tag))
        XCTAssertEqual(notModified.status, 304)
        XCTAssertEqual(notModified.body, Data())

        // A restarted daemon on the same folder: its first round finds the same document.
        try harness.restart()
        XCTAssertTrue(harness.waitForLedgerRound())
        XCTAssertEqual(harness.daemon.ledger?.status.outcome?.publication,
                       .unchanged(entityTag: PeerUsageExchange.entityTag(body)))
        XCTAssertEqual(fileStamp(url), stamp)
        XCTAssertTrue(harness.daemon.peerServer.waitForPreparedUsageFacts())
        XCTAssertEqual(harness.get(PeerUsageExchange.route)?.headers["etag"], tag)

        // New usage: new bytes, new ETag.
        try home.writeTranscript(extraOutput: 77)
        guard case .written(let newTag)? = harness.daemon.runLedgerRoundNow()?.publication else {
            return XCTFail("new usage is published")
        }
        XCTAssertNotEqual(newTag, PeerUsageExchange.entityTag(body))
        XCTAssertTrue(harness.daemon.peerServer.waitForPreparedUsageFacts())
        let changed = try XCTUnwrap(harness.get(PeerUsageExchange.route))
        XCTAssertEqual(changed.status, 200)
        XCTAssertNotEqual(changed.headers["etag"], tag)
        XCTAssertEqual(changed.headers["etag"], try servedTag(try Data(contentsOf: url)))
    }

    /// #177 C5: what the daemon's own ledger publishes is served as it is,
    /// with no projection. A restarted daemon finds an unchanged file it did
    /// not write this run: that launch-time file is projected once, then
    /// never again while its bytes stay; new usage is served unprojected.
    func testPublishedDocumentIsServedWithoutAProjection() throws {
        let home = try FourToolHome()
        let harness = try start(home)
        XCTAssertTrue(harness.waitForLedgerRound())
        let url = usageFactsFile(harness)
        XCTAssertTrue(harness.daemon.peerServer.waitForPreparedUsageFacts())
        let served = try XCTUnwrap(harness.get(PeerUsageExchange.route))
        XCTAssertEqual(served.body, try Data(contentsOf: url), "the published bytes, as they are")
        XCTAssertEqual(served.headers["etag"], PeerUsageExchange.entityTag(served.body))
        XCTAssertEqual(harness.daemon.peerServer.usageServing.counts.projections, 0)

        try harness.restart()
        XCTAssertTrue(harness.waitForLedgerRound())
        XCTAssertTrue(harness.daemon.peerServer.waitForPreparedUsageFacts())
        XCTAssertEqual(harness.get(PeerUsageExchange.route)?.body, served.body)
        XCTAssertEqual(harness.daemon.peerServer.usageServing.counts.projections, 1, "the launch-time file, once")
        XCTAssertEqual(harness.daemon.runLedgerRoundNow()?.publication, .unchanged(entityTag: PeerUsageExchange.entityTag(served.body)))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 5)], ofItemAtPath: url.path)
        harness.daemon.peerServer.prepareUsageFactsIfChanged()
        XCTAssertTrue(harness.daemon.peerServer.waitForPreparedUsageFacts())
        XCTAssertEqual(harness.get(PeerUsageExchange.route)?.body, served.body)
        XCTAssertEqual(harness.daemon.peerServer.usageServing.counts.projections, 1, "same bytes, new stamp: no projection")

        try home.writeTranscript(extraOutput: 91)
        guard case .written? = harness.daemon.runLedgerRoundNow()?.publication else {
            return XCTFail("new usage is published")
        }
        XCTAssertTrue(harness.daemon.peerServer.waitForPreparedUsageFacts())
        let changed = try XCTUnwrap(harness.get(PeerUsageExchange.route))
        XCTAssertEqual(changed.body, try Data(contentsOf: url))
        XCTAssertNotEqual(changed.body, served.body)
        XCTAssertEqual(harness.daemon.peerServer.usageServing.counts.projections, 1, "published bytes are not projected")
    }

    // MARK: Ledger and session reads never overlap

    /// What the readers and the ledger's guarded window saw, across threads.
    final class Overlap: @unchecked Sendable {
        private let lock = NSLock()
        private var readersInside = 0
        private var guardedWindowOpen = false
        private(set) var overlapped = false
        private(set) var readerPasses = 0
        var daemon: CollectorDaemon? {
            get { lock.lock(); defer { lock.unlock() }; return storedDaemon }
            set { lock.lock(); storedDaemon = newValue; lock.unlock() }
        }
        private var storedDaemon: CollectorDaemon?

        func readerBegins() {
            lock.lock(); defer { lock.unlock() }
            readersInside += 1
            readerPasses += 1
            if guardedWindowOpen { overlapped = true }
        }

        func readerEnds() {
            lock.lock(); defer { lock.unlock() }
            readersInside -= 1
        }

        func guardedWindow(_ open: Bool) {
            lock.lock(); defer { lock.unlock() }
            guardedWindowOpen = open
            if readersInside > 0 { overlapped = true }
        }

        var passes: Int {
            lock.lock(); defer { lock.unlock() }
            return readerPasses
        }
    }

    /// A real reader that reports when it runs.
    struct RecordingReader: SessionCollector {
        let inner: SessionCollector
        let overlap: Overlap
        var provider: String { inner.provider }

        func collect(processes: ProcessTable, now: Date) throws -> CollectorReading {
            overlap.readerBegins()
            defer { overlap.readerEnds() }
            return try inner.collect(processes: processes, now: now)
        }
    }

    /// A tool committing one small write without waiting for a lock.
    static let probeScript = """
    import sqlite3, sys
    c = sqlite3.connect(sys.argv[1], timeout=0, isolation_level=None)
    try:
        c.execute("BEGIN IMMEDIATE")
        c.execute("INSERT INTO probe VALUES (1)")
        c.execute("COMMIT")
        print("committed")
    except Exception as error:
        print(error)
    c.close()
    """

    /// The ledger round holds a read lock (a guard) on each Hermes and
    /// OpenCode database. While it does, the daemon is asked for a session
    /// pass, whose Hermes and OpenCode readers open the same files outside
    /// SQLite (a header read); had that pass run, closing those descriptors
    /// would have dropped this process's guards. A separate-process tool then
    /// tries to commit to each database: both refusals prove the guards
    /// survived. The pass runs only after the round (one queue), and once the
    /// round is over the same tool commits, so the probe is not refused for
    /// any other reason.
    func testLedgerRoundAndSessionPassesNeverOverlap() throws {
        let home = try FourToolHome()
        let overlap = Overlap()
        final class Probe: @unchecked Sendable {
            var ran = false
            var passDuringRound = false
            var agentProbe: String?
            var openCode: String?
            let passDone = DispatchSemaphore(value: 0)
        }
        let probe = Probe()
        var ledger = home.ledger()
        let agentDatabase = home.agentDatabase, openCodeDatabase = home.openCodeDatabase
        ledger.whileDatabasesGuarded = {
            guard !probe.ran else { return }
            probe.ran = true
            overlap.guardedWindow(true)
            defer { overlap.guardedWindow(false) }
            var daemon = overlap.daemon
            let end = Date().addingTimeInterval(10)
            while daemon == nil, Date() < end {
                Thread.sleep(forTimeInterval: 0.01)
                daemon = overlap.daemon
            }
            guard let daemon else { return XCTFail("the daemon was never handed to the probe") }
            daemon.requestCollectPass { probe.passDone.signal() }
            // Long enough for a pass over four fixture tools to finish, if it could run.
            probe.passDuringRound = probe.passDone.wait(timeout: .now() + 3) == .success
            probe.agentProbe = CollectorLedgerBoundaryTests.tool(Self.probeScript, agentDatabase)
            probe.openCode = CollectorLedgerBoundaryTests.tool(Self.probeScript, openCodeDatabase)
        }
        let readers = home.readers().map { RecordingReader(inner: $0, overlap: overlap) as SessionCollector }
        let harness = try start(home, collectors: readers, ledger: ledger)
        overlap.daemon = harness.daemon
        XCTAssertTrue(harness.waitForLedgerRound(), "the first ledger round finishes")
        XCTAssertTrue(probe.ran, "the ledger round held its guards and ran the probe")

        XCTAssertFalse(probe.passDuringRound, "no session pass ran while the ledger round held its guards")
        XCTAssertFalse(overlap.overlapped, "no reader ran inside the ledger round's guarded window")
        XCTAssertEqual(probe.agentProbe, "database is locked", "the Hermes guard survived the session pass request")
        XCTAssertEqual(probe.openCode, "database is locked", "the OpenCode guard survived the session pass request")
        XCTAssertEqual(harness.daemon.ledger?.status.outcome?.deferredSources, [])
        XCTAssertEqual(harness.daemon.ledger?.status.outcome?.readySources, ["hermes:alpha", "opencode"])

        // The pass that was asked for ran after the round, with every reader.
        XCTAssertEqual(probe.passDone.wait(timeout: .now() + 30), .success, "the requested pass ran after the round")
        XCTAssertGreaterThanOrEqual(overlap.passes, 8, "the start pass and the requested pass each ran four readers")
        XCTAssertEqual(providers(try stateDocument(harness)), ["claude", "codex", "hermes", "opencode"])

        // With the queue drained and the guards gone, the same tool commits.
        harness.daemon.collectNow()
        XCTAssertEqual(try CollectorLedgerBoundaryTests.runTool(Self.probeScript, agentDatabase), "committed")
        XCTAssertEqual(try CollectorLedgerBoundaryTests.runTool(Self.probeScript, openCodeDatabase), "committed")
    }

    // MARK: Stop

    /// Once stopped, the daemon's ledger reads and writes nothing more.
    func testStopEndsLedgerPublication() throws {
        let home = try FourToolHome()
        let harness = try start(home)
        XCTAssertTrue(harness.waitForLedgerRound())
        let url = usageFactsFile(harness)
        let stamp = fileStamp(url)
        let daemon = try XCTUnwrap(harness.daemon)
        daemon.stop()
        try home.writeTranscript(extraOutput: 55)
        XCTAssertNil(daemon.runLedgerRoundNow(), "a round after stop does nothing")
        XCTAssertEqual(fileStamp(url), stamp)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: harness.dataFolder.appendingPathComponent(CollectorLedgerDatabaseMirror.folderName).path),
            "no database links are left behind")
    }
}
