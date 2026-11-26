import ClaudeVisualizerCore
import VisualizerTestSupport
import Darwin
import Foundation
import SQLite3

private func securityExpect(_ value: @autoclosure () -> Bool, _ message: String) {
    guard value() else { fatalError("Security audit: \(message)") }
}
private func securityRefuses(_ message: String, _ work: () throws -> Void) {
    do { try work(); fatalError("Security audit did not refuse: \(message)") } catch {}
}

func runSecurityAuditTests() async {
    do {
        let help = VisualizerCLI.run(["--help"], context: VisualizerCLIContext(
            environment: [:], stdinIsTerminal: false, stdoutIsTerminal: false,
            readConfirmation: { nil }, readHiddenSecret: { _ in nil }, readStandardInput: { _ in nil }, writePrompt: { _ in },
            transport: { _, _ in fatalError("help must not contact the app") }, local: .live))
        securityExpect(help.exit == .ok && !help.stdout.isEmpty, "CLI help succeeds offline")
        let privateMarker = "synthetic-private-marker"
        let raw: [String: Any] = ["schemaVersion": 1, "machineName": privateMarker,
            "futureField": privateMarker, "sessions": [["id": privateMarker, "provider": "claude",
            "displayName": privateMarker, "goalObjective": privateMarker, "cwd": "/tmp/\(privateMarker)",
            "currentTask": privateMarker, "status": "working", "tokens": ["total": 12, "extra": privateMarker],
            "children": [["id": privateMarker + "-child", "goalObjective": privateMarker]]]]]
        let encoded = try NetworkStateProjection.encode(JSONSerialization.data(withJSONObject: raw))
        securityExpect(!String(decoding: encoded, as: UTF8.self).contains(privateMarker), "network DTO strips private values at every depth")
        let projected = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        securityExpect(projected["futureField"] == nil && projected["machineName"] as? String == "Other Mac" && PeerMachineName.sanitized("  Office Mac ") == "Office Mac" && PeerMachineName.sanitized("") == nil && PeerMachineName.sanitized("a\u{0}b") == nil && (PeerMachineName.sanitized(String(repeating: "x", count: 80))?.count ?? 0) == PeerMachineName.maximumLength, "no forward unknown fields or hostname")
        // 1.5.16: the viewer names the other Mac; a 1.5.15 sender-side value is adopted once and removed.
        let nameScratch = IsolatedDefaults("peer-name")
        let names = nameScratch.defaults
        names.set("  Office Mac ", forKey: PeerMachineName.legacySenderKey)
        let adopted = PeerMachineName.migrated(names)
        names.set("Linux-1", forKey: PeerMachineName.legacySenderKey)
        let kept = PeerMachineName.migrated(names)
        securityExpect(adopted == "Office Mac" && kept == "Office Mac" && names.object(forKey: PeerMachineName.legacySenderKey) == nil,
                       "viewer-side name adopts the 1.5.15 value once and never sends it")
        nameScratch.remove()
        securityExpect(NetworkStateProjection.allowsBlobHost("[::1]:7777", port: 7777), "IPv6 host accepted")
        securityExpect(NetworkStateProjection.allowsBlobHost("[::1]", port: 7777), "IPv6 host without port accepted")
        for host in ["[::1]:7778", "::1:7777", "evil.test", "localhost.evil.test", "127.0.0.2"] {
            securityExpect(!NetworkStateProjection.allowsBlobHost(host, port: 7777), "foreign/malformed Blob host refused")
        }
        securityRefuses("exhausted query budget") { try ReadOnlyQueryDeadline(budget: 0).check() }
        let deadline = ConnectionDeadline(seconds: 2, now: 10_000_000_000)
        securityExpect(deadline.remaining(now: 11_500_000_000) == 0.5, "partial I/O cannot reset budget")
        securityExpect(deadline.remaining(now: 12_000_000_000) == 0, "deadline expires")
        securityExpect(deadline.remaining(now: 15_000_000_000) == 0, "expired budget stays expired")
        let slots = BoundedConnectionSlots(limit: 2)
        securityExpect(slots.acquire() && slots.acquire() && !slots.acquire(), "Blob World caps accepted connections")
        slots.release()
        securityExpect(slots.acquire() && !slots.acquire(), "released Blob World slot can be reused once")
        slots.release(); slots.release()
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let blobServer = try sourceText(contentsOf: repo.appendingPathComponent(
            "visualizer/visualizer/ClaudeVisualizer/Services/BlobWorldHTTPServer.swift"), encoding: .utf8)
        securityExpect(blobServer.contains("connections.acquire()") && blobServer.contains("connections.release()"),
                       "Blob World applies the connection cap to accepted sockets")
        securityExpect(blobServer.contains("DispatchQueue.global(qos: .utility).asyncAfter")
                       && !blobServer.contains("timeout.cancel()"),
                       "Blob World deadline survives header completion and response send")
        let account = NetworkStateProjection.accountPseudonym("synthetic-account")
        securityExpect(account != "synthetic-account", "account identity reduced")
        securityExpect(PeerRules.accountMatches(localFingerprint: "synthetic-account", peer: PeerRateLimits(weeklyAccountFingerprint: account)), "new peer still reconciles same account")
        securityExpect(!PeerRules.accountMatches(localFingerprint: "different-account", peer: PeerRateLimits(weeklyAccountFingerprint: account)), "different account never merges")
        let key = Data(repeating: 7, count: 32)
        securityExpect(DashboardAccountCorrelator.correlate("synthetic-account", key: key) == DashboardAccountCorrelator.correlate(account, key: key), "dashboard correlation agrees across local and projected peer")
        let now = Date(timeIntervalSince1970: 100_000)
        securityExpect(!PricingCatalogRetry.due(now: now, lastAttempt: now, failures: 1), "completion cannot retry immediately")
        securityExpect(PricingCatalogRetry.due(now: now.addingTimeInterval(600), lastAttempt: now, failures: 1), "first retry after ten minutes")
        securityExpect(PricingCatalogRetry.delay(failures: 2) == 1200 && PricingCatalogRetry.delay(failures: 100) == 86400, "backoff doubles then caps")
        // #192 retired the read-only API, so its socket deadline fixtures went with it.
        try securityArchiveFixtures()
        try await securityDownloadFixtures()
        print("Security audit regression tests passed (privacy, IPv6, deadlines, retry/streaming, archive safety).")
    } catch { fatalError("Security audit fixtures failed: \(error)") }
}

