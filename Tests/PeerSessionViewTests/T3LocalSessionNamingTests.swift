@testable import ClaudeVisualizerCore
import Foundation
import SQLite3
import XCTest
@testable import ClaudeVisualizer

final class T3LocalSessionNamingTests: XCTestCase {
    private let exact = "12345678-abcd-4234-8234-123456789001"

    private final class Fixture {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("T3 fixture #\(UUID())")
        let folder: URL
        let database: URL

        init() throws {
            folder = home.appendingPathComponent(".t3/userdata")
            database = folder.appendingPathComponent("statev2.sqlite")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: home) }

        func open(wal: Bool) throws -> OpaquePointer {
            var connection: OpaquePointer?
            let rc = sqlite3_open_v2(database.path, &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
            guard rc == SQLITE_OK, let connection else {
                if let connection { sqlite3_close(connection) }
                throw CocoaError(.fileWriteUnknown)
            }
            do {
                let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                    .appendingPathComponent("Fixtures/t3-thread-titles/matching.sql")
                let mode = wal ? "WAL" : "DELETE"
                try execute("PRAGMA journal_mode=\(mode); PRAGMA wal_autocheckpoint=0;", on: connection)
                try execute(String(contentsOf: script, encoding: .utf8), on: connection)
                return connection
            } catch {
                sqlite3_close(connection)
                throw error
            }
        }

        func execute(_ sql: String, on connection: OpaquePointer) throws {
            guard sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else {
                XCTFail("fixture SQL failed: \(String(cString: sqlite3_errmsg(connection)))")
                throw CocoaError(.fileWriteUnknown)
            }
        }

        func files() throws -> [String: Data] {
            try Dictionary(uniqueKeysWithValues: FileManager.default.contentsOfDirectory(atPath: folder.path).map {
                ($0, try Data(contentsOf: folder.appendingPathComponent($0)))
            })
        }
    }

    private func session(_ id: String, provider: SessionProvider = SessionProvider(rawValue: "claude")!) -> ClaudeSession {
        var session = goldenNativeSession(.init(id: id, provider: provider.rawValue, displayName: "Provider fallback",
            status: "working", contextFraction: 0.3, children: [
                .init(id: exact, displayName: "Original child", role: "agent", status: "working")
            ]))
        session.provider = provider
        session.usage = .init(inputTokens: 125, cacheCreationInputTokens: 0, cacheReadInputTokens: 0,
            outputTokens: 0, model: provider == .claude ? "claude-sonnet-4-5" : "gpt-5.2",
            contextWindowUsedOverride: 125, contextWindowLimitOverride: 1000)
        session.labelOrdinal = 2
        session.totalTokensConsumed = 427
        session.estimatedCostUSD = 0.125
        return session
    }

    @MainActor
    func testMixedPricesDoNotExposeAPartialAmountAsTheWholeSession() throws {
        let fixture = try Fixture()
        let output = fixture.home.appendingPathComponent("fixture.json")
        let exporter = ExternalStateExporter(outputURL: output, blobWorldOutputURL: fixture.home.appendingPathComponent("blob.json"))
        let weekly = ExternalStateExporter.WeeklyAggregate(tokens: 0, costUSD: 0, activeSeconds: 0)
        for provider in [SessionProvider.claude, .codex] {
            var row = session(exact, provider: provider)
            row.unpricedTokens = 100
            row.weeklyTokensConsumed = 50
            row.weeklyCostUSD = 0.0625
            XCTAssertFalse(row.hasCompleteCost)
            XCTAssertTrue(row.hasCompleteWeeklyCost)
            XCTAssertFalse(row.rowFacts(shownName: row.displayName, rowShowsUsage: false).contains("$0."))
            exporter.export(claudeSessions: provider == .claude ? [row] : [],
                            codexSessions: provider == .codex ? [row] : [], claudeRateLimits: nil, codexRateLimits: nil,
                            claudeWeekly: weekly, codexWeekly: weekly)
            let dashboard = try DashboardStateDTO(legacyExport: Data(contentsOf: output))
            let published = try XCTUnwrap(dashboard.sessions.first)
            XCTAssertNil(published.costs.totalUSD)
            XCTAssertNotNil(published.costs.weeklyUSD)
            XCTAssertEqual(published.tokens.total, 427)
        }
    }

    @MainActor
    func testBusyExportRestoresEveryPublishedChildName() throws {
        let fixture = try Fixture()
        let state = fixture.home.appendingPathComponent("state.json")
        let blob = fixture.home.appendingPathComponent("blob.json")
        let exporter = ExternalStateExporter(outputURL: state, blobWorldOutputURL: blob)
        let weekly = ExternalStateExporter.WeeklyAggregate(tokens: 0, costUSD: 0, activeSeconds: 0)
        for count in [69, BlobWorldLiveBudget.limit, BlobWorldLiveBudget.limit + 7] {
            var root = session(exact)
            root.subagents = children(count)
            exporter.export(claudeSessions: [root], codexSessions: [], claudeRateLimits: nil,
                            codexRateLimits: nil, claudeWeekly: weekly, codexWeekly: weekly)
            let expected = Array(root.subagents.prefix(BlobWorldLiveBudget.limit))
            let sharedChildren = try exportedChildren(at: state)
            let localChildren = try exportedChildren(at: blob)
            XCTAssertEqual(sharedChildren.compactMap { $0["id"] as? String }, expected.map(\.id), "\(count) inputs")
            XCTAssertEqual(localChildren.compactMap { $0["id"] as? String }, expected.map(\.id), "\(count) inputs")
            XCTAssertEqual(sharedChildren.compactMap { $0["displayName"] as? String },
                           expected.map { _ in "Claude session" }, "\(count) inputs")
            XCTAssertEqual(localChildren.compactMap { $0["displayName"] as? String }, expected.map(\.displayName),
                           "\(count) inputs")
        }
    }

