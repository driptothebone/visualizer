import ClaudeVisualizerCore
import Foundation

/// Answers the control socket for the Linux collector with the SAME typed
/// results the Mac app's router uses (`VisualizerCLIResults`), so the
/// existing `visualizer` command-line tool, built for Linux, renders them
/// unchanged.
///
/// It answers the key, network, status, provider directory, doctor, version and access-log
/// commands. The settings it holds are the Other Mac sharing switches
/// (`CollectorSettings.ids`); every other command or setting answers
/// `unavailable_on_linux_collector` (exit 3). No command reads or prints a
/// secret except `keys create`, which shows the new key once, as on a Mac.
/// `limits` and the limits in `status` are the last pass's Codex windows,
/// judged when the command runs (`CollectorLimits`).
final class CollectorRouter: ControlRouter, @unchecked Sendable {
    private weak var daemon: CollectorDaemon?

    init(daemon: CollectorDaemon) {
        self.daemon = daemon
    }

    static let unavailableCode = "unavailable_on_linux_collector"

    static func unavailable(_ what: String) -> ControlFailure {
        ControlFailure(code: unavailableCode,
                       message: "The Linux collector answers keys, network, status, limits, doctor, version and access-log only; \(what.prefix(80)) needs the Mac app.",
                       exit: .unavailable)
    }

    func handle(command: String, args: [String: Any]) async -> ControlReply {
        guard let daemon else { return .failure(Self.unavailable(command)) }
        return daemon.owner.sync { route(daemon, command, args) }
    }

    private func route(_ daemon: CollectorDaemon, _ command: String, _ args: [String: Any]) -> ControlReply {
        // Like the Mac app: a command that shares a secret or grants access
        // (#192) runs only when the CLI sent --yes.
        if AppControlGate.sharesSecretOrGrantsAccess(command: command, args: args),
           let refusal = AppControlGate.confirmationFailure(command: command, args: args) {
            return .failure(refusal)
        }
        switch command {
        case "keys.list": return keysList(daemon, args)
        case "keys.create": return keysCreate(daemon, args)
        case "keys.revoke": return keysRevoke(daemon, args)
        case "keys.rename": return keysRename(daemon, args)
        case "settings.list": return settingsList(daemon, args)
        case "settings.get": return settingsGet(daemon, args)
        case "settings.set": return settingsSet(daemon, args)
        case "network.status":
            return .ok(NetworkStatusResult(requireKeyOnThisMac: daemon.requireKeyOnThisMachine,
                                           listeners: [daemon.listenerStatus()],
                                           warnings: requireKeyWarnings(daemon)).json)
        case "providers.directory":
            let snapshot = daemon.sessionStatus
            let directory = Self.providerDirectory(snapshot.state, writeFailed: snapshot.problem != nil)
            return .ok(directory.json, partial: directory.coverage != .available)
        case "status": return status(daemon)
        case "access-log.list": return accessLogList(daemon, args)
        case "access-log.clear":
            if let refusal = confirmed(args, "access-log clear") { return refusal }
            daemon.accessLog.clear()
            return .ok(AccessLogClearResult(cleared: true).json)
        case "app.version":
            return .ok(VersionResult(app: appInfo).json)
        case "app.doctor": return .ok(doctor(daemon).json)
        case "limits":
            guard let limits = CollectorLimits.answer(daemon, now: Date()) else {
                return .failure(.unavailable("state_unavailable", daemon.sessionStatus.problem ?? "No session snapshot is available yet."))
            }
            return .ok(LimitsResult(limits: limits.rows).json, partial: limits.partial)
        default:
            return .failure(Self.unavailable(command))
        }
    }

    /// Use only the last in-memory publication. A failed write may have
    /// retained an earlier snapshot, so do not present it as complete.
    static func providerDirectory(_ state: CollectorState?, writeFailed: Bool) -> ProviderDirectoryResult {
        let observations = state?.sessions.compactMap { session -> ProviderDirectory.Observation? in
            guard session.status != "dead", session.hermesConversation?.kind != .placeholder,
                  let tool = SessionProvider(rawValue: session.provider) else { return nil }
            return .init(tool: tool, recordedBackend: session.backendProvider)
        } ?? []
        let coverage: ProviderDirectory.Coverage
        if let state {
            coverage = writeFailed || !state.unreadProviders.isEmpty ? .partial : .available
        } else {
            coverage = .unavailable
        }
        let codex = state?.rateLimits["codex"]
        return ProviderDirectoryResult(coverage: coverage, observations: observations,
            accounts: ProviderDirectory.linuxAccounts(hasCodexLimits: codex?.fiveHour != nil || codex?.weekly != nil))
    }

