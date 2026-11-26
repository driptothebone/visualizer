import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Plan 14 — the exact disclosure and labeling strings for the opt-in Kimi
/// subscription-capacity connector.
///
/// The disclosure is owned by Core and is the SAME string on every surface, so
/// no UI can shorten it into a claim the plan does not make. In particular it
/// states the fixed first-party endpoint boundary, the disabled baseline (zero
/// reads, zero requests) and the local-only correlator plainly.
public enum KimiQuotaDisclosure {
    /// The user-facing title for Kimi's subscription-limit observation.
    public static let connectorTitle = "Kimi subscription limits"

    /// Shown before the connector can be activated, and reused verbatim by every
    /// surface that mentions activation.
    public static let activation = "Kimi subscription-limit reading uses the fixed first-party Kimi usage endpoint. While enabled, an isolated child reads OpenCode's stored Kimi Code key without copying it and sends it only to that endpoint, at most one read-only request every 15 minutes; disabled means zero reads and zero requests. Kimi may change or restrict this behavior. A one-way key-derived correlator is stored locally for same-account reconciliation."
}

/// The raw child envelope fields, mirrored as bounded Swift values. The
/// normalizer owns every mapping and availability decision; nothing here
/// coerces a string that looks like a number into a number.
public enum KimiRawValue: Sendable, Equatable {
    case integer(Int64)
    case double(Double)
    case string(String)
    case boolean(Bool)
    case null
    case absent

    public static func from(_ value: Any?) -> KimiRawValue {
        if value == nil { return .null }
        if value is NSNull { return .null }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .boolean(number.boolValue) }
            if CFNumberIsFloatType(number) { return .double(number.doubleValue) }
            return .integer(number.int64Value)
        }
        if let text = value as? String { return .string(text) }
        return .absent
    }

    public var finiteDouble: Double? {
        switch self {
        case .integer(let value): return Double(value)
        case .double(let value): return value.isFinite ? value : nil
        case .string, .boolean, .null, .absent: return nil
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }
}

/// One provider usage window (`usages.limit_5h` / `usages.limit_7d`) reduced to
/// its two allowlisted raw fields.
public struct KimiQuotaUsageEntry: Sendable, Equatable {
    public let usedRatio: KimiRawValue
    public let resetTime: KimiRawValue

    public init(root: [String: Any]) {
        usedRatio = KimiRawValue.from(root["used_ratio"])
        resetTime = KimiRawValue.from(root["reset_time"])
    }
}

/// One quota window's raw counts (`usage` for the weekly window, a
/// `limits[].detail` for a rolling one), reduced to allowlisted fields.
/// `duration`/`timeUnit` are present only for `limits[]` entries.
public struct KimiQuotaCounts: Sendable, Equatable {
    public let limit: KimiRawValue
    public let used: KimiRawValue
    public let remaining: KimiRawValue
    public let resetTime: KimiRawValue
    public let duration: KimiRawValue
    public let timeUnit: KimiRawValue

    public init(root: [String: Any]) {
        limit = KimiRawValue.from(root["limit"])
        used = KimiRawValue.from(root["used"])
        remaining = KimiRawValue.from(root["remaining"])
        resetTime = KimiRawValue.from(root["reset_time"])
        duration = root.keys.contains("duration") ? KimiRawValue.from(root["duration"]) : .absent
        timeUnit = root.keys.contains("time_unit") ? KimiRawValue.from(root["time_unit"]) : .absent
    }
}

