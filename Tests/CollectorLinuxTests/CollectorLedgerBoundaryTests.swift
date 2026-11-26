import ClaudeVisualizerCore
import Foundation
import Glibc
import SQLite3
import VisualizerCollectorKit
import XCTest

private let agentHarness = UsageHarness(rawValue: "hermes")!

/// P5: the read boundary of the Hermes/OpenCode lane against a tool that
/// writes, crashes or switches its journal mode while a round reads
/// (`CollectorLedgerDatabaseMirror`). Every tool here is a separate process
/// (Python's own SQLite) working on a fixture database in a private temporary
/// folder; nothing reads a real home, data folder or port.
///
/// The uncommitted transaction is always the same: 9 000 000 input tokens and
/// a reported cost of 1 234 USD, plus enough rewritten padding that a writer
/// with a small cache spills dirty pages into the database file. None of it
/// may ever reach the ledger or the wire.
final class CollectorLedgerBoundaryTests: XCTestCase {
    static let machineID = UsageLedgerMachineIdentity.machineID(platformUUID: "linux-collector-boundary")
    static let installationID = HermesLedgerInstallationIdentity.installationID(machineID: machineID)
    static let uncommittedMoney: Int64 = 1_234_000_000

    private var fixtures: [UsageFixtureHome] = []
    private var owners: [WALOwnerProcess] = []

    override func tearDown() {
        owners.forEach { $0.stop() }
        owners = []
        fixtures.forEach { $0.remove() }
        fixtures = []
        super.tearDown()
    }

    private func ledger(_ fixture: UsageFixtureHome, environment: [String: String]? = nil) -> CollectorUsageLedger {
        CollectorUsageLedger(.init(dataDirectory: fixture.dataDirectory, environment: environment ?? fixture.environment,
                                   homeURL: fixture.home, machineID: Self.machineID,
                                   proposedInstallationID: Self.installationID))
    }

    /// What the wire carries for one harness: total tokens and every amount.
    struct Wire: Equatable, CustomStringConvertible {
        var tokens: Int64
        var money: [Int64]
        var description: String { "tokens=\(tokens) money=\(money)" }
    }

    private func wire(_ ledger: CollectorUsageLedger, _ harness: UsageHarness) throws -> Wire {
        let facts = try PeerUsageExchange.decode(Data(contentsOf: ledger.usageFactsURL)).facts.filter { $0.harness == harness }
        return Wire(tokens: facts.compactMap(\.counts.totalTokens).reduce(0, +),
                    money: facts.flatMap { $0.money.map(\.amount.value) }.sorted())
    }

    private func assertNothingUncommitted(_ wire: Wire, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThan(wire.tokens, 9_000_000, "\(message): uncommitted tokens published", file: file, line: line)
        XCTAssertFalse(wire.money.contains(Self.uncommittedMoney), "\(message): uncommitted money published",
                       file: file, line: line)
    }

    static let padding = """
    CREATE TABLE padding (v BLOB);
    WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 1000)
      INSERT INTO padding SELECT randomblob(4000) FROM n;
    """

    /// Hermes profile "alpha", rollback mode, padded.
    private func hermesFixture() throws -> UsageFixtureHome {
        let fixture = try UsageFixtureHome()
        fixtures.append(fixture)
        try fixture.writeHermes(profile: "alpha")
        try UsageFixtureHome.sql(fixture.profileDatabase(profile: "alpha"), Self.padding)
        return fixture
    }

    // MARK: Separate-process tools

    /// Python's SQLite, as a tool would run it. Every script prints its
    /// outcome (an error is printed, not raised) and exits 0.
    @discardableResult
    static func runTool(_ script: String, _ file: URL) throws -> String {
        try CollectorUsageLedgerTests.runOwner(script, file)
    }

    /// `runTool` from a non-throwing seam: a tool that does not run fails the
    /// test (and gives nil).
    @discardableResult
    static func tool(_ script: String, _ file: URL, line: UInt = #line) -> String? {
        do { return try runTool(script, file) } catch {
            XCTFail("the tool process did not run: \(error)", line: line)
            return nil
        }
    }

