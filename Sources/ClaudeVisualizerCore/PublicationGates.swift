import Foundation

// Issue #127 (review pass 1) — gates that decide BEFORE the expensive work.
//
// `IdleWorkRules.swift` holds the stamped-read rules; these two sit in front of
// the scanner's @Observable publication and the exporter's projection and
// encoding. Both are keyed on `SemanticDigest`, a complete fingerprint, never on
// a partial `==`.

/// Decides, BEFORE the export is projected or encoded, whether it is built at
/// all.
///
/// The caller hands the gate a KEY: a complete canonical fingerprint of every
/// input the export is built from. An export is admitted when its key differs
/// from the last admitted one, when its key is nil (something was not
/// fingerprintable, or the export carries a clock-derived field such as a
/// running task's timer: fail open), or when the last admission is
/// `republishInterval` old (a heartbeat, so `generatedAt` keeps advancing for
/// every freshness reader and every clock-derived value, such as a quota window
/// going stale, is re-evaluated at least that often).
public struct ExternalStateAdmissionGate: Sendable {
    public let republishInterval: TimeInterval
    private var lastKey: [UInt8]?
    private var lastAdmittedAt: Date?
    /// Counted for tests and measurements; never exported.
    public private(set) var admittedCount = 0
    public private(set) var skippedCount = 0

    public init(republishInterval: TimeInterval = DomainTiming.ExternalState.unchangedRepublishInterval) {
        precondition(republishInterval.isFinite && republishInterval > 0)
        self.republishInterval = republishInterval
    }

    public mutating func admit(key: [UInt8]?, now: Date) -> Bool {
        if let key, key == lastKey, let lastAdmittedAt {
            let age = now.timeIntervalSince(lastAdmittedAt)
            // A clock that moved backwards publishes rather than going quiet.
            if age >= 0 && age < republishInterval {
                skippedCount += 1
                return false
            }
        }
        lastKey = key
        lastAdmittedAt = now
        admittedCount += 1
        return true
    }

    /// Forget the last admission (the export it admitted was not published).
    public mutating func forget() {
        lastKey = nil
        lastAdmittedAt = nil
    }
}

/// The export pipeline's order of work: key -> admit -> build (project and
/// encode). `build` is not called for an export the gate skips, so projection
/// and JSON encoding are not done for unchanged inputs. The app's exporter
/// publishes through this type, so its counters are the real work counts.
public struct ExternalStatePublicationPipeline: Sendable {
    public private(set) var gate: ExternalStateAdmissionGate
    /// Times the input key was computed.
    public private(set) var keyedCount = 0
    /// Times `build` ran (row projection and JSON encoding).
    public private(set) var builtCount = 0

    public init(republishInterval: TimeInterval = DomainTiming.ExternalState.unchangedRepublishInterval) {
        gate = ExternalStateAdmissionGate(republishInterval: republishInterval)
    }

    /// The encoded export, or nil when the inputs are unchanged inside the
    /// heartbeat (nothing built) or when `build` failed (nothing remembered).
    /// `inputKey` returns nil to force a build (see `ExternalStateAdmissionGate`).
    public mutating func produce(now: Date, inputKey: () -> [UInt8]?, build: () -> Data?) -> Data? {
        keyedCount += 1
        guard gate.admit(key: inputKey(), now: now) else { return nil }
        builtCount += 1
        guard let data = build() else {
            gate.forget()
            return nil
        }
        return data
    }
}

/// Decides whether a scan's result replaces the rows the UI observes.
/// Assigning an array to an `@Observable` property re-evaluates every view that
/// reads it, equal or not, so a full scan that found nothing new must not
/// assign.
///
/// The gate compares a COMPLETE canonical fingerprint of the candidate rows
/// (every stored field, recursively: `SemanticDigest`). `ignoring` names fields
/// that are not content: stamps re-taken on every read, and values the app
/// derives from the roster after the scan.
public struct ScanPublicationGate: Sendable {
    public let ignoredFields: Set<String>
    private var last: [UInt8]?
    /// Counted for tests and measurements; never exported.
    public private(set) var publishedCount = 0
    public private(set) var skippedCount = 0

    public init(ignoring ignoredFields: Set<String> = []) {
        self.ignoredFields = ignoredFields
    }

    /// True when `rows` must replace the published rows. Records them when it
    /// returns true.
    public mutating func admit(_ rows: Any) -> Bool {
        guard let fingerprint = SemanticDigest.canonical(rows, ignoring: ignoredFields) else {
            last = nil   // not fingerprintable: always published, never deduplicated
            publishedCount += 1
            return true
        }
        if fingerprint == last {
            skippedCount += 1
            return false
        }
        last = fingerprint
        publishedCount += 1
        return true
    }

    /// The published rows were changed or replaced outside `admit` (a fast
    /// scan, a clear): the next scan publishes whatever it found.
    public mutating func invalidate() { last = nil }
}
