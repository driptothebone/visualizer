import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Plan 6 — the exact disclosure and labeling strings for the experimental GLM
/// Coding Plan capacity probe.
///
/// The disclosure is owned by Core and is the SAME string on every surface, so
/// no UI can shorten it into a claim the plan does not make. In particular it
/// never describes the source as documented, stable, supported or official, and
/// it states the disabled baseline (zero reads, zero requests) plainly.
public enum GLMQuotaDisclosure {
    /// The mandated row title. Plan 6 requires the capacity UI to say exactly
    /// this, and forbids implying the endpoint is documented or supported.
    public static let experimentalTitle = "Experimental GLM subscription limits — internal Z.ai source"

    /// Shown before the connector can be activated, and reused verbatim by every
    /// surface that mentions activation.
    public static let activation = "Experimental GLM subscription-limit reading uses an internal, undocumented Z.ai source. While enabled, an isolated child reads OpenCode's stored GLM key without copying it and makes at most one read-only request every 15 minutes; disabled means zero reads and zero requests. Z.ai may change or restrict this behavior. A one-way key-derived correlator is stored locally for same-account reconciliation."
}

/// A raw JSON scalar exactly as the child allowlisted it. Nothing here coerces:
/// a string that looks like a number stays a string and is rejected by the
/// numeric rules below, and a non-finite value is never carried forward.
public enum GLMRawValue: Sendable, Equatable {
    case integer(Int64)
    case double(Double)
    case string(String)
    case boolean(Bool)
    case null
    case absent

