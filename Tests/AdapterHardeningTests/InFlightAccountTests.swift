import Foundation
import ClaudeVisualizerCore

actor DelayedSyntheticTransport: HermesCodexQuotaTransport {
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var responseWaiter: CheckedContinuation<Void, Never>?
    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }
    func releaseResponse() { responseWaiter?.resume(); responseWaiter = nil }
    func fetch(_ request: URLRequest, timeout: TimeInterval) async throws -> Data {
        await withCheckedContinuation { continuation in
            responseWaiter = continuation
            started = true
            for waiter in startWaiters { waiter.resume() }
            startWaiters.removeAll()
        }
        return Data(#"{"rate_limit":{"secondary_window":{"used_percent":37,"reset_at":1800432000}}}"#.utf8)
    }
}

func inFlightAccountSwitchTracer() async throws {
    let root = try fixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    try writeStore(try syntheticStore("synthetic-account-a"), root: root)
    let transport = DelayedSyntheticTransport()
    let reader = HermesCodexQuotaScanService(hermesRootURL: root, transport: transport)
    let pending = Task { await reader.scanIfNeeded(orderedProfileNames: ["default"], now: Date(timeIntervalSince1970: 1_800_000_000)) }
    await transport.waitUntilStarted()
    try writeStore(try syntheticStore("synthetic-account-b"), root: root)
    await transport.releaseResponse()
    let result = await pending.value
    check(result.observation == nil, "account change during request must not publish obsolete intended-account quota")
}