/// The child's sanitized envelope. It carries raw allowlisted fields only: all
/// mapping, invariant validation, drift discrimination and availability
/// decisions live in `KimiCapacityNormalizer` below.
///
/// The envelope is accepted only when `ok` is the JSON boolean `true`. The
/// known current-generation schema also reports a string-level `usage` shape
/// label (e.g. `ok`); it is carried as an opaque bounded plan-shape hint and
/// never interpreted as success or identity.
public struct KimiQuotaEnvelope: Sendable, Equatable {
    public let isOK: Bool
    public let authRequired: Bool
    public let sourceVersion: String?
    public let correlator: String?
    public let usageShape: String?
    public let overflow: Bool
    public let usages: [String: KimiQuotaUsageEntry]
    /// The weekly window's raw counts (`usage`), or nil when not reported.
    public let weeklyCounts: KimiQuotaCounts?
    /// The rolling windows' raw counts (`limits[]`); a non-object element is
    /// nil so the normalizer can treat it as drift.
    public let limitWindows: [KimiQuotaCounts?]

    /// Decodes one child envelope. A payload that is not a single JSON object is
    /// not an envelope at all.
    public static func decode(_ data: Data) -> KimiQuotaEnvelope? {
        guard let object = try? JSONSerialization.jsonObject(with: data, options: []),
              let root = object as? [String: Any] else { return nil }
        return KimiQuotaEnvelope(root: root)
    }

    public init?(root: [String: Any]) {
        guard let ok = root["ok"] as? Bool else { return nil }
        isOK = ok
        authRequired = (root["auth"] as? NSNumber).map { $0.boolValue } ?? false
        sourceVersion = (root["source_version"] as? String).flatMap { value in
            value.isEmpty ? nil : value
        }
        correlator = root["correlator"] as? String
        overflow = (root["overflow"] as? NSNumber).map { $0.boolValue } ?? false
        // A string-level usage shape hint only. Bounded; anything else is nil.
        if let shape = root["usage_shape"] as? String, !shape.isEmpty, shape.count <= 32 {
            usageShape = shape
        } else {
            usageShape = nil
        }
        if let rawUsages = root["usages"] as? [String: Any] {
            var entries: [String: KimiQuotaUsageEntry] = [:]
            for (name, element) in rawUsages {
                guard let dictionary = element as? [String: Any] else { continue }
                entries[name] = KimiQuotaUsageEntry(root: dictionary)
            }
            usages = entries
        } else {
            usages = [:]
        }
        weeklyCounts = (root["weekly_counts"] as? [String: Any]).map(KimiQuotaCounts.init(root:))
        limitWindows = (root["limit_windows"] as? [Any] ?? []).map { element in
            (element as? [String: Any]).map(KimiQuotaCounts.init(root:))
        }
    }
}

/// The provider window classes this connector accepts. Kimi's coding-plan
/// usage payload reports the rolling 5-hour window always, and the weekly
/// window only for legacy plans — so a MISSING weekly window is VALID, never
/// an error and never a 0%.
public enum KimiUsageWindow: String, Sendable, Equatable, CaseIterable {
    case fiveHour = "limit_5h"
    case weekly = "limit_7d"

    public var durationMinutes: Int { self == .fiveHour ? 5 * 60 : 7 * 24 * 60 }
    public var limitID: String { "kimi" }
    public var limitName: String { self == .fiveHour ? "5-hour" : "Weekly" }
    public var usageKey: String { rawValue }

    /// Maps a `limits[]` window length to a known window, or nil for a window
    /// class this connector does not render.
    public init?(duration: KimiRawValue, timeUnit: KimiRawValue) {
        guard case .integer(let amount) = duration, amount > 0,
              let unit = timeUnit.stringValue else { return nil }
        let multiplier: Int64
        switch unit {
        case "TIME_UNIT_MINUTE": multiplier = 1
        case "TIME_UNIT_HOUR": multiplier = 60
        case "TIME_UNIT_DAY": multiplier = 24 * 60
        default: return nil
        }
        let (minutes, overflow) = amount.multipliedReportingOverflow(by: multiplier)
        guard !overflow else { return nil }
        switch minutes {
        case Int64(KimiUsageWindow.fiveHour.durationMinutes): self = .fiveHour
        case Int64(KimiUsageWindow.weekly.durationMinutes): self = .weekly
        default: return nil
        }
    }

