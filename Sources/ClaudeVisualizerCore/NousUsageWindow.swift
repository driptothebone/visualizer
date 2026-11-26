import Foundation

/// The only usage-window fields allowed out of the Hermes account probe.
/// No account identifiers, model picks, top-up settings or arbitrary metadata.
public struct NousUsageGauge: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let scope: String
    public let label: String
    public let usedBP: Int
    public let resetsAtMS: Int64?
    public var displayLabel: String {
        let key = ["day": "Daily allowance", "week": "Weekly allowance", "month": "Monthly allowance",
                   "top_tier": "Large-model allowance"][id]
        return key.map { VisualizerLocalization.text($0) } ?? label
    }
    public var usedPercent: Double { Double(usedBP) / 100 }
    public var resetsAt: Date? { resetsAtMS.map { Date(timeIntervalSince1970: Double($0) / 1000) } }

    private enum CodingKeys: String, CodingKey {
        case id, scope, label
        case usedBP = "used_bp"
        case resetsAtMS = "resets_at_ms"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        scope = try c.decode(String.self, forKey: .scope)
        usedBP = try c.decode(Int.self, forKey: .usedBP)
        guard !id.isEmpty, id.utf8.count <= 64,
              id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }),
              ["all", "top_tier"].contains(scope), (0...10_000).contains(usedBP) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid usage gauge"))
        }
        let raw = (try? c.decode(String.self, forKey: .label)) ?? id
        let cleaned = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.illegalCharacters.contains($0) && !CharacterSet(charactersIn: "\u{200B}\u{200C}\u{200D}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}").contains($0) }
        let bounded = String(String.UnicodeScalarView(cleaned)).split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(80)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_.()"))
        let candidate = String(bounded)
        label = !candidate.isEmpty && candidate.unicodeScalars.allSatisfy(allowed.contains) && DashboardSafeLabel.allows(candidate) ? candidate : id
        let reset = try? c.decode(Int64.self, forKey: .resetsAtMS)
        resetsAtMS = reset.flatMap { $0 > 0 && Double($0) <= (Date().timeIntervalSince1970 + 366 * 86400) * 1000 ? $0 : nil }
    }
}

/// A display observation, never a source of quota authority. Retention is in
/// memory only: Hermes provides no account identity safe for restart matching.
/// A successful empty read replaces it; failures keep its original timestamp.
public struct NousUsageWindowObservation: Codable, Equatable, Sendable {
    public let gauges: [NousUsageGauge]
    public let pausedReason: String?
    public let observedAt: Date
    public var currentUnknown: Bool

    public init(gauges: [NousUsageGauge], pausedReason: String?, observedAt: Date, currentUnknown: Bool = false) {
        var seen: Set<String> = []
        self.gauges = Array(gauges.prefix(32)).filter { seen.insert($0.id).inserted }
        self.pausedReason = ["payment_past_due", "unknown"].contains(pausedReason ?? "") ? pausedReason : nil
        self.observedAt = observedAt
        self.currentUnknown = currentUnknown
    }

    private enum CodingKeys: String, CodingKey { case gauges, pausedReason, observedAt, currentUnknown }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let stamp = try c.decode(String.self, forKey: .observedAt)
        guard let date = ISO8601DateFormatter().date(from: stamp) else {
            throw DecodingError.dataCorruptedError(forKey: .observedAt, in: c, debugDescription: "Invalid observation stamp")
        }
        guard date.timeIntervalSince1970 > 0, date <= Date().addingTimeInterval(60) else {
            throw DecodingError.dataCorruptedError(forKey: .observedAt, in: c, debugDescription: "Invalid observation date")
        }
        let rows = (try? c.decode([FailableDecodable<NousUsageGauge>].self, forKey: .gauges)) ?? []
        self.init(gauges: rows.compactMap(\.value), pausedReason: try? c.decode(String.self, forKey: .pausedReason),
                  observedAt: date, currentUnknown: (try? c.decode(Bool.self, forKey: .currentUnknown)) ?? true)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(gauges, forKey: .gauges)
        try c.encodeIfPresent(pausedReason, forKey: .pausedReason)
        try c.encode(ISO8601DateFormatter().string(from: observedAt), forKey: .observedAt)
        try c.encode(currentUnknown, forKey: .currentUnknown)
    }

    public var hasContent: Bool { !gauges.isEmpty }
    public func isCurrent(now: Date = Date()) -> Bool {
        !currentUnknown && now >= observedAt && now.timeIntervalSince(observedAt) < 900
    }
    public func isCurrent(_ gauge: NousUsageGauge, now: Date = Date()) -> Bool {
        isCurrent(now: now) && (gauge.resetsAt.map { $0 > now } ?? true)
    }
    public func visibleGauges(enabled: Bool, now: Date = Date()) -> [NousUsageGauge] {
        gauges.filter { enabled || (isCurrent($0, now: now) && $0.usedBP >= 8000) }
    }

    /// Use the same strict typed projection for dashboard and peer boundaries.
    public static func fromJSON(_ raw: Any?) -> Self? {
        guard let raw = raw as? [String: Any], let data = try? JSONSerialization.data(withJSONObject: raw),
              data.count <= 32 * 1024 else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Self.self, from: data)
    }
}

/// Pure retention policy, also exercised without launching any coordinator.
public enum NousUsageWindowRetention {
    public static func applying(_ outcome: NousPortalProbeOutcome, to previous: NousUsageWindowObservation?) -> NousUsageWindowObservation? {
        switch outcome {
        case .balance(let reading): return reading.usageWindow
        case .usageWindow(let reading): return reading
        case .signedOut: return nil
        case .unavailable, .signInExpired:
            var retained = previous
            retained?.currentUnknown = true
            return retained
        }
    }
}