private func securityArchiveFixtures() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("security-archive-\(UUID().uuidString)")
    try SecureAtomicFileWriter.ensurePrivateDirectory(at: root)
    defer { try? fm.removeItem(at: root) }
    let ledger = root.appendingPathComponent("usage-ledger.db")
    var db: OpaquePointer?
    securityExpect(sqlite3_open(ledger.path, &db) == SQLITE_OK, "create fixture")
    defer { sqlite3_close(db) }
    securityExpect(sqlite3_exec(db, "PRAGMA journal_mode=WAL; CREATE TABLE marker(value TEXT); INSERT INTO marker VALUES('saved');", nil, nil, nil) == SQLITE_OK, "write WAL fixture")
    _ = try UsageHistoryArchive.backup(at: root)
    securityExpect(sqlite3_exec(db, "UPDATE marker SET value='changed';", nil, nil, nil) == SQLITE_OK, "change live destination")
    let restored = try UsageHistoryArchive.restoreLast(at: root)
    securityExpect(restored, "restore live WAL")
    var row: OpaquePointer?
    sqlite3_prepare_v2(db, "SELECT value FROM marker", -1, &row, nil)
    securityExpect(sqlite3_step(row) == SQLITE_ROW && String(cString: sqlite3_column_text(row, 0)) == "saved", "restore replaces content visible to existing connection")
    sqlite3_finalize(row)
    // Synthetic symlink attack from the audit: the target must stay unchanged.
    let attack = root.appendingPathComponent("attack")
    try SecureAtomicFileWriter.ensurePrivateDirectory(at: attack)
    let saved = attack.appendingPathComponent("backups/usage-2000")
    try SecureAtomicFileWriter.ensurePrivateDirectory(at: saved)
    try SQLiteSnapshot.copy(from: ledger, to: saved.appendingPathComponent("usage-ledger.db"))
    let target = root.appendingPathComponent("victim.db")
    try SQLiteSnapshot.copy(from: ledger, to: target)
    let before = try Data(contentsOf: target)
    try fm.createSymbolicLink(at: attack.appendingPathComponent("usage-ledger.db"), withDestinationURL: target)
    securityRefuses("restore destination symlink") { _ = try UsageHistoryArchive.restoreLast(at: attack) }
    securityRefuses("backup destination symlink") { _ = try UsageHistoryArchive.backup(at: attack) }
    securityRefuses("clear preflight destination symlink") { try UsageHistoryArchive.validate(at: attack) }
    let after = try Data(contentsOf: target)
    securityExpect(after == before, "symlink victim unchanged")
    securityRefuses("SQLite destination symlink") { try SQLiteSnapshot.copy(from: ledger, to: attack.appendingPathComponent("usage-ledger.db")) }
    let parentLink = root.appendingPathComponent("parent-link")
    try fm.createSymbolicLink(at: parentLink, withDestinationURL: attack)
    securityRefuses("parent symlink") { try SecureAtomicFileWriter.ensurePrivateDirectory(at: parentLink) }
    securityRefuses("read source symlink") { _ = try SecureDirectory(attack).read("usage-ledger.db") }
    let fifo = root.appendingPathComponent("weekly-stats.json")
    securityExpect(mkfifo(fifo.path, 0o600) == 0, "create FIFO")
    securityRefuses("FIFO backup cannot block") { _ = try UsageHistoryArchive.backup(at: root) }
    try fm.removeItem(at: fifo)
    try fm.linkItem(at: target, to: fifo)
    securityRefuses("hardlink") { try SecureDirectory(root).write(Data(), name: "weekly-stats.json") }
    try fm.removeItem(at: fifo)
    // A pinned parent cannot be redirected by swapping its pathname.
    let pinnedURL = root.appendingPathComponent("pinned")
    try SecureAtomicFileWriter.ensurePrivateDirectory(at: pinnedURL)
    let pinned = try SecureDirectory(pinnedURL)
    let moved = root.appendingPathComponent("moved")
    try fm.moveItem(at: pinnedURL, to: moved)
    try fm.createSymbolicLink(at: pinnedURL, withDestinationURL: attack)
    try pinned.write(Data("pinned".utf8), name: "test.json")
    securityExpect(fm.fileExists(atPath: moved.appendingPathComponent("test.json").path), "write uses held directory")
    securityExpect(!fm.fileExists(atPath: attack.appendingPathComponent("test.json").path), "replacement parent untouched")
    // Swap an intermediate parent after SQLite preflight, at the exact open seam.
    let sqliteParent = root.appendingPathComponent("sqlite-parent")
    let sqliteMoved = root.appendingPathComponent("sqlite-moved")
    try SecureAtomicFileWriter.ensurePrivateDirectory(at: sqliteParent)
    let source = sqliteParent.appendingPathComponent("source.db")
    let destination = sqliteParent.appendingPathComponent("restored.db")
    try SQLiteSnapshot.copy(from: ledger, to: source)
    let bait = attack.appendingPathComponent("restored.db")
    try SQLiteSnapshot.copy(from: ledger, to: bait)
    let baitBefore = try Data(contentsOf: bait)
    try SQLiteSnapshot.copy(from: source, to: destination, afterPinning: {
        try fm.moveItem(at: sqliteParent, to: sqliteMoved)
        try fm.createSymbolicLink(at: sqliteParent, withDestinationURL: attack)
    })
    let baitAfter = try Data(contentsOf: bait)
    securityExpect(baitAfter == baitBefore, "SQLite parent swap leaves replacement untouched")
    try SQLiteSnapshot.check(sqliteMoved.appendingPathComponent("restored.db"))
}

