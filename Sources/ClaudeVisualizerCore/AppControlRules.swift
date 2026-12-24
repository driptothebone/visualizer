#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

// The pure half of the app's control router (agent-cli lane). The router in
// the app reads app state and calls the owner of each setting; everything it
// decides without app state lives here, so the regression suite can check it
// without launching the app: which commands need `--yes`, how a CLI command
// becomes a read-only query, how the exported state becomes session rows,
// what a closed listener tells the person, and which staging folders the app
// may write to or read from.

// MARK: - Arguments

/// Reads the control request's arguments by the CLI's one rule: positional
/// arguments and valued options are strings, a bare flag is `true`, and a
/// repeatable option is an array of strings.
public enum AppControlArgs {
    public static func string(_ args: [String: Any], _ key: String) -> String? {
        args[key] as? String
    }

    /// True only for a real JSON `true`, never for "yes" or 1.
    public static func flag(_ args: [String: Any], _ key: String) -> Bool {
        guard let value = args[key], CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() else { return false }
        return value as? Bool ?? false
    }

    /// `sessions --other-machines` (or its older spelling `--other-mac`, #138):
    /// the control request may carry either key, so an older or newer CLI both
    /// reach the other machines' rows.
    public static func includesOtherMachines(_ args: [String: Any]) -> Bool {
        flag(args, "other-mac") || flag(args, "other-machines")
    }

    /// A repeatable option: an array of strings, or one string.
    public static func strings(_ args: [String: Any], _ key: String) -> [String] {
        if let list = args[key] as? [String] { return list }
        if let one = args[key] as? String { return [one] }
        return []
    }

    /// A whole number above zero, `fallback` when absent, never above `maximum`.
    public static func count(_ args: [String: Any], _ key: String, fallback: Int,
                             maximum: Int) -> Result<Int, ControlFailure> {
        guard let text = string(args, key) else { return .success(fallback) }
        guard let value = Int(text.trimmingCharacters(in: .whitespaces)), value > 0 else {
            return .failure(.usage("invalid_value", "--\(key) takes a whole number above zero; got \"\(text.prefix(40))\"."))
        }
        return .success(min(value, maximum))
    }
}

// MARK: - Confirmation

public enum AppControlGate {
    /// Whether a command deletes or replaces data: the table's destructive
    /// commands, and `settings reset --page`.
    public static func isDestructive(command: String, args: [String: Any]) -> Bool {
        if command == "settings.reset", args["page"] != nil { return true }
        return VisualizerCommands.all.contains { $0.id == command && $0.destructive }
    }

    /// The app checks again what the CLI already asked: a destructive command,
    /// and one that shares a secret or grants access, runs only with
    /// `confirmed: true`, whoever sent it.
    public static func confirmationFailure(command: String, args: [String: Any]) -> ControlFailure? {
        guard !AppControlArgs.flag(args, "confirmed") else { return nil }
        if sharesSecretOrGrantsAccess(command: command, args: args) {
            return sharesSecretRefusal(VisualizerCommands.displayName(of: command, args: args))
        }
        guard isDestructive(command: command, args: args) else { return nil }
        return .refused(ControlClientError.confirmationRequired,
                        "This command changes or deletes data. Run it again with --yes to confirm.")
    }

    // MARK: Secrets and access (#192)

    /// What a command that shares a secret or grants access says without
    /// `--yes`, in the CLI and in the app alike (exit 4).
    public static let sharesSecretSentence = "this shares a secret / grants access: check with the user first"

    public static func sharesSecretRefusal(_ name: String) -> ControlFailure {
        .refused(ControlClientError.confirmationRequired,
                 "\(name): \(sharesSecretSentence), then run it again with --yes.")
    }

    /// Network settings that open access to this Mac in ONE direction: the
    /// value that opens it (`on` serves more, `off` drops a key requirement).
    public static let accessOpeningSettings: [String: Bool] = [
        "network.dashboard": true,
        "network.dashboard.lan": true,
        "network.dashboard.tailscale": true,
        "network.other-mac": true,
        "network.other-mac.share-lan": true,
        "network.other-mac.share-tailscale": true,
        "network.blob-world": true,
        "network.blob-world.other-mac-blobs": true,
        "network.dashboard.lan-require-key": false,
        "network.dashboard.tailscale-require-key": false,
        "network.other-mac.lan-require-key": false,
        "network.other-mac.tailscale-require-key": false,
        "network.require-key-on-this-mac": false,
    ]

    /// Whether a command hands out or accepts a secret (`keys create`,
    /// `peer key set`, `providers key set`) or grants access (a network
    /// switch turned the way that opens it, a reset that may do so). These
    /// need `--yes` every time: never a typed confirmation, never a default.
    public static func sharesSecretOrGrantsAccess(command: String, args: [String: Any]) -> Bool {
        if VisualizerCommands.all.contains(where: { $0.id == command && $0.sharesSecret }) { return true }
        switch command {
        case "settings.set":
            guard let id = AppControlArgs.string(args, "id"), let opening = accessOpeningSettings[id],
                  let spec = SettingsCatalog.spec(id), let text = AppControlArgs.string(args, "value"),
                  case .success(.bool(let value)) = SettingsCatalog.parse(text, for: spec) else { return false }
            return value == opening
        case "settings.reset":
            if let page = AppControlArgs.string(args, "page") {
                // A page reset may put a key requirement back to its default.
                return page == "network"
            }
            guard let id = AppControlArgs.string(args, "id"), let opening = accessOpeningSettings[id],
                  let spec = SettingsCatalog.spec(id) else { return false }
            return spec.defaultValue == .bool(opening)
        default:
            return false
        }
    }

    public static func unknownCommand(_ command: String) -> ControlFailure {
        .usage("unknown_command", "visualizer does not know the command \"\(command.prefix(64))\". Update the CLI or the app so they match.")
    }
}

// MARK: - Open in browser (#200)

/// `dashboard open`: what Settings › Open in browser does. The button is
/// shown only while the web dashboard answers, so the command opens the page
/// only then, and otherwise says what to do. Opening it grants no access: it
/// is this Mac's own loopback page, the one the switch already serves.
public enum DashboardOpenRules {
    /// Why the dashboard cannot be opened now, or nil when it can.
    public static func refusal(enabled: Bool, reachable: Bool) -> ControlFailure? {
        if reachable { return nil }
        guard enabled else {
            return .refused("dashboard_off",
                            "The web dashboard is off, so there is nothing to open. Turn it on first: visualizer network dashboard on --yes")
        }
        return .unavailable("dashboard_not_ready",
                            "The web dashboard is on but not answering yet. See why with: visualizer network status")
    }

