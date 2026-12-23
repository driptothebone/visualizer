// Loopback HTTP server for the Blob World headless service.
//
// A tiny Network.framework implementation keeps the supported runtime independent
// from Python while preserving the development FastAPI server's endpoint contract.
//
// Endpoints (matches the Python server exactly):
//   GET /state, /api/state    → reads ~/Library/Application Support/visualizer/state.json, adds {stale, schemaTooNew}
//   GET /healthz              → fixed {status: ok}
//   GET / (and any web path)  → static files from Bundle.main/Resources/web
//
// All responses get Cache-Control: no-store + Pragma: no-cache to match the Python middleware.
//
// Network state uses the shared, allowlisted Core projection.
import Foundation
import Network
import ClaudeVisualizerCore

final class BlobWorldHTTPServer {
    private static let maximumHeaderBytes = 16 * 1024
    private static let maximumFileBytes = 8 * 1024 * 1024
    private static let requestTimeout: TimeInterval = 2

    static func peerIsLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address):
            return peerIsLoopbackHost("\(address)")
        case .ipv6(let address):
            return peerIsLoopbackHost("\(address)")
        case .name(let name, _):
            return peerIsLoopbackHost(name)
        @unknown default:
            return false
        }
    }

    /// `127.0.0.0/8`, `::1`, an IPv4-mapped loopback address, or the literal
    /// `localhost`. Anything else — including the Tailscale mesh — is refused.
    static func peerIsLoopbackHost(_ raw: String) -> Bool {
        let host = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if host == "localhost" || host == "::1" || host == "0:0:0:0:0:0:0:1" { return true }
        if host.hasPrefix("127.") {
            let parts = host.dropFirst(4).split(separator: ".", omittingEmptySubsequences: false)
            return parts.allSatisfy { UInt8($0) != nil }
        }
        for prefix in ["::ffff:127.", "::ffff:7f", "0:0:0:0:0:ffff:127."] where host.hasPrefix(prefix) {
            return true
        }
        return false
    }

    // MARK: - The scene document (display-only peer rows, in memory)
    //
    // #188: the other machines' session rows and the spliced `/state`
    // document live in Core's `BlobWorldSceneState`, owned by
    // ExternalServicesController and shared with the web dashboard's
    // listener, so both Blob Worlds show the same machines. The controller
    // pushes the feed (one group per machine) whenever a peer client
    // publishes, and clears it when the peer-blobs toggle is off. The rows are
    // spliced into the RESPONSE only: the on-disk state.json this server reads
    // stays strictly local (no A↔B export loop). Each group ages out on its
    // own `peerFeedStaleAfter` clock, so a silent machine's blobs never freeze
    // on screen, and one document is serialized per change.
    let scene: BlobWorldSceneState

    /// `/state` is polled every 1.5 s by every open Blob World. The export
    /// bytes are re-read only when the file's stamp moves; the scene keeps the
    /// serialized document until the bytes, the peer rows or the stale flag
    /// change. Touched only on the server's serial queue.
    private struct StateFileStamp: Equatable {
        let modified: Date
        let size: Int
    }
    private var stateFile: (stamp: StateFileStamp, data: Data)?

    let port: UInt16
    let webRoot: URL
    let statePath: URL
    /// the public `state.json`); injectable only so tests can point it at a
    /// temporary fixture directory. Nothing about the route is configurable over
    /// HTTP — there is no path parameter, no query and no subtree.
    let listener: NWListener
    // Serial by design: Network.framework expects serial event delivery, and a
    // concurrent queue let the per-connection timeout work item race the
    // receive/send path (s111).
    private let queue = DispatchQueue(label: "com.local.blob-world.http", qos: .userInitiated)
    private let connections = BoundedConnectionSlots(limit: 16)

    init(
        port: UInt16 = 7777,
        webRoot: URL,
        statePath: URL,
        scene: BlobWorldSceneState = BlobWorldSceneState()
    ) throws {
        self.port = port
        self.webRoot = webRoot
        self.statePath = statePath
        self.scene = scene

        let params = NWParameters.tcp
        // Bind loopback only.
        params.requiredInterfaceType = .loopback
        let nwPort = NWEndpoint.Port(rawValue: port)!
        self.listener = try NWListener(using: params, on: nwPort)
    }

    func start(onReady: @escaping () -> Void, onFailure: @escaping (NWError) -> Void) {
        listener.newConnectionHandler = { [weak self] conn in
            self?.handle(conn)
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                NSLog("BlobWorldHTTPServer ready on 127.0.0.1:\(self.listener.port?.rawValue ?? self.port)")
                onReady()
            case .failed(let err):
                NSLog("BlobWorldHTTPServer failed: \(err)")
                onFailure(err)
            case .cancelled:
                NSLog("BlobWorldHTTPServer cancelled")
            default:
                break
            }
        }
        listener.start(queue: queue)
    }

    func stop() {
        listener.cancel()
    }

    // MARK: - Connection handling

    private func handle(_ conn: NWConnection) {
        guard connections.acquire() else { conn.cancel(); return }
        conn.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state { self?.connections.release() }
        }
        conn.start(queue: queue)
        // The listener binds loopback only; the peer's own address is still read
        // the bind (defence in depth, and the one route where being wrong means
        // publishing this Mac's Hub view to a network peer).
        let peerIsLoopback = Self.peerIsLoopback(conn.endpoint)
        let timeout = DispatchWorkItem { conn.cancel() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.requestTimeout, execute: timeout)
        receive(conn, accumulated: Data(), peerIsLoopback: peerIsLoopback)
    }

    private func receive(
        _ conn: NWConnection,
        accumulated: Data,
        peerIsLoopback: Bool
    ) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let error = error {
                NSLog("BlobWorldHTTPServer recv error: \(error)")
                conn.cancel()
                return
            }
            var buf = accumulated
            if let data = data { buf.append(data) }

            guard buf.count <= Self.maximumHeaderBytes else {
                let response = self.httpResponse(
                    status: 431,
                    contentType: "text/plain",
                    body: Data("Request Header Fields Too Large".utf8)
                )
                conn.send(content: response, completion: .contentProcessed { _ in conn.cancel() })
                return
            }

            // Look for end-of-headers; HTTP/1.1 GET has no body, so that's the full request.
            if let headerEnd = buf.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = buf.subdata(in: 0..<headerEnd.lowerBound)
                let response: Data
                if let request = self.parseRequest(headerData, peerIsLoopback: peerIsLoopback) {
                    response = self.respond(to: request)
                } else {
                    response = self.httpResponse(
                        status: 400,
                        contentType: "text/plain",
                        body: Data("Bad Request".utf8)
                    )
                }
                conn.send(content: response, completion: .contentProcessed { _ in
                    conn.cancel()
                })
                return
            }

            if isComplete {
                conn.cancel()
                return
            }
            self.receive(conn, accumulated: buf, peerIsLoopback: peerIsLoopback)
        }
    }

    // MARK: - Request parsing

    private struct Request {
        let method: String
        let path: String
        let host: String
        /// route that requires it.
        let peerIsLoopback: Bool
    }

    private func parseRequest(_ data: Data, peerIsLoopback: Bool) -> Request? {
        guard let s = String(data: data, encoding: .utf8) else {
            return nil
        }
        let lines = s.components(separatedBy: "\r\n")
        let firstLine = lines.first ?? ""
        let parts = firstLine.components(separatedBy: " ")
        guard parts.count == 3,
              parts.allSatisfy({ !$0.isEmpty }),
              parts[2] == "HTTP/1.1",
              parts[1].hasPrefix("/") else {
            return nil
        }
        var hosts: [String] = []
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = line[..<colon]
            let rawValue = line[line.index(after: colon)...]
            guard isValidHeaderName(name), isValidHeaderValue(rawValue) else { return nil }
            if name.lowercased() == "host" {
                hosts.append(rawValue.trimmingCharacters(in: .whitespaces))
            }
        }
        guard hosts.count == 1, let host = hosts.first, isAllowedHost(host) else { return nil }
        let method = parts[0]
        let rawPath = parts[1]
        // Strip query string for routing — matches FastAPI behavior.
        let path = rawPath.split(separator: "?").first.map(String.init) ?? rawPath
        return Request(method: method, path: path, host: host, peerIsLoopback: peerIsLoopback)
    }

    private func isValidHeaderName(_ name: Substring) -> Bool {
        guard !name.isEmpty else { return false }
        return name.unicodeScalars.allSatisfy { scalar in
            let value = scalar.value
            if (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value) {
                return true
            }
            return "!#$%&'*+-.^_`|~".unicodeScalars.contains(scalar)
        }
    }

    private func isValidHeaderValue(_ value: Substring) -> Bool {
        value.unicodeScalars.allSatisfy { scalar in
            scalar.value == 9 || (32...126).contains(scalar.value)
        }
    }

    private func isAllowedHost(_ host: String) -> Bool {
        // Port zero asks Network.framework for an available port. The browser
        // sends the port actually bound, even on the first page request.
        guard let boundPort = listener.port?.rawValue, boundPort != 0 else { return false }
        return NetworkStateProjection.allowsBlobHost(host, port: boundPort)
    }

    // MARK: - Routing

    private func respond(to req: Request) -> Data {
        if req.method == "HEAD" {
            let getRequest = Request(
                method: "GET",
                path: req.path,
                host: req.host,
                peerIsLoopback: req.peerIsLoopback
            )
            return responseHeadersOnly(from: respond(to: getRequest))
        }
        if req.method != "GET" {
            return httpResponse(
                status: 405,
                contentType: "text/plain",
                body: Data("Method Not Allowed".utf8),
                additionalHeaders: [("Allow", "GET, HEAD")]
            )
        }

        switch req.path {
        case "/state", "/api/state":
            return jsonStateResponse()
            // Exact match on purpose: no subtree, no query, no path parameter.
        case "/healthz":
            return jsonHealthzResponse()
        default:
            return staticFileResponse(path: req.path)
        }
    }

    // MARK: - State / Health

    private func loadState() -> (json: Data, stale: Bool, tooNew: Bool, ok: Bool, error: String?) {
        let attributes = try? FileManager.default.attributesOfItem(atPath: statePath.path)
        let stamp = (attributes?[.modificationDate] as? Date).flatMap { modified in
            (attributes?[.size] as? NSNumber).map { StateFileStamp(modified: modified, size: $0.intValue) }
        }
        let data: Data
        if let stamp, let kept = stateFile, kept.stamp == stamp {
            data = kept.data
        } else {
            guard let size = fileSize(at: statePath), size <= Self.maximumFileBytes,
                  let read = try? Data(contentsOf: statePath) else {
                return (Data(), true, false, false, "state unavailable")
            }
            guard read.count <= Self.maximumFileBytes else {
                return (Data(), true, false, false, "state file is larger than 8 MiB")
            }
            data = read
            stateFile = stamp.map { (stamp: $0, data: read) }
        }
        // The export with every fresh peer group spliced into the RESPONSE
        // (never written back), projected for the scene; shared with the web
        // dashboard's `/state` (#188).
        switch scene.document(local: data) {
        case .served(let body, let stale, let tooNew):
            return (body, stale, tooNew, true, nil)
        case .unavailable(let reason):
            return (Data(), true, false, false, reason)
        }
    }

    private func jsonStateResponse() -> Data {
        let result = loadState()
        if !result.ok {
            let payload = ["detail": result.error ?? "state error"]
            let body = (try? JSONSerialization.data(withJSONObject: payload, options: []))
                ?? Data("{\"detail\":\"state error\"}".utf8)
            return httpResponse(status: 503, contentType: "application/json", body: body)
        }
        return httpResponse(status: 200, contentType: "application/json", body: result.json)
    }

    private func jsonHealthzResponse() -> Data {
        return httpResponse(status: 200, contentType: "application/json", body: Data("{\"status\":\"ok\"}".utf8))
    }

    // MARK: - Static files

    private func staticFileResponse(path: String) -> Data {
        var rel = path
        if rel == "/" { rel = "/index.html" }
        // Strip leading slash for path joining.
        if rel.hasPrefix("/") { rel.removeFirst() }
        let fileURL = webRoot.appendingPathComponent(rel)

        // Resolve both `..` components and symlinks before enforcing the boundary.
        // A plain string-prefix check is insufficient because a sibling such as
        // `blob-world-secret` also starts with `blob-world`.
        let resolvedRoot = webRoot.resolvingSymlinksInPath().standardizedFileURL
        let resolvedFile = fileURL.resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = resolvedRoot.path.hasSuffix("/")
            ? resolvedRoot.path
            : resolvedRoot.path + "/"
        guard resolvedFile.path.hasPrefix(rootPrefix) else {
            return httpResponse(status: 403, contentType: "text/plain", body: Data("Forbidden".utf8))
        }

        guard let size = fileSize(at: resolvedFile) else {
            return httpResponse(status: 404, contentType: "text/plain", body: Data("Not Found".utf8))
        }
        guard size <= Self.maximumFileBytes else {
            return httpResponse(status: 413, contentType: "text/plain", body: Data("File Too Large".utf8))
        }
        guard let data = try? Data(contentsOf: resolvedFile) else {
            return httpResponse(status: 404, contentType: "text/plain", body: Data("Not Found".utf8))
        }
        guard data.count <= Self.maximumFileBytes else {
            return httpResponse(status: 413, contentType: "text/plain", body: Data("File Too Large".utf8))
        }

        return httpResponse(status: 200, contentType: contentType(forPath: rel), body: data)
    }

    private func contentType(forPath path: String) -> String {
        if path.hasSuffix(".html") { return "text/html; charset=utf-8" }
        if path.hasSuffix(".js")   { return "application/javascript; charset=utf-8" }
        if path.hasSuffix(".css")  { return "text/css; charset=utf-8" }
        if path.hasSuffix(".json") { return "application/json; charset=utf-8" }
        if path.hasSuffix(".png")  { return "image/png" }
        if path.hasSuffix(".svg")  { return "image/svg+xml" }
        if path.hasSuffix(".ttf")  { return "font/ttf" }
        return "application/octet-stream"
    }

    private func fileSize(at url: URL) -> Int? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else {
            return nil
        }
        return size.intValue
    }

    // MARK: - Response framing

    private func responseHeadersOnly(from response: Data) -> Data {
        guard let headerEnd = response.range(of: Data("\r\n\r\n".utf8)) else { return response }
        return response.subdata(in: 0..<headerEnd.upperBound)
    }

    private func httpResponse(
        status: Int,
        contentType: String,
        body: Data,
        additionalHeaders: [(String, String)] = []
    ) -> Data {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 413: reason = "Payload Too Large"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        case 405: reason = "Method Not Allowed"
        case 431: reason = "Request Header Fields Too Large"
        case 503: reason = "Service Unavailable"
        default:  reason = "OK"
        }
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store, no-cache, must-revalidate, max-age=0\r\n"
        head += "Pragma: no-cache\r\n"
        head += "Expires: 0\r\n"
        for (name, value) in additionalHeaders {
            head += "\(name): \(value)\r\n"
        }
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        return out
    }
}
