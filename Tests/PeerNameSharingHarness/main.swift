import Foundation
import ClaudeVisualizerCore

// Real peer sockets, synthetic data, ephemeral loopback port. No live app.
func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
}
let parent = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let root = parent.appendingPathComponent("peer-names-\(UUID().uuidString)", isDirectory: true)
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
let store = AccessKeyStore(directory: root.appendingPathComponent("keys"))
let log = ServerAccessLog(url: root.appendingPathComponent("access/events.json"))
let statePath = root.appendingPathComponent("state.json")
let privatePath = "/Users/" + "fixture/private-project"
let payload: [String: Any] = ["schemaVersion": 1, "generatedAt": "2026-10-11T00:00:00Z",
    "sessions": [["id": "fixture", "provider": "codex", "displayName": "notes-app",
                  "status": "available", "operationalState": "free", "cwd": privatePath,
                  "children": [["id": "child", "provider": "codex", "displayName": privatePath,
                                "status": "available", "children": []]]]]]
try JSONSerialization.data(withJSONObject: payload).write(to: statePath)
let names = LocalKeyRequirement(false)
let protection = LocalKeyRequirement(false)
let server = PeerStateHTTPServer(port: 0, statePath: statePath, keyStore: store,
                                 requireKeyOnThisMac: protection.reader,
                                 shareSessionNames: names.reader, accessLog: log, interfaceAddresses: { [] })
server.start(network: .init(), onReady: {}, onFailure: { _ in expect(false, "start") })
guard let port = server.boundPort, port != 0 else { fatalError("no fixture port") }
func get(_ key: String? = nil) -> (Int, [String: Any], String) {
    var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/state")!)
    request.timeoutInterval = 3
    if let key { request.setValue(key, forHTTPHeaderField: "X-Visualizer-Peer-Token") }
    let semaphore = DispatchSemaphore(value: 0)
    var answer = (0, [String: Any](), "")
    URLSession.shared.dataTask(with: request) { data, response, _ in
        defer { semaphore.signal() }
        if let data, let response = response as? HTTPURLResponse {
            answer = (response.statusCode,
                      (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:],
                      String(decoding: data, as: UTF8.self))
        }
    }.resume()
    expect(semaphore.wait(timeout: .now() + 5) == .success, "bounded fixture request")
    return answer
}
func first(_ answer: (Int, [String: Any], String)) -> [String: Any] {
    expect(answer.0 == 200, "successful state read")
    return (answer.1["sessions"] as? [[String: Any]])?.first ?? [:]
}
expect(first(get())["displayName"] as? String == "Codex session", "default keeps generic label")
let binds = server.networkBindAttempts
names.isOn = true
let shared = get()
let row = first(shared)
expect(row["displayName"] as? String == "notes-app", "opt-in retains safe label")
let child = (row["children"] as? [[String: Any]])?.first
expect(child?["displayName"] as? String == "Codex session", "private child name redacted")
expect(!shared.2.contains(privatePath) && !shared.2.contains("cwd"), "private fields stay excluded")
expect(server.boundPort == port && server.networkBindAttempts == binds, "no listener rebinding")
protection.isOn = true
expect(get().0 == 403, "name opt-in does not bypass authentication")
let peerKey = try store.create(name: "fixture-peer", scopes: [.peer], expiresAt: nil)
let wrongScope = try store.create(name: "fixture-dashboard", scopes: [.dashboard], expiresAt: nil)
expect(get(wrongScope.secret).0 == 403, "name opt-in does not widen key scopes")
expect(first(get(peerKey.secret))["displayName"] as? String == "notes-app", "valid peer key reads opted-in label")
names.isOn = false
expect(first(get(peerKey.secret))["displayName"] as? String == "Codex session", "opt-out immediate")
server.stop()
store.close()
log.clear()
try FileManager.default.removeItem(at: root)
print("PASS: real peer names default/opt-in/opt-out, child privacy, unchanged binds, key enforcement and scopes")