    /// macOS did not hand the address to a browser.
    public static let browserFailure = ControlFailure.failed("browser_not_opened",
                                                            "macOS did not open the web dashboard in a browser.")
}

// MARK: - Read-only queries

/// `usage`, `series`, `pricing`, `reports list` and `reports show`: the
/// read-only usage queries, asked in-app over the control socket.
public enum AppControlQuery {
    static let usageParameters = ["grain", "from", "to", "source", "group", "billing", "harness",
                                  "provider", "model", "quality", "page-size", "cursor"]
    static let seriesParameters = ["grain", "from", "to", "last", "group", "billing", "harness", "source"]
    static let reportParameters = ["page-size", "cursor"]

    /// The query parameters a command's arguments stand for, in the read-only
    /// CLI's own spelling (`page-size`, never camelCase).
    public static func parameters(for command: String, args: [String: Any]) -> [(String, String)] {
        let names: [String]
        switch command {
        case "usage": names = usageParameters
        case "series": names = seriesParameters
        case "reports.list": names = reportParameters
        default: names = []
        }
        var parameters: [(String, String)] = []
        for name in names {
            for value in AppControlArgs.strings(args, name) { parameters.append((name, value)) }
        }
        return parameters
    }

    public static func request(for command: String, args: [String: Any]) -> Result<ReadOnlyQueryRequest, ControlFailure> {
        let path: String
        switch command {
        case "usage": path = ReadOnlyRoute.usage.rawValue
        case "series": path = ReadOnlyRoute.usageSeries.rawValue
        case "pricing": path = ReadOnlyRoute.pricing.rawValue
        case "reports.list": path = ReadOnlyRoute.reports.rawValue
        case "reports.show":
            let token = AppControlArgs.string(args, "token") ?? ""
            guard ReadOnlyQueryRequestParser.isCursorShaped(token) else {
                return .failure(.usage("invalid_value", "reports show takes the opaque token that reports list printed."))
            }
            path = ReadOnlyRoute.reportDetail.rawValue + token
        default:
            return .failure(AppControlGate.unknownCommand(command))
        }
        do {
            return .success(try ReadOnlyQueryRequestParser.local(path: path, parameters: parameters(for: command, args: args)))
        } catch let error as ReadOnlyQueryError {
            return .failure(failure(for: error, status: error.httpStatus))
        } catch {
            return .failure(.usage("invalid_value", "The question could not be read."))
        }
    }

    /// A refusal in the CLI's exit codes: 400 is a usage error, 404 is not
    /// found, 503 and faults are unavailable, everything else refused.
    public static func failure(for error: ReadOnlyQueryError?, status: Int) -> ControlFailure {
        let code = error?.code ?? "query_failed"
        let detail = error?.detail.map { " (\($0))" } ?? ""
        switch status {
        case 400 where !(error?.validSources ?? []).isEmpty:
            // #192: what the retired HTTP API listed in `error.validSources`,
            // the CLI states too, so a script can retry with a real source.
            let valid = (error?.validSources ?? []).joined(separator: ", ")
            return ControlFailure(code: code, message: "The question was not accepted: \(code)\(detail).",
                                  exit: .usage, detail: ["validSources": "Valid sources: \(valid)"])
        case 400: return .usage(code, "The question was not accepted: \(code)\(detail).")
        case 404: return .notFound(code, "Nothing matches: \(code)\(detail).")
        case 403, 405, 409, 429: return .refused(code, "The question was refused: \(code)\(detail).")
        default: return .unavailable(code, "That answer is unavailable right now: \(code)\(detail).")
        }
    }

    /// The service's answer as the router's reply: the document unchanged,
    /// flagged partial (exit 5) when its answer or coverage is partial.
    public static func reply(_ response: ReadOnlyQueryResponse) -> ControlReply {
        guard response.error == nil, (200..<300).contains(response.status) else {
            return .failure(failure(for: response.error, status: response.status))
        }
        guard let document = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] else {
            return .failure(.failed("malformed_answer", "The answer could not be read."))
        }
        let result = QueryDocumentResult(document: document)
        return .ok(result.json, partial: result.isPartial)
    }

    /// `status`'s usage lines, from a `series --grain day --last 7` document:
    /// today is the last period, the seven days are every period summed.
    public static func usageSummaries(seriesDocument document: [String: Any]) -> (today: UsageSummary?, last7Days: UsageSummary?) {
        guard let periods = document["periods"] as? [String], let today = periods.last,
              let totals = document["totals"] as? [[String: Any]] else { return (nil, nil) }
        let partial = ((document["coverage"] as? [String: Any])?["state"] as? String) == ReadOnlyCoverageState.partial.rawValue
        func summary(_ points: [[String: Any]]) -> UsageSummary {
            var tokens = 0
            var micros: [String: Int] = [:]
            for point in points {
                tokens += ((point["tokens"] as? [String: Any])?["totalTokens"] as? NSNumber)?.intValue ?? 0
                let money = point["moneyMicrosByKind"] as? [String: Any] ?? [:]
                for (kind, key) in moneyKeys {
                    micros[key, default: 0] += (money[kind.rawValue] as? NSNumber)?.intValue ?? 0
                }
            }
            var dollars: [String: String] = [:]
            for (_, key) in moneyKeys { dollars[key] = AppControlMoney.usd(micros: Int64(micros[key] ?? 0)) }
            return UsageSummary(totalTokens: tokens, moneyUSDByKind: dollars, partial: partial)
        }
        let todayPoints = totals.filter { ($0["period"] as? String) == today }
        return (summary(todayPoints), summary(totals))
    }

    /// The money kinds `status` shows, keyed as `UsageSummary` spells them.
    static let moneyKeys: [(MoneyKind, String)] = [
        (.actualAPI, "actual_api"), (.estimatedAPI, "estimated_api"),
        (.subscriptionAPIEquivalent, "subscription_api_equivalent"),
    ]
}

// MARK: - Money

public enum AppControlMoney {
    /// "12.50" → 12_500_000. Dollars with at most two decimals, no sign.
    public static func micros(fromUSD text: String) -> Int64? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.range(of: #"^[0-9]{1,9}(\.[0-9]{1,2})?$"#, options: .regularExpression) != nil else { return nil }
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard let whole = Int64(parts[0]) else { return nil }
        var cents: Int64 = 0
        if parts.count == 2 {
            let fraction = parts[1].count == 1 ? parts[1] + "0" : parts[1]
            guard let value = Int64(fraction) else { return nil }
            cents = value
        }
        return whole * 1_000_000 + cents * 10_000
    }

