import Foundation
import CoreFoundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Bounded public labels, including Unicode names, spaces and model suffixes.
public enum DashboardSafeLabel {
    public static func allows(_ raw: String) -> Bool {
        DashboardPrivacy.allowsValue(raw)
    }
    public static func label(_ raw: String, dimension: String) -> String {
        if allows(raw) { return raw }
        if dimension == "model" { return ReadOnlyPseudonym.safeModelLabel(raw) }
        return ReadOnlyPseudonym.make("private-\(dimension)", raw: raw)
    }
}

/// The same local installation key is applied to local and already-fetched peer
/// fingerprints before serving either response. No account identity leaves the server.
public enum DashboardAccountCorrelator {
    private static let fileName = "dashboard-account-salt.bin"
    public static let processKey = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    public static func installationKey(in directory: URL) throws -> Data {
        let file = directory.appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: file.path) {
            let stored = try Data(contentsOf: file)
            guard stored.count == 32 else { throw CocoaError(.fileReadCorruptFile) }
            return stored
        }
        let generated = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        try SecureAtomicFileWriter.write(generated, to: file, createPrivateParent: true)
        return generated
    }
    public static func correlate(_ fingerprint: String, key: Data) -> String? {
        guard !fingerprint.isEmpty, fingerprint.utf8.count <= 256, key.count == 32 else { return nil }
        let digest = HMAC<SHA256>.authenticationCode(for: Data(("dashboard-account-v1|" + NetworkStateProjection.accountPseudonym(fingerprint)).utf8), using: SymmetricKey(data: key))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

/// A bounded projection of local and peer exports. Typed operational fields keep
/// their validation; safe additional telemetry is forwarded through dashboard privacy.
public struct DashboardStateDTO: Encodable {
    public enum ProjectionError: Error { case malformedRoot, malformedSessions, tooManySessions }
    private static let identitySalt = UUID().uuidString
    private static let providers: Set<String> = ["claude", "codex", "hermes", "opencode", "antigravity"]

    private static func opaque(_ value: String) -> String {
        let digest = SHA256.hash(data: Data((identitySalt + ":" + value).utf8))
        return "dashboard-" + digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }
    private static func provider(_ key: String) -> String? { providers.contains(key) ? key : nil }
    private static func number(_ value: Any?, maximum: Int = 1_000_000_000_000) -> Int? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              !["d", "f"].contains(String(cString: n.objCType)),
              n.intValue >= 0, n.intValue <= maximum, n.stringValue == String(n.intValue) else { return nil }
        return n.intValue
    }
    private static func decimal(_ value: Any?, maximum: Double = 1_000_000_000) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue.isFinite, n.doubleValue >= 0, n.doubleValue <= maximum else { return nil }
        return n.doubleValue
    }
    // Built once: creating an ISO8601DateFormatter per timestamp dominated the
    // Blob World /state projection (sampled 2026-10-05). Parsing is thread-safe.
    private static let fractionalParser: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let plainParser: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static func timestamp(_ value: Any?) -> String? {
        guard let text = value as? String, text.utf8.count <= 40 else { return nil }
        if fractionalParser.date(from: text) != nil { return text }
        return plainParser.date(from: text) == nil ? nil : text
    }

    public struct Counts: Encodable {
        public let total: Int?
        public let active: Int?
        public let available: Int?
        public let dead: Int?
        fileprivate init(_ raw: Any?) {
            let values = raw as? [String: Any] ?? [:]
            total = DashboardStateDTO.number(values["total"])
            active = DashboardStateDTO.number(values["active"])
            available = DashboardStateDTO.number(values["available"])
            dead = DashboardStateDTO.number(values["dead"])
        }
    }
    public struct Tokens: Encodable {
        public let total: Int?
        public let weekly: Int?
        private let additionalFields: [String: DashboardJSONValue]
        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: DashboardJSONKey.self)
            for (key, value) in additionalFields { try container.encode(value, forKey: DashboardJSONKey(key)) }
            try container.encodeIfPresent(total, forKey: DashboardJSONKey("total"))
            try container.encodeIfPresent(weekly, forKey: DashboardJSONKey("weekly"))
        }
        fileprivate init(_ raw: Any?) {
            let value = raw as? [String: Any] ?? [:]
            additionalFields = (try? DashboardPrivacy.additionalFields(value, excluding: ["total", "weekly"])) ?? [:]
            total = DashboardStateDTO.number(value["total"])
            weekly = DashboardStateDTO.number(value["weekly"])
        }
    }
    public struct Costs: Encodable {
        public let totalUSD: Double?
        public let weeklyUSD: Double?
        fileprivate init(_ raw: Any?) {
            let value = raw as? [String: Any] ?? [:]
            totalUSD = DashboardStateDTO.decimal(value["totalUSD"])
            weeklyUSD = DashboardStateDTO.decimal(value["weeklyUSD"])
        }
    }
    public struct Window: Encodable {
        public let usagePercent: Int?
        public let resetsAt: String?
        public let observedAt: String?
        public let isStale: Bool
        private let additionalFields: [String: DashboardJSONValue]
        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: DashboardJSONKey.self)
            for (key, value) in additionalFields { try container.encode(value, forKey: DashboardJSONKey(key)) }
            try container.encodeIfPresent(usagePercent, forKey: DashboardJSONKey("usagePercent"))
            try container.encodeIfPresent(resetsAt, forKey: DashboardJSONKey("resetsAt"))
            try container.encodeIfPresent(observedAt, forKey: DashboardJSONKey("observedAt"))
            try container.encode(isStale, forKey: DashboardJSONKey("isStale"))
        }
        fileprivate init?(_ raw: Any?) {
            guard let value = raw as? [String: Any] else { return nil }
            additionalFields = (try? DashboardPrivacy.additionalFields(value, excluding: ["usagePercent", "resetsAt", "observedAt", "isStale"])) ?? [:]
            isStale = value["isStale"] as? Bool != false
            resetsAt = DashboardStateDTO.timestamp(value["resetsAt"])
            observedAt = DashboardStateDTO.timestamp(value["observedAt"])
            usagePercent = !isStale && resetsAt != nil ? DashboardStateDTO.number(value["usagePercent"], maximum: 100) : nil
        }
    }
    public struct Limits: Encodable {
        public let fiveHour: Window?
        public let weekly: Window?
        public let fableWeekly: Window?
        public let weeklyAccountCorrelator: String?
        private let additionalFields: [String: DashboardJSONValue]
        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: DashboardJSONKey.self)
            for (key, value) in additionalFields { try container.encode(value, forKey: DashboardJSONKey(key)) }
            try container.encodeIfPresent(fiveHour, forKey: DashboardJSONKey("fiveHour"))
            try container.encodeIfPresent(weekly, forKey: DashboardJSONKey("weekly"))
            try container.encodeIfPresent(fableWeekly, forKey: DashboardJSONKey("fableWeekly"))
            try container.encodeIfPresent(weeklyAccountCorrelator, forKey: DashboardJSONKey("weeklyAccountCorrelator"))
        }
        fileprivate init(_ raw: Any?, key: Data) {
            let value = raw as? [String: Any] ?? [:]
            additionalFields = (try? DashboardPrivacy.additionalFields(value, excluding: ["fiveHour", "weekly", "fableWeekly", "weeklyAccountCorrelator", "weeklyAccountFingerprint"])) ?? [:]
            fiveHour = Window(value["fiveHour"])
            weekly = Window(value["weekly"])
            fableWeekly = Window(value["fableWeekly"])
            weeklyAccountCorrelator = (value["weeklyAccountFingerprint"] as? String)
                .flatMap { DashboardAccountCorrelator.correlate($0, key: key) }
        }
    }
    public struct Weekly: Encodable {
        public let tokens: Int?
        public let costUSD: Double?
        public let activeSeconds: Double?
        public let weekId: String?
        public let weekStart: String?
        fileprivate init(_ raw: Any?) {
            let value = raw as? [String: Any] ?? [:]
            tokens = DashboardStateDTO.number(value["tokens"])
            costUSD = DashboardStateDTO.decimal(value["costUSD"])
            activeSeconds = DashboardStateDTO.decimal(value["activeSeconds"], maximum: 100_000_000)
            let id = value["weekId"] as? String ?? ""
            weekId = id.range(of: #"^\d{4}-W\d{2}$"#, options: .regularExpression) != nil ? id : nil
            weekStart = DashboardStateDTO.timestamp(value["weekStart"])
        }
    }
    public struct Stamps: Encodable {
        public let startedAt: String?
        public let lastActiveAt: String?
        public let currentTaskStartedAt: String?
        public let endedAt: String?
        private let additionalFields: [String: DashboardJSONValue]
        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: DashboardJSONKey.self)
            for (key, value) in additionalFields { try container.encode(value, forKey: DashboardJSONKey(key)) }
            try container.encodeIfPresent(startedAt, forKey: DashboardJSONKey("startedAt"))
            try container.encodeIfPresent(lastActiveAt, forKey: DashboardJSONKey("lastActiveAt"))
            try container.encodeIfPresent(currentTaskStartedAt, forKey: DashboardJSONKey("currentTaskStartedAt"))
            try container.encodeIfPresent(endedAt, forKey: DashboardJSONKey("endedAt"))
        }
        fileprivate init(_ raw: Any?) {
            let value = raw as? [String: Any] ?? [:]
            additionalFields = (try? DashboardPrivacy.additionalFields(value, excluding: ["startedAt", "lastActiveAt", "currentTaskStartedAt", "endedAt"])) ?? [:]
            startedAt = DashboardStateDTO.timestamp(value["startedAt"])
            lastActiveAt = DashboardStateDTO.timestamp(value["lastActiveAt"])
            currentTaskStartedAt = DashboardStateDTO.timestamp(value["currentTaskStartedAt"])
            endedAt = DashboardStateDTO.timestamp(value["endedAt"])
        }
    }
    public struct Session: Encodable {
        public let id: String
        public let provider: String
        public let displayName: String
        public let displayNameSource: String?
        public let hermesConversation: HermesConversationMetadata?
        public let model: String?
        public let backendProvider: String?
        public let route: String?
        public let role: String
        public let status: String
        public let operationalState: String
        public let goalActive: Bool
        public let tokens: Tokens
        public let costs: Costs
        public let contextFraction: Double?
        public let contextUsed: Int?
        public let contextLimit: Int?
        public let contextCapacitySource: ContextCapacitySource?
        public let healthPhase: String?
        public let shellCount: Int?
        public let monitorCount: Int?
        public let toolCallCount: Int?
        public let toolCounts: [String: Int]
        public let activeTools: [String]
        public let activeSeconds: Double?
        public let currentTaskSeconds: Double?
        public let accomplishedAt: String?
        public let timestamps: Stamps
        public let children: [Session]
        private let additionalFields: [String: DashboardJSONValue]

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: DashboardJSONKey.self)
            for (key, value) in additionalFields { try container.encode(value, forKey: DashboardJSONKey(key)) }
            try container.encode(id, forKey: DashboardJSONKey("id"))
            try container.encode(provider, forKey: DashboardJSONKey("provider"))
            try container.encode(displayName, forKey: DashboardJSONKey("displayName"))
            try container.encodeIfPresent(displayNameSource, forKey: DashboardJSONKey("displayNameSource"))
            try container.encodeIfPresent(hermesConversation, forKey: DashboardJSONKey("hermesConversation"))
            try container.encodeIfPresent(model, forKey: DashboardJSONKey("model"))
            try container.encodeIfPresent(backendProvider, forKey: DashboardJSONKey("backendProvider"))
            try container.encodeIfPresent(route, forKey: DashboardJSONKey("route"))
            try container.encode(role, forKey: DashboardJSONKey("role"))
            try container.encode(status, forKey: DashboardJSONKey("status"))
            try container.encode(operationalState, forKey: DashboardJSONKey("operationalState"))
            try container.encode(goalActive, forKey: DashboardJSONKey("goalActive"))
            try container.encode(tokens, forKey: DashboardJSONKey("tokens"))
            try container.encode(costs, forKey: DashboardJSONKey("costs"))
            try container.encodeIfPresent(contextFraction, forKey: DashboardJSONKey("contextFraction"))
            try container.encodeIfPresent(contextUsed, forKey: DashboardJSONKey("contextUsed"))
            try container.encodeIfPresent(contextLimit, forKey: DashboardJSONKey("contextLimit"))
            try container.encodeIfPresent(contextCapacitySource, forKey: DashboardJSONKey("contextCapacitySource"))
            try container.encodeIfPresent(healthPhase, forKey: DashboardJSONKey("healthPhase"))
            try container.encodeIfPresent(shellCount, forKey: DashboardJSONKey("shellCount"))
            try container.encodeIfPresent(monitorCount, forKey: DashboardJSONKey("monitorCount"))
            try container.encodeIfPresent(toolCallCount, forKey: DashboardJSONKey("toolCallCount"))
            try container.encode(toolCounts, forKey: DashboardJSONKey("toolCounts"))
            try container.encode(activeTools, forKey: DashboardJSONKey("activeTools"))
            try container.encodeIfPresent(activeSeconds, forKey: DashboardJSONKey("activeSeconds"))
            try container.encodeIfPresent(currentTaskSeconds, forKey: DashboardJSONKey("currentTaskSeconds"))
            try container.encodeIfPresent(accomplishedAt, forKey: DashboardJSONKey("accomplishedAt"))
            try container.encode(timestamps, forKey: DashboardJSONKey("timestamps"))
            try container.encode(children, forKey: DashboardJSONKey("children"))
        }

        fileprivate init(_ raw: [String: Any], fallback: String, depth: Int, budget: inout Int, peerNameSharing: Bool?) throws {
            budget += 1
            guard budget <= 256, depth <= 16 else { throw ProjectionError.tooManySessions }
            additionalFields = try DashboardPrivacy.additionalFields(raw, excluding: ["id", "provider", "displayName", "displayNameSource", "hermesConversation", "model", "backendProvider", "route", "role", "status", "operationalState", "goalActive", "tokens", "costs", "contextFraction", "contextUsed", "contextLimit", "contextCapacitySource", "healthPhase", "shellCount", "monitorCount", "toolCallCount", "toolCounts", "activeTools", "activeSeconds", "currentTaskSeconds", "accomplishedAt", "timestamps", "children"])
            let sourceID = raw["id"] as? String
            provider = DashboardStateDTO.provider(raw["provider"] as? String ?? "") ?? "unknown"
            if depth == 0, provider == "hermes", let block = raw["hermesConversation"] as? [String: Any],
               let bytes = try? JSONSerialization.data(withJSONObject: block), bytes.count <= 4096,
               let scope = try? JSONDecoder().decode(HermesConversationMetadata.self, from: bytes) {
                if let peerNameSharing {
                    hermesConversation = scope.forPeer(shareSessionNames: peerNameSharing)
                } else {
                    hermesConversation = HermesConversationMetadata(profileID: scope.profileID,
                        profileLabel: DashboardSafeLabel.label(scope.profileLabel, dimension: "profile"), kind: scope.kind,
                        ordinal: scope.ordinal, title: scope.title)
                }
            } else {
                hermesConversation = nil
            }
            if hermesConversation != nil, let sourceID,
               let canonicalID = HermesConversationMetadata.validatedPresentationID(sourceID) {
                id = canonicalID
            } else {
                id = DashboardStateDTO.opaque((sourceID?.isEmpty == false && sourceID!.utf8.count <= 4096) ? sourceID! : fallback)
            }
            let fallbackName = ["claude": "Claude session", "codex": "Codex session",
                                "hermes": "Hermes session", "opencode": "OpenCode session", "antigravity": "Antigravity session"][provider] ?? "Session"
            let safeName = peerNameSharing == false ? nil
                : (raw["displayName"] as? String).flatMap { DashboardSafeLabel.allows($0) ? $0 : nil }
            let claimsT3 = raw["displayNameSource"] as? String == "t3"
            let exactT3 = depth == 0 && raw["role"] as? String == "session" && claimsT3
                && T3DashboardTitles.isProvider(provider) && safeName.map(T3DashboardTitles.allowsTitle) == true
            let admittedName = peerNameSharing == true && claimsT3 && !exactT3 ? nil : safeName
            let peerHermesName = peerNameSharing == nil ? nil : hermesConversation?.rowName
            displayName = peerHermesName ?? admittedName ?? fallbackName
            displayNameSource = exactT3 ? "t3" : nil
            model = (raw["model"] as? String).map { DashboardSafeLabel.label($0, dimension: "model") }
            backendProvider = (raw["backendProvider"] as? String).map { DashboardSafeLabel.label($0, dimension: "provider") }
            route = (raw["route"] as? String).map { DashboardSafeLabel.label($0, dimension: "route") }
            role = (raw["role"] as? String).flatMap { DashboardSafeLabel.allows($0) ? $0 : nil } ?? (depth == 0 ? "session" : "child")
            let rawStatus = raw["status"] as? String ?? ""
            status = ["working", "available", "dead"].contains(rawStatus) ? rawStatus : "unknown"
            let operation = raw["operationalState"] as? String ?? ""
            operationalState = ["working", "agentsWorking", "free", "dead"].contains(operation) ? operation : "unknown"
            goalActive = raw["goalActive"] as? Bool == true
            tokens = Tokens(raw["tokens"])
            costs = Costs(raw["costs"])
            contextFraction = DashboardStateDTO.decimal(raw["contextFraction"], maximum: 1)
            contextUsed = DashboardStateDTO.number(raw["contextUsed"])
            contextLimit = DashboardStateDTO.number(raw["contextLimit"])
            contextCapacitySource = (raw["contextCapacitySource"] as? String).flatMap(ContextCapacitySource.init(rawValue:))
            healthPhase = (raw["healthPhase"] as? String).flatMap { DashboardSafeLabel.allows($0) ? $0 : nil }
            shellCount = DashboardStateDTO.number(raw["shellCount"])
            monitorCount = DashboardStateDTO.number(raw["monitorCount"])
            toolCallCount = DashboardStateDTO.number(raw["toolCallCount"])
            toolCounts = PeerToolSummary.counts(raw["toolCounts"] as? [String: Int] ?? [:])
            activeTools = PeerToolSummary.active(raw["activeTools"] as? [String] ?? [])
            activeSeconds = DashboardStateDTO.decimal(raw["activeSeconds"])
            currentTaskSeconds = DashboardStateDTO.decimal(raw["currentTaskSeconds"])
            accomplishedAt = DashboardStateDTO.timestamp(raw["accomplishedAt"])
            timestamps = Stamps(raw["timestamps"])
            if let value = raw["children"], !(value is [[String: Any]]) { throw ProjectionError.malformedSessions }
            let rows = raw["children"] as? [[String: Any]] ?? []
            // A root can export 100 live children plus completed history.
            // Keep the separate root and whole-document bounds intact.
            let childLimit = depth == 0 ? DomainTiming.Peer.maxDecodedChildrenPerSession : 64
            guard rows.count <= childLimit else { throw ProjectionError.tooManySessions }
            children = try rows.enumerated().map { index, row in
                try Session(row, fallback: fallback + ":\(index)", depth: depth + 1, budget: &budget, peerNameSharing: peerNameSharing)
            }
        }
    }

    public let schemaVersion: Int = 2
    public let machineName: String
    public let generatedAt: String?
    public let updatedAt: String?
    public let counts: Counts
    public let providerCounts: [String: Counts]
    public let rateLimits: [String: Limits]
    public let weekly: [String: Weekly]
    public let sessions: [Session]
    /// The owner's provider order, known entry names only (a peer cannot
    /// inject anything else). Absent when the export carries none.
    public let providerOrder: [String]?
    public let rateLimitRows: ProviderRateLimitRowSelection?
    public let nousUsageWindow: NousUsageWindowObservation?
    /// The peer's platform (P6, additive), known values only. A Mac's own
    /// export has none, so its projection is unchanged.
    public let platform: String?
    private let additionalFields: [String: DashboardJSONValue]

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: DashboardJSONKey.self)
        for (key, value) in additionalFields { try container.encode(value, forKey: DashboardJSONKey(key)) }
        try container.encode(schemaVersion, forKey: DashboardJSONKey("schemaVersion"))
        try container.encode(machineName, forKey: DashboardJSONKey("machineName"))
        try container.encodeIfPresent(platform, forKey: DashboardJSONKey("platform"))
        try container.encodeIfPresent(generatedAt, forKey: DashboardJSONKey("generatedAt"))
        try container.encodeIfPresent(updatedAt, forKey: DashboardJSONKey("updatedAt"))
        try container.encode(counts, forKey: DashboardJSONKey("counts"))
        try container.encode(providerCounts, forKey: DashboardJSONKey("providerCounts"))
        try container.encode(rateLimits, forKey: DashboardJSONKey("rateLimits"))
        try container.encode(weekly, forKey: DashboardJSONKey("weekly"))
        try container.encode(sessions, forKey: DashboardJSONKey("sessions"))
        try container.encodeIfPresent(providerOrder, forKey: DashboardJSONKey("providerOrder"))
        try container.encodeIfPresent(rateLimitRows, forKey: DashboardJSONKey("rateLimitRows"))
        try container.encodeIfPresent(nousUsageWindow, forKey: DashboardJSONKey("nousUsageWindow"))
    }

    public init(legacyExport: Data, machineName: String? = nil,
                correlatorKey: Data = DashboardAccountCorrelator.processKey, peerNameSharing: Bool? = nil) throws {
        guard legacyExport.count <= 8 * 1024 * 1024,
              let root = try JSONSerialization.jsonObject(with: legacyExport) as? [String: Any] else {
            throw ProjectionError.malformedRoot
        }
        // Validate the whole export once so nested forward fields share the
        // count/depth budget and a bound failure becomes HTTP unavailable.
        var privacyBudget = 0
        // Usage gauges carry epoch MILLISECONDS (> the generic numeric cap).
        // Their separate typed decoder bounds and validates the complete block;
        // never widen the generic privacy limits for other telemetry.
        _ = try DashboardPrivacy.scrub(root.filter { $0.key != "nousUsageWindow" }, budget: &privacyBudget)
        if let version = root["schemaVersion"], Self.number(version, maximum: 2) == nil {
            throw ProjectionError.malformedRoot
        }
        if let value = root["sessions"], !(value is [[String: Any]]) { throw ProjectionError.malformedSessions }
        let rows = root["sessions"] as? [[String: Any]] ?? []
        guard rows.count <= 64 else { throw ProjectionError.tooManySessions }
        let candidate = machineName ?? (root["machineName"] as? String ?? "This Mac")
        self.machineName = candidate == "This Mac" || candidate == "Other Mac"
            ? candidate : DashboardSafeLabel.label(candidate, dimension: "machine")
        generatedAt = Self.timestamp(root["generatedAt"])
        updatedAt = Self.timestamp(root["updatedAt"])
        // Reader status belongs to Other machines (#65, #226). Only the
        // native app shows it, after `PeerState` validates it; the web
        // dashboard never passes a peer's copy on.
        additionalFields = try DashboardPrivacy.additionalFields(root, excluding: ["schemaVersion", "machineName", "generatedAt", "updatedAt", "counts", "providerCounts", "rateLimits", "weekly", "sessions", "providerOrder", "rateLimitRows", "nousUsageWindow", "platform", "unreadProviders", "readingProviders"])
        platform = (root["platform"] as? String).flatMap { PeerState.knownPlatforms.contains($0) ? $0 : nil }
        nousUsageWindow = NousUsageWindowObservation.fromJSON(root["nousUsageWindow"])
        providerOrder = ProviderOrder.fromExport(root["providerOrder"])?.exportKeys
        if let rows = root["rateLimitRows"] as? [String: Any],
           let data = try? JSONSerialization.data(withJSONObject: rows) {
            rateLimitRows = try? JSONDecoder().decode(ProviderRateLimitRowSelection.self, from: data)
        } else { rateLimitRows = nil }
        counts = Counts(root["counts"])
        let providerRaw = root["providerCounts"] as? [String: Any] ?? [:]
        providerCounts = Dictionary(uniqueKeysWithValues: providerRaw.compactMap { key, value in
            Self.provider(key).map { ($0, Counts(value)) }
        })
        let rateRaw = root["rateLimits"] as? [String: Any] ?? [:]
        rateLimits = Dictionary(uniqueKeysWithValues: rateRaw.compactMap { key, value in
            Self.provider(key).map { ($0, Limits(value, key: correlatorKey)) }
        })
        let weeklyRaw = root["weekly"] as? [String: Any] ?? [:]
        weekly = Dictionary(uniqueKeysWithValues: weeklyRaw.compactMap { key, value in
            Self.provider(key).map { ($0, Weekly(value)) }
        })
        var budget = 0
        sessions = try rows.enumerated().map { index, row in
            try Session(row, fallback: "root:\(index)", depth: 0, budget: &budget, peerNameSharing: peerNameSharing)
        }
    }

    struct MemoKey: Hashable {
        let legacyExport: Data
        let machineName: String?
        let correlatorKey: Data
        let peerNameSharing: Bool?
    }
    static let memo = BoundedMemo<MemoKey, DashboardStateDTO>(capacity: ProjectionMemoRules.capacity)
    /// Reused and built projections since launch, for measurements.
    public static var memoCounts: (hits: Int, misses: Int) { (memo.hits, memo.misses) }

    /// #134: the web dashboard polls `/state` (and `/api/dashboard-state`
    /// projects every machine's export) while `state.json` changes at most
    /// every few seconds; each request re-ran the whole-document privacy scrub
    /// (`DashboardPrivacy.scrub`). The projection reads no clock and no
    /// setting, only these explicit inputs, so an identical request reuses the
    /// projection kept from the last one. Errors are never kept.
    public static func memoized(legacyExport: Data, machineName: String? = nil,
                                correlatorKey: Data = DashboardAccountCorrelator.processKey,
                                peerNameSharing: Bool? = nil) throws -> DashboardStateDTO {
        let build = { try DashboardStateDTO(legacyExport: legacyExport, machineName: machineName,
                                            correlatorKey: correlatorKey, peerNameSharing: peerNameSharing) }
        guard ProjectionMemoRules.admits(legacyExport) else { return try build() }
        return try memo.value(for: MemoKey(legacyExport: legacyExport, machineName: machineName,
                                           correlatorKey: correlatorKey, peerNameSharing: peerNameSharing), compute: build)
    }
}
