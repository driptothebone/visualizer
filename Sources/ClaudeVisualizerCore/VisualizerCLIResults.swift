import CoreFoundation
import Foundation

/// The typed answers of the `visualizer` CLI (agent-cli lane, SPEC section 7).
///
/// The app's control router BUILDS these and sends `json`; the CLI DECODES them
/// with `init?(json:)` for its human output and passes the same object through
/// unchanged under `--json`. One struct per answer keeps the two sides from
/// drifting: a field the router forgets or mistypes makes the decode fail in a
/// round-trip test, not in front of an agent.
///
/// Wire rules every struct follows:
///
/// * dates are `ControlTime` ISO-8601 strings, or `null`;
/// * missing data is `null` plus a reason where the shape has one — never `0`;
/// * money is a decimal STRING ("12.50"), never a float;
/// * no struct ever carries a secret, except `KeyCreatedResult.secret`, which
///   is shown once at creation.
public protocol VisualizerCLIResult {
    var json: [String: Any] { get }
    init?(json: [String: Any])
}

// MARK: - Decoding helper

/// Reads one JSON object field by field and remembers whether any field had the
/// wrong type, so a failable initializer can read every field and then decide
/// once. Booleans and numbers are told apart: `true` never decodes as `1`.
struct CLIFields {
    let object: [String: Any]
    private(set) var failed = false

    init(_ object: [String: Any]) { self.object = object }

    static func isBool(_ value: Any) -> Bool {
        CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID()
    }

    private func present(_ key: String) -> Any? {
        guard let value = object[key], !(value is NSNull) else { return nil }
        return value
    }

    mutating func string(_ key: String) -> String {
        if let value = present(key) as? String { return value }
        failed = true
        return ""
    }

    mutating func optionalString(_ key: String) -> String? {
        guard let value = present(key) else { return nil }
        if let text = value as? String { return text }
        failed = true
        return nil
    }

    mutating func bool(_ key: String) -> Bool {
        if let value = present(key), Self.isBool(value), let flag = value as? Bool { return flag }
        failed = true
        return false
    }

    mutating func optionalBool(_ key: String) -> Bool? {
        guard let value = present(key) else { return nil }
        if Self.isBool(value), let flag = value as? Bool { return flag }
        failed = true
        return nil
    }

    mutating func int(_ key: String) -> Int {
        if let value = optionalInt(key) { return value }
        failed = true
        return 0
    }

    mutating func optionalInt(_ key: String) -> Int? {
        guard let value = present(key) else { return nil }
        if !Self.isBool(value), let number = value as? NSNumber {
            let double = number.doubleValue
            if double.isFinite, double == double.rounded(), abs(double) < 9.0e15 { return number.intValue }
        }
        failed = true
        return nil
    }

    mutating func optionalDouble(_ key: String) -> Double? {
        guard let value = present(key) else { return nil }
        if !Self.isBool(value), let number = value as? NSNumber, number.doubleValue.isFinite { return number.doubleValue }
        failed = true
        return nil
    }

    mutating func date(_ key: String) -> Date {
        if let value = optionalDate(key) { return value }
        failed = true
        return Date(timeIntervalSince1970: 0)
    }

    mutating func optionalDate(_ key: String) -> Date? {
        guard let value = present(key) else { return nil }
        if let text = value as? String, let date = ControlDates.parse(text) { return date }
        failed = true
        return nil
    }

    mutating func strings(_ key: String) -> [String] {
        if let value = optionalStrings(key) { return value }
        failed = true
        return []
    }

    mutating func optionalStrings(_ key: String) -> [String]? {
        guard let value = present(key) else { return nil }
        if let list = value as? [Any], let strings = list as? [String], strings.count == list.count { return strings }
        failed = true
        return nil
    }

    mutating func object<T>(_ key: String, _ make: ([String: Any]) -> T?) -> T? {
        guard let value = optionalObject(key, make) else {
            failed = true
            return nil
        }
        return value
    }

    mutating func optionalObject<T>(_ key: String, _ make: ([String: Any]) -> T?) -> T? {
        guard let value = present(key) else { return nil }
        guard let dictionary = value as? [String: Any], let made = make(dictionary) else {
            failed = true
            return nil
        }
        return made
    }

    mutating func objects<T>(_ key: String, _ make: ([String: Any]) -> T?) -> [T] {
        guard let value = optionalObjects(key, make) else {
            failed = true
            return []
        }
        return value
    }

    mutating func optionalObjects<T>(_ key: String, _ make: ([String: Any]) -> T?) -> [T]? {
        guard let value = present(key) else { return nil }
        guard let list = value as? [Any] else {
            failed = true
            return nil
        }
        var result: [T] = []
        for item in list {
            guard let dictionary = item as? [String: Any], let made = make(dictionary) else {
                failed = true
                return nil
            }
            result.append(made)
        }
        return result
    }

    mutating func rawObject(_ key: String) -> [String: Any] {
        if let value = present(key) as? [String: Any] { return value }
        failed = true
        return [:]
    }
}

/// ISO-8601 parsing for the wire dates `ControlTime` writes.
enum ControlDates {
    static func parse(_ text: String) -> Date? {
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: text) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text)
    }
}

func orNull(_ value: Any?) -> Any { value ?? NSNull() }
private func dateOrNull(_ date: Date?) -> Any { ControlTime.string(date) }

/// `[String: Any]` has no `==`; two answers are the same when Foundation's
/// JSON objects compare equal.
func cliJSONEqual(_ left: [String: Any], _ right: [String: Any]) -> Bool {
    NSDictionary(dictionary: left).isEqual(to: right)
}

// MARK: - Shared rows

/// One amount in one currency. `total` is a decimal string as the provider
/// reported it, so no float rounding ever reaches a balance.
public struct CLIAmount: Equatable, Sendable {
    public var currency: String
    public var total: String

    public init(currency: String, total: String) {
        self.currency = currency
        self.total = total
    }

    public var json: [String: Any] { ["currency": currency, "total": total] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        currency = f.string("currency")
        total = f.string("total")
        if f.failed { return nil }
    }
}

/// The running app's own version, from its bundle.
public struct AppInfo: Equatable, Sendable {
    public var version: String
    public var build: String
    /// Privacy-safe app identity, never its installation path.
    public var bundleIdentifier: String?

    public init(version: String, build: String, bundleIdentifier: String? = nil) {
        self.version = version
        self.build = build
        self.bundleIdentifier = bundleIdentifier
    }

    public var json: [String: Any] { ["version": version, "build": build, "bundleIdentifier": orNull(bundleIdentifier)] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        version = f.string("version")
        build = f.string("build")
        bundleIdentifier = f.optionalString("bundleIdentifier")
        if f.failed { return nil }
    }
}

public struct SessionCounts: Equatable, Sendable {
    public var working: Int
    public var available: Int
    public var total: Int

    public init(working: Int, available: Int, total: Int) {
        self.working = working
        self.available = available
        self.total = total
    }

    public var json: [String: Any] { ["working": working, "available": available, "total": total] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        working = f.int("working")
        available = f.int("available")
        total = f.int("total")
        if f.failed { return nil }
    }
}

/// Usage over one window. `moneyUSDByKind` keys are the read-only query service's money
/// kinds (`actual_api`, `estimated_api`, `subscription_api_equivalent`).
public struct UsageSummary: Equatable, Sendable {
    public var totalTokens: Int
    public var moneyUSDByKind: [String: String]
    public var partial: Bool

    public init(totalTokens: Int, moneyUSDByKind: [String: String], partial: Bool) {
        self.totalTokens = totalTokens
        self.moneyUSDByKind = moneyUSDByKind
        self.partial = partial
    }

    public var json: [String: Any] { ["totalTokens": totalTokens, "moneyUSDByKind": moneyUSDByKind, "partial": partial] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        totalTokens = f.int("totalTokens")
        partial = f.bool("partial")
        let money = f.rawObject("moneyUSDByKind")
        guard let strings = money as? [String: String], strings.count == money.count else { return nil }
        moneyUSDByKind = strings
        if f.failed { return nil }
    }
}

// MARK: - Listeners

/// One network a listener may serve beyond loopback.
public struct NetworkReach: Equatable, Sendable {
    /// `lan` or `tailscale`.
    public var network: String
    /// The owner's switch for this network.
    public var wanted: Bool
    /// Whether an address on this network is bound right now.
    public var open: Bool
    public var addresses: [String]
    /// Why a wanted network is closed: `no_key`, `no_address`, `switch_off`,
    /// `listener_off`, `bind_failed` or `key_store_unavailable`.
    public var closedReason: String?

    public init(network: String, wanted: Bool, open: Bool, addresses: [String], closedReason: String?) {
        self.network = network
        self.wanted = wanted
        self.open = open
        self.addresses = addresses
        self.closedReason = closedReason
    }

    public var json: [String: Any] {
        ["network": network, "wanted": wanted, "open": open, "addresses": addresses, "closedReason": orNull(closedReason)]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        network = f.string("network")
        wanted = f.bool("wanted")
        open = f.bool("open")
        addresses = f.strings("addresses")
        closedReason = f.optionalString("closedReason")
        if f.failed { return nil }
    }
}

public struct ListenerStatus: Equatable, Sendable {
    /// The stable closed-reason codes (SPEC section 7).
    public static let closedReasons = ["no_key", "no_address", "switch_off", "listener_off", "bind_failed", "key_store_unavailable"]

    /// `dashboard`, `otherMac` or `blobWorld`.
    public var name: String
    public var enabled: Bool
    public var port: Int
    public var running: Bool
    public var loopbackAddresses: [String]
    public var networks: [NetworkReach]
    /// Valid keys that open this listener's networks (nil where keys do not apply).
    public var acceptedKeys: Int?
    public var failure: String?

    public init(name: String, enabled: Bool, port: Int, running: Bool, loopbackAddresses: [String],
                networks: [NetworkReach], acceptedKeys: Int?, failure: String?) {
        self.name = name
        self.enabled = enabled
        self.port = port
        self.running = running
        self.loopbackAddresses = loopbackAddresses
        self.networks = networks
        self.acceptedKeys = acceptedKeys
        self.failure = failure
    }

    public var json: [String: Any] {
        ["name": name, "enabled": enabled, "port": port, "running": running, "loopbackAddresses": loopbackAddresses,
         "networks": networks.map(\.json), "acceptedKeys": orNull(acceptedKeys), "failure": orNull(failure)]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        name = f.string("name")
        enabled = f.bool("enabled")
        port = f.int("port")
        running = f.bool("running")
        loopbackAddresses = f.strings("loopbackAddresses")
        networks = f.objects("networks", NetworkReach.init(json:))
        acceptedKeys = f.optionalInt("acceptedKeys")
        failure = f.optionalString("failure")
        if f.failed { return nil }
    }
}