    /// 12_500_000 → "12.50"; whole cents, rounded half up.
    public static func usd(micros: Int64) -> String {
        let negative = micros < 0
        let magnitude = negative ? -micros : micros
        let cents = (magnitude + 5_000) / 10_000
        let text = "\(cents / 100)." + String(format: "%02d", Int(cents % 100))
        return negative ? "-" + text : text
    }

    /// A decimal as the wire carries it ("7.88"), never a float.
    public static func decimalText(_ value: Decimal) -> String {
        NSDecimalNumber(decimal: value).description(withLocale: Locale(identifier: "en_US_POSIX"))
    }

    /// "$1,234.50" (as Settings shows spend) → "1234.50"; nil when it is not
    /// a plain dollar amount.
    public static func usd(fromDisplay text: String) -> String? {
        let cleaned = text.filter { !"$, \u{00A0}".contains($0) }
        guard cleaned.range(of: #"^-?[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil else { return nil }
        return cleaned
    }
}

// MARK: - Sessions

/// What the dashboard export leaves out, known only in the app's memory.
///
/// The export (`state.json`, also what the other Mac reads) carries at most
/// `DomainTiming.Peer.publishedSessionBudget` root sessions
/// (`ExternalStateRules.rosterForPublication`) and at most
/// `BlobWorldLiveBudget.limit` running children per session. A real
/// 300-agent fan-out read 100 agents, and a Mac with 80 sessions read 56,
/// without saying so. The exporter hands these totals along in its
/// didPublish notification (`userInfoKey`), and ONLY there: they are never
/// written to the export, the disk or the wire, and the type is not
/// `Encodable` so it cannot be.
public struct SessionExportTotals: Equatable, Sendable {
    /// The didPublish notification's userInfo key.
    public static let userInfoKey = "sessionTotals"

    /// Root sessions before the clamp, by `sessions`' state (working,
    /// available, idle, dead).
    public let rootSessions: [String: Int]
    /// Per root session id in the export: its running children before the
    /// live budget.
    public let runningChildren: [String: Int]

    public init(rootSessions: [String: Int], runningChildren: [String: Int]) {
        self.rootSessions = rootSessions
        self.runningChildren = runningChildren
    }

    /// From the exporter's two answers: every root session's export status
    /// before the clamp, and each published root's id with its running
    /// children before the budget.
    public init(rootStatuses: [String], published: [(id: String, runningChildren: Int)]) {
        var states: [String: Int] = [:]
        for status in rootStatuses { states[AppControlSessions.state(status), default: 0] += 1 }
        var running: [String: Int] = [:]
        for root in published { running[root.id] = max(running[root.id] ?? 0, root.runningChildren) }
        self.init(rootSessions: states, runningChildren: running)
    }

    /// The counts `sessions` reports: ended sessions only with `--all`.
    public func counts(includeEnded: Bool) -> SessionCounts {
        let total = rootSessions.filter { includeEnded || $0.key != "dead" }.values.reduce(0, +)
        return SessionCounts(working: rootSessions["working"] ?? 0, available: rootSessions["available"] ?? 0,
                             total: total)
    }
}

public enum AppControlSessions {
    /// One salt per app launch: a session's opaque id is stable while the app
    /// runs and says nothing about the transcript behind it.
    static let peerSalt = UUID().uuidString

    /// `working`, `available`, `dead` pass through; anything else is `idle`.
    public static func state(_ status: String?) -> String {
        switch status {
        case "working", "available", "dead": return status ?? "idle"
        default: return "idle"
        }
    }

    /// The most rows `sessions` prints. The counts always cover every
    /// session; past this many rows the answer is partial and says so.
    public static let rowLimit = 200
    /// Far above any export the app writes (a few MB with every fan-out);
    /// anything bigger is not the app's export.
    public static let maximumExportBytes = 64 * 1024 * 1024
    static let harnesses: Set<String> = ["claude", "codex", "hermes", "opencode", "antigravity"]
    /// One salt per app launch for this Mac's session ids, as for the other
    /// Mac's.
    static let localSalt = UUID().uuidString

    /// This Mac's sessions, read by the CLI's own bounded projection of the
    /// export. Per root session it keeps only: the project label by the web
    /// dashboard's rule (`DashboardSafeLabel`, else "Claude session" and the
    /// like), the tool, the state, how many of its children are running, the
    /// context use, the model label (`DashboardSafeLabel`) and two times. No
    /// path, no goal text, no id from the export: ids are hashed on this Mac.
    ///
    /// Unlike the web dashboard's projection (64 sessions, 64 children, 256
    /// rows) it refuses nothing for size: every child in the export counts,
    /// and every session in it is a row (`listed` caps what is printed). Nil
    /// only for an export that is not the app's shape: not a JSON object, a
    /// `sessions` or `children` value that is not a list of objects, or more
    /// than `maximumExportBytes`.
    ///
    /// The export itself is capped (`SessionExportTotals`). With the totals
    /// the app kept in memory, a row's `agents` is its full running count and
    /// `counts` covers every session; when the export left sessions out,
    /// `note` says how many are listed (the answer is then partial). Without
    /// them, both come from the rows.
    public static func rows(export data: Data, includeEnded: Bool, totals: SessionExportTotals? = nil)
        -> (observedAt: Date?, rows: [SessionRow], counts: SessionCounts, note: String?)? {
        guard data.count <= maximumExportBytes,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var sessions: [[String: Any]] = []
        if let value = root["sessions"], !(value is NSNull) {
            guard let list = value as? [[String: Any]] else { return nil }
            sessions = list
        }
        var rows: [SessionRow] = []
        for (index, session) in sessions.enumerated() {
            guard var row = row(session, index: index) else { return nil }
            if let id = session["id"] as? String, let running = totals?.runningChildren[id] {
                row.agents = max(row.agents, running)
            }
            if includeEnded || row.state != "dead" { rows.append(row) }
        }
        var counts = Self.counts(rows)
        // Totals from another publication than this export would describe
        // other sessions; they never count fewer than the rows themselves.
        if let full = totals?.counts(includeEnded: includeEnded), full.total >= rows.count,
           full.working >= counts.working, full.available >= counts.available {
            counts = full
        }
        return (timestamp(root["generatedAt"]), rows, counts, note(listed: rows.count, total: counts.total))
    }

    /// Why a list is shorter than its counts when this Mac's dashboard
    /// export left sessions out. Which ones it keeps is the export's choice
    /// (live ones first), not `sessions`', so the note says how many and why.
    static func note(listed: Int, total: Int) -> String? {
        guard total > listed else { return nil }
        return "Only \(listed) of \(total) sessions are listed (this Mac's dashboard export carries at most "
            + "\(DomainTiming.Peer.publishedSessionBudget) of its sessions); the counts cover all \(total)."
    }