    @MainActor
    func testBlobWorldMilestoneUsesLocalNameWithoutPublishingIt() throws {
        let fixture = try Fixture()
        let state = fixture.home.appendingPathComponent("state.json")
        let blob = fixture.home.appendingPathComponent("blob.json")
        let exporter = ExternalStateExporter(outputURL: state, blobWorldOutputURL: blob)
        let weekly = ExternalStateExporter.WeeklyAggregate(tokens: 0, costUSD: 0, activeSeconds: 0)
        var root = session(exact)
        // Local history records the actual local name, including one that is
        // not eligible for either the companion or a network response.
        root.displayNameOverride = "/fixture/Local milestone project"
        root.subagents = children(69)
        root.backgroundTasks = (69..<BlobWorldLiveBudget.limit).map { index in
            BackgroundTaskInfo(id: "fixture-job-\(index)", kind: "shell", label: "Fixture background work",
                               description: nil, startedAt: Date(), processState: .running)
        }
        exporter.export(claudeSessions: [root], codexSessions: [], claudeRateLimits: nil,
                        codexRateLimits: nil, claudeWeekly: weekly, codexWeekly: weekly)
        let journal = try BlobWorldAchievements.read(at: fixture.home)
        XCTAssertEqual(journal.count, 1)
        XCTAssertEqual(journal.first?.sessionName, root.displayName)
        XCTAssertEqual(journal.first?.count, BlobWorldLiveBudget.limit)
        for url in [state, blob, fixture.home.appendingPathComponent(T3DashboardTitles.fileName)] {
            XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("Local milestone project"))
        }
    }

    private func children(_ count: Int) -> [SubagentInfo] {
        let now = Date()
        return (0..<count).map { index in
            SubagentInfo(id: "fixture-child-\(index)", displayName: "Delegated work \(index)", description: "",
                         subagentType: "fixture-agent", model: "fixture-model", tokenCount: 0, estimatedCostUSD: 0,
                         isActive: true, startDate: now, lastActiveDate: now, didComplete: false)
        }
    }

    private func exportedChildren(at url: URL) throws -> [[String: Any]] {
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let sessions = try XCTUnwrap(doc["sessions"] as? [[String: Any]])
        return try XCTUnwrap(sessions.first?["children"] as? [[String: Any]])
    }

    @MainActor
    func testLegacyExportContainsOnlyGenericNamesAndNamesUsePrivateCompanion() throws {
        let fixture = try Fixture()
        let state = fixture.home.appendingPathComponent("state.json")
        let blob = fixture.home.appendingPathComponent("blob.json")
        let exporter = ExternalStateExporter(outputURL: state, blobWorldOutputURL: blob)
        let weekly = ExternalStateExporter.WeeklyAggregate(tokens: 0, costUSD: 0, activeSeconds: 0)
        var first = session(exact)
        first.displayNameOverride = "Project folder marker"
        var second = session("22345678-abcd-4234-8234-123456789001", provider: SessionProvider(rawValue: "codex")!)
        second.displayNameOverride = "Second project marker"
        let profileID = "hermes-profile-" + String(repeating: "a", count: 64)
        let scope = try XCTUnwrap(HermesConversationMetadata(profileID: profileID,
            profileLabel: "Profile marker", kind: .conversation, ordinal: 321, title: "Conversation marker"))
        let scopeJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(scope))
        let fixtureRow: [String: Any] = ["id": "hermes-conversation-" + String(repeating: "b", count: 64),
            "provider": "hermes", "displayName": "Profile marker", "status": "working", "hermesConversation": scopeJSON]
        let conversation = try goldenNativeSession(JSONDecoder().decode(PeerSession.self, from: JSONSerialization.data(withJSONObject: fixtureRow)))
        let fourth = session("ses_fixtureAlpha123", provider: .opencode)
        exporter.export(claudeSessions: [first], codexSessions: [second], hermesSessions: [conversation], opencodeSessions: [fourth],
            claudeRateLimits: nil, codexRateLimits: nil, claudeWeekly: weekly, codexWeekly: weekly)

        let raw = try Data(contentsOf: state)
        let file = fixture.home.appendingPathComponent(T3DashboardTitles.fileName)
        let attributes = FileManager.default.attributesOfItem(atPath:)
        XCTAssertEqual(try attributes(file.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try attributes(file.deletingLastPathComponent().path)[.posixPermissions] as? Int, 0o700)
        let privateNames = try JSONDecoder().decode(T3DashboardTitles.self, from: Data(contentsOf: file))
        let named = try XCTUnwrap(privateNames.applying(to: raw))
        XCTAssertEqual(try Data(contentsOf: blob), named)
        XCTAssertNil(privateNames.applying(to: raw + Data(" ".utf8)))
        let oldBody = String(decoding: raw, as: UTF8.self)
        let ownerBody = String(decoding: named, as: UTF8.self)
        for name in ["Project folder marker", "Second project marker", "Profile marker", "Conversation marker", "Provider fallback", "Original child"] {
            XCTAssertFalse(oldBody.contains(name), name)
            XCTAssertTrue(ownerBody.contains(name), name)
        }
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        let rows = try XCTUnwrap(document["sessions"] as? [[String: Any]])
        XCTAssertTrue(rows.allSatisfy { $0["cwd"] == nil })
        let exportedScope = try XCTUnwrap(rows.compactMap { $0["hermesConversation"] as? [String: Any] }.first)
        XCTAssertEqual(exportedScope["profileID"] as? String, profileID)
        XCTAssertEqual(exportedScope["ordinal"] as? Int, 321)
        XCTAssertNil(exportedScope["title"])
    }

    /// #140: several Codex runs in one T3 worktree are grouped under the
    /// oldest rollout, while T3 keeps only the thread's newest native ID.
    @MainActor
    func testCodexRootTakesTheT3TitleOfItsGroupedRollouts() async throws {
        let fixture = try Fixture()
        let writer = try fixture.open(wal: false)
        defer { sqlite3_close(writer) }
        let oldest = "12345678-abcd-4234-8234-123456789140"
        let second = "12345678-abcd-4234-8234-123456789141"
        let shared = "12345678-abcd-4234-8234-123456789142"
        func bind(_ thread: String, _ native: String) -> String {
            "('\(thread)',NULL,'codex','{\"nativeThreadRef\":{\"driver\":\"codex\",\"nativeId\":\"\(native)\",\"strength\":\"strong\"}}')"
        }
        // `exact` is the fixture's Codex thread; `second` another thread;
        // `shared` is in both, so it has no exact title.
        try fixture.execute("""
            INSERT INTO orchestration_v2_projection_threads VALUES ('second','Another Codex thread',NULL);
            INSERT INTO orchestration_v2_projection_provider_threads VALUES
            \(bind("second", second)), \(bind("codex", shared)), \(bind("second", shared));
            """, on: writer)
        func root(_ id: String, rollouts: [String], type: String = "codex-session") -> ClaudeSession {
            var row = session(id, provider: .codex)
            row.subagents = rollouts.enumerated().map { index, child in
                SubagentInfo(id: child, displayName: "Rollout \(index + 1)", description: "", subagentType: type,
                             model: "gpt-5.5", tokenCount: 0, estimatedCostUSD: 0, isActive: false,
                             startDate: nil, lastActiveDate: nil, didComplete: false)
            }
            return row
        }
        let input = [
            root(oldest, rollouts: [exact]),                 // the newest rollout is the one T3 knows
            root(oldest, rollouts: [exact, second]),         // two different titles
            root(oldest, rollouts: [shared, exact]),         // one rollout has no exact title
            root(oldest, rollouts: [exact], type: "worker"), // a spawned agent, not a rollout
            root(shared, rollouts: [exact]),                 // the root's own match decides
            root(second, rollouts: [exact]),                 // its own title beats the rollout's
        ]
        let resolver = T3ThreadTitles(home: fixture.home)
        let output = await T3LocalSessionNaming.applying(to: input, titles: resolver)
        XCTAssertEqual(output.map(\.t3Title), ["Fixture Codex thread", nil, nil, nil, nil, "Another Codex thread"])
        XCTAssertEqual(output.map(\.displayName), ["Fixture Codex thread", "Provider fallback 2", "Provider fallback 2",
                                                   "Provider fallback 2", "Provider fallback 2", "Another Codex thread"])
        XCTAssertEqual(output.map { $0.subagents.map(\.displayName) }, input.map { $0.subagents.map(\.displayName) })
        XCTAssertEqual(resolver.queryCount, 1, "rollout IDs go into the same batched lookup")
        _ = await T3LocalSessionNaming.applying(to: input, titles: resolver)
        XCTAssertEqual(resolver.queryCount, 1, "unchanged scans do not query")
    }

    /// #206: two T3 threads in one folder are two rows; a session T3 does not
    /// know stays under the oldest, and one thread's rollouts stay one row.
    @MainActor
    func testTwoT3ThreadsInOneFolderAreTwoRows() async throws {
        let fixture = try Fixture()
        let writer = try fixture.open(wal: false)
        defer { sqlite3_close(writer) }
        let second = "12345678-abcd-4234-8234-123456789141"
        let unknown = "12345678-abcd-4234-8234-123456789143"
        try fixture.execute("""
            INSERT INTO orchestration_v2_projection_threads VALUES ('second','Second Claude thread',NULL);
            INSERT INTO orchestration_v2_projection_provider_threads VALUES ('second',NULL,'claudeAgent',
            '{"nativeThreadRef":{"driver":"claudeAgent","nativeId":"\(second)","strength":"strong"}}');
            """, on: writer)
        func row(_ id: String) -> ClaudeSession {
            var row = session(id)
            row.subagents = []
            return row
        }
        let sessions = [exact, second, unknown].map(row)
        let old = await T3LocalSessionNaming.conversations(of: sessions, titles: T3ThreadTitles(home: fixture.home))
        XCTAssertTrue(old.isEmpty, "an older T3 layout has names only")
        try fixture.execute("""
            ALTER TABLE orchestration_v2_projection_threads ADD COLUMN archived_at TEXT;
            ALTER TABLE orchestration_v2_projection_threads ADD COLUMN payload_json TEXT NOT NULL DEFAULT '{}';
            ALTER TABLE orchestration_v2_projection_provider_threads ADD COLUMN provider_thread_id TEXT;
            CREATE TABLE orchestration_v2_projection_run_attempts (thread_id TEXT, provider_thread_id TEXT, payload_json TEXT);
            UPDATE orchestration_v2_projection_threads SET title = 'First Claude thread' WHERE thread_id = 'claude';
            """, on: writer)
        let titles = T3ThreadTitles(home: fixture.home)
        let conversations = await T3LocalSessionNaming.conversations(of: sessions, titles: titles)
        XCTAssertEqual(conversations.count, 2)
        XCTAssertNotEqual(conversations[exact], conversations[second])
        let grouped = SessionScanner.groupSameCwdSessions(sessions, conversations: conversations)
        let named = await T3LocalSessionNaming.applying(to: grouped, titles: titles)
        XCTAssertEqual(Set(named.map(\.displayName)), ["First Claude thread", "Second Claude thread"])
        XCTAssertEqual(named.flatMap(\.subagents).map(\.id), [unknown])
        XCTAssertEqual(SessionScanner.groupSameCwdSessions(sessions).count, 1, "without T3 the folder is one row")
        let alone = await T3LocalSessionNaming.conversations(of: [row(exact)], titles: T3ThreadTitles(home: fixture.home))
        XCTAssertTrue(alone.isEmpty, "nothing is asked while no folder is shared")
    }

    /// #206: a settled thread leaves the live list once it is idle.
    @MainActor
    func testASettledThreadLeavesTheLiveListOnlyOnceIdle() {
        var row = session(exact)
        row.subagents = []
        XCTAssertFalse(row.leavesLiveList)
        row.isSettledInT3 = true
        XCTAssertFalse(row.leavesLiveList, "it still works")
        row.currentTaskIsActive = false
        row.currentTaskStart = nil
        XCTAssertTrue(row.leavesLiveList)
        row.isSettledInT3 = false
        XCTAssertFalse(row.leavesLiveList)
    }

    /// #206: T3's title, then the tool's own title, then the folder a person
    /// named, then the tool, as the Linux collector names a row.
    @MainActor
    func testARowIsNamedByT3ThenTheToolThenItsFolder() {
        var row = session(exact)
        row.displayNameOverride = nil
        row.labelOrdinal = nil
        XCTAssertEqual(row.displayName, "fixture", "the folder a person named")
        row.toolTitle = SessionFolderName.toolTitle("Chosen title")
        XCTAssertEqual(row.displayName, "Chosen title", "the tool's own title comes before the folder")
        row.t3Title = "Thread title"
        XCTAssertEqual(row.displayName, "Thread title")
        row.t3Title = nil
        for generated in ["DEADBEEFCAFE", "2026.12.21-fix", "9f2a6c1", "   "] {
            row.toolTitle = SessionFolderName.toolTitle(generated)
            XCTAssertEqual(row.displayName, "fixture", "\(generated.debugDescription) is no title")
        }
    }

    /// #206: the popover has the facts the row does not show, or nothing.
    @MainActor
    func testTheRowPopoverHasOnlyNewFacts() {
        var row = session(exact)
        row.t3Title = "Short title"
        row.project = "fixture-repository"
        row.gitBranch = "fixture-branch"
        let facts = row.rowFacts(shownName: "Short title", rowShowsUsage: false)
        XCTAssertFalse(facts.contains("Short title"), "the row has the name")
        for fact in ["fixture-repository", "fixture-branch", "427"] { XCTAssertTrue(facts.contains(fact), fact) }
        XCTAssertFalse(facts.contains(exact), "no internal identifier")
        XCTAssertFalse(facts.contains(row.cwd + "\n"), "no path")
        let peer = PeerSession(id: "opaque-row-id", provider: "codex", status: "working")
        XCTAssertEqual(peer.rowFacts(machine: nil, rowShowsUsage: true), "")
        XCTAssertTrue(peer.rowFacts(machine: "Fixture machine", rowShowsUsage: false).contains("Fixture machine"))
    }

    @MainActor
    func testNativeNamesAndExportReachDashboardAndOptInPeer() async throws {
        let fixture = try Fixture()
        sqlite3_close(try fixture.open(wal: false))
        let before = try fixture.files()
        let input = [session(exact), session(exact, provider: .codex), session("ses_fixtureAlpha123", provider: .opencode),
                     session(exact, provider: SessionProvider(rawValue: "hermes")!),
                     session(exact, provider: .opencode), session(exact.uppercased())]
            + (2...10).map { session(String(format: "12345678-abcd-4234-8234-123456789%03d", $0)) }
        let output = await T3LocalSessionNaming.applying(to: input, titles: T3ThreadTitles(home: fixture.home))
        XCTAssertEqual(output.map(\.displayName), ["  Fixture Claude thread  ", "Fixture Codex thread", "Fixture OpenCode thread"]
            + Array(repeating: "Provider fallback 2", count: input.count - 3))
        for (original, named) in zip(input, output) {
            var restored = named
            restored.t3Title = original.t3Title
            restored.hidesProviderTitle = original.hidesProviderTitle
            XCTAssertEqual(SemanticDigest.canonical(restored), SemanticDigest.canonical(original))
            XCTAssertEqual(named.subagents.first?.displayName, "Original child")
        }
        XCTAssertEqual(try fixture.files(), before)

        let state = fixture.home.appendingPathComponent("state.json")
        let blob = fixture.home.appendingPathComponent("blob.json")
        let exporter = ExternalStateExporter(outputURL: state, blobWorldOutputURL: blob)
        let keyStore = AccessKeyStore(directory: fixture.home.appendingPathComponent("keys"))
        let accessLog = ServerAccessLog(url: fixture.home.appendingPathComponent("access-log/events.json"))
        func listener(sharing: Bool) -> PeerStateHTTPServer {
            let server = PeerStateHTTPServer(port: 0, statePath: blob, keyStore: keyStore,
                shareSessionNames: { sharing }, accessLog: accessLog, interfaceAddresses: { [] })
            server.start(network: PeerNetworkSettings(), onReady: {}, onFailure: { XCTFail("\($0)") })
            return server
        }
        let receiver = URLSession(configuration: .ephemeral)
        let optedIn = listener(sharing: true), optedOut = listener(sharing: false)
        defer { optedIn.stop(); optedOut.stop(); receiver.invalidateAndCancel() }
        func read(_ server: PeerStateHTTPServer) async throws -> Data {
            let port = try XCTUnwrap(server.boundPort)
            XCTAssertNotEqual(port, 0)
            let (data, response) = try await receiver.data(from: URL(string: "http://127.0.0.1:\(port)/api/state")!)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            return data
        }
        let weekly = ExternalStateExporter.WeeklyAggregate(tokens: 0, costUSD: 0, activeSeconds: 0)
        // Each provider uses the same synthetic native ID to exercise the
        // provider match; export them separately to model unique roster IDs.
        for var row in output.prefix(3) {
            // T3 can put its label into the provider’s own OpenCode title.
            if row.provider == .opencode { row.displayNameOverride = row.t3Title }
            exporter.export(claudeSessions: row.provider.rawValue == "claude" ? [row] : [],
                codexSessions: row.provider == .codex ? [row] : [],
                opencodeSessions: row.provider == .opencode ? [row] : [], claudeRateLimits: nil, codexRateLimits: nil,
                claudeWeekly: weekly, codexWeekly: weekly)
            let fallback = try Data(contentsOf: state)
            XCTAssertFalse(String(decoding: fallback, as: UTF8.self).contains(row.displayName))
            let local = try Data(contentsOf: fixture.home.appendingPathComponent("blob.json"))
            let dashboard = try DashboardStateDTO(legacyExport: local)
            XCTAssertEqual(dashboard.sessions.first?.displayName, row.displayName)
            XCTAssertEqual(dashboard.sessions.first?.tokens.total, 427)
            XCTAssertEqual(dashboard.sessions.first?.costs.totalUSD, 0.125)
            let shared = try await read(optedIn)
            let hidden = try await read(optedOut)
            let peer = try XCTUnwrap(PeerState.decode(shared).sessions.first)
            let privatePeer = try XCTUnwrap(PeerState.decode(hidden).sessions.first)
            XCTAssertEqual(peer.name, row.displayName)
            XCTAssertTrue(peer.hasExactT3Title)
            XCTAssertFalse(privatePeer.hasExactT3Title)
            XCTAssertEqual(peer.id, privatePeer.id)
            XCTAssertNotEqual(peer.id, row.id)
            XCTAssertNotEqual(privatePeer.name, row.displayName)
            XCTAssertEqual(try DashboardStateDTO(legacyExport: shared).sessions.first?.displayName, row.displayName)
            XCTAssertNotEqual(try DashboardStateDTO(legacyExport: hidden).sessions.first?.displayName, row.displayName)
            for data in [local, shared, hidden] {
                XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("fixture-private-payload"))
            }
        }
    }

    @MainActor
    func testNativeDashboardAndLegacyPeerUseSeparateTitleRoutes() throws {
        let data = Data(#"{"schemaVersion":1,"machineName":"Fixture","generatedAt":"2026-01-01T00:00:00Z","sessions":[{"id":"12345678-abcd-4234-8234-123456789001","provider":"claude","role":"session","status":"working","displayName":"Provider fallback"}]}"#.utf8)
        let title = "Exact T3 — browser & desktop"
        let companion = T3DashboardTitles(state: data, titles: [.init(provider: "claude", id: exact, title: title)])
        let named = try XCTUnwrap(companion.applying(to: data))
        let on = try NetworkStateProjection.encode(named, keepDisplayNames: true)
        let off = try NetworkStateProjection.encode(named, keepDisplayNames: false)
        func response(_ path: String, peerWire: Data?, companion: T3DashboardTitles?) throws -> String {
            let result = DashboardLocalHTTP.respond(to: Data("GET \(path) HTTP/1.1\r\nHost: localhost:8077".utf8),
                peerIsLoopback: true, page: { _ in nil }, blobAsset: { _ in nil }, legacyState: { nil },
                stateSnapshot: { .data(data) }, localSessionTitles: { companion },
                peerSnapshot: { (peerWire != nil, "live", peerWire) }, now: Date(timeIntervalSince1970: 1_767_225_600))
            XCTAssertEqual(result.status, 200)
            return String(decoding: result.body, as: UTF8.self)
        }
        let legacy = try response("/api/state", peerWire: on, companion: companion)
        XCTAssertFalse(legacy.contains(title))
        XCTAssertTrue(legacy.contains("Claude session"))
        XCTAssertFalse(legacy.contains("Provider fallback"))
        let withoutLocalTitle = try response("/api/dashboard-state", peerWire: on, companion: nil)
        XCTAssertTrue(withoutLocalTitle.contains(title))
        XCTAssertTrue(withoutLocalTitle.contains("Provider fallback"))
        let offDashboard = try response("/api/dashboard-state", peerWire: off, companion: companion)
        XCTAssertEqual(offDashboard.components(separatedBy: title).count, 2) // Local only.
        let stale = T3DashboardTitles(state: data + Data(" ".utf8), titles: [.init(provider: "claude", id: exact, title: title)])
        XCTAssertNil(stale.applying(to: data))
    }

    @MainActor
    func testNativeOverviewAndPeerBlobDoNotNumberExactTitles() async throws {
        let fixture = try Fixture()
        let writer = try fixture.open(wal: false)
        defer { sqlite3_close(writer) }
        let other = "12345678-abcd-4234-8234-123456789011"
        try fixture.execute("""
            UPDATE orchestration_v2_projection_threads SET title='An identical T3 title' WHERE thread_id='claude';
            INSERT INTO orchestration_v2_projection_threads VALUES ('test','An identical T3 title',NULL);
            INSERT INTO orchestration_v2_projection_provider_threads VALUES
            ('test',NULL,'claudeAgent','{"nativeThreadRef":{"driver":"claudeAgent","nativeId":"\(other)","strength":"strong"}}');
            """, on: writer)
        let local = await T3LocalSessionNaming.applying(to: [session(exact), session(other)], titles: T3ThreadTitles(home: fixture.home))
        let raw = Data(#"{"schemaVersion":1,"sessions":[{"id":"one","provider":"claude","role":"session","displayName":"An identical T3 title","displayNameSource":"t3","status":"working","operationalState":"working"},{"id":"two","provider":"claude","role":"session","displayName":"An identical T3 title","displayNameSource":"t3","status":"working","operationalState":"working"}]}"#.utf8)
        let state = try PeerState.decode(NetworkStateProjection.encode(raw, keepDisplayNames: true))
        let overview = DashboardOverviewActivity(local: local, visiblePeerSessions: state.sessions,
            peerIdentity: "fixture-peer", peerLabel: "Fixture")
        XCTAssertEqual(overview.entries.map(\.name), Array(repeating: "An identical T3 title", count: 4))
        let blobs = PeerBlobFeed.sessions(from: state)
        XCTAssertEqual(blobs.map(\.displayName), ["An identical T3 title", "An identical T3 title"])
        XCTAssertEqual(blobs.map(\.displayNameSource), ["t3", "t3"])
    }

    @MainActor
    func testLegacyFallbackHidesOpenCodeCopyAcrossT3RenameAndLostBinding() async throws {
        // T3 updates the OpenCode copy on the next turn, not on rename.
        let fixture = try Fixture()
        let writer = try fixture.open(wal: true)
        defer { sqlite3_close(writer) }
        let privateState = fixture.home.appendingPathComponent("fixture-repo")
        let resolver = T3ThreadTitles(home: fixture.home, provenanceDirectory: privateState)
        let originalTitle = "Fixture OpenCode thread"
        var openCode = session("ses_fixtureAlpha123", provider: .opencode)
        openCode.displayNameOverride = OpenCodeSessionRules.displayName(title: originalTitle, directory: "/fixture")
        openCode.labelOrdinal = nil
        let state = fixture.home.appendingPathComponent("state.json")
        let blob = fixture.home.appendingPathComponent("blob.json")
        let exporter = ExternalStateExporter(outputURL: state, blobWorldOutputURL: blob)
        let weekly = ExternalStateExporter.WeeklyAggregate(tokens: 0, costUSD: 0, activeSeconds: 0)

        func publish(_ expectedTitle: String?, with resolver: T3ThreadTitles) async throws {
            let rows = await T3LocalSessionNaming.applying(to: [openCode], titles: resolver)
            XCTAssertEqual(rows.first?.t3Title, expectedTitle)
            exporter.export(claudeSessions: [], codexSessions: [], opencodeSessions: rows,
                claudeRateLimits: nil, codexRateLimits: nil, claudeWeekly: weekly, codexWeekly: weekly)
            let raw = try Data(contentsOf: state)
            let response = DashboardLocalHTTP.respond(to: Data("GET /api/state HTTP/1.1\r\nHost: localhost:8077".utf8),
                peerIsLoopback: true, page: { _ in nil }, blobAsset: { _ in nil }, legacyState: { nil },
                stateSnapshot: { .data(raw) })
            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(try PeerState.decode(response.body).sessions.first?.name, "OpenCode session")
            let named = try Data(contentsOf: blob)
            let off = try NetworkStateProjection.encode(named, keepDisplayNames: false)
            XCTAssertFalse(String(decoding: off, as: UTF8.self).contains(originalTitle))
            let on = try NetworkStateProjection.encode(named, keepDisplayNames: true)
            XCTAssertEqual(try PeerState.decode(on).sessions.first?.name, expectedTitle ?? "Session")
        }

        try await publish(originalTitle, with: resolver)
        try fixture.execute("UPDATE orchestration_v2_projection_threads SET title='Renamed in T3' WHERE thread_id='opencode'", on: writer)
        try await publish("Renamed in T3", with: resolver)
        try fixture.execute("DELETE FROM orchestration_v2_projection_provider_threads WHERE thread_id='opencode'", on: writer)
        try await publish(nil, with: resolver)
        try await publish(nil, with: T3ThreadTitles(home: fixture.home, provenanceDirectory: privateState))
    }

    @MainActor
    func testLegacyOpenCodeNamesRequireOptInRegardlessOfBindingAgeOrRestart() async throws {
        let fixture = try Fixture()
        let copy = "Private T3 thread name"
        let ordinary = "Standalone OpenCode title"
        let nativeID = "ses_nativeFixtureStart"
        let db = try fixture.open(wal: true)
        defer { sqlite3_close(db) }
        try fixture.execute("INSERT INTO orchestration_v2_projection_threads VALUES ('t3-new','\(copy)',NULL)", on: db)
        let provider = fixture.home.appendingPathComponent("opencode.db")
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(provider.path, &connection), SQLITE_OK)
        let native = try XCTUnwrap(connection)
        defer { sqlite3_close(native) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let milliseconds = Int64(now.timeIntervalSince1970 * 1_000)
        try fixture.execute("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE session (id TEXT PRIMARY KEY, project_id TEXT, parent_id TEXT, directory TEXT NOT NULL, title TEXT NOT NULL,
                agent TEXT, model TEXT, cost REAL, tokens_input INTEGER, tokens_output INTEGER,
                tokens_reasoning INTEGER, tokens_cache_read INTEGER, tokens_cache_write INTEGER,
                time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, time_archived INTEGER);
            INSERT INTO session VALUES ('\(nativeID)', 'project', NULL, '/fixture', '\(copy)', 'build', NULL, 0, 0, 0, 0, 0, 0,
                \(milliseconds), \(milliseconds), NULL);
            INSERT INTO session VALUES ('ses_standaloneFixture', 'project', NULL, '/fixture', '\(ordinary)', 'build', NULL, 0, 0, 0, 0, 0, 0,
                \(milliseconds), \(milliseconds), NULL);
            """, on: native)
        let reading = OpenCodeSessionReader.readSessions(databasePath: provider.path)
        XCTAssertTrue(reading.wasReadable && !reading.isSchemaDegraded)
        let roots = OpenCodeSessionRules.rosterRoots(reading.rows, now: now, openCodeProcessRunning: true, processObservationIsAuthoritative: true)
        XCTAssertEqual(roots.count, 2)
        let scan = OpenCodeProviderScanService.Snapshot(roots: roots, childrenByParent: [:], observedAt: now, wasReadable: true,
            schemaDegraded: false, skippedMalformedRows: 0, openCodeProcessRunning: true, processObservationIsAuthoritative: true,
            weeklyBySession: [:], ledgerSweep: nil)
        let input = OpenCodeProviderScanService.materialize(scan, now: now)
        let resolver = T3ThreadTitles(home: fixture.home)
        let state = fixture.home.appendingPathComponent("state.json")
        let blob = fixture.home.appendingPathComponent("blob.json")
        let exporter = ExternalStateExporter(outputURL: state, blobWorldOutputURL: blob)
        let weekly = ExternalStateExporter.WeeklyAggregate(tokens: 0, costUSD: 0, activeSeconds: 0)
        let keys = AccessKeyStore(directory: fixture.home.appendingPathComponent("fixture-keys"))
        let accessLog = ServerAccessLog(url: fixture.home.appendingPathComponent("access-log/events.json"))
        func listener(sharing: Bool) -> PeerStateHTTPServer {
            let server = PeerStateHTTPServer(port: 0, statePath: blob, keyStore: keys,
                shareSessionNames: { sharing }, accessLog: accessLog, interfaceAddresses: { [] })
            server.start(network: PeerNetworkSettings(), onReady: {}, onFailure: { XCTFail("\($0)") })
            return server
        }
        let optedOut = listener(sharing: false), optedIn = listener(sharing: true)
        let receiver = URLSession(configuration: .ephemeral)
        defer { optedOut.stop(); optedIn.stop(); receiver.invalidateAndCancel() }
        func peer(_ listener: PeerStateHTTPServer) async throws -> [String] {
            let port = try XCTUnwrap(listener.boundPort)
            let (data, response) = try await receiver.data(from: URL(string: "http://127.0.0.1:\(port)/api/state")!)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            return try PeerState.decode(data).sessions.map(\.name).sorted()
        }
        func publish(_ rows: [ClaudeSession], phase: String) async throws {
            exporter.export(claudeSessions: [], codexSessions: [], opencodeSessions: rows, claudeRateLimits: nil,
                codexRateLimits: nil, claudeWeekly: weekly, codexWeekly: weekly)
            let bytes = try Data(contentsOf: state)
            func respond(_ path: String, sharing: Bool) -> DashboardLocalHTTP.Response {
                DashboardLocalHTTP.respond(to: Data("GET \(path) HTTP/1.1\r\nHost: 192.168.77.3:8077".utf8),
                    peerIsLoopback: false, listenerAddress: "192.168.77.3", peerAddress: "192.168.77.9",
                    network: DashboardNetworkSettings(lan: true, requireKeyOnLAN: false),
                    keyAccess: DashboardKeyAccess(store: keys, sessions: DashboardAccessSessions(), requireKeyOnThisMac: false),
                    page: { _ in nil }, blobAsset: { _ in nil }, legacyState: { nil }, stateSnapshot: { .data(bytes) },
                    localSessionTitles: {
                        guard let data = try? Data(contentsOf: fixture.home.appendingPathComponent(T3DashboardTitles.fileName)) else { return nil }
                        return try? JSONDecoder().decode(T3DashboardTitles.self, from: data)
                    }, shareSessionNames: sharing)
            }
            let dashboard = respond("/api/dashboard-state", sharing: false)
            XCTAssertEqual(dashboard.status, 200, phase)
            let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: dashboard.body) as? [String: Any])
            let machines = try XCTUnwrap(envelope["machines"] as? [[String: Any]])
            let local = try XCTUnwrap(machines.first { $0["origin"] as? String == "local" }?["state"] as? [String: Any])
            let localRows = try XCTUnwrap(local["sessions"] as? [[String: Any]])
            XCTAssertEqual(localRows.compactMap { $0["displayName"] as? String }.sorted(), [copy, ordinary].sorted(), phase)
            XCTAssertEqual(localRows.filter { $0["displayNameSource"] as? String == "t3" }.count,
                           rows.filter { $0.t3Title != nil }.count, phase)
            let off = try await peer(optedOut)
            let on = try await peer(optedIn)
            XCTAssertEqual(off, ["OpenCode session", "OpenCode session"], "8078 sharing off: \(phase)")
            XCTAssertEqual(on, [copy, ordinary].sorted(), "8078 sharing on: \(phase)")
            for (sharing, expected) in [(false, off), (true, on), (false, off)] {
                let reply = respond("/api/state", sharing: sharing)
                XCTAssertEqual(reply.status, 200, phase)
                let legacy = try PeerState.decode(reply.body).sessions
                XCTAssertEqual(legacy.map(\.name).sorted(), expected, "8077 sharing=\(sharing): \(phase)")
                XCTAssertEqual(legacy.filter(\.hasExactT3Title).count,
                               sharing ? rows.filter { $0.t3Title != nil }.count : 0, phase)
            }
            XCTAssertEqual(rows.map(\.displayName).sorted(), [copy, ordinary].sorted(), "native: \(phase)")
        }
        let noStore = T3ThreadTitles(home: fixture.home.appendingPathComponent("no-t3"))
        try await publish(await T3LocalSessionNaming.applying(to: input, titles: noStore), phase: "no T3 store")
        XCTAssertEqual(noStore.queryCount, 0)

        try fixture.execute("""
            BEGIN IMMEDIATE;
            INSERT INTO orchestration_v2_projection_provider_threads (thread_id,owner_node_id,driver,payload_json)
              VALUES ('t3-new',NULL,'opencode','{"nativeThreadRef":{"driver":"opencode","nativeId":"\(nativeID)","strength":"strong"}}');
            """, on: db)
        let pending = await T3LocalSessionNaming.applying(to: input, titles: resolver)
        try await publish(pending, phase: "T3 WAL binding not yet committed")
        XCTAssertEqual(resolver.queryCount, 1)

        // Simulate an old row / a +60s wall clock jump analytically using the
        // same production materializer with a later observation. No sleep or
        // T3 clock is needed: the network gate never uses the creation stamp.
        let later = now.addingTimeInterval(60)
        let laterInput = OpenCodeProviderScanService.materialize(scan, now: later)
        let warm = await T3LocalSessionNaming.applying(to: laterInput, titles: resolver)
        try await publish(warm, phase: "past 30 seconds with the same uncommitted binding")
        XCTAssertEqual(resolver.queryCount, 1, "time cannot add a SQLite query")
        let restarted = T3ThreadTitles(home: fixture.home)
        try await publish(await T3LocalSessionNaming.applying(to: laterInput, titles: restarted),
                          phase: "restart while the binding is still uncommitted")
        XCTAssertEqual(restarted.queryCount, 1)

        try fixture.execute("COMMIT", on: db)
        let bound = await T3LocalSessionNaming.applying(to: laterInput, titles: resolver)
        try await publish(bound, phase: "same WAL transaction committed")
        XCTAssertEqual(resolver.queryCount, 2)
        let unchanged = await T3LocalSessionNaming.applying(to: laterInput, titles: resolver)
        XCTAssertEqual(unchanged.map(\.t3Title), bound.map(\.t3Title))
        XCTAssertEqual(resolver.queryCount, 2, "unchanged polls do not query")
    }

    @MainActor
    func testLargeT3HistoryDoesNotLeakOrRetainRenamedAndDeletedTitles() async throws {
        let fixture = try Fixture()
        var writer: OpaquePointer? = try fixture.open(wal: true)
        defer { if let writer { sqlite3_close(writer) } }
        let db = try XCTUnwrap(writer)
        let resolver = T3ThreadTitles(home: fixture.home)
        let old = "Fixture OpenCode thread"
        let renamed = "Rename after 4096 history rows"
        let ordinary = "Standalone OpenCode title"
        func openCode(_ id: String, title: String) -> ClaudeSession {
            var row = session(id, provider: .opencode)
            row.displayNameOverride = OpenCodeSessionRules.displayName(title: title, directory: "/fixture")
            row.labelOrdinal = nil
            return row
        }
        let input = [openCode("ses_fixtureAlpha123", title: old),
                     openCode("ses_fixtureStandalone", title: ordinary)]
        let state = fixture.home.appendingPathComponent("state.json")
        let blob = fixture.home.appendingPathComponent("blob.json")
        let exporter = ExternalStateExporter(outputURL: state, blobWorldOutputURL: blob)
        let weekly = ExternalStateExporter.WeeklyAggregate(tokens: 0, costUSD: 0, activeSeconds: 0)

        func publish(_ resolver: T3ThreadTitles, title: String?, phase: String) async throws {
            let rows = await T3LocalSessionNaming.applying(to: input, titles: resolver)
            let named = [title ?? "Session", ordinary].sorted()
            XCTAssertEqual(rows.map(\.t3Title), [title, nil], phase)
            XCTAssertEqual(rows.map(\.displayName).sorted(), named, "native: \(phase)")
            XCTAssertEqual(rows.map(\.hidesProviderTitle), [true, false], phase)
            exporter.export(claudeSessions: [], codexSessions: [], opencodeSessions: rows,
                claudeRateLimits: nil, codexRateLimits: nil, claudeWeekly: weekly, codexWeekly: weekly)
            let raw = try Data(contentsOf: state)
            let response = DashboardLocalHTTP.respond(to: Data("GET /api/state HTTP/1.1\r\nHost: localhost:8077".utf8),
                peerIsLoopback: true, page: { _ in nil }, blobAsset: { _ in nil }, legacyState: { nil },
                stateSnapshot: { .data(raw) })
            XCTAssertEqual(response.status, 200, phase)
            XCTAssertEqual(try PeerState.decode(response.body).sessions.map(\.name).sorted(),
                           ["OpenCode session", "OpenCode session"], "legacy: \(phase)")
            let published = try Data(contentsOf: blob)
            XCTAssertEqual(try DashboardStateDTO(legacyExport: published).sessions.map(\.displayName).sorted(),
                           named, "dashboard: \(phase)")
            let on = try NetworkStateProjection.encode(published, keepDisplayNames: true)
            XCTAssertEqual(try PeerState.decode(on).sessions.map(\.name).sorted(), named, "opted-in peer: \(phase)")
            let off = try NetworkStateProjection.encode(published, keepDisplayNames: false)
            XCTAssertFalse(String(decoding: off, as: UTF8.self).contains(old), phase)
        }

        try await publish(resolver, title: old, phase: "warm before history grows")
        try fixture.execute("""
            BEGIN;
            WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<4096)
              INSERT INTO orchestration_v2_projection_threads
              SELECT printf('history-%d', i), printf('History title %d', i), NULL FROM n;
            WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<4096)
              INSERT INTO orchestration_v2_projection_provider_threads
              SELECT printf('history-%d', i), NULL, 'claudeAgent',
                json_object('nativeThreadRef', json_object('driver','claudeAgent','nativeId',
                  printf('deadbeef-abcd-4234-8234-%012d',i),'strength','strong')) FROM n;
            UPDATE orchestration_v2_projection_threads SET title='\(renamed)' WHERE thread_id='opencode';
            COMMIT;
            """, on: db)
        try await publish(resolver, title: renamed, phase: "warm after rename")
        try await publish(T3ThreadTitles(home: fixture.home), title: renamed, phase: "fresh after rename")
        try fixture.execute("UPDATE orchestration_v2_projection_threads SET deleted_at='now' WHERE thread_id='opencode'", on: db)
        try await publish(resolver, title: nil, phase: "warm after soft delete with WAL open")
        var persist: Int32 = 0
        XCTAssertEqual(sqlite3_file_control(db, "main", SQLITE_FCNTL_PERSIST_WAL, &persist), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
        writer = nil
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path), ["statev2.sqlite"])
        try await publish(resolver, title: nil, phase: "warm after clean close")
        try await publish(T3ThreadTitles(home: fixture.home), title: nil, phase: "fresh after soft delete")
    }

    @MainActor
    func testUnreadableT3DatabaseHidesOnlyKnownOpenCodeCopiesAndKeepsLastGoodTitles() async throws {
        let fixture = try Fixture()
        let privateState = fixture.home.appendingPathComponent("fixture-repo")
        let bound = session("ses_fixtureAlpha123", provider: .opencode)
        var unrelated = session("ses_fixtureStandalone", provider: .opencode)
        unrelated.labelOrdinal = nil
        let mainLabel = OpenCodeSessionRules.displayName(title: " Standalone OpenCode title ", directory: "/fixture")
        unrelated.displayNameOverride = mainLabel
        let input = [bound, unrelated, session(exact)]
        let resolver = T3ThreadTitles(home: fixture.home, provenanceDirectory: privateState)
        XCTAssertEqual(sqlite3_close(try fixture.open(wal: false)), SQLITE_OK)
        let valid = try Data(contentsOf: fixture.database)
        let initial = await T3LocalSessionNaming.applying(to: input, titles: resolver)
        XCTAssertEqual(initial.map(\.displayName), ["Fixture OpenCode thread", mainLabel, "  Fixture Claude thread  "])
        XCTAssertEqual(initial.map(\.hidesProviderTitle), [true, false, false])

        let invalid = Data("not a database".utf8)
        try invalid.write(to: fixture.database)
        let warm = await T3LocalSessionNaming.applying(to: input, titles: resolver)
        XCTAssertEqual(warm.map(\.displayName), initial.map(\.displayName), "a failed refresh must not erase good titles")
        _ = resolver.snapshot(for: Set(input.compactMap {
            T3ThreadTitles.SessionKey(provider: $0.provider.rawValue, sessionID: $0.id)
        }))
        XCTAssertEqual(resolver.queryCount, 3, "retry even if the failed generation is unchanged")
        let cold = T3ThreadTitles(home: fixture.home, provenanceDirectory: privateState)
        var marked = session("ses_fixtureExplicitT3Marker", provider: .opencode)
        marked.hidesProviderTitle = true
        let hidden = await T3LocalSessionNaming.applying(to: input + [marked], titles: cold)
        XCTAssertEqual(hidden.map(\.hidesProviderTitle), [true, false, false, true])
        XCTAssertEqual(hidden.map(\.displayName), ["Session", mainLabel, "Provider fallback 2", "Session"])
        let unmarked = await T3LocalSessionNaming.applying(to: [unrelated], titles: T3ThreadTitles(home: fixture.home))
        XCTAssertEqual(unmarked.first?.displayName, mainLabel)
        XCTAssertEqual(try fixture.files(), ["statev2.sqlite": invalid])

        try valid.write(to: fixture.database)
        let recovered = await T3LocalSessionNaming.applying(to: input, titles: cold)
        XCTAssertEqual(recovered.map(\.displayName), initial.map(\.displayName))
    }

    @MainActor
    func testLargeCheckpointedWALRetainsExactTitlesAfterCloseAndRestart() async throws {
        let fixture = try Fixture()
        let privateState = fixture.home.appendingPathComponent("fixture-repo")
        let resolver = T3ThreadTitles(home: fixture.home, provenanceDirectory: privateState)
        let openCode = session("ses_fixtureAlpha123", provider: .opencode)
        let input = [session(exact), openCode]
        var db: OpaquePointer? = try fixture.open(wal: true)
        defer { if let db { sqlite3_close(db) } }
        let writer = try XCTUnwrap(db)
        try fixture.execute("""
            PRAGMA synchronous=OFF;
            CREATE TABLE orchestration_v2_projection_turn_items (payload_json TEXT);
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<257)
            INSERT INTO orchestration_v2_projection_turn_items SELECT zeroblob(1048576) FROM n;
            """, on: writer)
        let live = await T3LocalSessionNaming.applying(to: input, titles: resolver)
        XCTAssertEqual(live.map(\.displayName), ["  Fixture Claude thread  ", "Fixture OpenCode thread"])
        try fixture.execute("UPDATE orchestration_v2_projection_threads SET title='  Renamed just before close  ' WHERE thread_id='opencode'", on: writer)
        var persist: Int32 = 0
        XCTAssertEqual(sqlite3_file_control(writer, "main", SQLITE_FCNTL_PERSIST_WAL, &persist), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(writer), SQLITE_OK)
        db = nil

        let fm = FileManager.default
        let closed = try fm.attributesOfItem(atPath: fixture.database.path)
        let size = try XCTUnwrap(closed[.size] as? NSNumber)
        XCTAssertGreaterThan(size.int64Value, 256 * 1024 * 1024)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: fixture.folder.path), ["statev2.sqlite"])
        for reader in [resolver, T3ThreadTitles(home: fixture.home, provenanceDirectory: privateState)] {
            let rows = await T3LocalSessionNaming.applying(to: input, titles: reader)
            XCTAssertEqual(rows.map(\.displayName), ["  Fixture Claude thread  ", "  Renamed just before close  "])
            XCTAssertEqual(rows.map(\.t3Title), rows.map { Optional($0.displayName) })
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: fixture.folder.path), ["statev2.sqlite"])
        let after = try fm.attributesOfItem(atPath: fixture.database.path)
        for key: FileAttributeKey in [.size, .systemFileNumber, .modificationDate] {
            XCTAssertEqual(after[key] as? NSObject, closed[key] as? NSObject)
        }
    }

    func testSpacePaddedAbsolutePathIsRejectedByDashboardAndPeer() throws {
        let title = "  /opt/acme/internal/roadmap.md  "
        let raw = Data(#"{"schemaVersion":1,"sessions":[{"id":"12345678-abcd-4234-8234-123456789001","provider":"claude","role":"session","status":"working","displayName":"Session"}]}"#.utf8)
        let companion = T3DashboardTitles(state: raw, titles: [.init(provider: "claude", id: exact, title: title)])
        XCTAssertNil(companion.applying(to: raw))
        let named = Data(#"{"schemaVersion":1,"sessions":[{"id":"12345678-abcd-4234-8234-123456789001","provider":"claude","role":"session","status":"working","displayNameSource":"t3","displayName":"  /opt/acme/internal/roadmap.md  "}]}"#.utf8)
        let on = try NetworkStateProjection.encode(named, keepDisplayNames: true)
        XCTAssertFalse(String(decoding: on, as: UTF8.self).contains("roadmap.md"))
    }

    @MainActor
    func testLiveWALRenameAndFallbackRepublishWithoutChangingFiles() async throws {
        let fixture = try Fixture()
        let resolver = T3ThreadTitles(home: fixture.home)
        let input = [session(exact)]
        var gate = ScanPublicationGate(ignoring: SessionScanner.scanVolatileFields)
        var rows = await T3LocalSessionNaming.applying(to: input, titles: resolver)
        XCTAssertEqual(rows.first?.displayName, "Provider fallback 2")
        XCTAssertTrue(try fixture.files().isEmpty)
        XCTAssertTrue(gate.admit(rows))

        var db: OpaquePointer? = try fixture.open(wal: true)
        defer { if let db { sqlite3_close(db) } }
        let writer = try XCTUnwrap(db)
        let original = try fixture.files()
        XCTAssertNotNil(original["statev2.sqlite-wal"])
        XCTAssertNotNil(original["statev2.sqlite-shm"])
        rows = await T3LocalSessionNaming.applying(to: input, titles: resolver)
        XCTAssertEqual(rows.first?.displayName, "  Fixture Claude thread  ")
        XCTAssertTrue(gate.admit(rows))
        let afterRead = try fixture.files()
        XCTAssertEqual(afterRead.keys.sorted(), original.keys.sorted())
        for file in original.keys where !file.hasSuffix("-shm") { XCTAssertEqual(afterRead[file], original[file]) }

        try fixture.execute("UPDATE orchestration_v2_projection_threads SET title='Renamed thread' WHERE thread_id='claude';", on: writer)
        let renamed = try fixture.files()
        rows = await T3LocalSessionNaming.applying(to: input, titles: resolver)
        XCTAssertEqual(rows.first?.displayName, "Renamed thread")
        XCTAssertTrue(gate.admit(rows), "a title-only rename reaches observed state")
        XCTAssertFalse(gate.admit(rows))
        let afterRename = try fixture.files()
        XCTAssertEqual(afterRename.keys.sorted(), renamed.keys.sorted())
        // Same-process SQLite connections can update WAL read marks in shm.
        for file in renamed.keys where !file.hasSuffix("-shm") { XCTAssertEqual(afterRename[file], renamed[file]) }

        // Apple's SQLite may persist sidecars by default. This fixture
        // explicitly exercises a clean close with neither sidecar present.
        var persist: Int32 = 0
        XCTAssertEqual(sqlite3_file_control(writer, "main", SQLITE_FCNTL_PERSIST_WAL, &persist), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(writer), SQLITE_OK)
        db = nil
        let closed = try fixture.files()
        XCTAssertEqual(Set(closed.keys), ["statev2.sqlite"])
        rows = await T3LocalSessionNaming.applying(to: input, titles: resolver)
        XCTAssertEqual(rows.first?.displayName, "Renamed thread")
        XCTAssertFalse(gate.admit(rows), "closing the writer does not change the title")
        let coldResolver = T3ThreadTitles(home: fixture.home)
        let cold = coldResolver.snapshot(for: [
            try XCTUnwrap(T3ThreadTitles.SessionKey(provider: "claude", sessionID: exact)),
            try XCTUnwrap(T3ThreadTitles.SessionKey(provider: "opencode", sessionID: "ses_fixtureAlpha123")),
        ])
        XCTAssertEqual(cold.title(provider: "claude", sessionID: exact), "Renamed thread")
        XCTAssertTrue(cold.hidesProviderTitle(provider: "opencode", sessionID: "ses_fixtureAlpha123"))
        XCTAssertEqual(try fixture.files(), closed)

        // Stale classification/open race: even a raw in-place open must not
        // recreate either of the sidecars that the writer just removed.
        let reader = try XCTUnwrap(SQLiteInPlaceRead.open(fixture.database.path))
        _ = sqlite3_exec(reader, "SELECT title FROM orchestration_v2_projection_threads", nil, nil, nil)
        XCTAssertEqual(sqlite3_close(reader), SQLITE_OK)
        XCTAssertEqual(try fixture.files(), closed)

        // A partial WAL layout is not complete evidence of the latest title.
        // Don't reopen the main file as immutable or discard last good data.
        let wal = try XCTUnwrap(renamed["statev2.sqlite-wal"])
        try wal.write(to: fixture.folder.appendingPathComponent("statev2.sqlite-wal"))
        let partial = try fixture.files()
        rows = await T3LocalSessionNaming.applying(to: input, titles: resolver)
        XCTAssertEqual(rows.first?.displayName, "Renamed thread")
        let coldRows = await T3LocalSessionNaming.applying(to: input, titles: T3ThreadTitles(home: fixture.home))
        XCTAssertEqual(coldRows.first?.displayName, "Provider fallback 2")
        XCTAssertEqual(try fixture.files(), partial)
    }
}