public struct NetworkStatusResult: VisualizerCLIResult, Equatable {
    public var requireKeyOnThisMac: Bool
    public var listeners: [ListenerStatus]
    /// Plain-English warnings, for example "require-key is on and no key has
    /// the peer scope: this Mac's own Other machines reads are now refused".
    public var warnings: [String]

    public init(requireKeyOnThisMac: Bool, listeners: [ListenerStatus], warnings: [String] = []) {
        self.requireKeyOnThisMac = requireKeyOnThisMac
        self.listeners = listeners
        self.warnings = warnings
    }

    public var json: [String: Any] {
        ["requireKeyOnThisMac": requireKeyOnThisMac, "listeners": listeners.map(\.json), "warnings": warnings]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        requireKeyOnThisMac = f.bool("requireKeyOnThisMac")
        listeners = f.objects("listeners", ListenerStatus.init(json:))
        warnings = f.strings("warnings")
        if f.failed { return nil }
    }
}

// MARK: - status

public struct KeyCounts: Equatable, Sendable {
    public var dashboard: Int
    public var peer: Int
    public var requireKeyOnThisMac: Bool

    public init(dashboard: Int, peer: Int, requireKeyOnThisMac: Bool) {
        self.dashboard = dashboard
        self.peer = peer
        self.requireKeyOnThisMac = requireKeyOnThisMac
    }

    public var json: [String: Any] {
        ["dashboard": dashboard, "peer": peer, "requireKeyOnThisMac": requireKeyOnThisMac]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        dashboard = f.int("dashboard")
        peer = f.int("peer")
        requireKeyOnThisMac = f.bool("requireKeyOnThisMac")
        if f.failed { return nil }
    }
}

public struct StatusUsage: Equatable, Sendable {
    public var today: UsageSummary?
    public var last7Days: UsageSummary?
    public var unavailableReason: String?

    public init(today: UsageSummary?, last7Days: UsageSummary?, unavailableReason: String?) {
        self.today = today
        self.last7Days = last7Days
        self.unavailableReason = unavailableReason
    }

    public var json: [String: Any] {
        ["today": orNull(today?.json), "last7Days": orNull(last7Days?.json), "unavailableReason": orNull(unavailableReason)]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        today = f.optionalObject("today", UsageSummary.init(json:))
        last7Days = f.optionalObject("last7Days", UsageSummary.init(json:))
        unavailableReason = f.optionalString("unavailableReason")
        if f.failed { return nil }
    }
}

/// One row of the app's Overview › Alerts panel, built by the same function
/// the dashboard uses, so the CLI and the panel never disagree.
public struct OverviewAlert: Equatable, Sendable {
    public static let severities = ["critical", "warning"]

    /// `critical` (red on the dashboard) or `warning` (orange).
    public var severity: String
    /// The session's privacy-safe project label (as `sessions` shows it);
    /// null for an account-level alert, such as a rate limit.
    public var project: String?
    /// `claude`, `codex`, `hermes` or `opencode`, when known.
    public var provider: String?
    public var message: String

    public init(severity: String, project: String?, provider: String?, message: String) {
        self.severity = severity
        self.project = project
        self.provider = provider
        self.message = message
    }

    public var json: [String: Any] {
        ["severity": severity, "project": orNull(project), "provider": orNull(provider), "message": message]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        severity = f.string("severity")
        project = f.optionalString("project")
        provider = f.optionalString("provider")
        message = f.string("message")
        if f.failed { return nil }
    }
}

/// One row of the app's Overview › Recent events feed (a session finished,
/// or reached its goal), newest first.
public struct OverviewEvent: Equatable, Sendable {
    public var time: Date
    /// `finished` (it stopped working and is ready) or `accomplished` (a goal
    /// met, a task list completed).
    public var kind: String
    public var provider: String
    /// The privacy-safe project label, as `sessions` shows it.
    public var project: String
    public var message: String

    public init(time: Date, kind: String, provider: String, project: String, message: String) {
        self.time = time
        self.kind = kind
        self.provider = provider
        self.project = project
        self.message = message
    }

    public var json: [String: Any] {
        ["time": ControlTime.string(time), "kind": kind, "provider": provider, "project": project, "message": message]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        time = f.date("time")
        kind = f.string("kind")
        provider = f.string("provider")
        project = f.string("project")
        message = f.string("message")
        if f.failed { return nil }
    }
}

public struct StatusResult: VisualizerCLIResult, Equatable {
    public var app: AppInfo
    public var sessions: SessionCounts?
    public var sessionsUnavailableReason: String?
    /// `sessions`' own note when it would list fewer sessions than it
    /// counts (the counts here still cover every session).
    public var sessionsNote: String?
    public var limits: [LimitRow]
    public var balances: [BalanceRow]
    public var listeners: [ListenerStatus]
    public var keys: KeyCounts
    public var usage: StatusUsage
    /// The Overview's Alerts panel, most severe first. Always present; empty
    /// when nothing is wrong.
    public var alerts: [OverviewAlert]
    /// The Overview's Recent events, newest first (at most
    /// `AppControlOverview.maximumEvents`). Always present; empty when
    /// nothing has finished since the app started.
    public var recentEvents: [OverviewEvent]

    public init(app: AppInfo, sessions: SessionCounts?, sessionsUnavailableReason: String?, sessionsNote: String? = nil,
                limits: [LimitRow], balances: [BalanceRow], listeners: [ListenerStatus], keys: KeyCounts, usage: StatusUsage,
                alerts: [OverviewAlert] = [], recentEvents: [OverviewEvent] = []) {
        self.app = app
        self.sessions = sessions
        self.sessionsUnavailableReason = sessionsUnavailableReason
        self.sessionsNote = sessionsNote
        self.limits = limits
        self.balances = balances
        self.listeners = listeners
        self.keys = keys
        self.usage = usage
        self.alerts = alerts
        self.recentEvents = recentEvents
    }

    /// The router answers `partial` (exit 5) when any part is unavailable.
    /// A `sessionsNote` alone is not: the counts still cover every session.
    public var isPartial: Bool {
        sessions == nil || usage.today == nil || usage.last7Days == nil
            || (usage.today?.partial ?? false) || (usage.last7Days?.partial ?? false)
    }

    public var json: [String: Any] {
        ["app": app.json, "sessions": orNull(sessions?.json), "sessionsUnavailableReason": orNull(sessionsUnavailableReason),
         "sessionsNote": orNull(sessionsNote),
         "limits": limits.map(\.json), "balances": balances.map(\.json), "listeners": listeners.map(\.json),
         "keys": keys.json, "usage": usage.json,
         "alerts": alerts.map(\.json), "recentEvents": recentEvents.map(\.json)]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        let app = f.object("app", AppInfo.init(json:))
        sessions = f.optionalObject("sessions", SessionCounts.init(json:))
        sessionsUnavailableReason = f.optionalString("sessionsUnavailableReason")
        sessionsNote = f.optionalString("sessionsNote")
        limits = f.objects("limits", LimitRow.init(json:))
        balances = f.objects("balances", BalanceRow.init(json:))
        listeners = f.objects("listeners", ListenerStatus.init(json:))
        let keys = f.object("keys", KeyCounts.init(json:))
        let usage = f.object("usage", StatusUsage.init(json:))
        alerts = f.objects("alerts", OverviewAlert.init(json:))
        recentEvents = f.objects("recentEvents", OverviewEvent.init(json:))
        guard !f.failed, let app, let keys, let usage else { return nil }
        self.app = app
        self.keys = keys
        self.usage = usage
    }
}

// MARK: - sessions

public struct SessionRow: Equatable, Sendable {
    /// Opaque: stable for the session's life, never a transcript id or path.
    public var id: String
    /// `this-mac` or the other Mac's name.
    public var machine: String
    /// `claude`, `codex`, `hermes` or `opencode`.
    public var harness: String
    /// The privacy-safe project label the web dashboard shows.
    public var project: String
    /// `working`, `available`, `idle` or `dead`.
    public var state: String
    /// Child sessions and subagents running now.
    public var agents: Int
    public var contextPercent: Double?
    public var model: String?
    public var startedAt: Date?
    public var lastActiveAt: Date?

    public init(id: String, machine: String, harness: String, project: String, state: String, agents: Int,
                contextPercent: Double?, model: String?, startedAt: Date?, lastActiveAt: Date?) {
        self.id = id
        self.machine = machine
        self.harness = harness
        self.project = project
        self.state = state
        self.agents = agents
        self.contextPercent = contextPercent
        self.model = model
        self.startedAt = startedAt
        self.lastActiveAt = lastActiveAt
    }

    public var json: [String: Any] {
        ["id": id, "machine": machine, "harness": harness, "project": project, "state": state, "agents": agents,
         "contextPercent": orNull(contextPercent), "model": orNull(model),
         "startedAt": dateOrNull(startedAt), "lastActiveAt": dateOrNull(lastActiveAt)]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        id = f.string("id")
        machine = f.string("machine")
        harness = f.string("harness")
        project = f.string("project")
        state = f.string("state")
        agents = f.int("agents")
        contextPercent = f.optionalDouble("contextPercent")
        model = f.optionalString("model")
        startedAt = f.optionalDate("startedAt")
        lastActiveAt = f.optionalDate("lastActiveAt")
        if f.failed { return nil }
    }
}

public struct SessionsResult: VisualizerCLIResult, Equatable {
    public var observedAt: Date?
    public var counts: SessionCounts
    public var sessions: [SessionRow]
    /// Something could not be read at all (the first scan, the other Mac).
    public var unavailableReason: String?
    /// The list is shorter than the counts: "Only N of M sessions are
    /// listed …". The answer is partial; nothing is unavailable.
    public var note: String?

    public init(observedAt: Date?, counts: SessionCounts, sessions: [SessionRow], unavailableReason: String?,
                note: String? = nil) {
        self.observedAt = observedAt
        self.counts = counts
        self.sessions = sessions
        self.unavailableReason = unavailableReason
        self.note = note
    }

    public var json: [String: Any] {
        ["observedAt": dateOrNull(observedAt), "counts": counts.json, "sessions": sessions.map(\.json),
         "unavailableReason": orNull(unavailableReason), "note": orNull(note)]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        observedAt = f.optionalDate("observedAt")
        let counts = f.object("counts", SessionCounts.init(json:))
        sessions = f.objects("sessions", SessionRow.init(json:))
        unavailableReason = f.optionalString("unavailableReason")
        note = f.optionalString("note")
        guard !f.failed, let counts else { return nil }
        self.counts = counts
    }
}

// MARK: - limits and balances