    /// One root session. Nil when its `children` is not a list of objects.
    static func row(_ session: [String: Any], index: Int) -> SessionRow? {
        var running = 0
        if let value = session["children"], !(value is NSNull) {
            guard let children = value as? [[String: Any]] else { return nil }
            // Every child counts: no cap, and nothing about a child but its
            // state is read.
            for child in children where (child["status"] as? String) != "dead" { running += 1 }
        }
        let sourceID = (session["id"] as? String).flatMap { !$0.isEmpty && $0.utf8.count <= 4096 ? $0 : nil }
        let harness = (session["provider"] as? String).flatMap { harnesses.contains($0) ? $0 : nil } ?? "unknown"
        let fallback = ["claude": "Claude session", "codex": "Codex session", "hermes": "Hermes session",
                        "opencode": "OpenCode session", "antigravity": "Antigravity session"][harness] ?? "Session"
        let project = (session["displayName"] as? String).flatMap { DashboardSafeLabel.allows($0) ? $0 : nil } ?? fallback
        let fraction = (session["contextFraction"] as? NSNumber).flatMap { number -> Double? in
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let value = number.doubleValue
            return value.isFinite && (0...1).contains(value) ? value : nil
        }
        let stamps = session["timestamps"] as? [String: Any] ?? [:]
        return SessionRow(
            id: localOpaque(sourceID ?? "root:\(index)"), machine: "this-mac", harness: harness, project: project,
            state: state(session["status"] as? String), agents: running,
            contextPercent: fraction.map { ($0 * 1000).rounded() / 10 },
            model: (session["model"] as? String).map { DashboardSafeLabel.label($0, dimension: "model") },
            startedAt: timestamp(stamps["startedAt"]), lastActiveAt: timestamp(stamps["lastActiveAt"]))
    }

    /// An ISO time as the export writes it; anything else is no time.
    static func timestamp(_ value: Any?) -> Date? {
        guard let text = value as? String, text.utf8.count <= 40 else { return nil }
        return ControlDates.parse(text)
    }

    static func localOpaque(_ value: String) -> String {
        let digest = SHA256.hash(data: Data((localSalt + ":" + value).utf8))
        return "session-" + digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// Why an export could not be listed, in plain words. Size of a fan-out
    /// or of the session list is never the reason.
    public static func unreadableReason(export data: Data) -> String {
        data.count > maximumExportBytes
            ? "The dashboard export could not be read: it is larger than visualizer writes."
            : "The dashboard export could not be read: it is malformed."
    }

    /// What `sessions` prints: every row while there are at most `limit`;
    /// past that, `limit` rows chosen working first, then available, idle
    /// and ended (export order within each), printed in export order, with a
    /// note that makes the answer partial. `total` is how many sessions the
    /// counts cover (the rows, or more when the export left some out, which
    /// the note says too). Counts never come from this list.
    public static func listed(_ rows: [SessionRow], total: Int? = nil,
                              limit: Int = rowLimit) -> (rows: [SessionRow], note: String?) {
        let limit = max(1, limit)
        let total = max(total ?? rows.count, rows.count)
        guard rows.count > limit else { return (rows, note(listed: rows.count, total: total)) }
        let rank = ["working": 0, "available": 1, "idle": 2, "dead": 3]
        let kept = rows.indices
            .sorted { (rank[rows[$0].state] ?? 2, $0) < (rank[rows[$1].state] ?? 2, $1) }
            .prefix(limit)
            .sorted()
        return (kept.map { rows[$0] },
                "Only \(limit) of \(total) sessions are listed (working first, then available); the counts cover all \(total).")
    }

    /// Two sets of counts as one (this Mac's and the other Mac's).
    public static func counts(_ counts: SessionCounts, adding more: SessionCounts) -> SessionCounts {
        SessionCounts(working: counts.working + more.working, available: counts.available + more.available,
                      total: counts.total + more.total)
    }

    /// The other Mac's sessions for the CLI: every live one (the peer pane's
    /// display cap does not apply to an answer about counts), and with
    /// `includeEnded` the ended ones too, de-duplicated by id.
    public static func peerSessionsForCLI(_ sessions: [PeerSession], includeEnded: Bool) -> [PeerSession] {
        guard includeEnded else { return PeerRules.visibleSessions(sessions, cap: Int.max) }
        var seen = Set<String>()
        return sessions.filter { seen.insert($0.id).inserted }
    }

    /// The other Mac's own export is cut the same way this Mac's is (at most
    /// `publishedSessionBudget` sessions, at most `BlobWorldLiveBudget.limit`
    /// running agents per session). This Mac cannot see past that, so when
    /// the received list reaches either cap the answer says so — partial,
    /// never silently low.
    public static func peerCapNote(_ sessions: [PeerSession]) -> String? {
        let roots = Set(sessions.map(\.id)).count
        let busiest = sessions.map { ($0.children ?? []).filter { $0.status != "dead" }.count }.max() ?? 0
        guard roots >= DomainTiming.Peer.publishedSessionBudget || busiest >= BlobWorldLiveBudget.limit else { return nil }
        return "The other machine shares at most \(DomainTiming.Peer.publishedSessionBudget) of its sessions and "
            + "\(BlobWorldLiveBudget.limit) running agents per session, so its numbers may be higher than shown."
    }

    /// The other Mac's live sessions, labelled by its machine name and with
    /// ids hashed on this Mac, so nothing it exported is echoed verbatim.
    public static func peerRows(_ sessions: [PeerSession], machine: String, includeEnded: Bool) -> [SessionRow] {
        let label = DashboardSafeLabel.label(String(machine.prefix(64)), dimension: "machine")
        return sessions.compactMap { session in
            let status = state(session.status)
            guard includeEnded || status != "dead" else { return nil }
            let provider = session.provider.flatMap { AppControlSessions.harnesses.contains($0) ? $0 : nil } ?? "unknown"
            let fallback = ["claude": "Claude session", "codex": "Codex session", "hermes": "Hermes session",
                            "opencode": "OpenCode session", "antigravity": "Antigravity session"][provider] ?? "Session"
            let project = session.displayName.flatMap { DashboardSafeLabel.allows($0) ? $0 : nil } ?? fallback
            return SessionRow(
                id: opaque(session.id), machine: label, harness: provider, project: project, state: status,
                agents: (session.children ?? []).filter { $0.status != "dead" }.count,
                contextPercent: session.contextFraction.flatMap { $0.isFinite && (0...1).contains($0) ? ($0 * 1000).rounded() / 10 : nil },
                model: session.model.map { DashboardSafeLabel.label($0, dimension: "model") },
                startedAt: session.timestamps?.startedAt, lastActiveAt: session.timestamps?.lastActiveAt)
        }
    }

    static func opaque(_ value: String) -> String {
        let digest = SHA256.hash(data: Data((peerSalt + ":" + value).utf8))
        return "peer-" + digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    public static func counts(_ rows: [SessionRow]) -> SessionCounts {
        SessionCounts(working: rows.filter { $0.state == "working" }.count,
                      available: rows.filter { $0.state == "available" }.count,
                      total: rows.count)
    }

    /// Blob World's crowd, from the same export: working blobs, available
    /// blobs holding context, and the idle ones "Hide idle" leaves out
    /// (available with no context to show). Ended sessions are not blobs.
    public static func blobCounts(export data: Data) -> BlobCounts? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let sessions = root["sessions"] as? [[String: Any]] else { return nil }
        var working = 0
        var available = 0
        var idle = 0
        for session in sessions {
            let status = session["status"] as? String
            if status == "dead" { continue }
            let fraction = (session["contextFraction"] as? NSNumber)?.doubleValue ?? 0
            if status == "working" {
                working += 1
            } else if status == "available" && fraction > 0.02 {
                available += 1
            } else {
                idle += 1
            }
        }
        return BlobCounts(working: working, available: available, idle: idle, total: working + available + idle)
    }
}

// MARK: - Overview (alerts and recent events)

/// What `status` says of the app's Overview: the Alerts panel and the Recent
/// events feed. The app builds the rows with the SAME functions the dashboard
/// uses (`dashboardAlerts(for:)`, `SessionScanner.recentSessionEvents`); this
/// only projects them for the CLI. A project label passes the web dashboard's
/// rule (`DashboardSafeLabel`, else "Claude session" and the like), and a
/// message that fails the same value check (an absolute or home path, a tool's
/// home folder, a key prefix) is replaced by `hiddenMessage`. Plain words and
/// relative names pass, as they do in the dashboard's own panel, which this
/// same user can read anyway.
public enum AppControlOverview {
    /// The most recent events `status` lists (the app keeps fewer today).
    public static let maximumEvents = 20
    /// Said instead of a message that could name a private file or command.
    public static let hiddenMessage = "Details hidden: they may name a private file or command."