    private var appInfo: AppInfo {
        AppInfo(version: "visualizer-collector \(CollectorDaemon.version)", build: "linux")
    }

    // MARK: - Arguments

    private func string(_ args: [String: Any], _ name: String) -> String? { args[name] as? String }

    private func strings(_ args: [String: Any], _ name: String) -> [String] {
        if let list = args[name] as? [String] { return list }
        return (args[name] as? String).map { [$0] } ?? []
    }

    private func flag(_ args: [String: Any], _ name: String) -> Bool { args[name] as? Bool ?? false }

    private func confirmed(_ args: [String: Any], _ what: String) -> ControlReply? {
        guard flag(args, "confirmed") else {
            return .failure(.refused(ControlClientError.confirmationRequired, "\(what) needs --yes."))
        }
        return nil
    }

    // MARK: - Keys

    private func keysList(_ daemon: CollectorDaemon, _ args: [String: Any]) -> ControlReply {
        let rows = daemon.keyStore.list(includeRevoked: flag(args, "all")).map { KeyRow($0) }
        return .ok(KeysResult(keys: rows, requireKeyOnThisMac: daemon.requireKeyOnThisMachine,
                              recoveryNote: daemon.keyStore.recoveryNote).json)
    }

    /// Only peer-scoped keys: the collector runs no web dashboard, so a
    /// dashboard key would open nothing here.
    private func keysCreate(_ daemon: CollectorDaemon, _ args: [String: Any]) -> ControlReply {
        let name = string(args, "name") ?? ""
        var scopes: [AccessKeyScope] = []
        for text in strings(args, "scope") {
            guard let scope = AccessKeyScope.parse(text) else {
                return .failure(.usage("invalid_value", "--scope takes dashboard or peer; got \"\(text.prefix(40))\"."))
            }
            guard scope == .peer else {
                return .failure(.usage("invalid_value", "The Linux collector serves only the Other machines listener; create the key with --scope peer."))
            }
            scopes.append(scope)
        }
        var expiresAt: Date?
        if let text = string(args, "expires") {
            switch AccessKeyExpiry.parse(text) {
            case .failure:
                return .failure(.usage("invalid_value", "--expires takes never, 30d, 12h, 2w, YYYY-MM-DD or an ISO time."))
            case .success(let date):
                expiresAt = date
            }
        }
        let created: AccessKeyCreated
        do {
            created = try daemon.keyStore.create(name: name, scopes: scopes, expiresAt: expiresAt)
        } catch let error as AccessKeyError {
            return .failure(.from(error))
        } catch {
            return .failure(.failed("key_store_unavailable", "The key could not be created."))
        }
        // The key list's observer has already rebound the listener on this
        // queue: the addresses below are the ones listening now.
        daemon.configuration.log("visualizer-collector: created key \(created.summary.name) [peer]")
        return .ok(KeyCreatedResult(key: KeyRow(created.summary), secret: created.secret,
                                    dashboard: nil, peer: peerNextSteps(daemon)).json)
    }

    private func peerNextSteps(_ daemon: CollectorDaemon) -> KeyCreatedPeer {
        let status = daemon.listenerStatus()
        var steps = ["On the Mac, save the secret: visualizer peer key set (it reads the key from standard input)."]
        if !status.networks.contains(where: \.wanted) {
            steps.append("Share this machine: visualizer network other-machines tailscale on (or: lan on)")
        }
        for network in status.networks where network.open {
            for address in network.addresses {
                let option = network.network == "lan" ? "--lan" : "--tailscale"
                let authority = status.port == PeerRules.appStatePort
                    ? address
                    : DashboardLocalHTTP.authority(address, port: UInt16(status.port))
                steps.append("On the Mac: visualizer peer address \(option) \(authority)")
            }
        }
        return KeyCreatedPeer(nextSteps: steps)
    }

    private func keysRevoke(_ daemon: CollectorDaemon, _ args: [String: Any]) -> ControlReply {
        if let refusal = confirmed(args, "keys revoke") { return refusal }
        do {
            let revocation = try daemon.keyStore.revokeIfNeeded(name: string(args, "name") ?? "")
            daemon.configuration.log("visualizer-collector: key \(revocation.summary.name) \(revocation.changed ? "revoked" : "was already revoked")")
            return .ok(KeyChangeResult(revocation).json)
        } catch let error as AccessKeyError {
            return .failure(.from(error))
        } catch {
            return .failure(.failed("key_store_unavailable", "The key could not be revoked."))
        }
    }