public struct LimitRow: Equatable, Sendable {
    public var provider: String
    /// `five_hour`, `weekly`, `fable_weekly` or a connector's own window name.
    public var window: String
    public var usedPercent: Double?
    public var resetsAt: Date?
    /// `fresh`, `stale` or `unavailable`.
    public var freshness: String
    public var observedAt: Date?

    public init(provider: String, window: String, usedPercent: Double?, resetsAt: Date?, freshness: String, observedAt: Date?) {
        self.provider = provider
        self.window = window
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
        self.freshness = freshness
        self.observedAt = observedAt
    }

    public var json: [String: Any] {
        ["provider": provider, "window": window, "usedPercent": orNull(usedPercent), "resetsAt": dateOrNull(resetsAt),
         "freshness": freshness, "observedAt": dateOrNull(observedAt)]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        provider = f.string("provider")
        window = f.string("window")
        usedPercent = f.optionalDouble("usedPercent")
        resetsAt = f.optionalDate("resetsAt")
        freshness = f.string("freshness")
        observedAt = f.optionalDate("observedAt")
        if f.failed { return nil }
    }
}

public struct LimitsResult: VisualizerCLIResult, Equatable {
    public var limits: [LimitRow]

    public init(limits: [LimitRow]) { self.limits = limits }

    public var json: [String: Any] { ["limits": limits.map(\.json)] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        limits = f.objects("limits", LimitRow.init(json:))
        if f.failed { return nil }
    }
}

public struct BalanceRow: Equatable, Sendable {
    public var provider: String
    public var amounts: [CLIAmount]
    public var observedAt: Date?

    public init(provider: String, amounts: [CLIAmount], observedAt: Date?) {
        self.provider = provider
        self.amounts = amounts
        self.observedAt = observedAt
    }

    public var json: [String: Any] {
        ["provider": provider, "amounts": amounts.map(\.json), "observedAt": dateOrNull(observedAt)]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        provider = f.string("provider")
        amounts = f.objects("amounts", CLIAmount.init(json:))
        observedAt = f.optionalDate("observedAt")
        if f.failed { return nil }
    }
}

public struct BalancesResult: VisualizerCLIResult, Equatable {
    public var balances: [BalanceRow]

    public init(balances: [BalanceRow]) { self.balances = balances }

    public var json: [String: Any] { ["balances": balances.map(\.json)] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        balances = f.objects("balances", BalanceRow.init(json:))
        if f.failed { return nil }
    }
}

// MARK: - read-only query documents

/// `usage`, `series`, `pricing`, `reports list` and `reports show` answer with
/// the read-only query service's own document, unchanged.
public struct QueryDocumentResult: VisualizerCLIResult {
    public var document: [String: Any]

    public init(document: [String: Any]) { self.document = document }

    /// Partial (exit 5) when the document says its answer or its coverage is
    /// partial.
    public var isPartial: Bool {
        if (document["outcome"] as? String) == ReadOnlyAnswer.partial.rawValue { return true }
        if let coverage = document["coverage"] as? [String: Any],
           (coverage["state"] as? String) == ReadOnlyCoverageState.partial.rawValue {
            return true
        }
        return false
    }

    public var json: [String: Any] { ["document": document] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        document = f.rawObject("document")
        if f.failed { return nil }
    }
}

// MARK: - history

public struct HistoryToolRow: Equatable, Sendable {
    public var tool: String
    public var tokens: Int?
    public var costUSD: String?
    public var sessions: Int?
    public var activeSeconds: Int?
    /// Why this tool's week has no numbers (#234), or nil. A week whose usage
    /// was not saved and cannot be rebuilt reads as unknown, never as zero.
    public var unavailableReason: String?

    public init(tool: String, tokens: Int?, costUSD: String?, sessions: Int?, activeSeconds: Int?,
                unavailableReason: String? = nil) {
        self.tool = tool
        self.tokens = tokens
        self.costUSD = costUSD
        self.sessions = sessions
        self.activeSeconds = activeSeconds
        self.unavailableReason = unavailableReason
    }

    public var json: [String: Any] {
        ["tool": tool, "tokens": orNull(tokens), "costUSD": orNull(costUSD), "sessions": orNull(sessions),
         "activeSeconds": orNull(activeSeconds), "unavailableReason": orNull(unavailableReason)]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        tool = f.string("tool")
        tokens = f.optionalInt("tokens")
        costUSD = f.optionalString("costUSD")
        sessions = f.optionalInt("sessions")
        activeSeconds = f.optionalInt("activeSeconds")
        unavailableReason = f.optionalString("unavailableReason")
        if f.failed { return nil }
    }
}

public struct HistoryWeek: Equatable, Sendable {
    public var weekId: String
    public var weekStart: Date?
    public var tools: [HistoryToolRow]

    public init(weekId: String, weekStart: Date?, tools: [HistoryToolRow]) {
        self.weekId = weekId
        self.weekStart = weekStart
        self.tools = tools
    }

    public var json: [String: Any] { ["weekId": weekId, "weekStart": dateOrNull(weekStart), "tools": tools.map(\.json)] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        weekId = f.string("weekId")
        weekStart = f.optionalDate("weekStart")
        tools = f.objects("tools", HistoryToolRow.init(json:))
        if f.failed { return nil }
    }
}

public struct HistoryResult: VisualizerCLIResult, Equatable {
    public var weeks: [HistoryWeek]
    public var unavailableReason: String?

    public init(weeks: [HistoryWeek], unavailableReason: String?) {
        self.weeks = weeks
        self.unavailableReason = unavailableReason
    }

    public var json: [String: Any] { ["weeks": weeks.map(\.json), "unavailableReason": orNull(unavailableReason)] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        weeks = f.objects("weeks", HistoryWeek.init(json:))
        unavailableReason = f.optionalString("unavailableReason")
        if f.failed { return nil }
    }
}

// MARK: - Other Mac

public struct PeerStatus: VisualizerCLIResult, Equatable {
    public var enabled: Bool
    public var lanAddress: String
    public var tailscaleAddress: String
    public var activeAddress: String?
    /// Freshness or an actionable authorization/credential problem. New values
    /// are additive; clients must tolerate unknown connection states.
    public var connection: String
    public var machineName: String?
    public var lastError: String?
    /// Plain words for shared usage, or nil when it does not apply.
    public var usageSharing: String?
    /// Whether this Mac holds a key from the other Mac (never the key itself).
    public var outboundKeyStored: Bool
    /// Memory-only read result, never a fresh Keychain query or secret.
    public var outboundKeyReadStatus: String?
    public var outboundKeyProblem: String?
    /// This Mac's own Other Mac listener.
    public var sharing: ListenerStatus
    /// Valid keys with the peer scope.
    public var acceptedKeys: Int

    public init(enabled: Bool, lanAddress: String, tailscaleAddress: String, activeAddress: String?, connection: String,
                machineName: String?, lastError: String?, usageSharing: String?, outboundKeyStored: Bool,
                sharing: ListenerStatus, acceptedKeys: Int, outboundKeyReadStatus: String? = nil,
                outboundKeyProblem: String? = nil) {
        self.enabled = enabled
        self.lanAddress = lanAddress
        self.tailscaleAddress = tailscaleAddress
        self.activeAddress = activeAddress
        self.connection = connection
        self.machineName = machineName
        self.lastError = lastError
        self.usageSharing = usageSharing
        self.outboundKeyStored = outboundKeyStored
        self.outboundKeyReadStatus = outboundKeyReadStatus
        self.outboundKeyProblem = outboundKeyProblem
        self.sharing = sharing
        self.acceptedKeys = acceptedKeys
    }

    public var json: [String: Any] {
        ["enabled": enabled, "lanAddress": lanAddress, "tailscaleAddress": tailscaleAddress,
         "activeAddress": orNull(activeAddress), "connection": connection, "machineName": orNull(machineName),
         "lastError": orNull(lastError), "usageSharing": orNull(usageSharing), "outboundKeyStored": outboundKeyStored,
         "outboundKeyReadStatus": orNull(outboundKeyReadStatus), "outboundKeyProblem": orNull(outboundKeyProblem),
         "sharing": sharing.json, "acceptedKeys": acceptedKeys]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        enabled = f.bool("enabled")
        lanAddress = f.string("lanAddress")
        tailscaleAddress = f.string("tailscaleAddress")
        activeAddress = f.optionalString("activeAddress")
        connection = f.string("connection")
        machineName = f.optionalString("machineName")
        lastError = f.optionalString("lastError")
        usageSharing = f.optionalString("usageSharing")
        outboundKeyStored = f.bool("outboundKeyStored")
        outboundKeyReadStatus = f.optionalString("outboundKeyReadStatus")
        outboundKeyProblem = f.optionalString("outboundKeyProblem")
        let sharing = f.object("sharing", ListenerStatus.init(json:))
        acceptedKeys = f.int("acceptedKeys")
        guard !f.failed, let sharing else { return nil }
        self.sharing = sharing
    }
}

/// `peer address`: the addresses now saved.
public struct PeerAddressResult: VisualizerCLIResult, Equatable {
    public var lanAddress: String
    public var tailscaleAddress: String
    public var changed: Bool
    /// The added machine's id; absent (nil) for the first machine.
    public var machine: String?

    public init(lanAddress: String, tailscaleAddress: String, changed: Bool, machine: String? = nil) {
        self.lanAddress = lanAddress
        self.tailscaleAddress = tailscaleAddress
        self.changed = changed
        self.machine = machine
    }

    public var json: [String: Any] {
        var object: [String: Any] = ["lanAddress": lanAddress, "tailscaleAddress": tailscaleAddress, "changed": changed]
        if let machine { object["machine"] = machine }
        return object
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        lanAddress = f.string("lanAddress")
        tailscaleAddress = f.string("tailscaleAddress")
        changed = f.bool("changed")
        machine = f.optionalString("machine")
        if f.failed { return nil }
    }
}

/// `peer key set` / `peer key remove`: whether a key from the other Mac is
/// stored now. Never the key.
public struct PeerKeyResult: VisualizerCLIResult, Equatable {
    public var stored: Bool
    public var changed: Bool
    /// The added machine's id; absent (nil) for the first machine.
    public var machine: String?

    public init(stored: Bool, changed: Bool, machine: String? = nil) {
        self.stored = stored
        self.changed = changed
        self.machine = machine
    }

    public var json: [String: Any] {
        var object: [String: Any] = ["stored": stored, "changed": changed]
        if let machine { object["machine"] = machine }
        return object
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        stored = f.bool("stored")
        changed = f.bool("changed")
        machine = f.optionalString("machine")
        if f.failed { return nil }
    }
}

// MARK: - access log