    /// A session's project label, by the rule `sessions` uses.
    public static func projectLabel(_ raw: String?, provider: String?) -> String {
        if let raw, DashboardSafeLabel.allows(raw) { return raw }
        return ["claude": "Claude session", "codex": "Codex session", "hermes": "Hermes session",
                "opencode": "OpenCode session", "antigravity": "Antigravity session"][provider ?? ""] ?? "Session"
    }

    static func safeMessage(_ message: String) -> String {
        DashboardSafeLabel.allows(message) ? message : hiddenMessage
    }

    static func providerID(_ raw: String?) -> String? {
        guard let raw = raw?.lowercased(), !raw.isEmpty else { return nil }
        return AppControlSessions.harnesses.contains(raw) ? raw : DashboardSafeLabel.label(raw, dimension: "provider")
    }

    /// One alert. `critical` is the dashboard's red; anything else (orange)
    /// is a warning. An account-level alert (a rate limit) has no project.
    public static func alert(critical: Bool, sessionName: String, provider: String?, accountLevel: Bool,
                             message: String) -> OverviewAlert {
        let provider = providerID(provider)
        return OverviewAlert(severity: critical ? "critical" : "warning",
                             project: accountLevel ? nil : projectLabel(sessionName, provider: provider),
                             provider: provider, message: safeMessage(message))
    }

    /// The feed, newest first, at most `maximumEvents`. The app keeps it
    /// oldest first (the dashboard reverses it the same way).
    public static func recentEvents(_ events: [RecentSessionEvent]) -> [OverviewEvent] {
        // Newest first; a tie keeps the later entry first, as the panel does.
        let newestFirst = events.enumerated().sorted {
            $0.element.timestamp != $1.element.timestamp ? $0.element.timestamp > $1.element.timestamp : $0.offset > $1.offset
        }.map(\.element)
        return newestFirst.prefix(maximumEvents).map { event in
            let provider = providerID(event.provider) ?? "unknown"
            let finished = event.message == "available"
            let kind = finished ? "finished" : (event.color == "gold" ? "accomplished" : "event")
            return OverviewEvent(time: event.timestamp, kind: kind, provider: provider,
                                 project: projectLabel(event.sessionName, provider: provider),
                                 message: finished ? "finished and ready" : safeMessage(event.message))
        }
    }
}

// MARK: - Limits and balances

public enum AppControlLiveRows {
    public static func limits(_ snapshot: ReadOnlyLiveSnapshot) -> [LimitRow] {
        snapshot.capacity.map { state in
            LimitRow(provider: state.provider, window: state.window, usedPercent: state.usedPercent.map(Double.init),
                     resetsAt: state.resetsAt.flatMap(ControlDates.parse), freshness: state.freshness,
                     observedAt: state.observedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) })
        }
    }

    public static func balances(_ snapshot: ReadOnlyLiveSnapshot) -> [BalanceRow] {
        snapshot.balances.compactMap { row in
            guard let provider = row["provider"] as? String,
                  let amounts = row["amounts"] as? [[String: String]] else { return nil }
            return BalanceRow(provider: provider,
                              amounts: amounts.compactMap { amount in
                                  guard let currency = amount["currency"], let total = amount["total"] else { return nil }
                                  return CLIAmount(currency: currency, total: total)
                              },
                              observedAt: (row["observedAt"] as? String).flatMap(ControlDates.parse))
        }
    }
}

// MARK: - Listeners

public enum AppControlListeners {
    public static func reach(_ status: ListenerNetworkStatus) -> NetworkReach {
        NetworkReach(network: status.network.rawValue, wanted: status.wanted, open: status.open,
                     addresses: status.addresses, closedReason: status.closedReason?.rawValue)
    }

    public static func title(_ name: String) -> String {
        switch name {
        case "dashboard": return "The web dashboard"
        case "otherMac": return "Other machines sharing"
        case "blobWorld": return "Blob World"
        default: return name
        }
    }

    public static func networkTitle(_ network: String) -> String {
        switch network {
        case "lan": return "the local network"
        case "tailscale": return "Tailscale"
        default: return network
        }
    }

