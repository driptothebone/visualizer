import Foundation

/// Compact snapshot the menu-bar app writes for the desktop widget to read.
///
/// The widget runs sandboxed in its own process and cannot read `~/.claude`
/// directly, so the app publishes this small payload into a shared App Group
/// container. Keep it tiny — a widget only needs at-a-glance numbers, and the
/// OS refreshes widgets on a budget (this is not a live feed).
///
/// Lives in `ClaudeVisualizerCore` so both the app target and the widget
/// extension target depend on the same type.
public struct WidgetSnapshot: Codable, Equatable, Sendable {
    public var generatedAt: Date
    public var claudeFiveHourPercent: Int?
    public var claudeWeeklyPercent: Int?
    public var codexFiveHourPercent: Int?
    public var codexWeeklyPercent: Int?
    /// Working sessions (operational: main actively processing), by provider.
    public var activeClaudeSessions: Int
    public var activeCodexSessions: Int
    /// Optional so pre-Hermes widget snapshots remain decodable.
    public var activeHermesSessions: Int?
    /// Operational "agents working" sessions — main idle, child agents still busy.
    /// Optional so older snapshot files (pre-operational-model) still decode.
    public var agentSessions: Int?
    /// Total live (alive) sessions across both providers. Optional for the same reason.
    public var liveSessions: Int?

    public init(
        generatedAt: Date,
        claudeFiveHourPercent: Int? = nil,
        claudeWeeklyPercent: Int? = nil,
        codexFiveHourPercent: Int? = nil,
        codexWeeklyPercent: Int? = nil,
        activeClaudeSessions: Int = 0,
        activeCodexSessions: Int = 0,
        activeHermesSessions: Int? = nil,
        agentSessions: Int? = nil,
        liveSessions: Int? = nil
    ) {
        self.generatedAt = generatedAt
        self.claudeFiveHourPercent = claudeFiveHourPercent
        self.claudeWeeklyPercent = claudeWeeklyPercent
        self.codexFiveHourPercent = codexFiveHourPercent
        self.codexWeeklyPercent = codexWeeklyPercent
        self.activeClaudeSessions = activeClaudeSessions
        self.activeCodexSessions = activeCodexSessions
        self.activeHermesSessions = activeHermesSessions
        self.agentSessions = agentSessions
        self.liveSessions = liveSessions
    }

    /// `generatedAt` is freshness metadata, not widget content. Use this to
    /// avoid consuming widget refresh budget when every displayed value is unchanged.
    public func hasSameContent(as other: WidgetSnapshot) -> Bool {
        claudeFiveHourPercent == other.claudeFiveHourPercent
        && claudeWeeklyPercent == other.claudeWeeklyPercent
        && codexFiveHourPercent == other.codexFiveHourPercent
        && codexWeeklyPercent == other.codexWeeklyPercent
        && activeClaudeSessions == other.activeClaudeSessions
        && activeCodexSessions == other.activeCodexSessions
        && activeHermesSessions == other.activeHermesSessions
        && agentSessions == other.agentSessions
        && liveSessions == other.liveSessions
    }
}

/// Reads/writes `WidgetSnapshot` to disk. The app writes to the App Group
/// container (when entitled) plus a fallback path under `~/Library/Application Support/visualizer`
/// for debugging; the widget reads the App Group copy.
public enum WidgetSnapshotStore {
    /// App Group identifier shared by the app target and the widget extension.
    /// Both must declare this exact group + the matching `com.apple.security
    /// .application-groups` entitlement (signed by the same team) for the
    /// shared container to resolve.
    public static let appGroupID = "group.com.driptothebone.visualizer"

    public static let fileName = "widget-snapshot.json"

    /// Shared container URL for the App Group, or nil when the entitlement is
    /// not present (e.g. the public ad-hoc build with no widget).
    public static func containerURL() -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    /// Fallback path so the writer is observable under plain SwiftPM builds
    /// (no entitlement). Not read by the sandboxed widget.
    public static func fallbackURL() -> URL {
        URL(fileURLWithPath: VisualizerPaths.file(fileName).path)
    }

    public static func encode(_ snapshot: WidgetSnapshot) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(snapshot)
    }

    public static func decode(_ data: Data) throws -> WidgetSnapshot {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(WidgetSnapshot.self, from: data)
    }

    /// Write the snapshot to the App Group container (when available) and the
    /// fallback path. Failures are swallowed — a missing widget snapshot is
    /// never worth disrupting a scan.
    public static func write(_ snapshot: WidgetSnapshot) {
        guard let data = try? encode(snapshot) else { return }
        if let container = containerURL() {
            try? SecureAtomicFileWriter.write(data, to: container.appendingPathComponent(fileName))
        }
        try? SecureAtomicFileWriter.write(data, to: fallbackURL(), createPrivateParent: true)
    }

    /// Read the snapshot from the App Group container (used by the widget).
    public static func read(from url: URL) -> WidgetSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decode(data)
    }
}