public struct AccessLogEvent: Equatable, Sendable {
    public var time: Date
    /// `dashboard`, `peer` or `api`.
    public var listener: String
    /// `loopback`, `lan` or `tailscale`.
    public var network: String
    /// The client's numeric IP address.
    public var client: String
    public var route: String
    public var status: Int
    public var count: Int
    /// The key's NAME (never its secret), when a key was judged.
    public var key: String?
    /// An `AccessKeyOutcome` raw value.
    public var auth: String?

    public init(time: Date, listener: String, network: String, client: String, route: String, status: Int, count: Int,
                key: String?, auth: String?) {
        self.time = time
        self.listener = listener
        self.network = network
        self.client = client
        self.route = route
        self.status = status
        self.count = count
        self.key = key
        self.auth = auth
    }

    public var json: [String: Any] {
        ["time": dateOrNull(time), "listener": listener, "network": network, "client": client, "route": route,
         "status": status, "count": count, "key": orNull(key), "auth": orNull(auth)]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        time = f.date("time")
        listener = f.string("listener")
        network = f.string("network")
        client = f.string("client")
        route = f.string("route")
        status = f.int("status")
        count = f.int("count")
        key = f.optionalString("key")
        auth = f.optionalString("auth")
        if f.failed { return nil }
    }
}

public struct AccessLogResult: VisualizerCLIResult, Equatable {
    public var events: [AccessLogEvent]

    public init(events: [AccessLogEvent]) { self.events = events }

    public var json: [String: Any] { ["events": events.map(\.json)] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        events = f.objects("events", AccessLogEvent.init(json:))
        if f.failed { return nil }
    }
}

public struct AccessLogClearResult: VisualizerCLIResult, Equatable {
    public var cleared: Bool

    public init(cleared: Bool) { self.cleared = cleared }

    public var json: [String: Any] { ["cleared": cleared] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        cleared = f.bool("cleared")
        if f.failed { return nil }
    }
}

// MARK: - Blob World

public struct BlobCounts: Equatable, Sendable {
    public var working: Int
    public var available: Int
    public var idle: Int
    public var total: Int

    public init(working: Int, available: Int, idle: Int, total: Int) {
        self.working = working
        self.available = available
        self.idle = idle
        self.total = total
    }

    public var json: [String: Any] { ["working": working, "available": available, "idle": idle, "total": total] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        working = f.int("working")
        available = f.int("available")
        idle = f.int("idle")
        total = f.int("total")
        if f.failed { return nil }
    }
}

public struct BlobWorldStatus: VisualizerCLIResult, Equatable {
    public var enabled: Bool
    public var running: Bool
    public var port: Int
    public var url: String
    public var otherMacBlobs: Bool
    public var hideIdle: Bool
    public var hideNames: Bool
    /// Blob counts from the exported state, nil while it is unavailable.
    public var blobs: BlobCounts?
    public var failure: String?

    public init(enabled: Bool, running: Bool, port: Int, url: String, otherMacBlobs: Bool, hideIdle: Bool,
                hideNames: Bool, blobs: BlobCounts?, failure: String?) {
        self.enabled = enabled
        self.running = running
        self.port = port
        self.url = url
        self.otherMacBlobs = otherMacBlobs
        self.hideIdle = hideIdle
        self.hideNames = hideNames
        self.blobs = blobs
        self.failure = failure
    }

    public var json: [String: Any] {
        ["enabled": enabled, "running": running, "port": port, "url": url, "otherMacBlobs": otherMacBlobs,
         "hideIdle": hideIdle, "hideNames": hideNames, "blobs": orNull(blobs?.json), "failure": orNull(failure)]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        enabled = f.bool("enabled")
        running = f.bool("running")
        port = f.int("port")
        url = f.string("url")
        otherMacBlobs = f.bool("otherMacBlobs")
        hideIdle = f.bool("hideIdle")
        hideNames = f.bool("hideNames")
        blobs = f.optionalObject("blobs", BlobCounts.init(json:))
        failure = f.optionalString("failure")
        if f.failed { return nil }
    }
}

// MARK: - settings

/// One row of `settings list` / `settings get`: exactly
/// `SettingsCatalog.describe`, decoded.
public struct SettingRow: Equatable, Sendable {
    public var id: String
    public var page: String
    public var title: String
    public var description: String
    public var type: String
    public var allowed: [String]?
    public var defaultValue: SettingValue
    /// nil while the app is not running (the catalogue still answers).
    public var value: SettingValue?
    public var live: Bool

    public init(spec: SettingSpec, value: SettingValue?) {
        id = spec.id
        page = spec.page
        title = spec.title
        description = spec.description
        type = spec.kind.typeName
        allowed = spec.kind.allowed
        defaultValue = spec.defaultValue
        self.value = value
        live = true
    }

    public var json: [String: Any] {
        var row: [String: Any] = ["id": id, "page": page, "title": title, "description": description, "type": type,
                                  "default": defaultValue.json, "value": value?.json ?? NSNull(), "live": live]
        if let allowed { row["allowed"] = allowed }
        return row
    }

    /// `.some(nil)` for null or missing, `nil` for a value of the wrong type.
    static func settingValue(_ raw: Any?) -> SettingValue?? {
        guard let raw, !(raw is NSNull) else { return .some(nil) }
        if CLIFields.isBool(raw), let flag = raw as? Bool { return .some(SettingValue.bool(flag)) }
        if let text = raw as? String { return .some(SettingValue.string(text)) }
        if let list = raw as? [Any], let strings = list as? [String], strings.count == list.count {
            return .some(SettingValue.list(strings))
        }
        return nil
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        id = f.string("id")
        page = f.string("page")
        title = f.string("title")
        description = f.string("description")
        type = f.string("type")
        allowed = f.optionalStrings("allowed")
        live = f.bool("live")
        guard !f.failed,
              let parsedDefault = Self.settingValue(json["default"]), let defaultValue = parsedDefault,
              let parsedValue = Self.settingValue(json["value"]) else { return nil }
        self.defaultValue = defaultValue
        value = parsedValue
    }
}

public struct SettingsListResult: VisualizerCLIResult, Equatable {
    public var settings: [SettingRow]
    /// Set (false) only by the CLI when it answers from the compiled-in
    /// catalogue because the app is not running; the app leaves it out.
    public var appRunning: Bool?

    public init(settings: [SettingRow], appRunning: Bool? = nil) {
        self.settings = settings
        self.appRunning = appRunning
    }

    public var json: [String: Any] {
        var object: [String: Any] = ["settings": settings.map(\.json)]
        if let appRunning { object["appRunning"] = appRunning }
        return object
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        settings = f.objects("settings", SettingRow.init(json:))
        appRunning = f.optionalBool("appRunning")
        if f.failed { return nil }
    }
}

public struct SettingResult: VisualizerCLIResult, Equatable {
    public var setting: SettingRow

    public init(setting: SettingRow) { self.setting = setting }

    public var json: [String: Any] { ["setting": setting.json] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        guard let setting = f.object("setting", SettingRow.init(json:)), !f.failed else { return nil }
        self.setting = setting
    }
}

/// `settings set` and every shortcut that routes to it (`network …`, `peer on`).
public struct SettingChangeResult: VisualizerCLIResult, Equatable {
    public var setting: SettingRow
    /// False when the value was already set: setters are safe to repeat.
    public var changed: Bool
    public var warnings: [String]
    /// For network settings: the listeners after the change, with any closed
    /// reason, so "turned on but still closed: create a key first" is visible.
    public var listeners: [ListenerStatus]?

    public init(setting: SettingRow, changed: Bool, warnings: [String] = [], listeners: [ListenerStatus]? = nil) {
        self.setting = setting
        self.changed = changed
        self.warnings = warnings
        self.listeners = listeners
    }

    public var json: [String: Any] {
        ["setting": setting.json, "changed": changed, "warnings": warnings, "listeners": orNull(listeners?.map(\.json))]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        let setting = f.object("setting", SettingRow.init(json:))
        changed = f.bool("changed")
        warnings = f.strings("warnings")
        listeners = f.optionalObjects("listeners", ListenerStatus.init(json:))
        guard !f.failed, let setting else { return nil }
        self.setting = setting
    }
}

public struct SettingsResetResult: VisualizerCLIResult, Equatable {
    public var settings: [SettingRow]
    /// Ids whose value actually changed.
    public var changed: [String]

    public init(settings: [SettingRow], changed: [String]) {
        self.settings = settings
        self.changed = changed
    }

    public var json: [String: Any] { ["settings": settings.map(\.json), "changed": changed] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        settings = f.objects("settings", SettingRow.init(json:))
        changed = f.strings("changed")
        if f.failed { return nil }
    }
}

// MARK: - keys

public struct KeyRow: Equatable, Sendable {
    public var name: String
    public var scopes: [String]
    /// `active`, `expired` or `revoked`.
    public var state: String
    public var createdAt: Date
    public var expiresAt: Date?
    public var revokedAt: Date?
    public var lastUsedAt: Date?
    /// `loopback`, `lan` or `tailscale`.
    public var lastNetwork: String?
    /// `dashboard`, `peer` or `api`.
    public var lastListener: String?
    /// `generated` or `legacy`.
    public var origin: String

    public init(name: String, scopes: [String], state: String, createdAt: Date, expiresAt: Date?, revokedAt: Date?,
                lastUsedAt: Date?, lastNetwork: String?, lastListener: String?, origin: String) {
        self.name = name
        self.scopes = scopes
        self.state = state
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.revokedAt = revokedAt
        self.lastUsedAt = lastUsedAt
        self.lastNetwork = lastNetwork
        self.lastListener = lastListener
        self.origin = origin
    }

    /// The router's one way to list a key: never a secret, salt or hash.
    public init(_ summary: AccessKeySummary, now: Date = Date()) {
        self.init(name: summary.name, scopes: summary.scopes.map(\.rawValue), state: summary.state(at: now).rawValue,
                  createdAt: summary.createdAt, expiresAt: summary.expiresAt, revokedAt: summary.revokedAt,
                  lastUsedAt: summary.lastUsedAt, lastNetwork: summary.lastClientKind, lastListener: summary.lastListener,
                  origin: summary.origin.rawValue)
    }

    public var json: [String: Any] {
        ["name": name, "scopes": scopes, "state": state, "createdAt": dateOrNull(createdAt),
         "expiresAt": dateOrNull(expiresAt), "revokedAt": dateOrNull(revokedAt), "lastUsedAt": dateOrNull(lastUsedAt),
         "lastNetwork": orNull(lastNetwork), "lastListener": orNull(lastListener), "origin": origin]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        name = f.string("name")
        scopes = f.strings("scopes")
        state = f.string("state")
        createdAt = f.date("createdAt")
        expiresAt = f.optionalDate("expiresAt")
        revokedAt = f.optionalDate("revokedAt")
        lastUsedAt = f.optionalDate("lastUsedAt")
        lastNetwork = f.optionalString("lastNetwork")
        lastListener = f.optionalString("lastListener")
        origin = f.string("origin")
        if f.failed { return nil }
    }
}