    /// One plain sentence per thing the person asked for that is not
    /// happening: a listener that is on but not running, or a network that is
    /// switched on but closed (with the reason in words).
    public static func warnings(_ listeners: [ListenerStatus]) -> [String] {
        var warnings: [String] = []
        // A listener that is off says nothing: its network switches only
        // matter once it is on.
        for listener in listeners where listener.enabled {
            if !listener.running {
                warnings.append("\(title(listener.name)) is on but not running" + (listener.failure.map { ": \($0)" } ?? "."))
                continue
            }
            for network in listener.networks where network.wanted && !network.open {
                let reason = network.closedReason.flatMap(ListenerClosedReason.init(rawValue:))
                warnings.append("\(title(listener.name)) is closed on \(networkTitle(network.network)): "
                                + (reason?.message ?? "it is not listening there."))
            }
        }
        return warnings
    }

    /// Turning on "Require a key from this Mac too" while a scope has no key
    /// shuts this Mac's own clients out of that listener; say so.
    public static let keyStoreUnusableWarning = "This copy of visualizer cannot use the key list (another copy owns it, "
        + "or it is not private), so its network access stays closed and keys can only be changed in the copy that owns the list."

    /// When this copy cannot use the key list, the warning says that rather
    /// than asking for keys that may already exist in the copy that owns it.
    public static func requireKeyWarnings(missing scopes: [AccessKeyScope], storeAvailable: Bool = true) -> [String] {
        guard storeAvailable else { return [keyStoreUnusableWarning] }
        return scopes.map { scope in
            switch scope {
            case .dashboard:
                return "No key has the dashboard scope, so a browser on this Mac now needs one too. "
                    + AccessKeyHints.create(scope: scope.rawValue)
            case .peer:
                return "No key has the peer scope, so this Mac's own Other machines reads are now refused. "
                    + AccessKeyHints.create(scope: scope.rawValue)
            }
        }
    }

    /// What `keys create --scope dashboard` says next, phone first.
    public static func dashboardGuide(enabled: Bool, urls: [ListenerURL], networks: [NetworkReach]) -> KeyCreatedDashboard {
        let shown = urls.map { DashboardURL(network: $0.network.rawValue, url: $0.url.absoluteString + "login") }
        var closed: [String] = []
        var steps: [String] = []
        if !enabled {
            closed.append("The web dashboard is off.")
            steps.append("Turn it on: visualizer network dashboard on")
        }
        let wanted = networks.filter(\.wanted)
        for network in wanted where !network.open {
            let reason = network.closedReason.flatMap(ListenerClosedReason.init(rawValue:))
            if enabled || reason != .listenerOff {
                closed.append("\(networkTitle(network.network).capitalizedFirst): \(reason?.message ?? "not listening.")")
            }
            if reason == .noAddress {
                steps.append(network.network == "tailscale"
                             ? "Start Tailscale on this Mac and sign in; the address appears within a few seconds."
                             : "Join the local network on this Mac; the address appears within a few seconds.")
            }
        }
        if wanted.isEmpty {
            steps.append("Open it to your phone: visualizer network dashboard tailscale on (or lan for the local network). Traffic on the local network is unencrypted HTTP.")
        }
        if !shown.isEmpty {
            steps.append("On the phone, open one of the addresses above and enter the secret once; the browser stays signed in.")
        } else {
            steps.append("Then check the address with: visualizer network status")
        }
        return KeyCreatedDashboard(enabled: enabled, urls: shown, closedReasons: closed, nextSteps: steps)
    }

    /// What `keys create --scope peer` says next: the other Mac sends this
    /// key, this Mac checks it. An older Mac (1.3.26 or earlier) has one
    /// shared token for both directions, so the same secret is saved on both.
    public static func peerGuide(sharingOn: Bool) -> KeyCreatedPeer {
        var steps = [
            "On the Mac that will view this one, save this secret as the key from this Mac: pbpaste | visualizer peer key set (or Settings › Connections › Other machines › Key created on that machine).",
        ]
        if !sharingOn {
            steps.append("Let other machines reach this one: visualizer network other-machines tailscale on (or lan).")
        }
        steps.append("Between two Macs on this version, each Mac creates its own peer key for the other: one key per direction.")
        steps.append("If the viewing Mac runs visualizer 1.3.26 or older, paste this same secret as its Shared access token, and save it on this Mac too with: visualizer peer key set. That one key then works both ways.")
        return KeyCreatedPeer(nextSteps: steps)
    }
}

extension String {
    fileprivate var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

// MARK: - Doctor

/// The app's own doctor checks (`VisualizerDoctor.appAreas`, plus the
/// local-network approval). It never touches the Keychain: the Keychain line
/// reads what the launch-time migration already recorded.
public enum AppControlDoctor {
    public static func listenerChecks(_ listeners: [ListenerStatus]) -> [DoctorCheck] {
        listeners.map { listener in
            let id = "listeners.\(listener.name)"
            let name = AppControlListeners.title(listener.name)
            if !listener.enabled {
                return DoctorCheck(id: id, area: "listeners", status: "ok", summary: "\(name) is off.")
            }
            if !listener.running {
                return DoctorCheck(id: id, area: "listeners", status: "action_needed",
                                   summary: "\(name) is on but not running" + (listener.failure.map { ": \($0)" } ?? "."),
                                   humanStep: "Quit and reopen visualizer. If it keeps failing, another app may be using port \(listener.port).")
            }
            let closed = AppControlListeners.warnings([listener])
            if !closed.isEmpty {
                // Closed for want of a key: the step is the one private-file form.
                let wantsKey = listener.networks.contains { $0.wanted && !$0.open && $0.closedReason == "no_key" }
                let step = wantsKey ? VisualizerCLIRender.keyScope(forListener: listener.name).map {
                    AccessKeyHints.create(scope: $0)
                } : nil
                return DoctorCheck(id: id, area: "listeners", status: "warning", summary: closed.joined(separator: " "),
                                   humanStep: step)
            }
            let open = listener.networks.filter(\.open).map { AppControlListeners.networkTitle($0.network) }
            let reach = open.isEmpty ? "this Mac only" : "this Mac and " + open.joined(separator: " and ")
            return DoctorCheck(id: id, area: "listeners", status: "ok", summary: "\(name) is running (\(reach)).")
        }
    }

