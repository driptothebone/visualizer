"""Exercise the production Hermes SQLite bridge without launching the app.

Run: python3 -m unittest scripts.tests.test_hermes_sqlite_reader -v
The tiny Swift host compiles the exact bridge definitions from the app source,
not a Python reimplementation; all databases are synthetic and temporary.
"""
import hashlib
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
CORE = ROOT / "Sources/ClaudeVisualizerCore"
SERVICE = ROOT / "visualizer/visualizer/ClaudeVisualizer/Services/HermesProviderScanService.swift"


def linux_compile_inputs(sources):
    """What the package build gives Core on Linux and a bare swiftc lacks.

    macOS imports `SQLite3` from the SDK. On Linux it is the package's own
    system-library module (`Sources/LinuxSystem`), and Core's Darwin names
    come from `LinuxCompat.swift` (which imports `CZlib`). The SQLite header
    is wherever pkg-config says (a `libsqlite3-dev` install), else the
    default include path. Without a header there is nothing to compile.
    """
    system = ROOT / "Sources/LinuxSystem"
    flags = []
    for module in ("SQLite3", "CZlib"):
        flags += ["-Xcc", f"-fmodule-map-file={system / module / 'module.modulemap'}"]
    include = None
    if shutil.which("pkg-config"):
        found = subprocess.run(["pkg-config", "--cflags", "--libs", "sqlite3"], capture_output=True, text=True)
        if found.returncode == 0:
            for flag in found.stdout.split():
                if flag.startswith("-I"):
                    include = Path(flag[2:])
                    flags += ["-Xcc", flag]
                elif flag.startswith("-L"):
                    flags.append(flag)
    if not ((include or Path("/usr/include")) / "sqlite3.h").is_file():
        raise unittest.SkipTest("no sqlite3.h on this Linux machine (install libsqlite3-dev, or put its "
                                "pkg-config folder on PKG_CONFIG_PATH); the bridge cannot be compiled")
    return [*sources, CORE / "LinuxCompat.swift"], flags


class HermesSQLiteReaderTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # Decided before the build folder exists: a skip leaves nothing behind.
        linux = linux_compile_inputs([]) if sys.platform.startswith("linux") else None
        cls.build = tempfile.TemporaryDirectory(prefix="hermes-sqlite-test-")
        folder = Path(cls.build.name)
        text = SERVICE.read_text()
        assert text.count("private enum ProcessBridge {") == 1
        assert text.count("private extension String {") == 1
        bridge = text.split("private enum ProcessBridge {", 1)[1].split("private extension String {", 1)[0]
        host = folder / "main.swift"
        snapshot_host = '''
if CommandLine.arguments.count > 3 {
    let result = SQLiteReadOnlySnapshot.read(databaseURL: database) { uri in
        let value = ProcessBridge.run(executable: "/usr/bin/sqlite3",
            arguments: ["-readonly", "-json", uri, sql], timeout: 3)
        switch CommandLine.arguments[3] {
        case "change-source":
            let handle = try! FileHandle(forWritingTo: database)
            try! handle.seekToEnd()
            try! handle.write(contentsOf: Data([0]))
            try! handle.close()
        case "new-wal":
            try! Data([1]).write(to: URL(fileURLWithPath: database.path + "-wal"))
        default: break
        }
        return value
    }
    if let result { print(result); exit(0) }
    exit(2)
}
'''
        fallback = CORE / "SQLiteReadOnlySnapshot.swift"
        host.write_text("import Foundation\nprivate enum ProcessBridge {" + bridge + '''
let database = URL(fileURLWithPath: CommandLine.arguments[1])
let sql = CommandLine.arguments[2]
''' + (snapshot_host if fallback.exists() else "") + '''
if let result = SQLiteBridge.query(databaseURL: database, sql: sql) {
    print(result)
} else {
    exit(2)
}
''')
        sources = [CORE / "BoundedProcessOutput.swift", CORE / "ReadOnlySQLiteQuery.swift",
                   CORE / "SQLiteInPlaceRead.swift"]
        if fallback.exists():
            sources.append(fallback)
        cls.executable = folder / "reader"
        flags = []
        if linux:
            sources, flags = sources + linux[0], linux[1]
        subprocess.run(["swiftc", *map(str, sources), str(host), *flags, "-lsqlite3", "-o", str(cls.executable)],
                       check=True, capture_output=True, text=True, timeout=90)

    @classmethod
    def tearDownClass(cls):
        cls.build.cleanup()

    def setUp(self):
        self.folder = tempfile.TemporaryDirectory(prefix="hermes-sqlite-db-")
        self.addCleanup(self.folder.cleanup)
        self.db = Path(self.folder.name) / "state.db"

    def closed_wal_database(self):
        connection = sqlite3.connect(self.db)
        connection.execute("PRAGMA journal_mode=WAL").fetchall()
        connection.execute("CREATE TABLE sessions(ended_at INTEGER)").close()
        connection.execute("INSERT INTO sessions VALUES (123)").close()
        connection.commit()
        self.assertEqual(connection.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchall(), [(0, 0, 0)])
        connection.close()
        # Only this closed, explicitly checkpointed fixture is altered. Some
        # system SQLite builds retain these empty sidecars after the last close.
        for suffix in ("-wal", "-shm"):
            Path(str(self.db) + suffix).unlink(missing_ok=True)
        self.assertEqual(self.db.read_bytes()[18:20], b"\x02\x02")

    def read(self, sql="SELECT ended_at FROM sessions", mode=None):
        temporary = self.db.parent / "private-snapshots"
        temporary.mkdir(exist_ok=True)
        result = subprocess.run([str(self.executable), str(self.db), sql, *([mode] if mode else [])],
                                env={**os.environ, "TMPDIR": str(temporary)},
                                capture_output=True, text=True, timeout=15)
        self.assertEqual(list(temporary.iterdir()), [], "private database copies must be removed after success AND failure")
        temporary.rmdir()
        return result

    @unittest.skipIf(sys.platform.startswith("linux"),
                     "Linux SQLite's read-only open of a checkpointed WAL database creates -wal/-shm beside it "
                     "(CollectorSQLiteTransitionTests.testStockReadOnlyOpenOfACleanWALDatabaseCreatesSidecars "
                     "pins that), so the direct read touches the source before the snapshot fallback is reached. "
                     "This bridge is the Mac app's Hermes reader; the Linux collector reads tool databases "
                     "through CollectorSQLite (VisualizerCollectorKit), which is tested for that state.")
    def test_checkpointed_wal_without_sidecars_is_read_without_source_changes(self):
        self.closed_wal_database()
        before = (hashlib.sha256(self.db.read_bytes()).hexdigest(), self.db.stat().st_mtime_ns)
        result = self.read()
        self.assertEqual(result.returncode, 0, "checkpointed WAL database must remain readable: " + result.stderr)
        self.assertEqual(json.loads(result.stdout), [{"ended_at": 123}])
        self.assertEqual(before, (hashlib.sha256(self.db.read_bytes()).hexdigest(), self.db.stat().st_mtime_ns))
        self.assertEqual(sorted(p.name for p in self.db.parent.iterdir()), ["state.db"])


    def test_live_wal_reads_latest_commit_and_never_uses_snapshot(self):
        connection = sqlite3.connect(self.db)
        self.addCleanup(connection.close)
        connection.execute("PRAGMA journal_mode=WAL").fetchall()
        connection.execute("CREATE TABLE sessions(ended_at INTEGER)").close()
        connection.execute("INSERT INTO sessions VALUES (123)").close()
        connection.commit()
        connection.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchall()
        connection.execute("INSERT INTO sessions VALUES (456)").close()
        connection.commit()
        self.assertGreater(Path(str(self.db) + "-wal").stat().st_size, 0)
        result = self.read()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), [{"ended_at": 123}, {"ended_at": 456}])
        self.assertEqual(self.read(mode="snapshot-only").returncode, 2,
                         "fallback must never ignore committed WAL data")

    def test_sidecar_presence_including_dangling_symlink_refuses_snapshot(self):
        self.closed_wal_database()
        for suffix in ("-wal", "-shm", "-journal"):
            with self.subTest(suffix=suffix):
                sidecar = Path(str(self.db) + suffix)
                sidecar.write_bytes(b"")
                self.assertEqual(self.read(mode="snapshot-only").returncode, 2)
                sidecar.unlink()
                sidecar.symlink_to(self.db.parent / "missing-target")
                self.assertEqual(self.read(mode="snapshot-only").returncode, 2)
                sidecar.unlink()

    def test_source_change_during_query_discards_snapshot_result(self):
        self.closed_wal_database()
        self.assertEqual(self.read(mode="change-source").returncode, 2)

    def test_wal_appearing_during_query_discards_snapshot_result(self):
        self.closed_wal_database()
        self.assertEqual(self.read(mode="new-wal").returncode, 2)

    def test_corrupt_database_fails_closed(self):
        self.closed_wal_database()
        with self.db.open("r+b") as file:
            file.seek(4096)
            file.write(b"not a valid btree page")
        self.assertEqual(self.read().returncode, 2)

    def test_missing_and_oversized_sources_do_not_snapshot(self):
        self.assertEqual(self.read(mode="snapshot-only").returncode, 2)
        with self.db.open("wb") as file:
            file.truncate(256 * 1024 * 1024 + 1)
        self.assertEqual(self.read(mode="snapshot-only").returncode, 2)

    def test_snapshot_uri_escapes_spaces_and_query_characters(self):
        self.db = self.db.with_name("state #? with spaces.db")
        self.closed_wal_database()
        result = self.read()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), [{"ended_at": 123}])

    def test_regular_rollback_database_keeps_normal_reader(self):
        connection = sqlite3.connect(self.db)
        connection.execute("CREATE TABLE sessions(ended_at INTEGER)").close()
        connection.execute("INSERT INTO sessions VALUES (789)").close()
        connection.commit()
        connection.close()
        result = self.read()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), [{"ended_at": 789}])
        self.assertEqual(self.read(mode="snapshot-only").returncode, 2)


if __name__ == "__main__":
    unittest.main()