    public init?(usageKey: String) {
        switch usageKey {
        case "limit_5h": self = .fiveHour
        case "limit_7d": self = .weekly
        default: return nil
        }
    }
}

/// Every bound the Plan 14 contract states, as one executable rule set.
public enum KimiQuotaRules {
    /// A bounded plan-shape label, or nil. Never an account identity.
    public static let maximumUsageShapeLength = KimiQuotaProbe.maximumPlanLength
    /// `used_ratio` is a fraction in [0, 1]. A value in the 0–100 percentage
    /// domain is REJECTED rather than rescaled: guessing which domain a number
    /// is in is exactly how a 50% reading becomes a fabricated 0.5%.
    public static let maximumRatio = 1.0
    /// Bounded numeric headroom above 1.0 for provider rounding noise; anything
    /// beyond it is a contradictory reading, not a ratio.
    public static let ratioTolerance = 1e-9
    /// A reset stamp a few minutes in the past is a clock skew, not a rollover.
    public static let resetEarlyTolerance: TimeInterval = 5 * 60
    /// A reset stamp beyond this horizon is not a subscription window.
    public static let resetHorizon: TimeInterval = 400 * 24 * 60 * 60
    public static let maximumUsageEntries = KimiQuotaProbe.maximumUsageEntries

    /// A bounded plan-shape label, or nil. ASCII letters, digits, spaces, `_`
    /// or `-` only; never an account identity.
    public static func usageShape(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, raw.count <= maximumUsageShapeLength else { return nil }
        let allowed: (Character) -> Bool = { character in
            guard character.isASCII else { return false }
            return character.isLetter || character.isNumber || character == " " || character == "_" || character == "-"
        }
        guard raw.allSatisfy(allowed) else { return nil }
        return raw
    }

    /// A finite used-ratio fraction in [0, 1] scaled to a whole percentage.
    /// Strings are never parsed; a fraction outside [0, 1] is refused, never
    /// clamped into agreement.
    public static func usedPercent(from value: KimiRawValue) -> Int? {
        guard let raw = value.finiteDouble else { return nil }
        guard raw >= 0, raw <= maximumRatio + ratioTolerance else { return nil }
        let percent = (raw * 100).rounded()
        guard percent >= 0, percent <= 100 else { return nil }
        return Int(percent)
    }

    /// Kimi sends its quota counts as decimal strings ("43"). This is the ONE
    /// place a string becomes a number, and only an unsigned run of ASCII
    /// digits short enough to be a count qualifies — no sign, no decimal
    /// point, no whitespace, no exponent. A JSON integer is accepted as-is.
    public static let maximumCountDigits = 12

    public static func count(from value: KimiRawValue) -> Int64? {
        switch value {
        case .integer(let number):
            return number >= 0 ? number : nil
        case .string(let text):
            guard !text.isEmpty, text.count <= maximumCountDigits,
                  text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return Int64(text)
        case .double, .boolean, .null, .absent:
            return nil
        }
    }

    /// A whole used-percentage from raw counts. `limit` must be positive and
    /// `used` within it; when `remaining` is reported it must account for the
    /// rest exactly (`used + remaining == limit`), so a self-contradictory
    /// window is refused rather than rendered. Kimi OMITS `used` when it is
    /// zero (a freshly reset window arrives as `limit: 100, remaining: 100`),
    /// so a missing `used` is derived exactly from `limit − remaining`; a
    /// window missing both is still refused.
    public static func usedPercent(counts: KimiQuotaCounts) -> Int? {
        guard let limit = count(from: counts.limit), limit > 0 else { return nil }
        switch counts.used {
        case .absent, .null:
            guard let remaining = count(from: counts.remaining), remaining <= limit else { return nil }
            return Int((Double(limit - remaining) * 100 / Double(limit)).rounded())
        default:
            break
        }
        guard let used = count(from: counts.used), used <= limit else { return nil }
        switch counts.remaining {
        case .absent, .null:
            break
        default:
            guard let remaining = count(from: counts.remaining),
                  remaining == limit - used else { return nil }
        }
        return Int((Double(used) * 100 / Double(limit)).rounded())
    }