    /// `storeAvailable` false: the list cannot be used in this copy (another
    /// copy owns it, or it is not private), so creating keys would fail too;
    /// the step says how to get the list back instead.
    public static func keysCheck(_ counts: KeyCounts, recoveryNote: String?, storeAvailable: Bool = true) -> DoctorCheck {
        if let recoveryNote {
            guard storeAvailable else {
                let step = recoveryNote == AccessKeyStore.anotherOwnerNote
                    ? "Quit the other copy of visualizer, then quit and reopen this one."
                    : "Make visualizer's data folder and its access-keys files private to you again (or remove a damaged access-keys.lock), then quit and reopen visualizer."
                return DoctorCheck(id: "keys.file", area: "keys", status: "action_needed", summary: recoveryNote, humanStep: step)
            }
            return DoctorCheck(id: "keys.file", area: "keys", status: "action_needed", summary: recoveryNote,
                               humanStep: AccessKeyHints.create(
                                   scope: "SCOPE", lead: "Create new keys and give them to your devices again"))
        }
        let summary = "Valid keys: \(counts.dashboard) web dashboard, \(counts.peer) Other machines."
        if counts.requireKeyOnThisMac {
            let missing = [(counts.dashboard, "dashboard"), (counts.peer, "peer")]
                .filter { $0.0 == 0 }.map(\.1)
            if !missing.isEmpty {
                return DoctorCheck(id: "keys.count", area: "keys", status: "warning",
                                   summary: summary + " A key is required on this Mac too, and no key has the scope \(missing.joined(separator: ", ")).",
                                   humanStep: AccessKeyHints.create(scope: missing[0]))
            }
        }
        return DoctorCheck(id: "keys.count", area: "keys", status: "ok", summary: summary)
    }

    /// `status` is the notification permission as macOS reports it:
    /// authorized, provisional, ephemeral, denied, notDetermined or unknown.
    public static func notificationsCheck(_ status: String) -> DoctorCheck {
        switch status {
        case "authorized", "provisional", "ephemeral":
            return DoctorCheck(id: "notifications.permission", area: "notifications", status: "ok",
                               summary: "macOS lets visualizer show notifications.")
        case "denied":
            return DoctorCheck(id: "notifications.permission", area: "notifications", status: "action_needed",
                               summary: "Notifications are turned off for visualizer.",
                               humanStep: "Open System Settings › Notifications › visualizer and turn on Allow notifications.")
        case "notDetermined":
            return DoctorCheck(id: "notifications.permission", area: "notifications", status: "action_needed",
                               summary: "macOS has not asked about notifications yet.",
                               humanStep: "When macOS asks whether visualizer may send notifications, click Allow.")
        default:
            return DoctorCheck(id: "notifications.permission", area: "notifications", status: "unknown",
                               summary: "The notification permission could not be read.",
                               humanStep: "Check System Settings › Notifications › visualizer.")
        }
    }

    /// Said when nothing the app has read shows a waiting approval, but a
    /// provider key's Keychain read has not happened yet in this run.
    public static let keychainUnknownSummary = "Unknown: the app cannot tell whether macOS is waiting for a Keychain approval without reading the Keychain."
    public static let keychainUnknownStep = "If a balance key needs approval, approve visualizer for that item in Keychain Access. Open the provider in Settings › Providers and click Retry next to Saved key."

    /// `pendingImports` are the old tokens whose one-time import is waiting
    /// for a Keychain read the owner has not allowed yet.
    /// `providerKeyReadsKnown` is true only when no provider key's Keychain
    /// read can still be waiting: no DeepSeek or OpenRouter key is saved, or
    /// each saved one was already read in this run. Otherwise "nothing is
    /// waiting" is not known, and the check says so (`unknown`) instead of
    /// claiming it.
    /// Use only the last read status of each machine. A saved key can be
    /// unreadable even when the machine allows keyless access. Report all
    /// affected areas without exposing any machine names or account labels.
    public static func keychainCheck(pendingImports: [String], machineKeys: [PeerCredentialRecovery.Status],
                                     providerKeyReadsKnown: Bool, refusedProviders: [String] = []) -> DoctorCheck {
        var problems: [String] = []
        var steps: [String] = []
        if machineKeys.contains(.approvalNeeded) || machineKeys.contains(.unavailable) {
            if machineKeys.contains(.approvalNeeded) {
                problems.append("A saved machine key needs Keychain approval.")
            }
            if machineKeys.contains(.unavailable) {
                problems.append("A saved machine key could not be read.")
            }
            steps.append("Open Settings › Connections, select the machine by name and follow Keychain help. Then click Retry saved key.")
        }
        if !refusedProviders.isEmpty {
            let names = refusedProviders.joined(separator: " and ")
            problems.append("Could not read saved balance keys for \(names).")
            steps.append("In Settings › Providers, open the affected provider. Check its item in Keychain Access, then click Retry next to Saved key.")
        }
        if !pendingImports.isEmpty {
            let names = pendingImports.map { $0 == "peer" ? "the old shared token for other machines" : "the web dashboard token" }
            problems.append("Could not import \(names.joined(separator: " and ")) from the Keychain.")
            steps.append("Approve visualizer for the old item in Keychain Access, then quit and reopen visualizer to retry the import.")
        }
        if !problems.isEmpty {
            return DoctorCheck(id: "keychain.access", area: "keychain", status: "action_needed",
                               summary: problems.joined(separator: " "), humanStep: steps.joined(separator: " "))
        }
        guard providerKeyReadsKnown else {
            return DoctorCheck(id: "keychain.access", area: "keychain", status: "unknown",
                               summary: keychainUnknownSummary, humanStep: keychainUnknownStep)
        }
        return DoctorCheck(id: "keychain.access", area: "keychain", status: "ok",
                           summary: "No Keychain approval is waiting.")
    }

    /// macOS gives no way to read this approval; the step is stated instead.
    public static let localNetworkCheck = DoctorCheck(
        id: "local_network.approval", area: "local_network", status: "unknown",
        summary: "macOS asks once before visualizer may reach another machine on your local network; that answer cannot be read.",
        humanStep: "If macOS asks whether visualizer may find devices on your local network, click Allow (System Settings › Privacy & Security › Local Network).")

    /// #194: which Claude Code and Codex folders the app reads. Kinds and
    /// counts only, never a path or a folder name.
    public static func sourcesChecks(_ registry: SourceRegistry) -> [DoctorCheck] {
        SourceRegistry.t3Kinds.map { sourcesCheck(registry, kind: $0) }
    }

