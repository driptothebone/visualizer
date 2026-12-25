import Foundation

/// Human output and help for the `visualizer` CLI. Every renderer reads the
/// typed result structs, never raw dictionaries, so the text a person sees
/// and the JSON an agent reads come from one decoded answer.
public enum VisualizerCLIRender {
    public struct Style {
        public var now: Date
        public var timeZone: TimeZone

        public init(now: Date, timeZone: TimeZone) {
            self.now = now
            self.timeZone = timeZone
        }
    }

    // MARK: - Dispatch

    /// The readable answer for one command, or nil when the answer does not
    /// decode as its typed result (the caller then shows the raw JSON).
    public static func human(commandID: String, result: [String: Any], style: Style) -> String? {
        switch commandID {
        case "status": return StatusResult(json: result).map { status($0, style) }
        case "sessions.list": return SessionsResult(json: result).map { sessions($0, style) }
        case "usage", "series", "pricing", "reports.list", "reports.show":
            return QueryDocumentResult(json: result).map { prettyJSON($0.document) }
        case "limits": return LimitsResult(json: result).map { limits($0.limits, style) }
        case "balances": return BalancesResult(json: result).map { balances($0.balances, style) }
        case "history": return HistoryResult(json: result).map { history($0, style) }
        case "peer.status": return PeerStatus(json: result).map { peer($0, style) }
        case "access-log.list": return AccessLogResult(json: result).map { accessLog($0, style) }
        case "access-log.clear":
            return AccessLogClearResult(json: result).map { $0.cleared ? "Access log cleared." : "The access log was already empty." }
        case "blob-world.status": return BlobWorldStatus(json: result).map { blobWorld($0) }
        case "profiles.list", "profiles.archive", "profiles.unarchive":
            return ProfilesResult(json: result).map { table(["PROFILE", "ARCHIVED", "FOLDER"], $0.profiles.map { [$0.name, $0.archived ? "yes" : "no", $0.foundOnThisMac ? "found" : "not found on this Mac — archive?"] }) }
        case "settings.list": return SettingsListResult(json: result).map { settingsList($0, style) }
        case "settings.get": return SettingResult(json: result).map { settingDetail($0.setting) }
        case "settings.set": return SettingChangeResult(json: result).map { settingChange($0) }
        case "settings.reset": return SettingsResetResult(json: result).map { settingsReset($0) }
        case "network.status": return NetworkStatusResult(json: result).map { network($0) }
        case "peer.address": return PeerAddressResult(json: result).map { peerAddress($0) }
        case "peer.key.set", "peer.key.remove": return PeerKeyResult(json: result).map { peerKey($0) }
        case "peer.key.retry": return PeerKeyRetryResult(json: result).map { peerKeyRetry($0) }
        case "peer.machines.list", "peer.machines.add", "peer.machines.remove", "peer.machines.set":
            return PeerMachinesResult(json: result).map { peerMachines($0) }
        case "display.reset": return DisplayResetResult(json: result).map { displayReset($0) }
        case "dashboard.open": return DashboardOpenResult(json: result).map { dashboardOpen($0) }
        case "names.models.list": return ModelNamesResult(json: result).map { modelNames($0.models) }
        case "names.models.set", "names.models.remove": return ModelNameChangeResult(json: result).map { modelNameChange($0) }
        case "keys.list": return KeysResult(json: result).map { keys($0, style) }
        case "keys.create": return KeyCreatedResult(json: result).map { keyCreated($0, style) }
        case "keys.revoke":
            return KeyChangeResult(json: result).map {
                $0.changed ? keyChange($0.key, style) : "\"\($0.key.name)\" was already revoked. Nothing changed."
            }
        case "keys.rename":
            return KeyChangeResult(json: result).map { "Renamed. The key is now \"\($0.key.name)\" (\($0.key.scopes.joined(separator: ", ")), \($0.key.state))." }
        case "providers.directory": return ProviderDirectoryResult(json: result).map(providerDirectory)
        case "providers.list": return ProvidersResult(json: result).map { providers($0.providers, style) }
        case "providers.refresh":
            return ProvidersResult(json: result).map { providers($0.providers, style) + "\n" + providersRefreshNote }
        case "providers.key.set", "providers.key.remove": return ProviderChangeResult(json: result).map { providerChange($0) }
        case "budgets.list": return BudgetsResult(json: result).map { budgets($0.budgets) }
        case "budgets.set", "budgets.remove": return BudgetChangeResult(json: result).map { budgetChange($0) }
        case "names.list": return NamesResult(json: result).map { names($0.names) }
        case "projects.list", "projects.assign", "projects.unassign", "projects.group.create", "projects.group.rename", "projects.group.add", "projects.group.remove", "projects.group.delete", "projects.group.list": return ProjectsResult(json: result).map { projects($0) }
        case "names.set", "names.remove": return NameChangeResult(json: result).map { nameChange($0) }
        case "backups.list": return BackupsResult(json: result).map { backups($0.backups, style) }
        case "backups.create":
            return BackupSavedResult(json: result).map { "Saved \($0.path) (\(bytes($0.sizeBytes)))." }
        case "backups.import": return BackupImportResult(json: result).map { backupImport($0) }
        case "backups.restore": return BackupRestoreResult(json: result).map { backupRestore($0) }
        case "history.clear": return HistoryClearResult(json: result).map { historyClear($0) }
        case "history.recheck": return HistoryRecheckResult(json: result).map { historyRecheck($0) }
        case "app.quit": return QuitResult(json: result).map { $0.quitting ? "visualizer is quitting." : "visualizer did not quit." }
        case "app.doctor": return DoctorResult(json: result).map { doctor($0, style) }
        case "app.version": return VersionResult(json: result).map { version($0, style) }
        case "app.launch": return LaunchResult(json: result).map { launch($0, style) }
        case "cli.status", "cli.install", "cli.remove": return CommandLineToolResult(json: result).map { commandLineTool($0) }
        default: return nil
        }
    }

    // MARK: - Small formats