    private func keysRename(_ daemon: CollectorDaemon, _ args: [String: Any]) -> ControlReply {
        do {
            let renamed = try daemon.keyStore.rename(from: string(args, "old") ?? "", to: string(args, "new") ?? "")
            return .ok(KeyChangeResult(key: KeyRow(renamed)).json)
        } catch let error as AccessKeyError {
            return .failure(.from(error))
        } catch {
            return .failure(.failed("key_store_unavailable", "The key could not be renamed."))
        }
    }

    // MARK: - Settings (the Other Mac sharing switches only)

    private func heldSpec(_ id: String) -> Result<SettingSpec, ControlFailure> {
        guard SettingsCatalog.spec(id) != nil else {
            return .failure(.notFound("unknown_setting", "There is no setting \"\(id.prefix(80))\"."))
        }
        guard let spec = CollectorSettings.spec(id) else {
            if id == "network.other-mac" {
                return .failure(ControlFailure(
                    code: Self.unavailableCode,
                    message: "The collector's Other machines listener always runs on this machine's loopback; share it with: visualizer network other-machines tailscale on (or: lan on).",
                    exit: .unavailable))
            }
            return .failure(Self.unavailable(id))
        }
        return .success(spec)
    }

    private func row(_ daemon: CollectorDaemon, _ spec: SettingSpec) -> SettingRow {
        SettingRow(spec: spec, value: daemon.currentSettings.flag(spec.id).map(SettingValue.bool))
    }

    private func settingsList(_ daemon: CollectorDaemon, _ args: [String: Any]) -> ControlReply {
        if let page = string(args, "page"), page != "network" {
            return .failure(ControlFailure(code: Self.unavailableCode,
                                           message: "The Linux collector has only the settings on the network page; list them with: visualizer settings list.",
                                           exit: .unavailable))
        }
        let rows = CollectorSettings.ids.compactMap(CollectorSettings.spec).map { row(daemon, $0) }
        return .ok(SettingsListResult(settings: rows).json)
    }

    private func settingsGet(_ daemon: CollectorDaemon, _ args: [String: Any]) -> ControlReply {
        switch heldSpec(string(args, "id") ?? "") {
        case .failure(let failure): return .failure(failure)
        case .success(let spec): return .ok(SettingResult(setting: row(daemon, spec)).json)
        }
    }

    private func settingsSet(_ daemon: CollectorDaemon, _ args: [String: Any]) -> ControlReply {
        let spec: SettingSpec
        switch heldSpec(string(args, "id") ?? "") {
        case .failure(let failure): return .failure(failure)
        case .success(let found): spec = found
        }
        let on: Bool
        switch SettingsCatalog.parse(string(args, "value") ?? "", for: spec) {
        case .failure(let failure): return .failure(failure)
        case .success(.bool(let value)): on = value
        case .success: return .failure(.usage("invalid_value", "\(spec.id) takes on or off."))
        }
        let changed: Bool
        switch daemon.set(spec.id, on) {
        case .failure(let failure): return .failure(failure)
        case .success(let value): changed = value
        }
        var warnings = spec.id == "network.require-key-on-this-mac" ? requireKeyWarnings(daemon) : []
        if on, spec.id == "network.other-mac.share-lan" || spec.id == "network.other-mac.share-tailscale" {
            let network = spec.id.hasSuffix("lan") ? "lan" : "tailscale"
            if let reach = daemon.listenerStatus().networks.first(where: { $0.network == network }), !reach.open,
               let reason = reach.closedReason.flatMap(ListenerClosedReason.init(rawValue:)) {
                // #139: a key-closed network names both ways to open it.
                let why = reason == .noKey ? CollectorClosedWords.noKey(network: network, sentence: true) : reason.message
                warnings.append("\(network == "lan" ? "Local network" : "Tailscale") stays closed: \(why)"
                    + (reason == .noKey ? " " + AccessKeyHints.create(scope: AccessKeyScope.peer.rawValue) : ""))
            }
        }
        return .ok(SettingChangeResult(setting: row(daemon, spec), changed: changed, warnings: warnings,
                                       listeners: [daemon.listenerStatus()]).json)
    }

