import Foundation
import ClaudeVisualizerCore

func testServerAccessLogAndLoginBackoff() {
    func check(_ condition: @autoclosure () -> Bool, _ reason: String) {
        if !condition() { fatalError("Access log regression: \(reason)") }
    }
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent(".bounded-accesslog-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("access-log/events.json")
    let log = ServerAccessLog(url: url)
    // Runs before the folder is removed: `clear()` cancels the log's delayed
    // write, which otherwise recreated the folder 15 seconds later and left
    // it in the temp folder for good (the name is not one the sweep knows).
    defer { log.clear() }
    let start = Date(timeIntervalSince1970: 1_000)
    log.record(listener: "dashboard", client: "192.168.1.3", route: "page", status: 200, now: start)
    log.record(listener: "dashboard", client: "192.168.1.3", route: "page", status: 200,
               now: start.addingTimeInterval(1))
    log.record(listener: "dashboard", client: "192.168.1.3", route: "login", status: 403,
               now: start.addingTimeInterval(2))
    log.record(listener: "dashboard", client: "192.168.1.3", route: "page", status: 200,
               now: start.addingTimeInterval(3))
    log.record(listener: "dashboard", client: "192.168.1.3?token=SECRET_CANARY", route: "page", status: 200)
    log.record(listener: "dashboard", client: "192.168.1.3", route: "/login?token=SECRET_CANARY", status: 200)
    log.flush()
    let first = log.recent()
    check(first.count == 2 && first[1].count == 3, "interleaved polls coalesce, but not a different route")
    check(first[0].networkKind == "lan" && first[0].route == "login", "numeric IP and fixed route")

    // #65: Settings shows one summary line that expands to readable rows.
    check(ServerAccessLogPresentation.summary([], now: start) == "No access yet", "an empty log says so in words")
    check(ServerAccessLogPresentation.summary(first, now: start.addingTimeInterval(2 + 150)) == "2 events · last 2 min ago",
          "the summary counts events and says when the newest arrived")
    check(ServerAccessLogPresentation.summary(Array(first.prefix(1)), now: start.addingTimeInterval(10)) == "1 event · last just now",
          "one event is singular; under a minute is 'just now'")
    check(ServerAccessLogPresentation.headline(first[0]) == "Web dashboard · Refused", "login 403 reads as a refusal")
    check(ServerAccessLogPresentation.headline(first[1]) == "Web dashboard · Allowed", "a 200 reads as allowed")
    check(ServerAccessLogPresentation.detail(first[1], now: start.addingTimeInterval(3 + 7_200))
            == "2 h ago · Local network · 192.168.1.3 · page · 3 times",
          "the second line names when, the network, the address, what was asked and how often")
    check(ServerAccessLogPresentation.outcome(404) == "Not found" && ServerAccessLogPresentation.outcome(429) == "Too many attempts"
            && ServerAccessLogPresentation.outcome(500) == "Failed (500)", "statuses read in words")
    check(ServerAccessLogPresentation.networkName("loopback") == "This Mac"
            && ServerAccessLogPresentation.listenerName("dashboard") == "Web dashboard"
            && ServerAccessLogPresentation.listenerName("peer") == "Other machines"
            && ServerAccessLogPresentation.routeName("state_or_report") == "data",
          "listener, network and route names are plain English")
    let bytes = (try? Data(contentsOf: url)) ?? Data()
    check(!String(decoding: bytes, as: UTF8.self).contains("SECRET_CANARY"), "token/query canaries redacted")
    check(!String(decoding: bytes, as: UTF8.self).contains("cookie"), "no cookie field")
    let mode = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber)?.intValue
    check(mode == 0o600, "log file is private")
    for index in 0..<520 {
        log.record(listener: "peer", client: "127.0.0.1", route: "request", status: 200,
                   now: start.addingTimeInterval(Double(index * 61 + 120)))
    }
    log.flush()
    check(log.recent().count == ServerAccessLog.capacity, "memory ring bounded")
    check(ServerAccessLog(url: url).recent().count == ServerAccessLog.capacity, "disk ring bounded and reloadable")
    log.clear()
    check(log.recent().isEmpty && ServerAccessLog(url: url).recent().isEmpty, "clear removes disk and memory entries")
    log.record(listener: "peer", client: "100.75.1.2", route: "request", status: 200)
    log.flush()
    check(ServerAccessLog(url: url).recent().count == 1, "recording resumes after clear")

    let throttle = DashboardLoginBackoff()
    let client = "100.75.1.2"
    for attempt in 1...4 {
        check(throttle.failed(client, at: start) == 0, "failure \(attempt) has no delay")
    }
    check(throttle.failed(client, at: start) == 30, "fifth failure backs off 30 seconds")
    check(!throttle.allowed(client, at: start.addingTimeInterval(29)), "client refused during backoff")
    check(throttle.allowed("100.75.1.3", at: start), "other client unaffected")
    check(throttle.allowed(client, at: start.addingTimeInterval(30)), "retry allowed after 30 seconds")
    check(throttle.failed(client, at: start.addingTimeInterval(30)) == 60, "sixth failure doubles")
    var next = start.addingTimeInterval(90)
    for _ in 0..<10 {
        let delay = throttle.failed(client, at: next)
        check(delay <= 900, "backoff capped at 15 minutes")
        next = next.addingTimeInterval(delay)
    }
    check(!throttle.allowed(client, at: next.addingTimeInterval(-1)), "cap enforced")
    throttle.succeeded(client)
    check(throttle.allowed(client, at: next), "success clears throttle")
    check(throttle.failed(client, at: next) == 0, "success resets failure schedule")
    print("Access log and login backoff checks passed")
}