    /// ISO-8601 reset stamps bounded to `[now − 5 minutes, now + 400 days]`.
    /// Fractional seconds and `Z` are both accepted; a purely numeric stamp is
    /// refused because the observed schema is date-formatted and guessing a
    /// second encoding is how a wrong window gets a wrong reset.
    public static func resetDate(from value: KimiRawValue, now: Date) -> Date? {
        guard let raw = value.stringValue else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Refuse numeric stamps outright: the provider's observed schema is
        // ISO text, and guessing a second encoding is how a wrong window gets
        // a wrong reset.
        let isNumericOnly = !trimmed.isEmpty && trimmed.allSatisfy { $0.isNumber || $0 == "." || $0 == "-" }
        guard !isNumericOnly else { return nil }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var date = parser.date(from: trimmed)
        if date == nil {
            parser.formatOptions = [.withInternetDateTime]
            date = parser.date(from: trimmed)
        }
        guard let resolved = date else { return nil }
        guard resolved >= now.addingTimeInterval(-resetEarlyTolerance) else { return nil }
        guard resolved <= now.addingTimeInterval(resetHorizon) else { return nil }
        return resolved
    }
}

/// The bounded machine codes this lane records as `lastSafeErrorCode`.
public enum KimiQuotaErrorCode {
    public static let schemaDrift = "schemaDrift"
    public static let authenticationRequired = "authenticationRequired"
    public static let probeUnavailable = "probeUnavailable"
    public static let correlatorUnavailable = "correlatorUnavailable"
    public static let noCapacityWindows = "noCapacityWindows"
    public static let cancelled = "cancelled"
    public static let childFailed = "childFailed"
}

/// The one-way, key-derived account correlator.
///
///     sha256(ASCII("kimi-code-plan-global") + NUL + UTF8(raw_key))[:20]
///
/// It exists only so two machines observing the same subscription do not merge
/// by accident. Because it is derived from the credential, it is confined to
/// local connector state and the reviewed authenticated peer envelope — never a
/// receipt, export, report, archive, log or fixture.
public enum KimiCorrelatorRules {
    public static let domain = KimiQuotaProbe.recordKey
    public static let length = AccountFingerprintRules.fingerprintLength

    /// Computes the correlator for a key. Production code NEVER calls this with
    /// a real key — the digest is computed inside the child. It exists so the
    /// golden fixture can prove Python and Swift agree byte-for-byte on a
    /// synthetic key.
    public static func correlator(forSyntheticKey key: String) -> String? {
        guard !key.isEmpty else { return nil }
        var data = Data(domain.utf8)
        data.append(0)
        data.append(contentsOf: key.utf8)
        let digest = SHA256.hash(data: data)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(length))
    }

    /// Lower-case 20-hex, exactly `AccountFingerprintRules.fingerprintLength`.
    public static func isValid(_ value: String?) -> Bool {
        guard let value, value.count == length else { return false }
        return value.allSatisfy { $0.isHexDigit && !$0.isUppercase && $0.isASCII }
    }
}

/// The Kimi subscription-capacity normalizer.
///
/// Read the whole type as the answer to one question: "given only allowlisted
/// raw fields and a clock, what may Visualizer truthfully say?" Everything that
/// is not provable becomes an absent window plus a typed state — never a 0%.
public enum KimiCapacityNormalizer {
    /// Machine codes naming which provider schema the numbers were read under.
    public static let dualWindowSchema = "kimi.usage.v1.dual-window"
    public static let fiveHourOnlySchema = "kimi.usage.v1.five-hour-only"
    public static let partialUsageSchema = "kimi.usage.v1.partial"
    public static let unknownSchema = "kimi.unknown"

