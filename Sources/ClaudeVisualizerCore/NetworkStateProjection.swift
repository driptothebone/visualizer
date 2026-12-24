import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Network state is an allowlist, not a copy of the on-disk export. Unknown
/// fields fail closed even when their names do not look private.
public enum NetworkStateProjection {
    /// #134: views and quota rules compare accounts through this pseudonym,
    /// often pairwise inside filters, so the same few fingerprints were hashed
    /// (and hex-formatted byte by byte) many times per view update. The answer
    /// depends only on the fingerprint, so it is memoized.
    static let accountPseudonymMemo = BoundedMemo<String, String>(capacity: 256)
    /// Reused and computed pseudonyms since launch, for measurements.
    public static var accountPseudonymMemoCounts: (hits: Int, misses: Int) {
        (accountPseudonymMemo.hits, accountPseudonymMemo.misses)
    }
    public static func accountPseudonym(_ fingerprint: String) -> String {
        if fingerprint.hasPrefix("pa2-"), fingerprint.count == 68,
           fingerprint.dropFirst(4).allSatisfy({ "0123456789abcdef".contains($0) }) { return fingerprint }
        guard fingerprint.utf8.count <= 1024 else { return computedAccountPseudonym(fingerprint) }
        return accountPseudonymMemo.value(for: fingerprint) { computedAccountPseudonym(fingerprint) }
    }
    static func computedAccountPseudonym(_ fingerprint: String) -> String {
        "pa2-" + lowercaseHex(SHA256.hash(data: Data(("visualizer-peer-account-v2|" + fingerprint).utf8)))
    }
    /// The same text as `map { String(format: "%02x", $0) }.joined()`.
    static func lowercaseHex<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        let digits = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(64)
        for byte in bytes {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }
    private static let taskSalt = UUID().uuidString