private final class CatalogFixtureProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let mode = request.url!.lastPathComponent
        let response = HTTPURLResponse(url: request.url!, statusCode: mode == "failure" ? 503 : 200,
            httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for _ in 0..<(mode == "oversize" ? 100 : 1) { client?.urlProtocol(self, didLoad: Data(repeating: 65, count: 8)) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
private func securityDownloadFixtures() async throws {
    func config() -> URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [CatalogFixtureProtocol.self]
        return c
    }
    let data = try await PricingCatalogDownload(limit: 16).fetch(URL(string: "https://catalog.invalid/ok")!, configuration: config())
    securityExpect(data.count == 8, "stream success")
    for mode in ["failure", "oversize"] {
        do {
            _ = try await PricingCatalogDownload(limit: 16).fetch(URL(string: "https://catalog.invalid/\(mode)")!, configuration: config())
            fatalError("Download did not refuse \(mode)")
        } catch {}
    }
    let downloader = PricingCatalogDownload()
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let task = session.dataTask(with: URL(string: "https://catalog.invalid/original")!)
    let redirect = HTTPURLResponse(url: task.originalRequest!.url!, statusCode: 302, httpVersion: nil, headerFields: nil)!
    var refused = false
    downloader.urlSession(session, task: task, willPerformHTTPRedirection: redirect,
        newRequest: URLRequest(url: URL(string: "https://other.invalid/")!)) { refused = $0 == nil }
    securityExpect(refused, "redirect never followed")
}