    /// What a person must see when this machine asks itself for a key.
    private func requireKeyWarnings(_ daemon: CollectorDaemon) -> [String] {
        guard daemon.requireKeyOnThisMachine, !daemon.keyStore.hasValidKey(for: .peer) else { return [] }
        return ["No valid key has the peer scope, so this machine's own Other machines clients are refused until one exists. "
            + AccessKeyHints.create(scope: AccessKeyScope.peer.rawValue)]
    }

    // MARK: - Status

    /// Sessions only when every reader read: a partial pass has no total.
    /// Limits are the last pass's Codex windows (`CollectorLimits`).
    /// Balances and usage are not kept on the collector, so they are
    /// reported unavailable (exit 5, partial), never as zero.
    private func status(_ daemon: CollectorDaemon) -> ControlReply {
        let written = daemon.sessionStatus
        var counts: SessionCounts?
        var reason: String?
        if let problem = written.problem {
            reason = problem
        } else if let state = written.state, state.unreadProviders.isEmpty {
            let publication = ExternalStateRules.rosterForPublication(
                live: ExternalStateRules.liveRows(state.sessions, status: { $0.status }))
            let tally = ExternalStateRules.counts(for: publication.counted.map { $0.status ?? "" })
            counts = SessionCounts(working: tally.active, available: tally.available, total: tally.total)
        } else if let state = written.state {
            reason = state.coverageProblem
        } else {
            reason = "No pass has finished yet."
        }
        let limits = CollectorLimits.answer(daemon, now: Date())
        let keys = KeyCounts(dashboard: daemon.keyStore.validKeyCount(for: .dashboard),
                             peer: daemon.keyStore.validKeyCount(for: .peer),
                             requireKeyOnThisMac: daemon.requireKeyOnThisMachine)
        let result = StatusResult(app: appInfo, sessions: counts, sessionsUnavailableReason: reason,
                                  limits: limits?.rows ?? [], balances: [], listeners: [daemon.listenerStatus()], keys: keys,
                                  usage: StatusUsage(today: nil, last7Days: nil,
                                                     unavailableReason: "The Linux collector publishes its usage facts to the Mac, which shows the totals."))
        return .ok(result.json, partial: result.isPartial || limits?.partial == true)
    }

    // MARK: - Access log

    private func accessLogList(_ daemon: CollectorDaemon, _ args: [String: Any]) -> ControlReply {
        daemon.accessLog.flush()
        let limit = string(args, "limit").flatMap(Int.init) ?? 50
        let listener = string(args, "listener")
        let events = daemon.accessLog.recent()
            .filter { listener == nil || $0.listener == listener }
            .prefix(max(1, limit))
            .map {
                AccessLogEvent(time: $0.time, listener: $0.listener, network: $0.networkKind, client: $0.client,
                               route: $0.route, status: $0.status, count: $0.count, key: $0.key, auth: $0.auth)
            }
        return .ok(AccessLogResult(events: Array(events)).json)
    }

    // MARK: - Doctor

