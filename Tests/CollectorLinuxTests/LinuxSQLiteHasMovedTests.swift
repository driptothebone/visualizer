import ClaudeVisualizerCore
import Foundation
import SQLite3
@testable import VisualizerCollectorKit
import XCTest

/// #190 (review correction 2): a file identity is only ever proven by
/// `SQLITE_FCNTL_HAS_MOVED` answering 0. If a VFS the product uses does not
/// answer, every identity read through it fails closed and silently turns
/// the feature off, so the collector's own in-place VFS (`NoCreateVFS`,
/// wrapping the unix VFS) must answer in normal use, and report a rename.
final class LinuxSQLiteHasMovedTests: XCTestCase {
    private var folder: URL!
    private var database: URL { folder.appendingPathComponent("tool.db") }
    private static let schema = ["CREATE TABLE t(a);", "INSERT INTO t VALUES (1);"]

    override func setUpWithError() throws {
        folder = try LinuxFixtures.temporaryFolder()
    }

    override func tearDownWithError() throws {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    private func answers(_ expectedAccess: CollectorSQLite.Access, file: StaticString = #filePath, line: UInt = #line) {
        let read = CollectorSQLite.readReportingAccess(databaseURL: database) { connection -> [Bool?]? in
            let before = connection.fileHasMoved
            let aside = self.folder.appendingPathComponent("aside.db").path
            guard rename(self.database.path, aside) == 0 else { return nil }
            defer { _ = rename(aside, self.database.path) }
            return [before, connection.fileHasMoved]
        }
        XCTAssertEqual(read?.access, expectedAccess, file: file, line: line)
        XCTAssertEqual(read?.value.first ?? nil, false, "answers 0 in normal use", file: file, line: line)
        XCTAssertEqual(read?.value.last ?? nil, true, "reports the rename", file: file, line: line)
    }

    func testTheInPlaceVFSAnswersHasMovedOnALiveWALDatabase() throws {
        try FixtureDatabases.create(database, wal: true, Self.schema)
        let writer = try FixtureDatabases.Writer(database)
        try writer.execute(["INSERT INTO t VALUES (2);"])
        withExtendedLifetime(writer) { answers(.inPlace) }
    }

    func testTheInPlaceVFSAnswersHasMovedOnARollbackJournalDatabase() throws {
        try FixtureDatabases.create(database, wal: false, Self.schema)
        answers(.inPlace)
    }
}