    /// Starts a write on OpenCode's message `oc-m-1` (9 000 000 input tokens,
    /// cost 1 234, provider openrouter), spills dirty pages and dies without
    /// commit or rollback.
    static let openCodeCrashScript = """
    import json, os, sqlite3, sys
    c = sqlite3.connect(sys.argv[1], timeout=0, isolation_level=None)
    try:
        c.execute("PRAGMA cache_size=5")
        c.execute("PRAGMA synchronous=FULL")
        c.execute("BEGIN IMMEDIATE")
        row = c.execute("SELECT data FROM message WHERE id='oc-m-1'").fetchone()
        d = json.loads(row[0]); d["tokens"]["input"] = 9000000; d["cost"] = 1234; d["providerID"] = "openrouter"
        c.execute("UPDATE message SET data=? WHERE id='oc-m-1'", (json.dumps(d),))
        c.execute("UPDATE padding SET v = randomblob(4000)")
    except Exception as error:
        print(error)
    os._exit(0)
    """

    /// OpenCode opening its database again and writing (recovers a hot
    /// journal, clears a cold one); prints oc-m-1's committed input tokens.
    static let openCodeRecoverScript = """
    import json, sqlite3, sys
    c = sqlite3.connect(sys.argv[1], isolation_level=None)
    tokens = json.loads(c.execute("SELECT data FROM message WHERE id='oc-m-1'").fetchone()[0])["tokens"]["input"]
    c.execute("BEGIN IMMEDIATE")
    c.execute("INSERT INTO padding VALUES (zeroblob(1))")
    c.execute("COMMIT")
    c.close()
    print(tokens)
    """

    /// A tool switching its database out of WAL mode.
    static let toRollbackScript = """
    import sqlite3, sys
    c = sqlite3.connect(sys.argv[1], timeout=0, isolation_level=None)
    try:
        print(c.execute("PRAGMA journal_mode=DELETE").fetchone()[0])
    except Exception as error:
        print(error)
    c.close()
    """

    /// A tool committing one small write without waiting for a lock.
    static let commitScript = """
    import sqlite3, sys
    c = sqlite3.connect(sys.argv[1], timeout=0, isolation_level=None)
    try:
        c.execute("BEGIN IMMEDIATE")
        c.execute("INSERT INTO padding VALUES (zeroblob(1))")
        c.execute("COMMIT")
        print("committed")
    except Exception as error:
        print(error)
    c.close()
    """