    private func doctor(_ daemon: CollectorDaemon) -> DoctorResult {
        var checks: [DoctorCheck] = []
        let listener = daemon.listenerStatus()
        let closed = listener.networks.filter { $0.wanted && !$0.open }
        let title = { (network: String) in network == "lan" ? "Local network" : "Tailscale" }
        if !listener.running {
            checks.append(DoctorCheck(id: "listeners.other-mac", area: "listeners", status: "action_needed",
                                      summary: "The Other machines listener is not running" + (listener.failure.map { ": \($0)" } ?? ".")))
        } else if closed.isEmpty {
            let open = listener.networks.filter(\.open).map { title($0.network) }
            checks.append(DoctorCheck(id: "listeners.other-mac", area: "listeners", status: "ok",
                                      summary: "The Other machines listener is running on this machine"
                                        + (open.isEmpty ? " (loopback only)." : " and on \(open.joined(separator: ", ")).")))
        } else {
            let reasons = closed.map { "\(title($0.network)) closed: " + CollectorClosedWords.reason($0.closedReason, network: $0.network) }
            checks.append(DoctorCheck(id: "listeners.other-mac", area: "listeners", status: "warning",
                                      summary: "Other machines: " + reasons.joined(separator: "; ") + "."))
        }
        let count = daemon.keyStore.validKeyCount(for: .peer)
        checks.append(DoctorCheck(id: "keys.peer", area: "keys", status: daemon.keyStore.isAvailable ? "ok" : "action_needed",
                                  summary: daemon.keyStore.isAvailable
                                    ? "\(count) valid key\(count == 1 ? "" : "s") with the peer scope."
                                    : (daemon.keyStore.recoveryNote ?? "The key list is unavailable.")))
        let written = daemon.sessionStatus
        let providers = daemon.writer.providers
        if providers.isEmpty {
            checks.append(DoctorCheck(id: "collector.readers", area: "app", status: "warning",
                                      summary: "This build has no session readers yet, so the Mac sees no sessions from this machine."))
        } else if let problem = written.problem {
            // The latest pass failed: say so first, even when an older pass
            // wrote a file that is still what the listener serves.
            let retained = written.writtenAt.map {
                " The file on disk is the last successful snapshot, written \(ControlTime.string($0))."
            } ?? ""
            checks.append(DoctorCheck(id: "collector.readers", area: "app", status: "warning", summary: problem + retained))
        } else if let coverage = written.state?.coverageProblem {
            checks.append(DoctorCheck(id: "collector.readers", area: "app", status: "warning",
                                      summary: coverage))
        } else if let at = written.writtenAt {
            checks.append(DoctorCheck(id: "collector.readers", area: "app", status: "ok",
                                      summary: "Reads \(providers.joined(separator: ", ")); state written \(ControlTime.string(at))."))
        } else {
            checks.append(DoctorCheck(id: "collector.readers", area: "app", status: "warning",
                                      summary: "No state has been written yet."))
        }
        checks.append(ledgerCheck(daemon))
        if let problem = daemon.settingsProblem {
            checks.append(DoctorCheck(id: "collector.settings", area: "app", status: "warning", summary: problem.prefix(1).uppercased() + problem.dropFirst() + "."))
        }
        return DoctorResult(checks: checks)
    }

    /// The usage ledger: whether the last round published this machine's
    /// usage facts for the Mac, and what it had to leave for the next round.
    /// Counts only: never a path, profile name or source id.
    private func ledgerCheck(_ daemon: CollectorDaemon) -> DoctorCheck {
        let id = "collector.usage-ledger"
        guard let ledger = daemon.ledger else {
            return DoctorCheck(id: id, area: "app", status: "warning",
                               summary: "This build runs no usage ledger, so the Mac gets no usage facts from this machine.")
        }
        let status = ledger.status
        guard let outcome = status.outcome, let finished = status.finishedAt else {
            return DoctorCheck(id: id, area: "app", status: "warning",
                               summary: "The usage ledger has not finished a round yet.")
        }
        var notes: [String] = []
        if let failure = outcome.ledgerFailure {
            notes.append(failure == "ledger_unavailable"
                ? "The usage ledger in the data folder could not be opened."
                : "The last usage ledger round could not be written.")
        }
        if !outcome.deferredSources.isEmpty {
            let count = outcome.deferredSources.count
            notes.append("\(count) tool database\(count == 1 ? " was" : "s were") busy and \(count == 1 ? "is" : "are") read next round.")
        }
        if !outcome.failedSources.isEmpty {
            let count = outcome.failedSources.count
            notes.append("\(count) tool database\(count == 1 ? "" : "s") could not be read.")
        }
        // #244: a profile that stays unread is named by its reason and the
        // day of its last successful read, not only counted.
        if let stalled = HermesLedgerStalls.collectorNote(outcome.hermesStalls) { notes.append(stalled) }
        if outcome.cliFailedFiles > 0 {
            notes.append("\(outcome.cliFailedFiles) transcript\(outcome.cliFailedFiles == 1 ? "" : "s") could not be read.")
        }
        if outcome.hasBacklog { notes.append("Older transcripts are still being read.") }
        let published: String
        switch outcome.publication {
        case .written, .unchanged:
            published = "Usage facts published for the Mac; last round \(ControlTime.string(finished))."
        case .notPublished(let reason):
            let retained = status.publishedAt.map { " The file served is from \(ControlTime.string($0))." } ?? ""
            published = "Usage facts not published (\(reason)); last round \(ControlTime.string(finished))." + retained
        }
        let healthy: Bool = {
            guard outcome.ledgerFailure == nil, outcome.failedSources.isEmpty, outcome.cliFailedFiles == 0,
                  outcome.hermesStalls.isEmpty else { return false }
            if case .notPublished = outcome.publication { return false }
            return true
        }()
        return DoctorCheck(id: id, area: "app", status: healthy ? "ok" : "warning",
                           summary: ([published] + notes).joined(separator: " "))
    }
}