    static func sourcesCheck(_ registry: SourceRegistry, kind: SourceRegistry.Kind) -> DoctorCheck {
        // This file never spells a tool's home folder (the release privacy
        // scan); the kind is told apart from Codex instead.
        let tool = kind == .codex ? "Codex" : "Claude Code"
        let variable = kind == .codex ? "CODEX_HOME" : "CLAUDE_CONFIG_DIR"
        let primary: String
        switch registry.primary(kind).provenance {
        case .userSetting: primary = "the folder chosen in Settings"
        case .environment: primary = "the folder \(variable) names"
        default: primary = "its standard folder"
        }
        let id = "sources.\(kind.rawValue)"
        let t3 = registry.t3Sources(kind).count
        guard t3 > 0 else {
            return DoctorCheck(id: id, area: "sources", status: "ok", summary: "\(tool): reading \(primary).")
        }
        let folders = t3 == 1 ? "1 T3 Code folder" : "\(t3) T3 Code folders"
        return DoctorCheck(id: id, area: "sources", status: "ok",
                           summary: "\(tool): reading \(primary) and \(folders) (read only, each call counted once).")
    }
}

// MARK: - Backups

public enum AppControlBackups {
    /// The automatic backups Clear, Restore and Import make, newest first in
    /// the same order Restore picks from (creation time, then name).
    public static func list(at root: URL) -> [BackupRow] {
        let folder = root.appendingPathComponent("backups", isDirectory: true)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .creationDateKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys) else {
            return []
        }
        let rows: [(row: BackupRow, created: Date)] = entries.compactMap { entry in
            guard entry.lastPathComponent.hasPrefix("usage-"),
                  let values = try? entry.resourceValues(forKeys: Set(keys)),
                  values.isDirectory == true, values.isSymbolicLink != true else { return nil }
            let created = values.creationDate
            return (BackupRow(id: entry.lastPathComponent, createdAt: created, sizeBytes: size(of: entry)),
                    created ?? .distantPast)
        }
        return rows.sorted {
            $0.created == $1.created ? $0.row.id > $1.row.id : $0.created > $1.created
        }.map(\.row)
    }

    /// Which backup `backups restore [--id ID]` restores, from `list(at:)`'s
    /// rows (newest first): always the newest. `--id` only guards a retry: an
    /// id that is not the newest is refused (`backup_not_newest`, exit 4)
    /// with the newest id named, and an id no backup has is not found
    /// (`backup_not_found`, exit 6). Checked before anything is restored.
    public static func restoreTarget(id: String?, backups: [BackupRow]) -> Result<BackupRow, ControlFailure> {
        guard let newest = backups.first else {
            return .failure(.notFound("backup_not_found", "There is no automatic backup to restore yet."))
        }
        guard let id, id != newest.id else { return .success(newest) }
        guard backups.contains(where: { $0.id == id }) else {
            return .failure(.notFound("backup_not_found", "There is no backup \"\(id.prefix(80))\". See: visualizer backups list"))
        }
        return .failure(.refused("backup_not_newest",
                                 "\(id) is not the newest backup (\(newest.id)); only the newest can be restored. Nothing was restored."))
    }

    static func size(of folder: URL) -> Int? {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys)) else { return nil }
        var total = 0
        for case let url as URL in walker {
            guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
            if values.isSymbolicLink == true { walker.skipDescendants(); continue }
            if values.isRegularFile == true { total += values.fileSize ?? 0 }
        }
        return total
    }
}

// MARK: - Staging folders

/// The private folders backups travel through, under the user's temp folder:
/// the app writes an export into `visualizer-export-<UUID>` and the CLI moves
/// it out; the CLI copies an import into `visualizer-import-<UUID>` and the
/// app reads it. The app never writes to or reads from anywhere else on the
/// CLI's behalf, so it needs no access to Downloads or Documents.
public enum AppControlStaging {
    /// An export the CLI never collected is deleted after an hour.
    public static let exportMaximumAge: TimeInterval = 60 * 60
    static let namePattern = #"^visualizer-(export|import)-[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$"#

    static func realPath(_ url: URL) -> String? {
        guard let resolved = realpath(url.path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Named like a staging folder of this kind, directly inside the staging
    /// root, a real folder (not a link), this user's, and private (0700).
    public static func isStagingFolder(_ folder: URL, prefix: String, stagingRoot: URL) -> Bool {
        let name = folder.lastPathComponent
        guard name.hasPrefix(prefix), name.range(of: namePattern, options: .regularExpression) != nil,
              let parent = realPath(folder.deletingLastPathComponent()), let root = realPath(stagingRoot),
              parent == root else { return false }
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
              info.st_mode & 0o777 == 0o700 else { return false }
        return true
    }

    public enum StagingError: Error, Equatable { case unavailable }

    /// Download checks every ancestor with lstat. Keep the physical spelling
    /// of the system temp root for both export and later cleanup.
    private static func exportFolder(in root: URL, named name: String) -> URL {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        return URL(fileURLWithPath: SecureDirectory.expandingSystemAliases(folder), isDirectory: true)
    }

    /// A fresh private export folder.
    public static func makeExportFolder(in root: URL) throws -> URL {
        let folder = exportFolder(in: root, named: BackupStagedResult.stagingPrefix + UUID().uuidString)
        guard realPath(root) == folder.deletingLastPathComponent().path else { throw StagingError.unavailable }
        guard mkdir(folder.path, 0o700) == 0 else { throw StagingError.unavailable }
        guard chmod(folder.path, 0o700) == 0,
              isStagingFolder(folder, prefix: BackupStagedResult.stagingPrefix, stagingRoot: root) else {
            try? FileManager.default.removeItem(at: folder)
            throw StagingError.unavailable
        }
        return folder
    }

    /// Export folders older than an hour that the CLI never collected.
    public static func staleExportFolders(in root: URL, now: Date = Date()) -> [URL] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        return names.filter { $0.hasPrefix(BackupStagedResult.stagingPrefix) }.compactMap { name in
            let folder = exportFolder(in: root, named: name)
            guard isStagingFolder(folder, prefix: BackupStagedResult.stagingPrefix, stagingRoot: root) else { return nil }
            var info = stat()
            guard lstat(folder.path, &info) == 0 else { return nil }
            let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
            return now.timeIntervalSince(modified) > exportMaximumAge ? folder : nil
        }
    }

    @discardableResult
    public static func removeStaleExportFolders(in root: URL, now: Date = Date()) -> Int {
        var removed = 0
        for folder in staleExportFolders(in: root, now: now) where (try? FileManager.default.removeItem(at: folder)) != nil {
            removed += 1
        }
        return removed
    }

    /// The file `backups import` may read: a regular, single-link file of this
    /// user's inside a `visualizer-import-<UUID>` staging folder. Anything
    /// else — another folder, a link, a path that climbs out — is nil.
    public static func importFile(_ path: String, stagingRoot: URL) -> URL? {
        guard path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return nil }
        let file = URL(fileURLWithPath: path).standardizedFileURL
        guard isStagingFolder(file.deletingLastPathComponent(), prefix: BackupImportResult.stagingPrefix,
                              stagingRoot: stagingRoot) else { return nil }
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_nlink == 1 else { return nil }
        return file
    }
}