    /// One OpenCode database that the registry finds twice: through
    /// `XDG_DATA_HOME` (`opencode`) and through Hermes profile alpha's home
    /// (`opencode:hermes:alpha`). Same path, two source ids.
    private func duplicateOpenCodeHome() throws -> (fixture: UsageFixtureHome, environment: [String: String], file: URL) {
        let fixture = try UsageFixtureHome()
        fixtures.append(fixture)
        try fixture.writeOpenCode()
        // Profile alpha's own home (`profiles/alpha` then `home`), its XDG data folder.
        let share = fixture.agentHome.appendingPathComponent("profiles/alpha")
            .appendingPathComponent("home", isDirectory: true).appendingPathComponent(".local/share")
        let file = share.appendingPathComponent("opencode/opencode.db")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: fixture.openCodeDatabase, to: file)
        try UsageFixtureHome.sql(file, Self.padding)
        var environment = fixture.environment
        environment["XDG_DATA_HOME"] = share.path
        let sources = SourceRegistry(environment: environment, homeURL: fixture.home).all(.opencode)
        XCTAssertEqual(sources.map(\.id).sorted(), ["opencode", "opencode:hermes:alpha"])
        XCTAssertEqual(Set(sources.map { $0.root.appendingPathComponent("opencode.db").path }), [file.path],
                       "fixture: both sources name the very same file")
        return (fixture, environment, file)
    }

    // MARK: One file, two sources

    /// Reviewer probe (re-review, finding 1). The second
    /// discovery of the same file must not drop the first one's lock: the
    /// writer that crashes at the first cancellation callback can spill
    /// nothing, and the round publishes exactly what a round without the
    /// crash publishes. The hot journal then defers both names until
    /// OpenCode recovers it.
    func testDuplicateOpenCodeDiscoveryMustNotDropGuard() throws {
        let control = try duplicateOpenCodeHome()
        let controlLedger = ledger(control.fixture, environment: control.environment)
        let controlRound = controlLedger.runRound(now: control.fixture.now)
        XCTAssertEqual(controlRound.readySources, ["opencode", "opencode:hermes:alpha"])
        let committed = try wire(controlLedger, .opencode)
        XCTAssertGreaterThan(committed.tokens, 0)
        assertNothingUncommitted(committed, "control")

        let home = try duplicateOpenCodeHome()
        let ledger = ledger(home.fixture, environment: home.environment)
        var crashed = false
        let first = ledger.runRound(now: home.fixture.now, isCancelled: {
            if !crashed {
                crashed = true
                Self.tool(Self.openCodeCrashScript, home.file)
            }
            return false
        })
        XCTAssertTrue(crashed)
        XCTAssertNil(first.ledgerFailure)
        XCTAssertEqual(first.readySources, ["opencode", "opencode:hermes:alpha"])
        let published = try wire(ledger, .opencode)
        assertNothingUncommitted(published, "crash round")
        XCTAssertEqual(published, committed, "the crash round publishes the committed rows only")

        // The writer's journal is still there: both names wait, nothing changes.
        let second = ledger.runRound(now: home.fixture.now.addingTimeInterval(60))
        XCTAssertEqual(second.deferredSources, ["opencode", "opencode:hermes:alpha"])
        XCTAssertEqual(try wire(ledger, .opencode), committed)

        XCTAssertEqual(try Self.runTool(Self.openCodeRecoverScript, home.file), "2200")
        let third = ledger.runRound(now: home.fixture.now.addingTimeInterval(120))
        XCTAssertEqual(third.deferredSources, [])
        XCTAssertEqual(third.readySources, ["opencode", "opencode:hermes:alpha"])
        XCTAssertEqual(try wire(ledger, .opencode), committed)
    }

    /// Two Hermes profile databases hard-linked to one file: one guard for
    /// both names, through the crash and the next round.
    func testHardLinkedProfilesMustNotDropGuard() throws {
        func home() throws -> UsageFixtureHome {
            let fixture = try hermesFixture()
            let beta = fixture.profileDatabase(profile: "beta")
            try FileManager.default.createDirectory(at: beta.deletingLastPathComponent(), withIntermediateDirectories: true)
            XCTAssertEqual(Glibc.link(fixture.profileDatabase(profile: "alpha").path, beta.path), 0)
            return fixture
        }
        let control = try home()
        let controlLedger = ledger(control)
        XCTAssertEqual(controlLedger.runRound(now: control.now).readySources, ["hermes:alpha", "hermes:beta"])
        let committed = try wire(controlLedger, agentHarness)
        assertNothingUncommitted(committed, "control")

        let fixture = try home()
        let file = fixture.profileDatabase(profile: "alpha")
        let ledger = ledger(fixture)
        var crashed = false
        let first = ledger.runRound(now: fixture.now, isCancelled: {
            if !crashed {
                crashed = true
                // An ordinary SQLite open and close of a link in the meantime
                // changes nothing (SQLite keeps its descriptor while locked).
                var transient: OpaquePointer?
                let link = ledger.mirrorURL.appendingPathComponent("hermes/profiles/alpha/state.db").path
                XCTAssertEqual(sqlite3_open_v2(link, &transient, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil), SQLITE_OK)
                XCTAssertEqual(sqlite3_exec(transient, "SELECT count(*) FROM sqlite_master;", nil, nil, nil), SQLITE_OK)
                XCTAssertEqual(sqlite3_close(transient), SQLITE_OK)
                Self.tool(CollectorUsageLedgerTests.crashScript, file)
            }
            return false
        })
        XCTAssertTrue(crashed)
        XCTAssertEqual(first.readySources, ["hermes:alpha", "hermes:beta"])
        XCTAssertEqual(try wire(ledger, agentHarness), committed)

        let second = ledger.runRound(now: fixture.now.addingTimeInterval(60))
        XCTAssertEqual(second.deferredSources, ["hermes:alpha", "hermes:beta"], "a journal beside one name defers the file")
        XCTAssertEqual(try wire(ledger, agentHarness), committed)
        XCTAssertEqual(try Self.runTool(CollectorUsageLedgerTests.recoverScript, file), "3000")
        let third = ledger.runRound(now: fixture.now.addingTimeInterval(120))
        XCTAssertEqual(third.deferredSources, [])
        XCTAssertEqual(try wire(ledger, agentHarness), committed)
    }

    /// The guard of a file found twice still blocks a writer after the
    /// second name is processed, and only `remove()` lets it commit.
    func testDuplicateNamesKeepTheGuardsLock() throws {
        let home = try duplicateOpenCodeHome()
        let registry = SourceRegistry(environment: home.environment, homeURL: home.fixture.home)
        let mirror = CollectorLedgerDatabaseMirror.build(
            registry: registry,
            mirrorRoot: home.fixture.dataDirectory.appendingPathComponent(CollectorLedgerDatabaseMirror.folderName))
        XCTAssertEqual(mirror.deferredSourceIDs, [])
        XCTAssertEqual(try Self.runTool(Self.commitScript, home.file), "database is locked")
        mirror.remove()
        XCTAssertEqual(try Self.runTool(Self.commitScript, home.file), "committed")
    }

    // MARK: WAL to rollback

    /// Reviewer probe (re-review, finding 2). A WAL database is
    /// linked while its owner has it open. At the first cancellation callback
    /// the owner closes, a tool tries to switch the file to rollback mode and
    /// a writer crashes mid-transaction. While the round holds the file the
    /// switch is refused, so the writer can only append uncommitted WAL frames
    /// that no reader sees. After the round the switch goes through and the
    /// crash leaves a hot rollback journal: the next round defers the file
    /// (the original-path read-only control refuses it too), and after the
    /// tool's recovery the committed rows are read again.
    func testWALToRollbackAfterLinkMustNotPublishUncommitted() throws {
        let control = try hermesFixture()
        let controlLedger = ledger(control)
        _ = controlLedger.runRound(now: control.now)
        let committed = try wire(controlLedger, agentHarness)
        XCTAssertEqual(committed.tokens, 5_950, "no-crash control: the three profile rows")
        XCTAssertEqual(committed.money, [12_500])

        let fixture = try hermesFixture()
        let file = fixture.profileDatabase(profile: "alpha")
        let owner = try WALOwnerProcess(file)
        owners.append(owner)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path).sorted(),
                       ["state.db", "state.db-shm", "state.db-wal"])
        let ledger = ledger(fixture)
        var switchedDuringRound: String?
        let first = ledger.runRound(now: fixture.now, isCancelled: {
            if switchedDuringRound == nil {
                owner.stop()
                switchedDuringRound = Self.tool(Self.toRollbackScript, file) ?? "tool failed"
                Self.tool(CollectorUsageLedgerTests.crashScript, file)
            }
            return false
        })
        XCTAssertEqual(switchedDuringRound, "database is locked", "no journal-mode switch while the round reads")
        XCTAssertNil(first.ledgerFailure)
        XCTAssertEqual(first.readySources, ["hermes:alpha"])
        let published = try wire(ledger, agentHarness)
        assertNothingUncommitted(published, "crash round")
        XCTAssertEqual(published, committed)

        // After the round: the switch goes through, and a writer crashes in rollback mode.
        XCTAssertEqual(try Self.runTool(Self.toRollbackScript, file), "delete")
        Self.tool(CollectorUsageLedgerTests.crashScript, file)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path + "-journal"))
        var readOnly: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(file.path, &readOnly, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(readOnly, "SELECT input_tokens FROM session_model_usage;", nil, nil, nil),
                       SQLITE_READONLY, "original-path control: a read-only reader refuses the hot journal")
        sqlite3_close(readOnly)

        let second = ledger.runRound(now: fixture.now.addingTimeInterval(60))
        XCTAssertEqual(second.deferredSources, ["hermes:alpha"])
        let afterCrash = try wire(ledger, agentHarness)
        assertNothingUncommitted(afterCrash, "after the rollback-mode crash")
        XCTAssertEqual(afterCrash, committed)

        XCTAssertEqual(try Self.runTool(CollectorUsageLedgerTests.recoverScript, file), "3000")
        let third = ledger.runRound(now: fixture.now.addingTimeInterval(120))
        XCTAssertEqual(third.deferredSources, [])
        XCTAssertEqual(third.readySources, ["hermes:alpha"])
        XCTAssertEqual(try wire(ledger, agentHarness), committed)
    }

    /// The same switch and crash between the links and the guard: the links
    /// were made in WAL mode, the guard then finds a rollback file with a hot
    /// journal beside the tool's name (or a WAL index the tool no longer
    /// has). The file is deferred, nothing is read from it, and the tool's
    /// folder is exactly what the tool left.
    func testWALToRollbackBetweenLinkAndGuardDefers() throws {
        let fixture = try hermesFixture()
        let file = fixture.profileDatabase(profile: "alpha")
        let folder = file.deletingLastPathComponent()
        let owner = try WALOwnerProcess(file)
        owners.append(owner)
        let registry = SourceRegistry(environment: fixture.environment, homeURL: fixture.home)
        var left: [String: String] = [:]
        let mirror = CollectorLedgerDatabaseMirror.build(
            registry: registry,
            mirrorRoot: fixture.dataDirectory.appendingPathComponent(CollectorLedgerDatabaseMirror.folderName),
            beforeGuard: { source in
                guard source.id == "hermes:alpha" else { return }
                owner.stop()
                XCTAssertEqual(Self.tool(Self.toRollbackScript, file), "delete")
                Self.tool(CollectorUsageLedgerTests.crashScript, file)
                left = UsageFixtureHome.stamp(folder)
            })
        XCTAssertEqual(left.keys.sorted(), ["state.db", "state.db-journal"])
        XCTAssertEqual(mirror.deferredSourceIDs, ["hermes:alpha"])
        let linked = try XCTUnwrap(mirror.registry.all(SourceRegistry.Kind(rawValue: "hermes")!).first { $0.id == "hermes:alpha" })
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: linked.root.path)) ?? [], [],
                       "no link and no sidecar of ours stays behind")
        mirror.remove()
        XCTAssertEqual(UsageFixtureHome.stamp(folder), left, "the tool's database and journal are as the tool left them")

        let ledger = ledger(fixture)
        let round = ledger.runRound(now: fixture.now)
        XCTAssertEqual(round.deferredSources, ["hermes:alpha"])
        XCTAssertEqual(try wire(ledger, agentHarness), Wire(tokens: 0, money: []))
        XCTAssertEqual(try Self.runTool(CollectorUsageLedgerTests.recoverScript, file), "3000")
        XCTAssertEqual(ledger.runRound(now: fixture.now.addingTimeInterval(60)).deferredSources, [])
        XCTAssertEqual(try wire(ledger, agentHarness).tokens, 5_950)
    }

    /// While the mirror holds a WAL file its owner closed, the owner's last
    /// close keeps its own `-wal` and `-shm` (the same files, nothing new),
    /// and no tool can switch the file to rollback mode until `remove()`.
    func testWALGuardBlocksAJournalModeSwitchUntilRemoved() throws {
        let fixture = try hermesFixture()
        let file = fixture.profileDatabase(profile: "alpha")
        let folder = file.deletingLastPathComponent()
        let owner = try WALOwnerProcess(file)
        owners.append(owner)
        let before = UsageFixtureHome.stamp(folder)
        let mirror = CollectorLedgerDatabaseMirror.build(
            registry: SourceRegistry(environment: fixture.environment, homeURL: fixture.home),
            mirrorRoot: fixture.dataDirectory.appendingPathComponent(CollectorLedgerDatabaseMirror.folderName))
        XCTAssertEqual(mirror.deferredSourceIDs, [])
        owner.stop()
        XCTAssertEqual(try Self.runTool(Self.toRollbackScript, file), "database is locked")
        let after = UsageFixtureHome.stamp(folder)
        XCTAssertEqual(after.keys.sorted(), ["state.db", "state.db-shm", "state.db-wal"])
        for name in ["state.db", "state.db-wal"] { XCTAssertEqual(after[name], before[name], name) }
        XCTAssertEqual(inode(after["state.db-shm"]), inode(before["state.db-shm"]), "the owner's own -shm, never a new one")
        mirror.remove()
        XCTAssertEqual(try Self.runTool(Self.toRollbackScript, file), "delete")
    }

    private func inode(_ stamp: String?) -> Substring? {
        stamp?.split(separator: " ").first { $0.hasPrefix("ino=") }
    }

    /// Controls from the re-review: the rollback guard blocks a writer's
    /// commit until `remove()`, and is released by deinitialization too.
    func testGuardReleaseOnRemoveAndDeinit() throws {
        let fixture = try hermesFixture()
        let file = fixture.profileDatabase(profile: "alpha")
        let registry = SourceRegistry(environment: fixture.environment, homeURL: fixture.home)
        let root = fixture.dataDirectory.appendingPathComponent("release-mirror")
        var mirror: CollectorLedgerDatabaseMirror? = CollectorLedgerDatabaseMirror.build(registry: registry, mirrorRoot: root)
        XCTAssertEqual(mirror?.deferredSourceIDs, [])
        XCTAssertEqual(try Self.runTool(Self.commitScript, file), "database is locked")
        mirror?.remove()
        XCTAssertEqual(try Self.runTool(Self.commitScript, file), "committed")
        mirror = CollectorLedgerDatabaseMirror.build(registry: registry, mirrorRoot: root)
        XCTAssertEqual(mirror?.deferredSourceIDs, [])
        XCTAssertEqual(try Self.runTool(Self.commitScript, file), "database is locked")
        mirror = nil
        XCTAssertEqual(try Self.runTool(Self.commitScript, file), "committed")
    }
}

/// A tool holding its database open in WAL mode, in its own process, until
/// `stop()`; its last write is in the `-wal` only.
final class WALOwnerProcess {
    private let process = Process()
    private let commands = Pipe()
    private var running = true

    init(_ file: URL) throws {
        let python = "/usr/bin/python3"
        guard FileManager.default.isExecutableFile(atPath: python) else {
            throw XCTSkip("the separate tool process needs \(python)")
        }
        let status = Pipe()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-I", "-u", "-c", """
        import sqlite3, sys
        c = sqlite3.connect(sys.argv[1], isolation_level=None)
        c.execute("PRAGMA journal_mode=WAL")
        c.execute("INSERT INTO padding VALUES (zeroblob(1))")
        print("ready", flush=True)
        sys.stdin.readline()
        c.close()
        """, file.path]
        process.standardInput = commands
        process.standardOutput = status
        try process.run()
        guard try status.fileHandleForReading.read(upToCount: 6) == Data("ready\n".utf8) else {
            stop()
            throw CocoaError(.executableLoad)
        }
    }

    /// Closes the tool's connection and waits for the process to end.
    func stop() {
        guard running else { return }
        running = false
        commands.fileHandleForWriting.write(Data("close\n".utf8))
        process.waitUntilExit()
    }
}