public struct KeysResult: VisualizerCLIResult, Equatable {
    public var keys: [KeyRow]
    public var requireKeyOnThisMac: Bool
    /// Set when the key file could not be read and was set aside.
    public var recoveryNote: String?

    public init(keys: [KeyRow], requireKeyOnThisMac: Bool, recoveryNote: String?) {
        self.keys = keys
        self.requireKeyOnThisMac = requireKeyOnThisMac
        self.recoveryNote = recoveryNote
    }

    public var json: [String: Any] {
        ["keys": keys.map(\.json), "requireKeyOnThisMac": requireKeyOnThisMac, "recoveryNote": orNull(recoveryNote)]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        keys = f.objects("keys", KeyRow.init(json:))
        requireKeyOnThisMac = f.bool("requireKeyOnThisMac")
        recoveryNote = f.optionalString("recoveryNote")
        if f.failed { return nil }
    }
}

public struct DashboardURL: Equatable, Sendable {
    /// `lan` or `tailscale`.
    public var network: String
    /// An IP-literal URL (`http://100.101.102.103:8077/login`): a phone types
    /// it as shown, and the dashboard refuses names it cannot verify.
    public var url: String

    public init(network: String, url: String) {
        self.network = network
        self.url = url
    }

    public var json: [String: Any] { ["network": network, "url": url] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        network = f.string("network")
        url = f.string("url")
        if f.failed { return nil }
    }
}

public struct KeyCreatedDashboard: Equatable, Sendable {
    public var enabled: Bool
    public var urls: [DashboardURL]
    public var closedReasons: [String]
    public var nextSteps: [String]

    public init(enabled: Bool, urls: [DashboardURL], closedReasons: [String], nextSteps: [String]) {
        self.enabled = enabled
        self.urls = urls
        self.closedReasons = closedReasons
        self.nextSteps = nextSteps
    }

    public var json: [String: Any] {
        ["enabled": enabled, "urls": urls.map(\.json), "closedReasons": closedReasons, "nextSteps": nextSteps]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        enabled = f.bool("enabled")
        urls = f.objects("urls", DashboardURL.init(json:))
        closedReasons = f.strings("closedReasons")
        nextSteps = f.strings("nextSteps")
        if f.failed { return nil }
    }
}

public struct KeyCreatedPeer: Equatable, Sendable {
    public var nextSteps: [String]

    public init(nextSteps: [String]) { self.nextSteps = nextSteps }

    public var json: [String: Any] { ["nextSteps": nextSteps] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        nextSteps = f.strings("nextSteps")
        if f.failed { return nil }
    }
}

/// `keys create`: the ONE answer that carries a secret, shown once.
public struct KeyCreatedResult: VisualizerCLIResult, Equatable {
    public var key: KeyRow
    public var secret: String
    public var dashboard: KeyCreatedDashboard?
    public var peer: KeyCreatedPeer?

    public init(key: KeyRow, secret: String, dashboard: KeyCreatedDashboard?, peer: KeyCreatedPeer?) {
        self.key = key
        self.secret = secret
        self.dashboard = dashboard
        self.peer = peer
    }

    public var json: [String: Any] {
        ["key": key.json, "secret": secret, "dashboard": orNull(dashboard?.json), "peer": orNull(peer?.json)]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        let key = f.object("key", KeyRow.init(json:))
        secret = f.string("secret")
        dashboard = f.optionalObject("dashboard", KeyCreatedDashboard.init(json:))
        peer = f.optionalObject("peer", KeyCreatedPeer.init(json:))
        guard !f.failed, let key else { return nil }
        self.key = key
    }
}

/// `keys revoke` / `keys rename`: the key as it is now.
public struct KeyChangeResult: VisualizerCLIResult, Equatable {
    public var key: KeyRow
    /// False when nothing had to change: `keys revoke` of a key that was
    /// already revoked answers ok, so an agent can safely retry it.
    public var changed: Bool
    /// A plain-English word on what happened when it is not the obvious, such
    /// as "already revoked".
    public var note: String?

    public init(key: KeyRow, changed: Bool = true, note: String? = nil) {
        self.key = key
        self.changed = changed
        self.note = note
    }

    /// The answer to `keys revoke`, from the store's retry-safe revoke.
    public init(_ revocation: AccessKeyRevocation, now: Date = Date()) {
        self.init(key: KeyRow(revocation.summary, now: now), changed: revocation.changed,
                  note: revocation.changed ? nil : "already revoked")
    }

    public var json: [String: Any] { ["key": key.json, "changed": changed, "note": orNull(note)] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        guard let key = f.object("key", KeyRow.init(json:)) else { return nil }
        let changed = f.bool("changed")
        let note = f.optionalString("note")
        guard !f.failed else { return nil }
        self.key = key
        self.changed = changed
        self.note = note
    }
}

// MARK: - providers, budgets, names

/// #113: where a provider's browser sign-in stands, as Settings shows it.
/// Only Nous Portal has one; key-based rows carry no sign-in status.
public enum ProviderSignInStatus: String, Sendable, CaseIterable {
    /// A reading with the saved sign-in succeeded (Settings: Connected).
    case signedIn = "signed_in"
    /// A sign-in is saved and its first reading is running (Checking…).
    case checking
    /// A sign-in is saved but no reading has confirmed it yet: none ran, or
    /// the provider could not be reached (Not checked yet). Not a reason to
    /// sign in again.
    case notChecked = "not_checked"
    /// No sign-in is saved, or the provider said it is gone (Not connected).
    case signedOut = "signed_out"
    /// The sign-in could not be renewed (Sign-in expired).
    case expired

    /// The STATUS word `providers list` and `providers refresh` print.
    public var humanText: String {
        switch self {
        case .signedIn: return "connected"
        case .checking: return "checking"
        case .notChecked: return "signed in, not checked yet"
        case .signedOut: return "not connected"
        case .expired: return "sign-in expired"
        }
    }
}

public struct ProviderRow: Equatable, Sendable {
    /// `deepseek`, `openrouter`, `nous`, `glm` or `kimi`.
    public var id: String
    public var name: String
    /// Legacy flag, kept as it was for callers: a key or sign-in is saved (for
    /// GLM and Kimi, the limits connector is on) and is not known to be
    /// expired or signed out. It does NOT mean a reading confirmed it; for
    /// Nous Portal, `signIn` says whether one did (#113).
    public var connected: Bool
    /// `balance` or `limits`.
    public var kind: String
    public var balance: [CLIAmount]?
    public var limitsSummary: String?
    public var lastCheckedAt: Date?
    public var error: String?
    /// For a provider the CLI cannot connect (a browser sign-in), the step a
    /// person takes instead.
    public var signInCommand: String?
    /// A `ProviderSignInStatus` raw value for a browser sign-in (Nous
    /// Portal); nil for key-based rows. Kept as text so a newer value still
    /// decodes.
    public var signIn: String?

    public init(id: String, name: String, connected: Bool, kind: String, balance: [CLIAmount]?, limitsSummary: String?,
                lastCheckedAt: Date?, error: String?, signInCommand: String?, signIn: String? = nil) {
        self.id = id
        self.name = name
        self.connected = connected
        self.kind = kind
        self.balance = balance
        self.limitsSummary = limitsSummary
        self.lastCheckedAt = lastCheckedAt
        self.error = error
        self.signInCommand = signInCommand
        self.signIn = signIn
    }

    public var json: [String: Any] {
        ["id": id, "name": name, "connected": connected, "kind": kind, "balance": orNull(balance?.map(\.json)),
         "limitsSummary": orNull(limitsSummary), "lastCheckedAt": dateOrNull(lastCheckedAt), "error": orNull(error),
         "signInCommand": orNull(signInCommand), "signIn": orNull(signIn)]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        id = f.string("id")
        name = f.string("name")
        connected = f.bool("connected")
        kind = f.string("kind")
        balance = f.optionalObjects("balance", CLIAmount.init(json:))
        limitsSummary = f.optionalString("limitsSummary")
        lastCheckedAt = f.optionalDate("lastCheckedAt")
        error = f.optionalString("error")
        signInCommand = f.optionalString("signInCommand")
        signIn = f.optionalString("signIn")
        if f.failed { return nil }
    }

    /// The STATUS word the human table prints: the sign-in status when the
    /// row has one, otherwise the legacy flag.
    public var statusText: String {
        if let signIn {
            return ProviderSignInStatus(rawValue: signIn)?.humanText ?? signIn.replacingOccurrences(of: "_", with: " ")
        }
        return connected ? "connected" : "not connected"
    }
}

/// #113: the Nous Portal row of `providers list` / `providers refresh`, from
/// the same sign-in state Settings › Providers shows. Pure, so both systems
/// test it; the app maps its coordinator's state in.
public enum NousPortalProviderRow {
    /// The app's `NousPortalAccountCoordinator.SignInState`.
    public enum SignInState: Sendable {
        /// A sign-in file exists; no reading has confirmed it this launch.
        case unknown
        case signedOut
        case signedIn
        case expired
    }

    public static let expiredMessage = "The Nous sign-in has expired; sign in again."

    public static func status(_ state: SignInState, isRefreshing: Bool) -> ProviderSignInStatus {
        switch state {
        case .unknown: return isRefreshing ? .checking : .notChecked
        case .signedOut: return .signedOut
        case .signedIn: return .signedIn
        case .expired: return .expired
        }
    }

    /// `connected` keeps its old meaning (a sign-in is saved and not known to
    /// be gone), so an unconfirmed sign-in stays `true` there and is told
    /// apart only by `signIn`. The sign-in command appears only when a person
    /// must sign in: signed out or expired, never because a check has not
    /// finished or could not reach the provider.
    public static func row(state: SignInState, isRefreshing: Bool, balanceUSD: String?, lastCheckedAt: Date?,
                           message: String?, signInCommand: String) -> ProviderRow {
        let status = status(state, isRefreshing: isRefreshing)
        let saved = state == .unknown || state == .signedIn
        return ProviderRow(id: "nous", name: "Nous Portal", connected: saved, kind: "balance",
                           balance: balanceUSD.map { [CLIAmount(currency: "USD", total: $0)] },
                           limitsSummary: nil, lastCheckedAt: lastCheckedAt,
                           error: state == .expired ? expiredMessage : message,
                           // The sign-in is a browser device code: a person runs it.
                           signInCommand: saved ? nil : signInCommand,
                           signIn: status.rawValue)
    }
}