    public static func from(_ value: Any?) -> GLMRawValue {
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

    /// A finite numeric interpretation, or nil. Strings are never parsed.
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

/// One `data.limits[]` entry reduced to the eight allowlisted fields. A
/// non-object entry is carried as `nil` so Swift can treat it as drift rather
/// than silently skipping it.
public struct GLMQuotaLimitEntry: Sendable, Equatable {
    public let type: GLMRawValue
    public let unit: GLMRawValue
    public let number: GLMRawValue
    public let usage: GLMRawValue
    public let currentValue: GLMRawValue
    public let remaining: GLMRawValue
    public let percentage: GLMRawValue
    public let nextResetTime: GLMRawValue

    public init(root: [String: Any]) {
        type = GLMRawValue.from(root["type"])
        unit = GLMRawValue.from(root["unit"])
        number = GLMRawValue.from(root["number"])
        usage = GLMRawValue.from(root["usage"])
        currentValue = GLMRawValue.from(root["currentValue"])
        remaining = GLMRawValue.from(root["remaining"])
        percentage = GLMRawValue.from(root["percentage"])
        nextResetTime = GLMRawValue.from(root["nextResetTime"])
    }
}

/// The child's sanitized envelope. It carries raw allowlisted fields only: all
/// mapping, invariant validation, drift discrimination and availability
/// decisions live in `GLMCapacityNormalizer` below.
///
/// The top-level success code is held to the reviewed contract EXACTLY: the
/// current-generation provider success code `200`, as a JSON number and nothing
/// else. A missing, null, string-encoded or different code is schema drift, so
/// `successCode` is `false` and the observation fails closed — an absent code
/// is never read as agreement, and the lane's own no-coercion rule (a string
/// that looks like a number is not a number) applies here too.
public struct GLMQuotaEnvelope: Sendable, Equatable {
    public let isOK: Bool
    public let authRequired: Bool
    public let sourceVersion: String?
    public let correlator: String?
    public let successCode: Bool
    public let bodyAuthRequired: Bool
    public let level: String?
    public let overflow: Bool
    public let limits: [GLMQuotaLimitEntry?]

    /// Decodes one child envelope. A payload that is not a single JSON object is
    /// not an envelope at all.
    public static func decode(_ data: Data) -> GLMQuotaEnvelope? {
        guard let object = try? JSONSerialization.jsonObject(with: data, options: []),
              let root = object as? [String: Any] else { return nil }
        return GLMQuotaEnvelope(root: root)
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
        level = root["level"] as? String
        // The reviewed contract names ONE success code: the current-generation
        // provider code 200. Only the exact JSON number is accepted. `absent`
        // and `null` are drift — a missing code is not an implicit success —
        // and a string `"200"` is not coerced into the number, exactly as the
        // numeric rules below never parse a string.
        switch GLMRawValue.from(root["code"]) {
        case .integer(200):
            successCode = true
        default:
            successCode = false
        }
        switch GLMRawValue.from(root["code"]) {
        case .integer(401), .string("401"), .integer(403), .string("403"):
            bodyAuthRequired = true
        default:
            bodyAuthRequired = false
        }
        if let rawLimits = root["limits"] as? [Any] {
            limits = rawLimits.map { element in
                guard let dictionary = element as? [String: Any] else { return nil }
                return GLMQuotaLimitEntry(root: dictionary)
            }
        } else {
            limits = []
        }
    }
}

/// A `CREDIT_LIMIT` window this connector accepts for display. The mapping is
/// the provider's own `(unit, number)` pair — never the array position — so a
/// reordered response cannot silently swap the five-hour and weekly windows.
///
/// Credits remain CREDITS here and everywhere downstream: a GLM window is never
/// relabelled as tokens, requests or currency, and no credit figure is ever
/// converted into money. The provider's reset stamps likewise stay
/// provider-defined and are never coerced into a Visualizer calendar week.
public enum GLMCreditWindow: String, Sendable, Equatable, CaseIterable {
    case fiveHour
    case weekly

    /// The provider's credit-limit discriminator.
    public static let acceptedType = "CREDIT_LIMIT"
    /// The legacy, pre-credit-migration discriminators. Fixtures for drift
    /// detection only: supporting them requires a new reviewed contract.
    public static let legacyTypes: Set<String> = ["TOKENS_LIMIT", "TIME_LIMIT"]

    public var unitCode: Int { self == .fiveHour ? 3 : 6 }
    public var numberCode: Int { self == .fiveHour ? 5 : 1 }
    public var durationMinutes: Int { self == .fiveHour ? 5 * 60 : 7 * 24 * 60 }
    public var limitID: String { "glm" }
    public var limitName: String { self == .fiveHour ? "5-hour credits" : "Weekly credits" }

    public init?(unit: Int?, number: Int?) {
        guard let unit, let number else { return nil }
        switch (unit, number) {
        case (3, 5): self = .fiveHour
        case (6, 1): self = .weekly
        default: return nil
        }
    }
}

/// The provider-reported credit triple for one window. The initializer is
/// FAILABLE on purpose: a total that disagrees with used + remaining can never
/// exist as a value, so no label can ever claim used or remaining credits from
/// numbers that do not add up.
public struct SubscriptionCreditTotals: Sendable, Equatable {
    public let total: Int64
    public let used: Int64
    public let remaining: Int64

    public init?(total: Int64, used: Int64, remaining: Int64) {
        guard total >= 0, used >= 0, remaining >= 0 else { return nil }
        guard used <= total, remaining <= total else { return nil }
        // Allow exactly one credit of rounding slop, which live providers do
        // produce; anything larger is a contradictory reading.
        let overflow = used.addingReportingOverflow(remaining)
        guard !overflow.overflow else { return nil }
        guard abs(overflow.partialValue - total) <= 1 else { return nil }
        self.total = total
        self.used = used
        self.remaining = remaining
    }

    public var usedPercent: Double {
        guard total > 0 else { return 0 }
        return (Double(used) / Double(total)) * 100
    }
}

/// Every bound the Plan 6 contract states, as one executable rule set.
public enum GLMQuotaRules {
    /// `data.level` is at most 32 ASCII letters, digits, spaces, `_` or `-`.
    public static let maximumLevelLength = GLMQuotaProbe.maximumLevelLength
    /// Bounded credit magnitude. Far above any real plan, low enough that a
    /// garbage or overflowing value is refused rather than displayed.
    public static let maximumCreditValue: Int64 = 1_000_000_000_000
    /// A reset stamp a few minutes in the past is a clock skew, not a rollover.
    public static let resetEarlyTolerance: TimeInterval = 5 * 60
    /// A reset stamp beyond this horizon is not a subscription window.
    public static let resetHorizon: TimeInterval = 400 * 24 * 60 * 60
    public static let maximumLimitEntries = GLMQuotaProbe.maximumLimitEntries

    /// A bounded plan label, or nil. Never an account identity.
    public static func level(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, raw.count <= maximumLevelLength else { return nil }
        let allowed: (Character) -> Bool = { character in
            guard character.isASCII else { return false }
            return character.isLetter || character.isNumber || character == " " || character == "_" || character == "-"
        }
        guard raw.allSatisfy(allowed) else { return nil }
        return raw
    }

    /// A finite 0–100 percentage. A value in the 0–1 fraction domain is REJECTED
    /// rather than rescaled: guessing which domain a number is in is exactly how
    /// a 0.5% reading becomes 50%.
    public static func percentage(from value: GLMRawValue) -> Int? {
        guard let raw = value.finiteDouble else { return nil }
        guard raw >= 0, raw <= 100 else { return nil }
        if raw > 0, raw < 1 { return nil }
        return Int(raw.rounded())
    }

    /// Epoch MILLISECONDS bounded to `[now − 5 minutes, now + 400 days]`.
    public static func resetDate(from value: GLMRawValue, now: Date) -> Date? {
        guard let raw = value.finiteDouble else { return nil }
        guard raw >= 0 else { return nil }
        guard raw.isFinite, raw / 1000 <= 1e15 else { return nil }
        let date = Date(timeIntervalSince1970: raw / 1000)
        guard date >= now.addingTimeInterval(-resetEarlyTolerance) else { return nil }
        guard date <= now.addingTimeInterval(resetHorizon) else { return nil }
        return date
    }

    /// A bounded non-negative integer credit figure, or nil.
    public static func credit(from value: GLMRawValue) -> Int64? {
        switch value {
        case .integer(let raw):
            return raw >= 0 && raw <= maximumCreditValue ? raw : nil
        case .double(let raw):
            guard raw.isFinite, raw >= 0, raw <= Double(maximumCreditValue) else { return nil }
            guard raw.rounded() == raw else { return nil }
            return Int64(raw)
        case .string, .boolean, .null, .absent:
            return nil
        }
    }

    /// Non-negative bounded integers only, and only from an integer-domain raw
    /// value: a `unit` of `"3"` is refused rather than coerced.
    public static func integerCode(from value: GLMRawValue) -> Int? {
        guard case .integer(let raw) = value else {
            if case .double(let raw) = value, raw.isFinite, raw.rounded() == raw,
               abs(raw) <= 1e9 {
                return Int(raw)
            }
            return nil
        }
        guard abs(raw) <= 1_000_000_000 else { return nil }
        return Int(raw)
    }
}

/// The bounded machine codes this lane records as `lastSafeErrorCode`.
public enum GLMQuotaErrorCode {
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
///     sha256(ASCII("zai-coding-plan") + NUL + UTF8(raw_key))[:20]
///
/// It exists only so two machines observing the same subscription do not merge
/// by accident. It is not an account ID and it is not proof that two different
/// keys belong to different subscriptions. Because it is derived from the
/// credential, it is confined to local connector state and the reviewed
/// authenticated peer envelope — never a receipt, export, report, archive, log
/// or fixture.
public enum GLMCorrelatorRules {
    public static let domain = GLMQuotaProbe.recordKey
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

/// The GLM Coding Plan capacity normalizer.
///
/// Read the whole type as the answer to one question: "given only allowlisted
/// raw fields and a clock, what may Visualizer truthfully say?" Everything that
/// is not provable becomes an absent window plus a typed state — never a 0%.
public enum GLMCapacityNormalizer {
    /// Machine codes naming which provider schema the numbers were read under.
    public static let creditLimitSchema = "zai.credit-limit.v1"
    public static let partialCreditLimitSchema = "zai.credit-limit.partial"
    public static let legacySchema = "zai.legacy.token-time"
    public static let unknownSchema = "zai.unknown"

    public static func observation(envelope: GLMQuotaEnvelope, now: Date) -> SubscriptionCapacityObservation {
        // 1. Transport/auth outcome. A handled child failure is a typed state,
        //    never a fabricated window.
        guard envelope.isOK else {
            if envelope.authRequired {
                return failure(state: .authenticationRequired, code: GLMQuotaErrorCode.authenticationRequired, now: now)
            }
            return failure(state: .unavailable, code: GLMQuotaErrorCode.probeUnavailable, now: now)
        }
        if envelope.bodyAuthRequired {
            return failure(state: .authenticationRequired, code: GLMQuotaErrorCode.authenticationRequired, now: now)
        }
        // 2. The correlator is mandatory. Without it the observation has no
        //    proven identity, and an unproven identity may not be rendered (it
        //    could otherwise merge into another account's lane).
        guard GLMCorrelatorRules.isValid(envelope.correlator),
              let correlator = envelope.correlator,
              let fingerprint = SubscriptionAccountFingerprint(digest: correlator) else {
            return failure(state: .unavailable, code: GLMQuotaErrorCode.correlatorUnavailable, now: now)
        }

        var driftCodes: Set<String> = []
        if envelope.overflow { driftCodes.insert("limitOverflow") }
        if !envelope.successCode { driftCodes.insert("successCodeDrift") }

        var resolved: [GLMCreditWindow: ResolvedWindow] = [:]
        var duplicated: Set<GLMCreditWindow> = []
        var sawCreditLimit = false
        var sawLegacy = false
        var sawUnknown = false

        for element in envelope.limits {
            guard let entry = element else {
                sawUnknown = true
                continue
            }
            guard let type = entry.type.stringValue else {
                sawUnknown = true
                continue
            }
            if GLMCreditWindow.legacyTypes.contains(type) {
                // Recorded as a fixture for drift detection, never accepted as a
                // production mapping without a new reviewed contract.
                sawLegacy = true
                continue
            }
            guard type == GLMCreditWindow.acceptedType else {
                sawUnknown = true
                continue
            }
            sawCreditLimit = true
            guard let window = GLMCreditWindow(
                unit: GLMQuotaRules.integerCode(from: entry.unit),
                number: GLMQuotaRules.integerCode(from: entry.number)
            ) else {
                sawUnknown = true
                continue
            }
            // A known window whose own numbers do not validate is drift, and
            // must not become a 0%.
            guard let percent = GLMQuotaRules.percentage(from: entry.percentage),
                  let resetsAt = GLMQuotaRules.resetDate(from: entry.nextResetTime, now: now) else {
                sawUnknown = true
                resolved.removeValue(forKey: window)
                duplicated.insert(window)
                continue
            }
            if resolved[window] != nil {
                duplicated.insert(window)
                resolved.removeValue(forKey: window)
                continue
            }
            resolved[window] = ResolvedWindow(
                usedPercent: percent,
                resetsAt: resetsAt,
                totals: creditTotals(from: entry)
            )
        }

        if !duplicated.isEmpty { driftCodes.insert("duplicateWindow") }
        if sawLegacy { driftCodes.insert("legacySchema") }
        if sawUnknown { driftCodes.insert("unknownEntry") }

        // Windows that are still independently valid survive; the affected
        // window is simply absent. Whether ANY percentage may render depends on
        // HOW the payload drifted, decided once here:
        //
        //   * Additive/schema drift does not invalidate a KNOWN window whose
        //     own identity, percentage, reset and credit totals all validated.
        //     The lane is observed-partial and those windows remain useful.
        //   * A known window that failed validation or arrived duplicated is
        //     not renderable. If no independently valid window survives, the
        //     lane remains unsupported rather than inventing a value.

        var windows: [SubscriptionCapacityWindow] = []
        for window in GLMCreditWindow.allCases {
            guard let resolvedWindow = resolved[window], !duplicated.contains(window) else { continue }
            windows.append(SubscriptionCapacityWindow(
                limitID: window.limitID,
                limitName: window.limitName,
                durationMinutes: window.durationMinutes,
                usedPercent: resolvedWindow.usedPercent,
                units: .credits,
                resetsAt: resolvedWindow.resetsAt,
                observedAt: now,
                stalenessCeiling: DomainTiming.GLM.staleCeiling,
                creditTotals: resolvedWindow.totals
            ))
        }
        windows = SubscriptionCapacityRules.mergeWindows(windows, [])

        let discriminator: String
        if !driftCodes.isEmpty {
            if sawCreditLimit {
                discriminator = partialCreditLimitSchema
            } else if sawLegacy {
                discriminator = legacySchema
            } else {
                discriminator = unknownSchema
            }
        } else {
            discriminator = creditLimitSchema
        }

        let state: SubscriptionConnectorState
        let errorCode: String?
        if !driftCodes.isEmpty, !windows.isEmpty, envelope.successCode {
            state = .partial
            errorCode = GLMQuotaErrorCode.schemaDrift
        } else if !driftCodes.isEmpty {
            state = .unsupported
            errorCode = GLMQuotaErrorCode.schemaDrift
        } else if windows.isEmpty {
            state = .unavailable
            errorCode = GLMQuotaErrorCode.noCapacityWindows
        } else {
            state = .fresh
            errorCode = nil
        }

        return SubscriptionCapacityObservation(
            providerID: .glm,
            state: state,
            accountFingerprint: fingerprint,
            // Identity is proven by the correlator alone. `level` is a plan
            // label and never becomes an account claim.
            accountConfidence: .identified,
            planType: GLMQuotaRules.level(envelope.level),
            windows: windows,
            credits: nil,
            sourceAuthority: .experimentalInternalProbe,
            observedAt: now,
            lastSafeErrorCode: errorCode,
            refreshPolicy: .glmExperimentalProbe,
            sourceVersion: envelope.sourceVersion ?? GLMQuotaProbe.sourceVersion,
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
            providerID: .glm,
            state: state,
            accountFingerprint: nil,
            accountConfidence: .unidentified,
            planType: nil,
            windows: [],
            credits: nil,
            sourceAuthority: .experimentalInternalProbe,
            observedAt: now,
            lastSafeErrorCode: code,
            refreshPolicy: .glmExperimentalProbe,
            sourceVersion: GLMQuotaProbe.sourceVersion,
            schemaDiscriminator: nil
        )
    }

    private struct ResolvedWindow {
        let usedPercent: Int
        let resetsAt: Date
        let totals: SubscriptionCreditTotals?
    }

    /// The credit triple is kept only when it is internally consistent. A
    /// contradictory reading leaves the percentage and reset intact and marks
    /// the detailed totals unavailable — the "retain only independently valid
    /// percentage/reset data" rule.
    private static func creditTotals(from entry: GLMQuotaLimitEntry) -> SubscriptionCreditTotals? {
        guard let total = GLMQuotaRules.credit(from: entry.usage),
              let used = GLMQuotaRules.credit(from: entry.currentValue),
              let remaining = GLMQuotaRules.credit(from: entry.remaining) else { return nil }
        return SubscriptionCreditTotals(total: total, used: used, remaining: remaining)
    }
}
