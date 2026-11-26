@testable import ClaudeVisualizerCore
import Foundation
import XCTest

// Named to sort AFTER LinuxCompatTests.swift. As IdleWorkRulesLinuxTests.swift
// it landed in LinuxCompatTests' compile batch ahead of it, and a clean build
// then failed there ("value of type 'stat' has no member 'st_mtimespec'": Core's
// internal Linux `stat` shims went unseen), whatever this file imported. A
// pre-existing batch-order sensitivity, not something this file uses.

/// #127: unchanged inputs cause no downstream work. Each test counts work over
/// one simulated minute of the app's real cadence on an unchanged fixture
/// (exports up to once a second, full scans every three seconds), then shows
/// a real change still goes through on the same pass.
final class LinuxIdleWorkRulesTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_794_560_000)

    // MARK: Stamped reads (the Hermes routing index and weekly turn count)

    /// A WAL database held open by a writer, the way a running gateway holds
    /// its `state.db` (live `-wal`, no checkpoint on its own).
    private func makeWALDatabase() throws -> (URL, FixtureDatabases.Writer) {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("idle-work-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("state.db")
        try FixtureDatabases.create(url, wal: true, [
            "CREATE TABLE gateway_routing (session_key TEXT PRIMARY KEY, entry_json TEXT);",
        ])
        let writer = try FixtureDatabases.Writer(url)
        try writer.execute(["INSERT INTO gateway_routing VALUES ('agent:alpha:telegram:dm:1', '{\"session_id\":\"s1\"}');"])
        addTeardownBlock { writer.close() }
        return (url, writer)
    }

    func testAnUnchangedDatabaseIsReadOnceOverOneMinuteOfScans() throws {
        let (url, db) = try makeWALDatabase()
        var cache = StampedReadCache<String, Int>()
        var reads = 0
        // 20 full scans: one minute at the three-second cadence. Before #127
        // each one spawned `/usr/bin/sqlite3` for the shared routing index.
        for _ in 0..<20 {
            let value = cache.value(stamp: { SourceFileStamp.databaseGeneration(url) }, read: { reads += 1; return reads })
            XCTAssertEqual(value, 1)
        }
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(cache.readCount, 1)
        XCTAssertEqual(cache.reuseCount, 19)

        // A committed write moves the stamp; the very next scan reads again.
        try db.execute(["INSERT INTO gateway_routing VALUES ('agent:beta:telegram:dm:2', '{\"session_id\":\"s2\"}');"])
        XCTAssertEqual(cache.value(stamp: { SourceFileStamp.databaseGeneration(url) }, read: { reads += 1; return reads }), 2)
        XCTAssertEqual(cache.value(stamp: { SourceFileStamp.databaseGeneration(url) }, read: { reads += 1; return reads }), 2)
        XCTAssertEqual(reads, 2)
    }

    func testDatabaseStampSeesWALWritesAndAMissingFile() throws {
        let (url, db) = try makeWALDatabase()
        let before = try XCTUnwrap(SourceFileStamp.databaseGeneration(url))
        XCTAssertTrue(before.contains("state.db-wal:"), "the live WAL is part of the stamp")
        XCTAssertEqual(SourceFileStamp.databaseGeneration(url), before, "reading the stamp changes nothing")
        try db.execute(["UPDATE gateway_routing SET entry_json = '{\"session_id\":\"s9\"}';"])
        XCTAssertNotEqual(SourceFileStamp.databaseGeneration(url), before)
        XCTAssertNil(SourceFileStamp.databaseGeneration(url.deletingLastPathComponent().appendingPathComponent("absent.db")))
    }

    func testARaceOrAnUnstampableSourceIsNeverPinned() {
        var cache = StampedReadCache<Int, String>()
        var stamp = 1
        // The stamp moves while the read runs: returned, not cached.
        XCTAssertEqual(cache.value(stamp: { stamp }, read: { stamp = 2; return "torn" }), "torn")
        XCTAssertEqual(cache.value(stamp: { stamp }, read: { "fresh" }), "fresh")
        XCTAssertEqual(cache.value(stamp: { stamp }, read: { "unused" }), "fresh")
        // No stamp: read every time.
        var unstamped = StampedReadCache<Int, String>()
        var reads = 0
        for _ in 0..<3 { _ = unstamped.value(stamp: { nil }, read: { reads += 1; return "r" }) }
        XCTAssertEqual(reads, 3)
        // A failed read is not cached either.
        var failing = StampedReadCache<Int, String>()
        reads = 0
        for _ in 0..<3 { XCTAssertNil(failing.value(stamp: { 7 }, read: { reads += 1; return nil })) }
        XCTAssertEqual(reads, 3)
    }

    func testThrottledReadIsReusedWhileItsSourceIsUnchanged() {
        let week = Date(timeIntervalSince1970: 1_794_265_200)
        let readAt = start
        func reuses(_ cached: String?, _ current: String?, key: Date = week, after seconds: TimeInterval) -> Bool {
            IdleReadRules.reusesThrottledRead(cachedStamp: cached, currentStamp: current, cachedKey: week, currentKey: key,
                                              cachedAt: readAt, now: readAt.addingTimeInterval(seconds), interval: 60)
        }
        // Unchanged database: an hour-old count is still exact. Before #127 the
        // whole-week scan re-ran every minute per profile regardless.
        XCTAssertTrue(reuses("a", "a", after: 3_600))
        // Changed database: the old one-a-minute throttle.
        XCTAssertTrue(reuses("a", "b", after: 59))
        XCTAssertFalse(reuses("a", "b", after: 60))
        XCTAssertFalse(reuses(nil, nil, after: 60))
        XCTAssertFalse(reuses("a", "a", key: week.addingTimeInterval(7 * 86_400), after: 1), "a new week always re-reads")
        XCTAssertFalse(reuses("a", "b", after: -1), "a clock that moved backwards re-reads")
    }
}