public struct ProviderActivityRow: Equatable, Sendable {
    public let tool: SessionProvider
    public let backend: ProviderDirectory.Backend
    public let sessions: Int

    init(_ observation: ProviderDirectory.Observation, sessions: Int) {
        tool = observation.tool
        backend = observation.backend
        self.sessions = sessions
    }

    public var json: [String: Any] {
        ["tool": tool.rawValue, "backend": backend.rawValue, "sessions": sessions]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        guard let tool = SessionProvider(rawValue: f.string("tool")),
              let backend = ProviderDirectory.Backend(rawValue: f.string("backend")) else { return nil }
        self.tool = tool
        self.backend = backend
        sessions = f.int("sessions")
        if f.failed || sessions <= 0 { return nil }
    }
}

public struct ProviderAccountRow: Equatable, Sendable {
    public let feature: ProviderDirectory.Feature
    public let source: ProviderDirectory.Source
    public let state: ProviderDirectory.State

    init(_ feature: ProviderDirectory.Feature, _ source: ProviderDirectory.Source, _ state: ProviderDirectory.State) {
        self.feature = feature
        self.source = source
        self.state = state
    }

    public var json: [String: Any] {
        ["feature": feature.rawValue, "source": source.rawValue, "state": state.rawValue]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        guard let feature = ProviderDirectory.Feature(rawValue: f.string("feature")),
              let source = ProviderDirectory.Source(rawValue: f.string("source")),
              let state = ProviderDirectory.State(rawValue: f.string("state")) else { return nil }
        self.init(feature, source, state)
    }
}

public struct ProviderDirectoryResult: VisualizerCLIResult, Equatable, Sendable {
    public let coverage: ProviderDirectory.Coverage
    public let activity: [ProviderActivityRow]
    public let accounts: [ProviderAccountRow]

    public init(coverage: ProviderDirectory.Coverage, observations: [ProviderDirectory.Observation],
                accounts: [ProviderAccountRow]) {
        self.coverage = coverage
        self.accounts = accounts
        var counts: [ProviderDirectory.Observation: Int] = [:]
        for observation in observations { counts[observation, default: 0] += 1 }
        activity = counts.map { ProviderActivityRow($0.key, sessions: $0.value) }.sorted {
            ($0.tool.rawValue, $0.backend.rawValue) < ($1.tool.rawValue, $1.backend.rawValue)
        }
    }

    public var json: [String: Any] {
        ["coverage": coverage.rawValue, "activity": activity.map(\.json), "accounts": accounts.map(\.json)]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        guard let coverage = ProviderDirectory.Coverage(rawValue: f.string("coverage")) else { return nil }
        self.coverage = coverage
        activity = f.objects("activity", ProviderActivityRow.init(json:))
        accounts = f.objects("accounts", ProviderAccountRow.init(json:))
        if f.failed { return nil }
    }
}

/// `providers list` and `providers refresh`.
public struct ProvidersResult: VisualizerCLIResult, Equatable {
    public var providers: [ProviderRow]

    public init(providers: [ProviderRow]) { self.providers = providers }

    public var json: [String: Any] { ["providers": providers.map(\.json)] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        providers = f.objects("providers", ProviderRow.init(json:))
        if f.failed { return nil }
    }
}

/// `providers key set` / `providers key remove`. Never the key.
public struct ProviderChangeResult: VisualizerCLIResult, Equatable {
    public var provider: ProviderRow
    public var changed: Bool

    public init(provider: ProviderRow, changed: Bool) {
        self.provider = provider
        self.changed = changed
    }

    public var json: [String: Any] { ["provider": provider.json, "changed": changed] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        let provider = f.object("provider", ProviderRow.init(json:))
        changed = f.bool("changed")
        guard !f.failed, let provider else { return nil }
        self.provider = provider
    }
}

public struct BudgetRow: Equatable, Sendable {
    public var route: String
    /// Decimal string, US dollars.
    public var monthlyLimitUSD: String
    public var spentThisMonthUSD: String?

    public init(route: String, monthlyLimitUSD: String, spentThisMonthUSD: String?) {
        self.route = route
        self.monthlyLimitUSD = monthlyLimitUSD
        self.spentThisMonthUSD = spentThisMonthUSD
    }

    public var json: [String: Any] {
        ["route": route, "monthlyLimitUSD": monthlyLimitUSD, "spentThisMonthUSD": orNull(spentThisMonthUSD)]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        route = f.string("route")
        monthlyLimitUSD = f.string("monthlyLimitUSD")
        spentThisMonthUSD = f.optionalString("spentThisMonthUSD")
        if f.failed { return nil }
    }
}

public struct BudgetsResult: VisualizerCLIResult, Equatable {
    public var budgets: [BudgetRow]

    public init(budgets: [BudgetRow]) { self.budgets = budgets }

    public var json: [String: Any] { ["budgets": budgets.map(\.json)] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        budgets = f.objects("budgets", BudgetRow.init(json:))
        if f.failed { return nil }
    }
}

/// `budgets set` / `budgets remove`: `budget` is nil once removed.
public struct BudgetChangeResult: VisualizerCLIResult, Equatable {
    public var route: String
    public var budget: BudgetRow?
    public var changed: Bool

    public init(route: String, budget: BudgetRow?, changed: Bool) {
        self.route = route
        self.budget = budget
        self.changed = changed
    }

    public var json: [String: Any] { ["route": route, "budget": orNull(budget?.json), "changed": changed] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        route = f.string("route")
        budget = f.optionalObject("budget", BudgetRow.init(json:))
        changed = f.bool("changed")
        if f.failed { return nil }
    }
}

public struct NameRow: Equatable, Sendable {
    public var host: String
    public var name: String

    public init(host: String, name: String) {
        self.host = host
        self.name = name
    }

    public var json: [String: Any] { ["host": host, "name": name] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        host = f.string("host")
        name = f.string("name")
        if f.failed { return nil }
    }
}

public struct NamesResult: VisualizerCLIResult, Equatable {
    public var names: [NameRow]

    public init(names: [NameRow]) { self.names = names }

    public var json: [String: Any] { ["names": names.map(\.json)] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        names = f.objects("names", NameRow.init(json:))
        if f.failed { return nil }
    }
}

public struct ProfileArchiveRow: Equatable, Sendable {
    public let name: String
    public let archived: Bool
    public let foundOnThisMac: Bool
    public init(name: String, archived: Bool, foundOnThisMac: Bool) { self.name = name; self.archived = archived; self.foundOnThisMac = foundOnThisMac }
    public var json: [String: Any] { ["name": name, "archived": archived, "foundOnThisMac": foundOnThisMac] }
    public init?(json: [String: Any]) {
        var fields = CLIFields(json)
        name = fields.string("name"); archived = fields.bool("archived"); foundOnThisMac = fields.bool("foundOnThisMac")
        if fields.failed { return nil }
    }
}
public struct ProfilesResult: VisualizerCLIResult, Equatable {
    public let profiles: [ProfileArchiveRow]
    public let changed: Bool
    public init(profiles: [ProfileArchiveRow], changed: Bool) { self.profiles = profiles; self.changed = changed }
    public var json: [String: Any] { ["profiles": profiles.map(\.json), "changed": changed] }
    public init?(json: [String: Any]) {
        var fields = CLIFields(json)
        profiles = fields.objects("profiles", ProfileArchiveRow.init(json:)); changed = fields.bool("changed")
        if fields.failed { return nil }
    }
}

/// `projects list` / `assign` / `unassign`: Hermes profile → project map,
/// profiles seen in the ledger and known project names.
public struct ProjectsResult: VisualizerCLIResult, Equatable {
    public var groups: [String: [String]] = [:]
    public var assignments: [String: String]
    public var profiles: [String]
    public var projects: [String]
    public var changed: Bool

    public init(assignments: [String: String], profiles: [String], projects: [String], changed: Bool, groups: [String: [String]] = [:]) {
        self.groups = groups
        self.assignments = assignments; self.profiles = profiles; self.projects = projects; self.changed = changed
    }

    public var json: [String: Any] {
        var result: [String: Any] = ["assignments": assignments, "profiles": profiles, "projects": projects, "changed": changed]
        result["groups"] = groups
        return result
    }

    public init?(json: [String: Any]) {
        guard let map = json["assignments"] as? [String: Any] else { return nil }
        var values: [String: String] = [:]
        for (key, value) in map { guard let text = value as? String else { return nil }; values[key] = text }
        assignments = values
        guard let groups = json["groups"] as? [String: [String]] else { return nil }
        self.groups = groups
        var f = CLIFields(json)
        profiles = f.strings("profiles")
        projects = f.strings("projects")
        changed = f.bool("changed")
        if f.failed { return nil }
    }
}

/// `names set` / `names remove`: `name` is nil once removed.
public struct NameChangeResult: VisualizerCLIResult, Equatable {
    public var host: String
    public var name: NameRow?
    public var changed: Bool

    public init(host: String, name: NameRow?, changed: Bool) {
        self.host = host
        self.name = name
        self.changed = changed
    }

    public var json: [String: Any] { ["host": host, "name": orNull(name?.json), "changed": changed] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        host = f.string("host")
        name = f.optionalObject("name", NameRow.init(json:))
        changed = f.bool("changed")
        if f.failed { return nil }
    }
}

// MARK: - parity (#192): machines, saved-key retry, Appearance Reset, model names

/// One row of `names models`: a model one of your own servers reported, with
/// the name and prices set for it here.
public struct SelfHostedModelRow: Equatable, Sendable {
    public var host: String
    public var model: String
    /// The name set for it, or nil when none was set.
    public var name: String?
    /// USD per million tokens: input, output, cache read, cache write. Empty
    /// is unpriced.
    public var prices: [String]
    /// `catalogue` (a published model name: its published price is used),
    /// `user` (prices typed here) or `none`.
    public var priceSource: String
    /// Tokens seen for it (nil for a model that is configured but not seen now).
    public var tokens: Int64?

    public init(host: String, model: String, name: String?, prices: [String], priceSource: String, tokens: Int64?) {
        self.host = host
        self.model = model
        self.name = name
        self.prices = prices
        self.priceSource = priceSource
        self.tokens = tokens
    }

    public var json: [String: Any] {
        ["host": host, "model": model, "name": orNull(name), "prices": prices, "priceSource": priceSource,
         "tokens": orNull(tokens)]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        host = f.string("host")
        model = f.string("model")
        name = f.optionalString("name")
        prices = f.strings("prices")
        priceSource = f.string("priceSource")
        tokens = f.optionalInt("tokens").map(Int64.init)
        if f.failed { return nil }
    }
}