    public static func prettyJSON(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object,
                                                     options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    static func time(_ date: Date?, _ style: Style) -> String {
        guard let date else { return "—" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = style.timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    static func ago(_ date: Date?, _ style: Style) -> String {
        guard let date else { return "never" }
        let seconds = Int(style.now.timeIntervalSince(date))
        if seconds < 0 { return time(date, style) }
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(seconds / 60) min ago" }
        if seconds < 86_400 { return "\(seconds / 3600) h ago" }
        return "\(seconds / 86_400) d ago"
    }

    static func grouped(_ number: Int) -> String {
        let digits = String(abs(number))
        var result = ""
        for (index, character) in digits.reversed().enumerated() {
            if index > 0 && index % 3 == 0 { result.append(",") }
            result.append(character)
        }
        return (number < 0 ? "-" : "") + String(result.reversed())
    }

    static func bytes(_ count: Int) -> String {
        let units = ["bytes", "KB", "MB", "GB", "TB"]
        var value = Double(count)
        var unit = 0
        while value >= 1000 && unit < units.count - 1 {
            value /= 1000
            unit += 1
        }
        return unit == 0 ? "\(count) bytes" : String(format: "%.1f %@", value, units[unit])
    }

    static func percent(_ value: Double?) -> String {
        guard let value else { return "—" }
        return String(format: "%.0f%%", value)
    }

    static func onOff(_ flag: Bool) -> String { flag ? "on" : "off" }

    /// Aligned columns, two spaces apart, no trailing spaces.
    static func table(_ header: [String], _ rows: [[String]]) -> String {
        let all = [header] + rows
        let widths = header.indices.map { column in all.map { $0.indices.contains(column) ? $0[column].count : 0 }.max() ?? 0 }
        return all.map { row in
            row.enumerated().map { column, cell in
                column == row.count - 1 ? cell : cell.padding(toLength: widths[column], withPad: " ", startingAt: 0)
            }.joined(separator: "  ").trimmingCharacters(in: .whitespaces)
        }.joined(separator: "\n")
    }

    static func amounts(_ amounts: [CLIAmount]) -> String {
        amounts.isEmpty ? "unavailable" : amounts.map { "\($0.total) \($0.currency)" }.joined(separator: " + ")
    }

    public static func providerName(_ id: String) -> String {
        switch id {
        case "deepseek": return "DeepSeek"
        case "openrouter": return "OpenRouter"
        case "nous": return "Nous Portal"
        case "glm": return "GLM"
        case "kimi": return "Kimi"
        default: return id
        }
    }

    /// `claude` → Claude; unknown providers keep their own spelling.
    static func limitProvider(_ id: String) -> String {
        switch id {
        case "claude": return "Claude"
        case "codex": return "Codex"
        default: return providerName(id)
        }
    }

    /// The window labels the dashboard uses ("5-hour", "Weekly").
    static func limitWindow(_ window: String) -> String {
        switch window {
        case "five_hour": return "5-hour"
        case "weekly": return "weekly"
        case "fable_weekly": return "Fable · weekly"
        default: return window.replacingOccurrences(of: "_", with: " ")
        }
    }

    static func listenerName(_ name: String) -> String {
        switch name {
        case "dashboard": return "Web dashboard"
        case "otherMac": return "Other machines"
        case "blobWorld": return "Blob World"
        default: return name
        }
    }

    static func networkName(_ network: String) -> String {
        switch network {
        case "lan": return "Local network"
        case "tailscale": return "Tailscale"
        case "loopback": return LocalMachineWording.adapt("This Mac")
        default: return network
        }
    }

    /// Plain words for a listener's closed reason.
    public static func closedReason(_ code: String) -> String {
        switch code {
        case "no_key": return "create a key first"
        case "no_address": return LocalMachineWording.adapt("this Mac has no address on that network")
        case "switch_off": return "switched off"
        case "listener_off": return "the listener is off"
        case "bind_failed": return "the port could not be opened"
        case "key_store_unavailable": return "the key list cannot be used here (not private, or another copy of visualizer owns it)"
        default: return code
        }
    }

    static func keyScope(forListener name: String) -> String? {
        switch name {
        case "dashboard": return AccessKeyScope.dashboard.rawValue
        case "otherMac": return AccessKeyScope.peer.rawValue
        default: return nil
        }
    }

    static func listenerSummary(_ listener: ListenerStatus) -> String {
        var text = "\(listenerName(listener.name)) \(onOff(listener.enabled))"
        if listener.enabled && !listener.running { text += " (not running\(listener.failure.map { ": \($0)" } ?? ""))" }
        let closed = listener.networks.filter { $0.wanted && !$0.open }
        for network in closed {
            text += " (\(networkName(network.network)) closed: \(closedReason(network.closedReason ?? "listener_off")))"
        }
        return text
    }

    // MARK: - Read commands

    static func usageLine(_ summary: UsageSummary?, reason: String?) -> String {
        guard let summary else { return "unavailable" + (reason.map { " (\($0))" } ?? "") }
        let labels = [("actual_api", "actual API"), ("estimated_api", "estimated API"),
                      ("subscription_api_equivalent", "subscription API equivalent")]
        var parts = ["\(grouped(summary.totalTokens)) tokens"]
        for (key, label) in labels {
            if let amount = summary.moneyUSDByKind[key] { parts.append("\(label) $\(amount)") }
        }
        return parts.joined(separator: " · ") + (summary.partial ? " (partial)" : "")
    }

    static func status(_ status: StatusResult, _ style: Style) -> String {
        var lines = ["visualizer \(status.app.version) (build \(status.app.build))"]
        if let sessions = status.sessions {
            lines.append("Sessions:    \(sessions.working) working · \(sessions.available) available · \(sessions.total) total")
            if let note = status.sessionsNote { lines.append("             \(note)") }
        } else {
            lines.append("Sessions:    unavailable" + (status.sessionsUnavailableReason.map { " (\($0))" } ?? ""))
        }
        let limitText = status.limits.map {
            "\(limitProvider($0.provider)) \(limitWindow($0.window)) \($0.usedPercent == nil ? "unavailable" : percent($0.usedPercent))"
                + ($0.freshness == "stale" ? " (stale)" : "")
        }
        lines.append("Limits:      " + (limitText.isEmpty ? "none reported" : limitText.joined(separator: " · ")))
        let balanceText = status.balances.map { "\(providerName($0.provider)) \(amounts($0.amounts))" }
        lines.append("Balances:    " + (balanceText.isEmpty ? "none reported" : balanceText.joined(separator: " · ")))
        lines.append("Listeners:   " + status.listeners.map(listenerSummary).joined(separator: " · "))
        let keys = status.keys
        lines.append("Keys:        \(keys.dashboard) dashboard · \(keys.peer) peer · "
                     + LocalMachineWording.adapt(keys.requireKeyOnThisMac ? "this Mac must use a key too" : "this Mac needs no key"))
        lines.append("Today:       " + usageLine(status.usage.today, reason: status.usage.unavailableReason))
        lines.append("Last 7 days: " + usageLine(status.usage.last7Days, reason: status.usage.unavailableReason))
        // The Overview: its Alerts panel, then its Recent events.
        if status.alerts.isEmpty {
            lines.append("Alerts:      none")
        } else {
            lines.append("Alerts:")
            lines += status.alerts.map { alert in
                let subject = alert.project.map { project in
                    alert.provider.map { "\(project) (\(harnessName($0)))" } ?? project
                } ?? alert.provider.map(harnessName) ?? "Account"
                return "  " + alert.severity.padding(toLength: 9, withPad: " ", startingAt: 0) + " \(subject): \(alert.message)"
            }
        }
        if status.recentEvents.isEmpty {
            lines.append("Recent events: none")
        } else {
            lines.append("Recent events:")
            lines += status.recentEvents.map { event in
                "  \(time(event.time, style))  \(event.project) (\(harnessName(event.provider))): \(event.message)"
            }
        }
        return lines.joined(separator: "\n")
    }

    /// `providers refresh` reads the balances only: GLM and Kimi limits keep
    /// their own schedule (`DomainTiming.GLM/Kimi.minimumAttemptInterval`).
    public static let providersRefreshNote = "GLM and Kimi limits are read on their own 15-minute schedule; this command does not read them again."

    /// `claude` → Claude, `opencode` → OpenCode; others keep their spelling.
    static func harnessName(_ id: String) -> String {
        switch id {
        case "claude": return "Claude"
        case "codex": return "Codex"
        case "hermes": return "Hermes"
        case "opencode": return "OpenCode"
        case "antigravity": return "Antigravity"
        default: return id
        }
    }

    static func sessions(_ result: SessionsResult, _ style: Style) -> String {
        let counts = result.counts
        var lines = ["\(counts.working) working · \(counts.available) available · \(counts.total) total"
                     + (result.observedAt.map { " (observed \(ago($0, style)))" } ?? "")]
        if let reason = result.unavailableReason { lines.append("Unavailable: \(reason)") }
        // A list shorter than its counts is partial, not unavailable.
        if let note = result.note { lines.append(note) }
        if !result.sessions.isEmpty {
            lines.append("")
            lines.append(table(["STATE", "TOOL", "PROJECT", "AGENTS", "CONTEXT", "MODEL", "MACHINE"],
                               result.sessions.map {
                                   [$0.state, $0.harness, $0.project, String($0.agents), percent($0.contextPercent),
                                    $0.model ?? "—", $0.machine]
                               }))
        }
        return lines.joined(separator: "\n")
    }

    static func limits(_ rows: [LimitRow], _ style: Style) -> String {
        guard !rows.isEmpty else { return "No limits reported." }
        return table(["PROVIDER", "WINDOW", "USED", "RESETS", "READING"],
                     rows.map { [limitProvider($0.provider), limitWindow($0.window), percent($0.usedPercent), time($0.resetsAt, style),
                                 $0.freshness + ($0.observedAt.map { " (\(ago($0, style)))" } ?? "")] })
    }

    static func balances(_ rows: [BalanceRow], _ style: Style) -> String {
        guard !rows.isEmpty else { return "No balances reported." }
        return table(["PROVIDER", "BALANCE", "READ"],
                     rows.map { [providerName($0.provider), amounts($0.amounts), ago($0.observedAt, style)] })
    }

    static func history(_ result: HistoryResult, _ style: Style) -> String {
        var blocks: [String] = []
        if let reason = result.unavailableReason { blocks.append("Unavailable: \(reason)") }
        for week in result.weeks {
            let title = week.weekId + (week.weekStart.map { " (from \(time($0, style).prefix(10)))" } ?? "")
            let rows = week.tools.map { tool -> [String] in
                [tool.tool, tool.tokens.map(grouped) ?? "—", tool.costUSD.map { "$\($0)" } ?? "—",
                 tool.sessions.map(String.init) ?? "—", tool.activeSeconds.map { "\($0 / 3600)h \($0 % 3600 / 60)m" } ?? "—"]
            }
            // A tool whose week is unknown says why under the table (#234).
            let reasons = week.tools.compactMap { tool in tool.unavailableReason.map { "\(tool.tool): \($0)" } }
            blocks.append(([title, table(["TOOL", "TOKENS", "COST", "SESSIONS", "ACTIVE"], rows)] + reasons)
                .joined(separator: "\n"))
        }
        return blocks.isEmpty ? "No weekly history yet." : blocks.joined(separator: "\n\n")
    }

    static func networkLines(_ listener: ListenerStatus) -> [String] {
        var lines: [String] = []
        if !listener.loopbackAddresses.isEmpty {
            lines.append("  " + (networkName("loopback") + ":").padding(toLength: 14, withPad: " ", startingAt: 0) + " " + listener.loopbackAddresses.joined(separator: ", "))
        }
        var needsKey: String?
        for network in listener.networks {
            let label = (networkName(network.network) + ":").padding(toLength: 14, withPad: " ", startingAt: 0)
            if network.open {
                lines.append("  \(label) open — " + network.addresses.joined(separator: ", "))
            } else if network.wanted {
                lines.append("  \(label) closed — \(closedReason(network.closedReason ?? "listener_off"))")
                if network.closedReason == "no_key", let scope = keyScope(forListener: listener.name) {
                    needsKey = scope
                }
            } else {
                lines.append("  \(label) off")
            }
        }
        // Once per listener, in the one private-file form (`AccessKeyHints`).
        if let needsKey { lines.append("  " + AccessKeyHints.create(scope: needsKey)) }
        if let accepted = listener.acceptedKeys { lines.append("  Keys:          \(accepted) accepted") }
        if let failure = listener.failure { lines.append("  Problem:       \(failure)") }
        return lines
    }

    static func network(_ result: NetworkStatusResult) -> String {
        var lines: [String] = []
        for listener in result.listeners {
            lines.append("\(listenerName(listener.name)): \(onOff(listener.enabled)) · port \(listener.port)"
                         + (listener.enabled ? (listener.running ? " · running" : " · not running") : ""))
            lines += networkLines(listener)
        }
        lines.append(LocalMachineWording.adapt("Require a key from this Mac too") + ": \(onOff(result.requireKeyOnThisMac))")
        lines += result.warnings.map { "Warning: \($0)" }
        return lines.joined(separator: "\n")
    }

    static func peer(_ peer: PeerStatus, _ style: Style) -> String {
        var head = "Other machines: \(onOff(peer.enabled)) · \(peer.connection)"
        if let name = peer.machineName { head += " · \(name)" }
        var lines = [head]
        func address(_ value: String) -> String {
            guard !value.isEmpty else { return "not set" }
            return value + (peer.activeAddress == value ? " (in use)" : "")
        }
        var addresses = "  Addresses:     Local network \(address(peer.lanAddress)) · Tailscale \(address(peer.tailscaleAddress))"
        if let active = peer.activeAddress, active != peer.lanAddress, active != peer.tailscaleAddress {
            addresses += " (using \(active))"
        }
        lines.append(addresses)
        lines.append("  Key from the first machine: " + (peer.outboundKeyStored ? "stored" : "none"))
        if let read = peer.outboundKeyReadStatus { lines.append("  Saved key access: \(read)") }
        if let problem = peer.outboundKeyProblem { lines.append("  Key problem:   \(problem)") }
        lines.append("  " + LocalMachineWording.adapt("Keys this Mac accepts") + ": \(peer.acceptedKeys)")
        if let sharing = peer.usageSharing { lines.append("  Shared usage:  \(sharing)") }
        if let error = peer.lastError { lines.append("  Last problem:  \(error)") }
        lines.append("  " + LocalMachineWording.adapt("Sharing this Mac") + ":")
        lines += networkLines(peer.sharing).map { "  " + $0 }
        return lines.joined(separator: "\n")
    }

    static func accessLog(_ result: AccessLogResult, _ style: Style) -> String {
        guard !result.events.isEmpty else { return "The access log is empty." }
        return table(["TIME", "LISTENER", "NETWORK", "CLIENT", "ROUTE", "STATUS", "COUNT", "KEY", "RESULT"],
                     result.events.map {
                         [time($0.time, style), $0.listener, $0.network, $0.client, $0.route, String($0.status),
                          String($0.count), $0.key ?? "—", $0.auth ?? "—"]
                     })
    }

    static func commandLineTool(_ result: CommandLineToolResult) -> String {
        var lines = [result.message]
        switch result.onPath {
        case true?: lines.append("~/.local/bin is on PATH.")
        case false?: lines.append("~/.local/bin is not on PATH: add it in your shell profile, or run \(result.path) by its full path.")
        case nil: break
        }
        return lines.joined(separator: "\n")
    }

    static func blobWorld(_ status: BlobWorldStatus) -> String {
        var lines = ["Blob World: \(onOff(status.enabled))" + (status.enabled ? (status.running ? " · running · \(status.url)" : " · not running") : "")]
        if let blobs = status.blobs {
            lines.append("  Blobs: \(blobs.working) working · \(blobs.available) available · \(blobs.idle) idle · \(blobs.total) total")
        }
        lines.append("  Other machines' blobs: \(onOff(status.otherMacBlobs)) · Hide idle: \(onOff(status.hideIdle)) · Hide names: \(onOff(status.hideNames))")
        if let failure = status.failure { lines.append("  Problem: \(failure)") }
        return lines.joined(separator: "\n")
    }

    // MARK: - Settings

    static func settingValue(_ value: SettingValue?) -> String { value?.text ?? "—" }

    static func settingsList(_ result: SettingsListResult, _ style: Style) -> String {
        var blocks: [String] = []
        if result.appRunning == false {
            blocks.append("visualizer is not running, so current values are unknown (shown as —). Defaults and allowed values are listed.")
        }
        for page in SettingsCatalog.pages {
            let rows = result.settings.filter { $0.page == page }
            guard !rows.isEmpty else { continue }
            blocks.append(page.uppercased() + "\n" + table(["ID", "VALUE", "DEFAULT", "ALLOWED"], rows.map {
                [$0.id, settingValue($0.value), $0.defaultValue.text, $0.allowed?.joined(separator: "|") ?? $0.type]
            }))
        }
        return blocks.joined(separator: "\n\n")
    }

    static func settingDetail(_ row: SettingRow) -> String {
        var lines = ["\(row.id) = \(settingValue(row.value))", "  \(row.title): \(row.description)"]
        lines.append("  Type: \(row.type)" + (row.allowed.map { " (\($0.joined(separator: ", ")))" } ?? "")
                     + " · Default: \(row.defaultValue.text)")
        return lines.joined(separator: "\n")
    }

    static func settingChange(_ result: SettingChangeResult) -> String {
        var lines = ["\(result.setting.id) = \(settingValue(result.setting.value))" + (result.changed ? "" : " (already set)")]
        lines += result.warnings.map { "Warning: \($0)" }
        for listener in result.listeners ?? [] {
            lines.append("\(listenerName(listener.name)): \(onOff(listener.enabled))")
            lines += networkLines(listener)
        }
        return lines.joined(separator: "\n")
    }

    static func settingsReset(_ result: SettingsResetResult) -> String {
        var lines = result.settings.map { "\($0.id) = \(settingValue($0.value))" + (result.changed.contains($0.id) ? " (reset)" : "") }
        lines.append(result.changed.isEmpty ? "Everything was already at its default." : "Reset \(result.changed.count) setting\(result.changed.count == 1 ? "" : "s").")
        return lines.joined(separator: "\n")
    }

    // MARK: - Other machines

    static func peerAddress(_ result: PeerAddressResult) -> String {
        let lan = result.lanAddress.isEmpty ? "not set" : result.lanAddress
        let tailscale = result.tailscaleAddress.isEmpty ? "not set" : result.tailscaleAddress
        let who = result.machine.map { "Machine \($0) addresses" } ?? "First machine addresses"
        return "\(who): Local network \(lan) · Tailscale \(tailscale)" + (result.changed ? "" : " (already set)")
    }

    static func peerKey(_ result: PeerKeyResult) -> String {
        if let machine = result.machine {
            switch (result.stored, result.changed) {
            case (true, true): return "Saved the key for machine \(machine). This Mac now sends it when it reads that machine."
            case (true, false): return "That key for machine \(machine) was already saved."
            case (false, true): return "Removed the key for machine \(machine)."
            case (false, false): return "No key for machine \(machine) was saved."
            }
        }
        switch (result.stored, result.changed) {
        case (true, true): return LocalMachineWording.adapt("Saved the key from the first machine. This Mac now sends it when it reads that machine.")
        case (true, false): return "That key from the first machine was already saved."
        case (false, true): return "Removed the key from the first machine."
        case (false, false): return "No key from the first machine was saved."
        }
    }

    // MARK: - Keys

    static func keys(_ result: KeysResult, _ style: Style) -> String {
        var lines: [String] = []
        if result.keys.isEmpty {
            lines.append("No keys yet. " + AccessKeyHints.create(scope: "dashboard"))
        } else {
            lines.append(table(["NAME", "SCOPES", "STATE", "CREATED", "EXPIRES", "LAST USED", "ORIGIN"], result.keys.map { key in
                var lastUsed = ago(key.lastUsedAt, style)
                if key.lastUsedAt != nil, let network = key.lastNetwork { lastUsed += " (\(networkName(network)))" }
                return [key.name, key.scopes.joined(separator: ","), key.state, time(key.createdAt, style),
                        key.expiresAt.map { time($0, style) } ?? "never", lastUsed, key.origin]
            }))
        }
        lines.append(LocalMachineWording.adapt("Require a key from this Mac too") + ": \(onOff(result.requireKeyOnThisMac))")
        if let note = result.recoveryNote { lines.append("Note: \(note)") }
        return lines.joined(separator: "\n")
    }

    static func keyCreated(_ result: KeyCreatedResult, _ style: Style) -> String {
        let scopes = result.key.scopes.compactMap(AccessKeyScope.init(rawValue:)).map(\.title).joined(separator: ", ")
        var lines = ["Created key \"\(result.key.name)\" for \(scopes)"
                     + (result.key.expiresAt.map { ", expires \(time($0, style))" } ?? ", never expires") + ".",
                     "",
                     "Secret (shown once; it cannot be shown again):",
                     result.secret]
        if let dashboard = result.dashboard {
            if !dashboard.urls.isEmpty {
                lines.append("")
                lines.append("Open the dashboard on the other device and enter the secret:")
                lines += dashboard.urls.map { "  \(networkName($0.network).padding(toLength: 14, withPad: " ", startingAt: 0)) \($0.url)" }
            }
            if !dashboard.closedReasons.isEmpty {
                lines.append("")
                lines.append("Not reachable yet:")
                lines += dashboard.closedReasons.map { "  - \($0)" }
            }
            if !dashboard.nextSteps.isEmpty {
                lines.append("")
                lines.append("Next steps:")
                lines += dashboard.nextSteps.map { "  - \($0)" }
            }
        }
        if let peer = result.peer, !peer.nextSteps.isEmpty {
            lines.append("")
            lines.append("For other machines:")
            lines += peer.nextSteps.map { "  - \($0)" }
        }
        return lines.joined(separator: "\n")
    }

    static func keyChange(_ key: KeyRow, _ style: Style) -> String {
        switch key.state {
        case "revoked": return "Revoked \"\(key.name)\". Other keys keep working."
        default: return "Key \"\(key.name)\" (\(key.scopes.joined(separator: ", ")), \(key.state))."
        }
    }

    // MARK: - Providers, budgets, names

    static func providers(_ rows: [ProviderRow], _ style: Style) -> String {
        guard !rows.isEmpty else { return "No providers." }
        var text = table(["PROVIDER", "STATUS", "DETAIL", "CHECKED"], rows.map { row in
            let detail = row.error ?? row.balance.map(amounts) ?? row.limitsSummary ?? "—"
            return [row.name, row.statusText, detail, ago(row.lastCheckedAt, style)]
        })
        let signIns = rows.filter { !$0.connected }.compactMap { row in row.signInCommand.map { "  \(row.name): \($0)" } }
        if !signIns.isEmpty { text += "\n\nTo connect:\n" + signIns.joined(separator: "\n") }
        return text
    }

    static func providerChange(_ result: ProviderChangeResult) -> String {
        let name = result.provider.name
        if result.provider.connected {
            return result.changed ? "Saved the \(name) key." + (result.provider.balance.map { " Balance: \(amounts($0))." } ?? "")
                                  : "That \(name) key was already saved."
        }
        return result.changed ? "Removed visualizer's copy of the \(name) key." : "No \(name) key was saved."
    }

    static func budgets(_ rows: [BudgetRow]) -> String {
        guard !rows.isEmpty else { return "No monthly spending limits." }
        return table(["ROUTE", "MONTHLY LIMIT", "SPENT THIS MONTH"],
                     rows.map { [$0.route, "$" + $0.monthlyLimitUSD, $0.spentThisMonthUSD.map { "$" + $0 } ?? "—"] })
    }

    static func budgetChange(_ result: BudgetChangeResult) -> String {
        if let budget = result.budget {
            return "\(result.route): $\(budget.monthlyLimitUSD) a month" + (result.changed ? "." : " (already set).")
        }
        return result.changed ? "Removed the limit for \(result.route)." : "\(result.route) had no limit."
    }

    static func projects(_ result: ProjectsResult) -> String {
        let profiles = Array(Set(result.profiles.map { $0.lowercased() }).union(result.assignments.keys)).sorted()
        let assignments = profiles.isEmpty ? "No Hermes profiles in the usage history yet." : table(["PROFILE", "PROJECT"], profiles.map { [$0, result.assignments[$0] ?? "— no project"] })
        guard !result.groups.isEmpty else { return assignments }
        return assignments + "\n\n" + table(["GROUP", "REPOSITORIES"], result.groups.keys.sorted().map { [$0, result.groups[$0]!.joined(separator: ", ")] })
    }

    static func names(_ rows: [NameRow]) -> String {
        guard !rows.isEmpty else { return "No server names." }
        return table(["SERVER", "NAME"], rows.map { [$0.host, $0.name] })
    }

    static func nameChange(_ result: NameChangeResult) -> String {
        if let name = result.name {
            return "\(name.host) is named \"\(name.name)\"" + (result.changed ? "." : " (already set).")
        }
        return result.changed ? "Removed the name for \(result.host)." : "\(result.host) had no name."
    }

    // MARK: - Backups and history

    static func backups(_ rows: [BackupRow], _ style: Style) -> String {
        guard !rows.isEmpty else { return "No automatic backups yet." }
        return table(["ID", "CREATED", "SIZE"], rows.map { [$0.id, time($0.createdAt, style), $0.sizeBytes.map(bytes) ?? "—"] })
    }

    static func backupImport(_ result: BackupImportResult) -> String {
        var lines = ["Imported the backup."]
        for key in result.summary.keys.sorted() {
            let value = result.summary[key]
            let text: String
            if let flag = value, CLIFields.isBool(flag) { text = (flag as? Bool ?? false) ? "yes" : "no" } else { text = "\(value ?? "")" }
            lines.append("  \(key): \(text)")
        }
        if let backup = result.backup { lines.append("A backup of the history before the import was saved first: \(backup)") }
        return lines.joined(separator: "\n")
    }

    static func backupRestore(_ result: BackupRestoreResult) -> String {
        var lines = ["Restored backup \(result.restored)."]
        if let safety = result.safetyBackup {
            lines.append("The history it replaced was saved as \(safety). To undo: visualizer backups restore --id \(safety) --yes")
        }
        return lines.joined(separator: "\n")
    }

    static func historyClear(_ result: HistoryClearResult) -> String {
        guard result.cleared else { return "Nothing was cleared." }
        return "Usage history cleared." + (result.backup.map { " A backup was saved first: \($0)." } ?? "")
    }

    /// #205: claims only what happened. A rebuild or a publication is named
    /// only when `published` says the shared file holds it.
    static func historyRecheck(_ result: HistoryRecheckResult) -> String {
        let reason = result.reason.map { " (\($0))" } ?? ""
        guard result.checked else {
            if result.published {
                return "Nothing was compared\(reason): no finished days were reused, so the usage shared with other machines was built from the whole history."
            }
            if result.reason == "history_unavailable" {
                return "Nothing was compared (history_unavailable): the usage history could not be read, so nothing was rebuilt or shared."
            }
            return "Nothing was compared\(reason), and the usage shared with other machines could not be published."
        }
        if result.differingParts == 0 && !result.documentDiffered {
            return "Re-checked \(result.parts) days and weeks: the usage shared with other machines matches a full rebuild."
                + (result.published ? "" : " The shared file could not be written\(reason).")
        }
        return "Re-checked \(result.parts) days and weeks: \(result.differingParts) differed"
            + (result.documentDiffered ? " and the shared file differed" : "")
            + (result.published ? ". A full rebuild was published and the difference was logged."
                : ". The difference was logged, but the full rebuild could not be written\(reason).")
    }

    // MARK: - App

    static func doctor(_ result: DoctorResult, _ style: Style) -> String {
        var lines: [String] = []
        if result.appRunning == false { lines.append("visualizer is not running; checks that need it are marked not running.") }
        let labels = ["ok": "ok", "warning": "warning", "action_needed": "action needed", "unknown": "unknown",
                      "not_running": "not running"]
        for check in result.checks {
            let label = "[\(labels[check.status] ?? check.status)]".padding(toLength: 17, withPad: " ", startingAt: 0)
            lines.append("\(label)\(check.area.padding(toLength: 15, withPad: " ", startingAt: 0))\(check.summary)")
            if let step = check.humanStep, check.status != "ok" {
                lines.append(String(repeating: " ", count: 32) + "→ \(step)")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func version(_ result: VersionResult, _ style: Style) -> String {
        var lines = ["visualizer CLI \(result.cli ?? VisualizerCLI.sourceCheckoutVersion)"]
        if let app = result.app {
            lines.append("visualizer app \(app.version) (build \(app.build))" + (app.bundleIdentifier.map { " — \($0)" } ?? ""))
        } else {
            lines.append("visualizer app: " + (result.appRunning == false ? "not running" : "unknown"))
        }
        return lines.joined(separator: "\n")
    }

    static func launch(_ result: LaunchResult, _ style: Style) -> String {
        if result.alreadyRunning {
            let detail = [result.app?.version, result.app?.bundleIdentifier].compactMap { $0 }.joined(separator: ", ")
            return "visualizer is already running" + (detail.isEmpty ? "." : " (\(detail)).")
        }
        var lines: [String] = []
        switch result.method {
        case "bundle-id":
            lines.append("Asked macOS to start visualizer (\(VisualizerLaunchTarget.bundleIdentifier)); macOS chose which installed copy.")
        default:
            lines.append("Started \(result.opened ?? "visualizer").")
        }
        if result.waited && result.running {
            lines.append("It is answering" + (result.app.map { " (\($0.version))" } ?? "") + ".")
        } else if !result.waited {
            lines.append("Use --wait to wait until it answers.")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Help

    public static func usageLine(_ spec: CLICommandSpec, options includeOptions: Bool = true) -> String {
        var parts = [spec.displayName]
        for argument in spec.arguments {
            let token = argument.choices.map { $0.joined(separator: "|") } ?? "<\(argument.name)>"
            parts.append(argument.required ? token : "[\(token)]")
        }
        if includeOptions {
            for option in spec.options {
                var token = "--\(option.name)"
                if let value = option.valueName { token += " \(value)" }
                if option.repeatable { token += " ..." }
                parts.append(option.summary.contains("(required") ? token : "[\(token)]")
            }
        }
        return parts.joined(separator: " ")
    }

    /// Each spelling once, in table order (the network switches share an id).
    static var distinctCommands: [CLICommandSpec] {
        var seen = Set<String>()
        return VisualizerCommands.all.filter { seen.insert($0.displayName).inserted }
    }

    static func twoColumns(_ rows: [(String, String)], indent: Int = 2, width: Int = 36) -> [String] {
        rows.map { left, right in
            let pad = String(repeating: " ", count: indent)
            if left.count + 2 > width { return pad + left + "\n" + pad + String(repeating: " ", count: width) + right }
            return pad + left.padding(toLength: width, withPad: " ", startingAt: 0) + right
        }
    }

    static var exitCodeLines: [String] {
        VisualizerExit.allCases.map { "  \($0.rawValue)  \($0.explanation)" }
    }

    static var globalFlagLines: [String] {
        twoColumns(VisualizerCLIParser.globalFlags.map { ($0.spelling, $0.summary) }, width: 16)
    }

    public static func helpText(_ topic: VisualizerHelpTopic) -> String {
        switch topic {
        case .overview: return overviewHelp()
        case .group(let words): return groupHelp(words)
        case .command(let spec): return commandHelp(spec)
        }
    }

    static func overviewHelp() -> String {
        var lines = [
            "visualizer — see and change the running visualizer app from Terminal or an agent.",
            "",
            "USAGE",
            "  visualizer <command> [arguments] [options] [--json] [--yes] [--socket PATH]",
            "  visualizer help <command or group>",
        ]
        for group in CLICommandSpec.Group.allCases {
            let specs = distinctCommands.filter { $0.group == group }
            guard !specs.isEmpty else { continue }
            lines.append("")
            lines.append(group.rawValue.uppercased())
            lines += twoColumns(specs.map { (usageLine($0, options: false), $0.summary) })
        }
        lines.append("")
        lines.append("GLOBAL FLAGS")
        lines += globalFlagLines
        lines.append("")
        lines.append("EXIT CODES")
        lines += exitCodeLines
        lines.append("")
        lines.append("Settings and admin commands go to the app over a private control socket that only")
        lines.append("your own user's processes can open; nothing on a network or in a browser can reach it.")
        lines.append("A command that needs the app exits 3 when visualizer is not running.")
        lines.append("Run `visualizer <command> --help` for a command's arguments and options.")
        return lines.joined(separator: "\n")
    }

    static func groupHelp(_ words: [String]) -> String {
        let name = words.joined(separator: " ")
        let specs = VisualizerCLIParser.commands(under: words)
        var lines = ["visualizer \(name) — \(specs.count) command\(specs.count == 1 ? "" : "s")", "", "COMMANDS"]
        lines += twoColumns(specs.map { (usageLine($0, options: false), $0.summary) })
        let aliases = specs.flatMap { spec in spec.aliases.map { ($0.joined(separator: " "), spec.displayName) } }
            .filter { $0.0.hasPrefix(name) }
        if !aliases.isEmpty {
            lines.append("")
            lines.append("SHORTER SPELLINGS")
            lines += aliases.map { "  visualizer \($0.0) = visualizer \($0.1)" }
        }
        lines.append("")
        lines.append("Run `visualizer \(name) <command> --help` for details.")
        return lines.joined(separator: "\n")
    }

    static func commandHelp(_ spec: CLICommandSpec) -> String {
        var lines = ["visualizer \(usageLine(spec))", "", spec.summary + "."]
        if !spec.arguments.isEmpty {
            lines.append("")
            lines.append("ARGUMENTS")
            lines += twoColumns(spec.arguments.map { argument in
                let left = argument.choices.map { $0.joined(separator: "|") } ?? "<\(argument.name)>"
                return (left, argument.summary + (argument.required ? "" : " (optional)"))
            }, width: 24)
        }
        if !spec.options.isEmpty {
            lines.append("")
            lines.append("OPTIONS")
            lines += twoColumns(spec.options.map { option in
                var left = "--\(option.name)"
                if let value = option.valueName { left += " \(value)" }
                var right = option.summary
                if let choices = option.choices, option.valueName != nil, !option.summary.contains(choices.joined(separator: ", ")) {
                    right += " [\(choices.joined(separator: "|"))]"
                }
                if !option.aliases.isEmpty {
                    right += " (also " + option.aliases.map { "--" + $0 }.joined(separator: ", ") + ")"
                }
                return (left, right)
            }, width: 24)
        }
        if !spec.aliases.isEmpty {
            lines.append("")
            lines.append("ALSO SPELLED")
            lines += spec.aliases.map { "  visualizer \($0.joined(separator: " "))" }
        }
        var notes: [String] = []
        if spec.destructive { notes.append("Destructive: needs --yes (or type yes when asked in a terminal; --json never asks).") }
        if spec.sharesSecret {
            notes.append("Needs --yes and never asks: \(AppControlGate.sharesSecretSentence).")
        }
        if let id = spec.fixedArgs["id"], let opening = AppControlGate.accessOpeningSettings[id] {
            notes.append("Turning it \(opening ? "on" : "off") needs --yes and never asks: \(AppControlGate.sharesSecretSentence).")
            if id == "network.blob-world" {
                notes.append("While Blob World is on, 127.0.0.1:7777 serves this Mac's session state to any program on this Mac, with no key. Turning it off needs no --yes.")
            }
        }
        if spec.id == "settings.set" && spec.fixedArgs.isEmpty {
            notes.append("A network setting turned the way that opens access (\(accessSettingsList)) needs --yes: \(AppControlGate.sharesSecretSentence).")
        }
        if spec.id == "settings.reset" {
            notes.append("Resetting a whole page with --page needs --yes; so does resetting a key requirement, which turns it off (\(AppControlGate.sharesSecretSentence)).")
        }
        if spec.secretFromStdin { notes.append("Reads the key from standard input (or --from-file PATH), never from the command line, and never prints it.") }
        if spec.id == "keys.create" {
            notes.append("The secret is printed once, here; it cannot be shown again.")
            notes.append(AccessKeyHints.create(
                scope: "SCOPE", lead: "From an agent or a script, send it to a private file, never to your own output"))
        }
        if VisualizerCommands.clientOnlyIDs.contains(spec.id) {
            notes.append("Works without the app running.")
        } else if spec.clientOnly {
            notes.append("Works without the app running, and asks the app for its part when it runs.")
        } else if spec.id == "providers.directory" {
            notes.append("Needs the local Mac app or Linux collector running (exit 3 otherwise).")
        } else {
            notes.append("Needs visualizer running (exit 3 otherwise: start it with `visualizer launch`).")
        }
        lines.append("")
        lines += notes
        if let example = spec.example {
            lines.append("")
            lines.append("EXAMPLE")
            lines.append("  \(example)")
        }
        lines.append("")
        lines.append("GLOBAL FLAGS")
        lines += globalFlagLines
        return lines.joined(separator: "\n")
    }

    // MARK: - Help and the command table as data

    public static func commandDescriptor(_ spec: CLICommandSpec) -> [String: Any] {
        var object: [String: Any] = [
            "id": spec.id, "words": spec.words, "aliases": spec.aliases, "group": spec.group.rawValue,
            "summary": spec.summary, "usage": "visualizer " + usageLine(spec),
            "arguments": spec.arguments.map { argument -> [String: Any] in
                var row: [String: Any] = ["name": argument.name, "summary": argument.summary, "required": argument.required]
                if let choices = argument.choices { row["choices"] = choices }
                return row
            },
            "options": spec.options.map { option -> [String: Any] in
                var row: [String: Any] = ["name": option.name, "repeatable": option.repeatable, "summary": option.summary,
                                          "takesValue": option.valueName != nil,
                                          // The CLI acts on it alone; it never reaches the app.
                                          "clientSide": VisualizerInvocation.isClientSide(option.name, of: spec)]
                if let value = option.valueName { row["value"] = value }
                if let choices = option.choices { row["choices"] = choices }
                // Additive (#138): only an option with an older spelling has it.
                if !option.aliases.isEmpty { row["aliases"] = option.aliases }
                return row
            },
            "fixedArgs": spec.fixedArgs, "destructive": spec.destructive, "secretFromStdin": spec.secretFromStdin,
            // #192: needs --yes every time, never a prompt.
            "sharesSecret": spec.sharesSecret,
            // `clientOnly` is the documented name (design review); `worksWithoutApp`
            // is kept for agents that read the first spelling.
            "clientOnly": spec.clientOnly, "worksWithoutApp": spec.clientOnly,
            "reachesApp": !VisualizerCommands.clientOnlyIDs.contains(spec.id),
        ]
        if let example = spec.example { object["example"] = example }
        // #192: a network switch that opens access one way needs --yes then.
        if let id = spec.fixedArgs["id"], let opening = AppControlGate.accessOpeningSettings[id] {
            object["grantsAccessWhen"] = opening ? "on" : "off"
        }
        // The one command that prints a secret: an agent learning the tool
        // from this document gets the private-file form next to the example.
        if spec.id == "keys.create" {
            object["printsSecret"] = true
            object["secretHandling"] = AccessKeyHints.create(scope: "SCOPE", lead: "Agents and scripts")
        }
        return object
    }

    /// `settings set`'s help: each access setting and the value that opens it.
    static var accessSettingsList: String {
        AppControlGate.accessOpeningSettings.sorted { $0.key < $1.key }
            .map { "\($0.key) \($0.value ? "on" : "off")" }.joined(separator: ", ")
    }

    static var exitCodeDocument: [[String: Any]] {
        VisualizerExit.allCases.map { ["code": Int($0.rawValue), "name": "\($0)", "meaning": $0.explanation] }
    }

    /// `visualizer commands --json`: the whole table, so an agent can learn
    /// every command without the docs.
    public static func commandsDocument() -> [String: Any] {
        ["schema": VisualizerCommands.jsonSchema,
         "commands": distinctCommands.map(commandDescriptor),
         "exitCodes": exitCodeDocument,
         "globalFlags": VisualizerCLIParser.globalFlags.map { ["spelling": $0.spelling, "summary": $0.summary] },
         "socketEnvironment": ControlChannel.socketEnvironmentKey]
    }

    static func commandsText() -> String {
        twoColumns(distinctCommands.map { ($0.id, "visualizer " + usageLine($0, options: false)) }, indent: 0, width: 22)
            .joined(separator: "\n")
    }

    static func helpDocument(_ topic: VisualizerHelpTopic) -> [String: Any] {
        switch topic {
        case .overview:
            return ["kind": "overview", "topic": "", "usage": overviewHelp(),
                    "commands": distinctCommands.map(commandDescriptor), "exitCodes": exitCodeDocument]
        case .group(let words):
            return ["kind": "group", "topic": words.joined(separator: " "), "usage": groupHelp(words),
                    "commands": VisualizerCLIParser.commands(under: words).map(commandDescriptor), "exitCodes": exitCodeDocument]
        case .command(let spec):
            return ["kind": "command", "topic": spec.displayName, "usage": commandHelp(spec),
                    "commands": [commandDescriptor(spec)], "exitCodes": exitCodeDocument]
        }
    }
}

extension VisualizerCLIRender {
    static func providerDirectory(_ directory: ProviderDirectoryResult) -> String {
        var lines = ["Local activity"]
        switch directory.coverage {
        case .unavailable: lines.append("No local snapshot available.")
        case .partial: lines.append("Incomplete snapshot. Some activity may be missing or out of date.")
        case .available:
            if directory.activity.isEmpty { lines.append("No sessions observed.") }
        }
        if !directory.activity.isEmpty {
            lines.append(table(["TOOL", "BACKEND", "SESSIONS"], directory.activity.map {
                [$0.tool.rawValue, $0.backend.rawValue, String($0.sessions)]
            }))
        }
        lines += ["", "Optional account readers (last known state)",
                  table(["FEATURE", "SOURCE", "STATE"], directory.accounts.map {
                      [$0.feature.label, $0.source.label, $0.state.label]
                  })]
        return lines.joined(separator: "\n")
    }
}

private extension ProviderDirectory.Feature {
    var label: String {
        switch self {
        case .claudeLimits: return "Claude limits"
        case .codexLimits: return "Codex limits"
        case .glmLimits: return "GLM limits"
        case .kimiLimits: return "Kimi limits"
        case .nousPortal: return "Nous Portal"
        case .deepSeekBalance: return "DeepSeek balance"
        case .openRouterBalance: return "OpenRouter balance"
        }
    }
}

private extension ProviderDirectory.Source {
    var label: String {
        switch self {
        case .toolSignIn: return "Tool-managed sign-in"
        case .codexRollout: return "Local Codex log"
        case .openCodeKey: return "OpenCode key (opt-in)"
        case .dedicatedHermesSignIn: return "Dedicated Hermes sign-in"
        case .savedAPIKey: return "Saved API key"
        case .savedManagementKey: return "Saved management key"
        case .none: return "—"
        }
    }
}

private extension ProviderDirectory.State {
    var label: String {
        switch self {
        case .signedIn: return "signed in"
        case .signedOut: return "signed out"
        case .authenticationRequired: return "authentication required"
        default: return rawValue
        }
    }
}