    /// The opaque id a background task carries outside this process: a salted
    /// hash, stable while the process runs (a Blob World robot keeps its body
    /// between polls) and never derivable back to the raw task id. The peer
    /// projection and the shared `state.json` both use it (#25).
    public static func opaqueBackgroundTaskID(_ rawID: String) -> String {
        "work-" + SHA256.hash(data: Data((taskSalt + rawID).utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// The platform this process serves from, stamped on the document as the
    /// additive top-level `platform` (P6). Only the Linux collector sends one;
    /// on a Mac it is nil, so a Mac's document is unchanged.
    public static let servingPlatform: String? = {
        #if os(Linux)
        return "linux"
        #else
        return nil
        #endif
    }()

    /// `keepDisplayNames`: Blob World on this Mac (loopback only) labels each blob
    /// with its session's name, as the web dashboard does (owner: names are part
    /// of Blob World). The name still passes `DashboardSafeLabel`; the peer
    /// service keeps the default and drops it.
    ///
    /// `machineName`: an explicit label always wins. Without one, a Mac sends
    /// the fixed "Other Mac" (the viewing Mac names its peer, 1.5.16), while the
    /// Linux collector (`platform: "linux"`) sends its own hostname from the
    /// document, when `PeerMachineName.sanitized` accepts it, so the Mac can
    /// show where a row ran. `platform` defaults to `servingPlatform`; tests
    /// pass it to project as the other side would.
    ///
    /// #134: the projection is a pure function of the document and these
    /// options, except for the one clock rule below (a quota-history row
    /// observed in the future is held back until it is not). Every polling
    /// client (the other Mac, Blob World) re-ran it on an unchanged
    /// `state.json`, so identical requests are answered from a small memo; a
    /// projection that held a row back for the clock is never kept. The
    /// optional publication deadline is checked even on memo hits.
    public static func encode(_ data: Data, machineName: String? = nil, keepDisplayNames: Bool = false,
                              platform: String? = NetworkStateProjection.servingPlatform,
                              maximumAge: TimeInterval? = nil) throws -> Data {
        let key = EncodeMemoKey(data: data, machineName: machineName, keepDisplayNames: keepDisplayNames, platform: platform)
        let admitted = ProjectionMemoRules.admits(data)
        if admitted, let kept = encodeMemo.value(for: key) { return try kept.bytes(maximumAge: maximumAge) }
        var heldBackForClock = false
        let projected = try encodeUncached(data, machineName: machineName, keepDisplayNames: keepDisplayNames,
                                           platform: platform, heldBackForClock: &heldBackForClock)
        if admitted, !heldBackForClock { encodeMemo.store(projected, for: key) }
        return try projected.bytes(maximumAge: maximumAge)
    }

    struct EncodeMemoKey: Hashable {
        let data: Data
        let machineName: String?
        let keepDisplayNames: Bool
        let platform: String?
    }
    /// Evaluate age on the publishing machine. A first-time client cannot
    /// tell whether a timestamp is advancing and its own clock may differ.
    /// Rewriting the file or answering an HTTP request cannot renew a scan.
    struct Projection {
        let data: Data
        let generatedAt: Date?
        let machineName: String?
        let platform: String?

        func bytes(maximumAge: TimeInterval?) throws -> Data {
            guard let maximumAge else { return data }
            if let generatedAt {
                // The wire format rounds the publication time down to seconds.
                let age = -generatedAt.timeIntervalSinceNow
                if age >= 0, age < maximumAge + 1 { return data }
            }
            // Even an older client understands a reachable machine without
            // a timestamp as stale. Retain no rows, totals or limit readings.
            var expired: [String: Any] = ["schemaVersion": 1, "sessions": []]
            expired["machineName"] = machineName
            expired["platform"] = platform
            return try JSONSerialization.data(withJSONObject: expired, options: [.sortedKeys])
        }
    }
    static let encodeMemo = BoundedMemo<EncodeMemoKey, Projection>(capacity: ProjectionMemoRules.capacity)

    private static func encodeUncached(_ data: Data, machineName: String?, keepDisplayNames: Bool,
                                       platform: String?, heldBackForClock: inout Bool) throws -> Projection {
        guard data.count <= 8 * 1024 * 1024,
              let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DashboardStateDTO.ProjectionError.malformedRoot
        }
        let platform = platform.flatMap { PeerState.knownPlatforms.contains($0) ? $0 : nil }
        let machineName = machineName
            ?? (platform == "linux" ? PeerMachineName.sanitized(raw["machineName"] as? String) : nil)
            ?? "Other Mac" // wire value, unchanged by #138 (`PeerMachineNaming.wireLabel`)
        func pick(_ object: [String: Any], _ keys: [String]) -> [String: Any] {
            object.filter { keys.contains($0.key) }
        }
        /// Strict JSON types: Foundation bridges a number to Bool and a Bool to
        /// Int, which would invent a routing fact. A wrong type is absent.
        func strictBool(_ value: Any?) -> Bool? {
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            return number.boolValue
        }
        func strictInt(_ value: Any?) -> Int? {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  !["d", "f"].contains(String(cString: number.objCType)),
                  number.stringValue == String(number.intValue) else { return nil }
            return number.intValue
        }
        /// A bounded label, or nil. `DashboardStateDTO` then applies
        /// `DashboardSafeLabel` to the ones it types (`route`), and dashboard
        /// privacy to the rest.
        func label(_ value: Any?, dimension: String) -> String? {
            guard let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  text.utf8.count <= 256 else { return nil }
            return DashboardSafeLabel.label(text, dimension: dimension)
        }
        /// Primary vs fallback (s129), typed field by field: unknown keys and
        /// wrong-typed values are dropped, model and route names are labels.
        func routing(_ value: Any?) -> [String: Any]? {
            guard let block = value as? [String: Any] else { return nil }
            var out: [String: Any] = [:]
            if let flag = strictBool(block["onFallback"]) { out["onFallback"] = flag }
            for key in ["position", "chainLength"] {
                if let number = strictInt(block[key]), (0...64).contains(number) { out[key] = number }
            }
            for key in ["primaryModel", "servedModel"] {
                if let text = label(block[key], dimension: "model") { out[key] = text }
            }
            for key in ["primaryRoute", "servedRoute"] {
                if let text = label(block[key], dimension: "route") { out[key] = text }
            }
            return out.isEmpty ? nil : out
        }
        func conversation(_ row: [String: Any]) -> HermesConversationMetadata? {
            guard row["provider"] as? String == "hermes",
                  let block = row["hermesConversation"] as? [String: Any],
                  let bytes = try? JSONSerialization.data(withJSONObject: block), bytes.count <= 4096 else { return nil }
            return try? JSONDecoder().decode(HermesConversationMetadata.self, from: bytes)
        }
        func session(_ row: [String: Any], depth: Int) throws -> [String: Any] {
            guard depth <= 16 else { throw DashboardStateDTO.ProjectionError.tooManySessions }
            var out = pick(row, ["id", "provider", "model", "backendProvider", "status", "operationalState", "goalActive", "contextFraction", "contextUsed", "contextLimit", "shellCount", "monitorCount", "toolCallCount", "activeSeconds", "currentTaskSeconds", "accomplishedAt"])
            if keepDisplayNames, let name = row["displayName"] as? String {
                if row["displayNameSource"] as? String == "t3" {
                    if depth == 0, row["role"] as? String == "session",
                       T3DashboardTitles.isProvider(row["provider"] as? String), T3DashboardTitles.allowsTitle(name) {
                        out["displayName"] = name
                        out["displayNameSource"] = "t3"
                    }
                } else {
                    out["displayName"] = name
                }
            }
            if let source = row["contextCapacitySource"] as? String, ContextCapacitySource(rawValue: source) != nil {
                out["contextCapacitySource"] = source
            }
            if let role = row["role"] as? String, ["session", "primary", "subagent", "agent", "child"].contains(role) { out["role"] = role }
            if let phase = row["healthPhase"] as? String, SessionHealthPhase(rawValue: phase) != nil { out["healthPhase"] = phase }
            // The tool's own lifecycle (#11): a known raw value or nothing.
            if let lifecycle = row["lifecycle"] as? String, SessionLifecycle(rawValue: lifecycle) != nil { out["lifecycle"] = lifecycle }
            // Readable route of the latest call and primary vs fallback (P6),
            // sent by the Linux collector only: a Mac's document keeps
            // dropping them here, byte for byte as before.
            if platform == "linux" {
                if let route = label(row["route"], dimension: "route") { out["route"] = route }
                if let routing = routing(row["routing"]) { out["routing"] = routing }
            }
            out["remote"] = row["remote"] as? Bool == true
            // On the peer wire a remote row is the fixed "Other Mac". Only on
            // this Mac's loopback Blob scene, and only for a row the feed
            // marked as a Linux peer's (`peerPlatform`) or named on this Mac
            // (`viewerNamed`: any machine with a name given here, the first
            // included, #138), it keeps the label the feed chose. An unnamed
            // machine there is the neutral "Other machine" (#138), never
            // "Other Mac".
            if row["remote"] as? Bool == true {
                let unnamed = keepDisplayNames ? "Other machine" : "Other Mac"
                out["machine"] = keepDisplayNames && (row["peerPlatform"] as? String == "linux" || row["viewerNamed"] as? Bool == true)
                    ? (PeerMachineName.sanitized(row["machine"] as? String) ?? unnamed) : unnamed
            }
            out["toolCounts"] = PeerToolSummary.counts(row["toolCounts"] as? [String: Int] ?? [:])
            out["activeTools"] = PeerToolSummary.active(row["activeTools"] as? [String] ?? [])
            out["tokens"] = pick(row["tokens"] as? [String: Any] ?? [:], ["total", "weekly"])
            out["costs"] = pick(row["costs"] as? [String: Any] ?? [:], ["totalUSD", "weeklyUSD"])
            out["timestamps"] = pick(row["timestamps"] as? [String: Any] ?? [:], ["startedAt", "lastActiveAt", "currentTaskStartedAt", "endedAt", "sourceObservedAt"])
            out["children"] = try (row["children"] as? [[String: Any]] ?? []).map { try session($0, depth: depth + 1) }
            return out
        }
        var out = pick(raw, ["schemaVersion", "generatedAt", "updatedAt", "providerOrder"])
        if let rows = raw["rateLimitRows"] as? [String: Any] {
            out["rateLimitRows"] = pick(rows, ["claudeFiveHour", "claudeWeekly", "claudeFable", "codexFiveHour", "codexWeekly", "nousGauges"])
                .filter { $0.value is Bool }
        }
        if let window = NousUsageWindowObservation.fromJSON(raw["nousUsageWindow"]),
           let bytes = try? { () throws -> Data in
               let encoder = JSONEncoder()
               encoder.dateEncodingStrategy = .iso8601
               return try encoder.encode(window)
           }() {
            out["nousUsageWindow"] = try? JSONSerialization.jsonObject(with: bytes)
        }
        out["counts"] = pick(raw["counts"] as? [String: Any] ?? [:], ["total", "active", "available", "dead"])
        out["providerCounts"] = (raw["providerCounts"] as? [String: [String: Any]] ?? [:]).mapValues { pick($0, ["total", "active", "available", "dead"]) }
        out["weekly"] = (raw["weekly"] as? [String: [String: Any]] ?? [:]).mapValues { pick($0, ["tokens", "costUSD", "activeSeconds", "weekId", "weekStart"]) }
        out["rateLimits"] = (raw["rateLimits"] as? [String: [String: Any]] ?? [:]).mapValues { limits in
            var result: [String: Any] = [:]
            if let code = limits["failureCode"] as? String, HermesCodexQuotaFailure(rawValue: code) != nil {
                result["failureCode"] = code
            }
            if let source = limits["weeklySource"] as? String,
               ["Hermes Codex account API", "Codex account API", "Codex CLI rollout"].contains(source) {
                result["weeklySource"] = source
            }
            if let date = limits["weeklyFetchedAt"] as? String, ISO8601DateFormatter().date(from: date) != nil {
                result["weeklyFetchedAt"] = date
            }
            if let health = limits["readHealth"] as? [String: Any],
               let attempted = health["attemptedAt"] as? String,
               ISO8601DateFormatter().date(from: attempted) != nil {
                var safe: [String: Any] = ["attemptedAt": attempted]
                if let code = health["failureCode"] as? String,
                   ClaudeQuotaReadFailure(rawValue: code) != nil { safe["failureCode"] = code }
                result["readHealth"] = safe
            }
            for key in ["fiveHour", "weekly", "fableWeekly"] {
                if let window = limits[key] as? [String: Any] {
                    var safe = pick(window, ["usagePercent", "reportedPercent", "resetsAt", "observedAt", "isStale"])
                    if let until = window["validUntil"] as? String, ISO8601DateFormatter().date(from: until) != nil { safe["validUntil"] = until }
                    if let reason = window["reasonCode"] as? String, QuotaAccountProjection.Reason(rawValue: reason) != nil { safe["reasonCode"] = reason }
                    if let source = window["source"] as? String,
                       ["local", "claude-local", "usage-api", "statusline", "account-api", "Codex account API", "Codex CLI rollout", "Hermes Codex account API"].contains(source) { safe["source"] = source }
                    result[key] = safe
                }
            }
            return result
        }
        out["balances"] = (raw["balances"] as? [String: [String: Any]] ?? [:]).filter { ["deepseek", "openrouter"].contains($0.key) }.mapValues { balance in
            var result = pick(balance, ["observedAt"])
            result["amounts"] = (balance["amounts"] as? [[String: Any]] ?? []).compactMap { row -> [String: Any]? in
                guard let currency = row["currency"] as? String, ["USD", "CNY"].contains(currency),
                      let value = row["total"] as? String, Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")) != nil,
                      value.range(of: #"^[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil else { return nil }
                return ["currency": currency, "total": value]
            }
            return result
        }
        out["capacity"] = (raw["capacity"] as? [String: [String: Any]] ?? [:]).filter { ["codex", "glm", "kimi"].contains($0.key) }.mapValues { capacity in
            var result = pick(capacity, ["provider", "state", "sourceQuality", "experimental", "observedAt", "accountIdentified"])
            result["windows"] = (capacity["windows"] as? [[String: Any]] ?? []).map { pick($0, ["limitID", "durationMinutes", "usedPercent", "units", "resetsAt", "observedAt", "isStale", "rendersPercent", "creditTotal", "creditUsed", "creditRemaining"]) }
            return result
        }
        // Historical rows are a bounded, sanitized presentation channel. Never
        // forward received peer history as this machine's own observation.
        out["quotaHistory"] = (raw["quotaHistory"] as? [[String: Any]] ?? []).prefix(256).compactMap { row -> [String: Any]? in
            guard let provider = row["provider"] as? String, ["claude", "codex", "glm", "kimi"].contains(provider),
                  let source = row["source"] as? String, ["usage-api", "statusline", "rollout", "hermes", "connector"].contains(source),
                  let id = row["limitID"] as? String, !id.isEmpty, id.utf8.count <= 128,
                  id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }),
                  let percentage = row["percentage"] as? Int, (0...100).contains(percentage),
                  row["currentUnknown"] as? Bool == true,
                  let observed = row["observedAt"] as? String, let date = ISO8601DateFormatter().date(from: observed),
                  date.timeIntervalSince1970 > 0 else { return nil }
            // The one clock rule: this answer changes by itself once the time
            // comes, so the projection holding it back is not memoized.
            guard date <= Date() else { heldBackForClock = true; return nil }
            var result: [String: Any] = ["provider": provider, "source": source, "limitID": id,
                "percentage": percentage, "observedAt": observed, "currentUnknown": true,
                "ownershipVerified": row["ownershipVerified"] as? Bool == true]
            if let duration = row["durationMinutes"] as? Int, (1...525600).contains(duration) { result["durationMinutes"] = duration }
            if let reset = row["resetsAt"] as? String, let resetDate = ISO8601DateFormatter().date(from: reset),
               resetDate.timeIntervalSince1970 > 0, resetDate.timeIntervalSince(date) <= 366 * 86400 { result["resetsAt"] = reset }
            return result
        }
        out["sessions"] = try (raw["sessions"] as? [[String: Any]] ?? []).map { try session($0, depth: 0) }
        let dto = try JSONEncoder().encode(DashboardStateDTO(legacyExport: JSONSerialization.data(withJSONObject: out), machineName: machineName))
        var result = try JSONSerialization.jsonObject(with: dto) as! [String: Any]
        var limits = result["rateLimits"] as? [String: [String: Any]] ?? [:]
        for provider in limits.keys {
            if let fingerprint = (raw["rateLimits"] as? [String: [String: Any]])?[provider]?["weeklyAccountFingerprint"] as? String,
               !fingerprint.isEmpty, fingerprint.utf8.count <= 256 {
                limits[provider]?["weeklyAccountFingerprint"] = accountPseudonym(fingerprint)
            }
        }
        result["rateLimits"] = limits
        // Background work is operational telemetry. Its free-form label,
        // command, description and PID never leave the process.
        func tasks(_ safe: [[String: Any]], _ original: [[String: Any]], depth: Int = 0) -> [[String: Any]] {
            zip(safe, original).map { safe, original in
                var row = safe
                row["children"] = tasks(safe["children"] as? [[String: Any]] ?? [], original["children"] as? [[String: Any]] ?? [], depth: depth + 1)
                if depth == 0, let scope = conversation(original) {
                    if let sourceID = original["id"] as? String,
                       let canonicalID = HermesConversationMetadata.validatedPresentationID(sourceID) {
                        row["id"] = canonicalID
                    }
                    // Additive schema 1 metadata; old peers simply omit it.
                    if let safeScope = scope.forPeer(shareSessionNames: keepDisplayNames) {
                        row["hermesConversation"] = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(safeScope))
                        row["displayName"] = safeScope.rowName
                    }
                }
                row["backgroundTasks"] = (original["backgroundTasks"] as? [[String: Any]] ?? []).prefix(64).compactMap { task -> [String: Any]? in
                    guard let kind = task["kind"] as? String, ["shell", "monitor"].contains(kind),
                          let process = task["process"] as? String, ["running", "exited", "unobserved"].contains(process),
                          let id = task["id"] as? String, id.utf8.count <= 4096 else { return nil }
                    var item: [String: Any] = ["id": opaqueBackgroundTaskID(id), "kind": kind, "label": kind == "shell" ? "Background shell" : "Monitor", "process": process]
                    if let cpu = task["cpuPercent"] as? Double, cpu.isFinite, (0...100_000).contains(cpu) { item["cpuPercent"] = cpu }
                    if let memory = task["memoryBytes"] as? UInt64, memory <= 1_000_000_000_000 { item["memoryBytes"] = memory }
                    return item
                }
                return row
            }
        }
        result["sessions"] = tasks(result["sessions"] as? [[String: Any]] ?? [], raw["sessions"] as? [[String: Any]] ?? [])
        // Additive (P6): older Macs ignore it; a Mac sends none.
        if let platform { result["platform"] = platform }
        if let values = raw["unreadProviders"] as? [Any] {
            let unread = PeerState.linuxUnreadProviders(values, platform: platform) { $0 as? String }
            if !unread.isEmpty {
                result["unreadProviders"] = unread
                result.removeValue(forKey: "counts")
                if let pending = raw["readingProviders"] as? [Any] {
                    let reading = PeerState.linuxUnreadProviders(pending, platform: platform) { $0 as? String }
                        .filter(unread.contains)
                    if !reading.isEmpty { result["readingProviders"] = reading }
                }
            }
        }
        let stamp = raw["generatedAt"] as? String
        return Projection(data: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]),
                          generatedAt: stamp.flatMap { ISO8601DateFormatter().date(from: $0) },
                          machineName: result["machineName"] as? String, platform: platform)
    }

    public static func allowsBlobHost(_ host: String, port: UInt16) -> Bool {
        ["localhost", "127.0.0.1", "[::1]"].contains { host.lowercased() == $0 || host.lowercased() == "\($0):\(port)" }
    }
}