/// One machine this Mac views: the first one (`id` = `first`) or an added one
/// (`m` and 12 hex digits).
public struct PeerMachineRow: Equatable, Sendable {
    public static let firstID = "first"

    public var id: String
    /// The name shown for it: the name given here, else the one a Linux
    /// collector reports, else a generic label.
    public var name: String
    /// The name given here (empty: none).
    public var localName: String
    public var enabled: Bool
    public var lanAddress: String
    public var tailscaleAddress: String
    /// Whether this Mac holds a key for it. Never the key.
    public var keyStored: Bool
    /// `ready`, `missing`, `approval_needed` or `unavailable`.
    public var keyStatus: String
    /// The same verdict as `peer status`, including a reachable machine
    /// that requires a key. Nil while this machine is off.
    public var connection: String?

    public init(id: String, name: String, localName: String, enabled: Bool, lanAddress: String, tailscaleAddress: String,
                keyStored: Bool, keyStatus: String, connection: String?) {
        self.id = id
        self.name = name
        self.localName = localName
        self.enabled = enabled
        self.lanAddress = lanAddress
        self.tailscaleAddress = tailscaleAddress
        self.keyStored = keyStored
        self.keyStatus = keyStatus
        self.connection = connection
    }

    public var json: [String: Any] {
        ["id": id, "name": name, "localName": localName, "enabled": enabled, "lanAddress": lanAddress,
         "tailscaleAddress": tailscaleAddress, "keyStored": keyStored, "keyStatus": keyStatus,
         "connection": orNull(connection)]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        id = f.string("id")
        name = f.string("name")
        localName = f.string("localName")
        enabled = f.bool("enabled")
        lanAddress = f.string("lanAddress")
        tailscaleAddress = f.string("tailscaleAddress")
        keyStored = f.bool("keyStored")
        keyStatus = f.string("keyStatus")
        connection = f.optionalString("connection")
        if f.failed { return nil }
    }
}

/// `peer machines` (list), `add`, `remove` and `set`: every machine now, and
/// the one the command was about.
public struct PeerMachinesResult: VisualizerCLIResult, Equatable {
    public var machines: [PeerMachineRow]
    public var changed: Bool
    /// The machine the command acted on (`add`: the new one); nil for a list
    /// and for a removal that left nothing to name.
    public var machine: String?

    public init(machines: [PeerMachineRow], changed: Bool, machine: String? = nil) {
        self.machines = machines
        self.changed = changed
        self.machine = machine
    }

    public var json: [String: Any] {
        ["machines": machines.map(\.json), "changed": changed, "machine": orNull(machine)]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        machines = f.objects("machines", PeerMachineRow.init(json:))
        changed = f.bool("changed")
        machine = f.optionalString("machine")
        if f.failed { return nil }
    }
}

/// `peer key retry`: the saved key read again. Never the key.
public struct PeerKeyRetryResult: VisualizerCLIResult, Equatable {
    /// The added machine's id, nil for the first machine.
    public var machine: String?
    public var stored: Bool
    /// `ready`, `missing`, `approval_needed` or `unavailable`.
    public var readStatus: String
    public var ready: Bool
    public var problem: String?

    public init(machine: String?, stored: Bool, readStatus: String, ready: Bool, problem: String?) {
        self.machine = machine
        self.stored = stored
        self.readStatus = readStatus
        self.ready = ready
        self.problem = problem
    }

    public var json: [String: Any] {
        ["machine": orNull(machine), "stored": stored, "readStatus": readStatus, "ready": ready, "problem": orNull(problem)]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        machine = f.optionalString("machine")
        stored = f.bool("stored")
        readStatus = f.string("readStatus")
        ready = f.bool("ready")
        problem = f.optionalString("problem")
        if f.failed { return nil }
    }
}

/// `display reset`: Appearance › Reset to defaults.
public struct DisplayResetResult: VisualizerCLIResult, Equatable {
    /// False when everything it covers was already at its default.
    public var changed: Bool

    public init(changed: Bool) { self.changed = changed }

    public var json: [String: Any] { ["changed": changed] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        changed = f.bool("changed")
        if f.failed { return nil }
    }
}

/// `dashboard open` (#200): Settings › Open in browser. `url` is this Mac's
/// own loopback address of the web dashboard, never a network address.
public struct DashboardOpenResult: VisualizerCLIResult, Equatable {
    /// True once macOS handed the address to the default browser.
    public var opened: Bool
    public var url: String

    public init(opened: Bool, url: String) {
        self.opened = opened
        self.url = url
    }

    public var json: [String: Any] { ["opened": opened, "url": url] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        opened = f.bool("opened")
        url = f.string("url")
        if f.failed { return nil }
    }
}

/// `names models` (list).
public struct ModelNamesResult: VisualizerCLIResult, Equatable {
    public var models: [SelfHostedModelRow]

    public init(models: [SelfHostedModelRow]) { self.models = models }

    public var json: [String: Any] { ["models": models.map(\.json)] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        models = f.objects("models", SelfHostedModelRow.init(json:))
        if f.failed { return nil }
    }
}

/// `names models set` / `remove`: `model` is nil once removed.
public struct ModelNameChangeResult: VisualizerCLIResult, Equatable {
    public var host: String
    public var modelID: String
    public var model: SelfHostedModelRow?
    public var changed: Bool

    public init(host: String, modelID: String, model: SelfHostedModelRow?, changed: Bool) {
        self.host = host
        self.modelID = modelID
        self.model = model
        self.changed = changed
    }

    public var json: [String: Any] {
        ["host": host, "modelID": modelID, "model": orNull(model?.json), "changed": changed]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        host = f.string("host")
        modelID = f.string("modelID")
        model = f.optionalObject("model", SelfHostedModelRow.init(json:))
        changed = f.bool("changed")
        if f.failed { return nil }
    }
}

// MARK: - backups and history

public struct BackupRow: Equatable, Sendable {
    /// The id `backups restore --id` takes.
    public var id: String
    public var createdAt: Date?
    public var sizeBytes: Int?

    public init(id: String, createdAt: Date?, sizeBytes: Int?) {
        self.id = id
        self.createdAt = createdAt
        self.sizeBytes = sizeBytes
    }

    public var json: [String: Any] { ["id": id, "createdAt": dateOrNull(createdAt), "sizeBytes": orNull(sizeBytes)] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        id = f.string("id")
        createdAt = f.optionalDate("createdAt")
        sizeBytes = f.optionalInt("sizeBytes")
        if f.failed { return nil }
    }
}

public struct BackupsResult: VisualizerCLIResult, Equatable {
    /// Newest first.
    public var backups: [BackupRow]

    public init(backups: [BackupRow]) { self.backups = backups }

    public var json: [String: Any] { ["backups": backups.map(\.json)] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        backups = f.objects("backups", BackupRow.init(json:))
        if f.failed { return nil }
    }
}

/// The APP's answer to `backups.create`: a file it wrote into a private
/// `visualizer-export-<UUID>` folder under the user's temp folder. The CLI
/// moves it where the person asked and deletes the folder, so the app never
/// needs permission for ~/Downloads or ~/Documents.
public struct BackupStagedResult: VisualizerCLIResult, Equatable {
    public static let stagingPrefix = "visualizer-export-"
    public var stagedPath: String
    public var fileName: String
    public var sizeBytes: Int

    public init(stagedPath: String, fileName: String, sizeBytes: Int) {
        self.stagedPath = stagedPath
        self.fileName = fileName
        self.sizeBytes = sizeBytes
    }

    public var json: [String: Any] { ["stagedPath": stagedPath, "fileName": fileName, "sizeBytes": sizeBytes] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        stagedPath = f.string("stagedPath")
        fileName = f.string("fileName")
        sizeBytes = f.int("sizeBytes")
        if f.failed { return nil }
    }
}

/// What `visualizer backups create` prints: where the file is now.
public struct BackupSavedResult: VisualizerCLIResult, Equatable {
    public var path: String
    public var sizeBytes: Int

    public init(path: String, sizeBytes: Int) {
        self.path = path
        self.sizeBytes = sizeBytes
    }

    public var json: [String: Any] { ["path": path, "sizeBytes": sizeBytes] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        path = f.string("path")
        sizeBytes = f.int("sizeBytes")
        if f.failed { return nil }
    }
}

/// `backups import`. `summary` holds plain counts and labels (strings,
/// integers or booleans only); `backup` is the safety backup made first.
public struct BackupImportResult: VisualizerCLIResult {
    /// The CLI copies the chosen file into a private folder with this prefix
    /// under the user's temp folder, and deletes it after the import.
    public static let stagingPrefix = "visualizer-import-"
    public var summary: [String: Any]
    public var backup: String?

    public init(summary: [String: Any], backup: String?) {
        self.summary = summary
        self.backup = backup
    }

    public var json: [String: Any] { ["summary": summary, "backup": orNull(backup)] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        summary = f.rawObject("summary")
        backup = f.optionalString("backup")
        let scalars = summary.values.allSatisfy { $0 is String || $0 is NSNumber }
        if f.failed || !scalars { return nil }
    }
}

/// `backups restore`. Running it again restores `safetyBackup` — the history
/// this restore replaced — which undoes it.
public struct BackupRestoreResult: VisualizerCLIResult, Equatable {
    public var restored: String
    public var safetyBackup: String?

    public init(restored: String, safetyBackup: String?) {
        self.restored = restored
        self.safetyBackup = safetyBackup
    }

    public var json: [String: Any] { ["restored": restored, "safetyBackup": orNull(safetyBackup)] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        restored = f.string("restored")
        safetyBackup = f.optionalString("safetyBackup")
        if f.failed { return nil }
    }
}

public struct HistoryClearResult: VisualizerCLIResult, Equatable {
    public var cleared: Bool
    /// The backup made before clearing.
    public var backup: String?

    public init(cleared: Bool, backup: String?) {
        self.cleared = cleared
        self.backup = backup
    }

    public var json: [String: Any] { ["cleared": cleared, "backup": orNull(backup)] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        cleared = f.bool("cleared")
        backup = f.optionalString("backup")
        if f.failed { return nil }
    }
}

/// `history recheck` (#205): what the full re-check of the peer usage file
/// found. Counts only, never a day or a value.
public struct HistoryRecheckResult: VisualizerCLIResult, Equatable {
    /// A comparison ran (false: the publication could not reach the usage
    /// history, or this cycle built the whole file without reuse anyway).
    public var checked: Bool
    /// Days and weeks compared.
    public var parts: Int
    /// Reused days or weeks whose rebuilt bytes differed (they were replaced).
    public var differingParts: Int
    /// The assembled file differed from a full rebuild (the rebuild is what
    /// was published, when `published`).
    public var documentDiffered: Bool
    /// The file shared with other machines now holds this re-check's bytes
    /// (written, or already equal). False: the usage history was not
    /// available or the publication failed; nothing new was shared.
    public var published: Bool
    /// Why nothing was compared when `checked` is false, else why the file
    /// could not be published when `published` is false, else null.
    public var reason: String?

