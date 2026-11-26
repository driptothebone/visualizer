import Foundation
import ClaudeVisualizerCore

/// In-memory URL loading only. No listener and no real DNS/TLS/provider call.
final class SyntheticQuotaURLProtocol: URLProtocol {
    enum Mode { case success, status(Int), declaredOversize, streamedOversize, redirect, stall }
    static var mode: Mode = .success
    static var requests = 0
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests += 1
        let mode = Self.mode
        if case .stall = mode { return }
        if case .redirect = mode {
            let response = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1",
                headerFields: ["Location": "https://synthetic-other-origin.invalid/leak"])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: "https://synthetic-other-origin.invalid/leak")!), redirectResponse: response)
            return
        }
        let status: Int
        if case .status(let value) = mode { status = value } else { status = 200 }
        let headers: [String: String]
        if case .declaredOversize = mode { headers = ["Content-Length": String(HermesCodexQuotaReader.maximumBytes + 1)] }
        else { headers = [:] }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if case .streamedOversize = mode {
            client?.urlProtocol(self, didLoad: Data(repeating: 65, count: HermesCodexQuotaReader.maximumBytes))
            client?.urlProtocol(self, didLoad: Data([65]))
        } else {
            client?.urlProtocol(self, didLoad: Data("synthetic-response".utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

func transportMatrix() async throws {
    let config = HermesCodexURLSessionTransport.configuration(timeout: 0.05)
    check(config.httpCookieStorage == nil && !config.httpShouldSetCookies && config.urlCache == nil
            && config.urlCredentialStorage == nil, "ephemeral transport prohibits cookies/cache/credential persistence")
    check(config.connectionProxyDictionary?.isEmpty == true, "system/inherited proxy prohibited")
    let transport = HermesCodexURLSessionTransport(protocolClasses: [SyntheticQuotaURLProtocol.self])
    var request = URLRequest(url: HermesCodexQuotaReader.usageURL)
    request.httpMethod = "GET"
    request.setValue("Bearer synthetic-only", forHTTPHeaderField: "Authorization")
    SyntheticQuotaURLProtocol.mode = .success
    let data = try await transport.fetch(request, timeout: 1)
    check(String(data: data, encoding: .utf8) == "synthetic-response", "real bounded transport receives synthetic response")
    for (mode, expected) in [(SyntheticQuotaURLProtocol.Mode.status(401), HermesCodexQuotaFailure.signInRequired),
                             (.status(403), .signInRequired), (.status(503), .providerUnavailable),
                             (.status(302), .providerUnavailable), (.declaredOversize, .incompatiblePayload),
                             (.streamedOversize, .incompatiblePayload), (.redirect, .providerUnavailable), (.stall, .timeout)] {
        SyntheticQuotaURLProtocol.mode = mode
        let before = SyntheticQuotaURLProtocol.requests
        do { _ = try await transport.fetch(request, timeout: 0.05); check(false, "expected safe failure \(expected.rawValue)") }
        catch let error as HermesCodexQuotaFailure { check(error == expected, "real transport failure \(expected.rawValue)") }
        check(SyntheticQuotaURLProtocol.requests == before + 1, "no second request/redirect origin")
    }
    SyntheticQuotaURLProtocol.mode = .stall
    let cancelled = Task { try await transport.fetch(request, timeout: 5) }
    try await Task.sleep(nanoseconds: 10_000_000)
    cancelled.cancel()
    do { _ = try await cancelled.value; check(false, "cancellation must fail") }
    catch let error as HermesCodexQuotaFailure { check(error == .cancelled, "task cancellation tears down transport") }
    var wrong = request
    wrong.url = URL(string: "https://synthetic-other-origin.invalid/")!
    let before = SyntheticQuotaURLProtocol.requests
    do { _ = try await transport.fetch(wrong, timeout: 1); check(false, "alternate endpoint must fail") }
    catch let error as HermesCodexQuotaFailure { check(error == .providerUnavailable, "no configurable network origin") }
    check(SyntheticQuotaURLProtocol.requests == before, "wrong origin refused before transport")
}