    public static func observation(envelope: KimiQuotaEnvelope, now: Date) -> SubscriptionCapacityObservation {
        // 1. Transport/auth outcome. A handled child failure is a typed state,
        //    never a fabricated window.
        guard envelope.isOK else {
            if envelope.authRequired {
                return failure(state: .authenticationRequired, code: KimiQuotaErrorCode.authenticationRequired, now: now)
            }
            return failure(state: .unavailable, code: KimiQuotaErrorCode.probeUnavailable, now: now)
        }
        // 2. The correlator is mandatory. Without it the observation has no
        //    proven identity, and an unproven identity may not be rendered (it
        //    could otherwise merge into another account's lane).
        guard KimiCorrelatorRules.isValid(envelope.correlator),
              let correlator = envelope.correlator,
              let fingerprint = SubscriptionAccountFingerprint(digest: correlator) else {
            return failure(state: .unavailable, code: KimiQuotaErrorCode.correlatorUnavailable, now: now)
        }

        var driftCodes: Set<String> = []
        if envelope.overflow { driftCodes.insert("usageOverflow") }
        if envelope.usages.isEmpty, envelope.weeklyCounts == nil, envelope.limitWindows.isEmpty {
            driftCodes.insert("emptyUsages")
        }
        // An unrecognized `usage` shape label is recorded as drift, never
        // interpreted.
        if let shape = envelope.usageShape, KimiQuotaRules.usageShape(shape) == nil {
            driftCodes.insert("usageShapeDrift")
        }

        var duplicated: Set<KimiUsageWindow> = []

        // Counts outrank `used_ratio`. Kimi's ratio has been observed as an
        // integer 0 while `usage`/`limits[]` reported 43/100 weekly and 3/100
        // five-hour, so a ratio-only reading pinned both bars at 0% no matter
        // how much the plan was used. A window with counts takes its percentage
        // from them; counts that do not validate are drift, never a quiet
        // fallback to the ratio.
        var counted: [KimiUsageWindow: KimiQuotaCounts] = [:]
        if let weekly = envelope.weeklyCounts {
            counted[.weekly] = weekly
        }
        var limitWindowsSeen: Set<KimiUsageWindow> = []
        for element in envelope.limitWindows {
            guard let counts = element else {
                driftCodes.insert("invalidLimitWindow")
                continue
            }
            // An unrecognized window length (e.g. a per-minute throttle) is not
            // one of the windows this connector renders; it is skipped.
            guard let window = KimiUsageWindow(duration: counts.duration, timeUnit: counts.timeUnit) else { continue }
            if limitWindowsSeen.contains(window) {
                duplicated.insert(window)
                continue
            }
            limitWindowsSeen.insert(window)
            counted[window] = counts
        }

        var ratioResolved: [KimiUsageWindow: ResolvedWindow] = [:]
        var ratioInvalid: Set<KimiUsageWindow> = []
        for (name, rawEntry) in envelope.usages {
            guard let window = KimiUsageWindow(usageKey: name) else {
                driftCodes.insert("unknownWindow")
                continue
            }
            // A non-object entry for a KNOWN window is an absent window: newer
            // plans report only the 5-hour window, so a missing weekly is
            // VALID — never an error and never a 0%.
            let entry = rawEntry
            guard let percent = KimiQuotaRules.usedPercent(from: entry.usedRatio),
                  let resetsAt = KimiQuotaRules.resetDate(from: entry.resetTime, now: now) else {
                ratioInvalid.insert(window)
                continue
            }
            ratioResolved[window] = ResolvedWindow(usedPercent: percent, resetsAt: resetsAt)
        }

        var resolved: [KimiUsageWindow: ResolvedWindow] = [:]
        for window in KimiUsageWindow.allCases {
            if let counts = counted[window] {
                guard let percent = KimiQuotaRules.usedPercent(counts: counts) else {
                    driftCodes.insert("invalidWindowCounts")
                    duplicated.insert(window)
                    continue
                }
                // The counts' own reset stamp, else the ratio entry's.
                guard let resetsAt = KimiQuotaRules.resetDate(from: counts.resetTime, now: now)
                        ?? ratioResolved[window]?.resetsAt else {
                    driftCodes.insert("invalidWindowNumbers")
                    duplicated.insert(window)
                    continue
                }
                resolved[window] = ResolvedWindow(usedPercent: percent, resetsAt: resetsAt)
            } else if ratioInvalid.contains(window) {
                // A window whose own numbers do not validate is drift, and
                // must not become a 0%.
                driftCodes.insert("invalidWindowNumbers")
                duplicated.insert(window)
            } else if let ratio = ratioResolved[window] {
                resolved[window] = ratio
            }
        }
        if !duplicated.isEmpty { driftCodes.insert("duplicateWindow") }

        // Windows that are still independently valid survive; the affected
        // window is simply absent. The SOURCE is marked drifted either way, so
        // no percentage renders from a partially understood payload.
        var windows: [SubscriptionCapacityWindow] = []
        for window in KimiUsageWindow.allCases {
            guard let resolvedWindow = resolved[window], !duplicated.contains(window) else { continue }
            windows.append(SubscriptionCapacityWindow(
                limitID: window.limitID,
                limitName: window.limitName,
                durationMinutes: window.durationMinutes,
                usedPercent: resolvedWindow.usedPercent,
                units: .percent,
                resetsAt: resolvedWindow.resetsAt,
                observedAt: now,
                stalenessCeiling: DomainTiming.Kimi.staleCeiling,
                creditTotals: nil
            ))
        }
        windows = SubscriptionCapacityRules.mergeWindows(windows, [])

        let discriminator: String
        if !driftCodes.isEmpty {
            discriminator = resolved.isEmpty
                ? unknownSchema
                : partialUsageSchema
        } else if resolved[KimiUsageWindow.weekly] != nil {
            discriminator = dualWindowSchema
        } else {
            discriminator = fiveHourOnlySchema
        }

        let state: SubscriptionConnectorState
        let errorCode: String?
        if !driftCodes.isEmpty {
            state = .unsupported
            errorCode = KimiQuotaErrorCode.schemaDrift
        } else if windows.isEmpty {
            state = .unavailable
            errorCode = KimiQuotaErrorCode.noCapacityWindows
        } else {
            state = .fresh
            errorCode = nil
        }

        return SubscriptionCapacityObservation(
            providerID: .kimi,
            state: state,
            accountFingerprint: fingerprint,
            // Identity is proven by the correlator alone. `usageShape` is a
            // plan-shape hint and never becomes an account claim.
            accountConfidence: .identified,
            planType: KimiQuotaRules.usageShape(envelope.usageShape),
            windows: windows,
            credits: nil,
            sourceAuthority: .firstPartyRemoteEndpoint,
            observedAt: now,
            lastSafeErrorCode: errorCode,
            refreshPolicy: .kimiOptInProbe,
            sourceVersion: envelope.sourceVersion ?? KimiQuotaProbe.sourceVersion,
            schemaDiscriminator: discriminator
        )
    }

    /// A typed, windowless observation for a transport-level failure.
    public static func failure(
        state: SubscriptionConnectorState,
        code: String,
        now: Date
    ) -> SubscriptionCapacityObservation {
        SubscriptionCapacityObservation(
            providerID: .kimi,
            state: state,
            accountFingerprint: nil,
            accountConfidence: .unidentified,
            planType: nil,
            windows: [],
            credits: nil,
            sourceAuthority: .firstPartyRemoteEndpoint,
            observedAt: now,
            lastSafeErrorCode: code,
            refreshPolicy: .kimiOptInProbe,
            sourceVersion: KimiQuotaProbe.sourceVersion,
            schemaDiscriminator: nil
        )
    }

    private struct ResolvedWindow {
        let usedPercent: Int
        let resetsAt: Date
    }
}