    public init(checked: Bool, parts: Int, differingParts: Int, documentDiffered: Bool, published: Bool, reason: String?) {
        self.checked = checked
        self.parts = parts
        self.differingParts = differingParts
        self.documentDiffered = documentDiffered
        self.published = published
        self.reason = reason
    }

    public var json: [String: Any] {
        ["checked": checked, "parts": parts, "differingParts": differingParts, "documentDiffered": documentDiffered,
         "published": published, "reason": orNull(reason)]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        checked = f.bool("checked")
        parts = f.int("parts")
        differingParts = f.int("differingParts")
        documentDiffered = f.bool("documentDiffered")
        published = f.bool("published")
        reason = f.optionalString("reason")
        if f.failed { return nil }
    }
}

// MARK: - app

/// `cli status`, `cli install`, `cli remove` (#192): the `visualizer` link in
/// `~/.local/bin`. Paths are shown home-relative (`~/...`), or by the app's
/// name alone outside the home folder; a foreign file's target is never shown.
public struct CommandLineToolResult: VisualizerCLIResult, Equatable {
    /// Always `~/.local/bin/visualizer`.
    public var path: String
    /// `linked`, `other_copy`, `missing` or `foreign`.
    public var state: String
    /// The other copy of visualizer.app a link points to (`other_copy` only).
    public var otherCopy: String?
    /// The person removed the link; launch does not bring it back.
    public var removedByUser: Bool
    /// Whether `~/.local/bin` is on PATH: the CLI's own PATH when the CLI
    /// prints it, the login shell's when the app knows it; nil when unknown.
    public var onPath: Bool?
    /// What `install` or `remove` did (`CommandLineToolLink.Change` /
    /// `Removal` raw values); nil for `status`.
    public var change: String?
    public var message: String

    public init(path: String = CommandLineToolLink.displayPath, state: String, otherCopy: String? = nil,
                removedByUser: Bool, onPath: Bool?, change: String? = nil, message: String) {
        self.path = path
        self.state = state
        self.otherCopy = otherCopy
        self.removedByUser = removedByUser
        self.onPath = onPath
        self.change = change
        self.message = message
    }

    public var json: [String: Any] {
        ["path": path, "state": state, "otherCopy": orNull(otherCopy), "removedByUser": removedByUser,
         "onPath": orNull(onPath), "change": orNull(change), "message": message]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        path = f.string("path")
        state = f.string("state")
        otherCopy = f.optionalString("otherCopy")
        removedByUser = f.bool("removedByUser")
        onPath = f.optionalBool("onPath")
        change = f.optionalString("change")
        message = f.string("message")
        if f.failed { return nil }
    }
}

public struct QuitResult: VisualizerCLIResult, Equatable {
    public var quitting: Bool

    public init(quitting: Bool) { self.quitting = quitting }

    public var json: [String: Any] { ["quitting": quitting] }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        quitting = f.bool("quitting")
        if f.failed { return nil }
    }
}

public struct DoctorCheck: Equatable, Sendable {
    public static let areas = ["app", "cli", "listeners", "keys", "tailscale", "firewall", "gatekeeper",
                               "notifications", "local_network", "keychain", "sources"]
    public static let statuses = ["ok", "warning", "action_needed", "unknown", "not_running"]

    public var id: String
    public var area: String
    public var status: String
    public var summary: String
    /// The exact click a person must make, when only a person can fix it.
    public var humanStep: String?

    public init(id: String, area: String, status: String, summary: String, humanStep: String? = nil) {
        self.id = id
        self.area = area
        self.status = status
        self.summary = summary
        self.humanStep = humanStep
    }

    public var json: [String: Any] {
        ["id": id, "area": area, "status": status, "summary": summary, "humanStep": orNull(humanStep)]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        id = f.string("id")
        area = f.string("area")
        status = f.string("status")
        summary = f.string("summary")
        humanStep = f.optionalString("humanStep")
        if f.failed { return nil }
    }
}

/// `doctor`: the app answers its own checks (listeners, keys, notifications,
/// keychain, local network); the CLI adds what it can see without the app
/// (cli, tailscale, firewall, gatekeeper) and merges both.
public struct DoctorResult: VisualizerCLIResult, Equatable {
    public var checks: [DoctorCheck]
    /// Set by the CLI after merging.
    public var appRunning: Bool?

    public init(checks: [DoctorCheck], appRunning: Bool? = nil) {
        self.checks = checks
        self.appRunning = appRunning
    }

    public var json: [String: Any] {
        var object: [String: Any] = ["checks": checks.map(\.json)]
        if let appRunning { object["appRunning"] = appRunning }
        return object
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        checks = f.objects("checks", DoctorCheck.init(json:))
        appRunning = f.optionalBool("appRunning")
        if f.failed { return nil }
    }
}

/// `version`: the app answers `app`; the CLI adds `cli` and `appRunning`.
public struct VersionResult: VisualizerCLIResult, Equatable {
    public var cli: String?
    public var app: AppInfo?
    public var appRunning: Bool?

    public init(cli: String? = nil, app: AppInfo?, appRunning: Bool? = nil) {
        self.cli = cli
        self.app = app
        self.appRunning = appRunning
    }

    public var json: [String: Any] {
        var object: [String: Any] = ["app": orNull(app?.json)]
        if let cli { object["cli"] = cli }
        if let appRunning { object["appRunning"] = appRunning }
        return object
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        cli = f.optionalString("cli")
        app = f.optionalObject("app", AppInfo.init(json:))
        appRunning = f.optionalBool("appRunning")
        if f.failed { return nil }
    }
}

/// `launch` (CLI only).
public struct LaunchResult: VisualizerCLIResult, Equatable {
    public var alreadyRunning: Bool
    /// The `.app` that was opened, or nil when LaunchServices chose by bundle id.
    public var opened: String?
    /// `none` (already running), `bundle` (this CLI's own app), `app` (`--app`)
    /// or `bundle-id` (LaunchServices chose the copy).
    public var method: String
    /// Whether the app answered on the control socket before the CLI returned.
    public var running: Bool
    public var waited: Bool
    public var app: AppInfo?

    public init(alreadyRunning: Bool, opened: String?, method: String, running: Bool, waited: Bool, app: AppInfo?) {
        self.alreadyRunning = alreadyRunning
        self.opened = opened
        self.method = method
        self.running = running
        self.waited = waited
        self.app = app
    }

    public var json: [String: Any] {
        ["alreadyRunning": alreadyRunning, "opened": orNull(opened), "method": method, "running": running,
         "waited": waited, "app": orNull(app?.json)]
    }

    public init?(json: [String: Any]) {
        var f = CLIFields(json)
        alreadyRunning = f.bool("alreadyRunning")
        opened = f.optionalString("opened")
        method = f.string("method")
        running = f.bool("running")
        waited = f.bool("waited")
        app = f.optionalObject("app", AppInfo.init(json:))
        if f.failed { return nil }
    }
}

// MARK: - Registry

public enum VisualizerCLIResults {
    /// The struct the APP's router answers with, per routed command id. The
    /// CLI decodes with it; a test checks every routed id has one.
    public static func appResultType(for commandID: String) -> VisualizerCLIResult.Type? {
        switch commandID {
        case "status": return StatusResult.self
        case "sessions.list": return SessionsResult.self
        case "usage", "series", "pricing", "reports.list", "reports.show": return QueryDocumentResult.self
        case "limits": return LimitsResult.self
        case "balances": return BalancesResult.self
        case "history": return HistoryResult.self
        case "peer.status": return PeerStatus.self
        case "access-log.list": return AccessLogResult.self
        case "access-log.clear": return AccessLogClearResult.self
        case "blob-world.status": return BlobWorldStatus.self
        case "projects.list", "projects.assign", "projects.unassign", "projects.group.create", "projects.group.rename", "projects.group.add", "projects.group.remove", "projects.group.delete", "projects.group.list": return ProjectsResult.self
        case "profiles.list", "profiles.archive", "profiles.unarchive": return ProfilesResult.self
        case "settings.list": return SettingsListResult.self
        case "settings.get": return SettingResult.self
        case "settings.set": return SettingChangeResult.self
        case "settings.reset": return SettingsResetResult.self
        case "network.status": return NetworkStatusResult.self
        case "peer.address": return PeerAddressResult.self
        case "peer.key.set", "peer.key.remove": return PeerKeyResult.self
        case "peer.key.retry": return PeerKeyRetryResult.self
        case "peer.machines.list", "peer.machines.add", "peer.machines.remove", "peer.machines.set": return PeerMachinesResult.self
        case "display.reset": return DisplayResetResult.self
        case "dashboard.open": return DashboardOpenResult.self
        case "names.models.list": return ModelNamesResult.self
        case "names.models.set", "names.models.remove": return ModelNameChangeResult.self
        case "keys.list": return KeysResult.self
        case "keys.create": return KeyCreatedResult.self
        case "keys.revoke", "keys.rename": return KeyChangeResult.self
        case "providers.directory": return ProviderDirectoryResult.self
        case "providers.list", "providers.refresh": return ProvidersResult.self
        case "providers.key.set", "providers.key.remove": return ProviderChangeResult.self
        case "budgets.list": return BudgetsResult.self
        case "budgets.set", "budgets.remove": return BudgetChangeResult.self
        case "names.list": return NamesResult.self
        case "names.set", "names.remove": return NameChangeResult.self
        case "backups.list": return BackupsResult.self
        case "backups.create": return BackupStagedResult.self
        case "backups.import": return BackupImportResult.self
        case "backups.restore": return BackupRestoreResult.self
        case "history.clear": return HistoryClearResult.self
        case "history.recheck": return HistoryRecheckResult.self
        case "app.quit": return QuitResult.self
        case "app.doctor": return DoctorResult.self
        case "app.version": return VersionResult.self
        case "cli.status", "cli.install", "cli.remove": return CommandLineToolResult.self
        default: return nil
        }
    }

    /// What the CLI PRINTS for a command, where it differs from the app's
    /// answer (`backups create` prints where the file went; `launch` is the
    /// CLI's own).
    public static func outputType(for commandID: String) -> VisualizerCLIResult.Type? {
        switch commandID {
        case "backups.create": return BackupSavedResult.self
        case "app.launch": return LaunchResult.self
        default: return appResultType(for: commandID)
        }
    }
}
