import Foundation
import ClaudeVisualizerCore

/// Keys, the Other Mac pairing, provider connections, spending limits and
/// self-hosted names, each through the owner its Settings page uses
/// (agent-cli lane). A secret that arrives here (`peer key set`, `providers
/// key set`) goes to its Keychain owner and nowhere else: it is never logged,
/// never put in an answer and never kept by the router.
@MainActor
extension AppControlHost {

    // MARK: - Access keys

    func listKeys(_ args: [String: Any]) -> ControlReply {
        let now = Date()
        let rows = services.accessKeyList(includeRevoked: AppControlArgs.flag(args, "all")).map { KeyRow($0, now: now) }
        return .ok(KeysResult(keys: rows, requireKeyOnThisMac: services.requireKeyOnThisMac,
                              recoveryNote: services.accessKeys.recoveryNote).json)
    }

    /// The listeners rebind before `createAccessKey` returns, so a dashboard
    /// key's answer already lists the addresses it opened.
    func createKey(_ args: [String: Any]) -> ControlReply {
        let name = AppControlArgs.string(args, "name") ?? ""
        var scopes: [AccessKeyScope] = []
        for text in AppControlArgs.strings(args, "scope") {
            guard let scope = AccessKeyScope(rawValue: text) else {
                return .failure(.usage("invalid_value", "--scope takes dashboard or peer; got \"\(text.prefix(40))\"."))
            }
            if !scopes.contains(scope) { scopes.append(scope) }
        }
        let expiresAt: Date?
        switch AccessKeyExpiry.parse(AppControlArgs.string(args, "expires") ?? "never") {
        case .success(let date): expiresAt = date
        case .failure:
            return .failure(.usage("invalid_value", "--expires takes never, 30d, 12h, 2w, YYYY-MM-DD or an ISO time."))
        }
        let created: AccessKeyCreated
        do {
            created = try services.createAccessKey(name: name, scopes: scopes, expiresAt: expiresAt)
        } catch let error as AccessKeyError {
            return .failure(.from(error))
        } catch {
            return .failure(.failed("store_unavailable", "The key list could not be saved."))
        }
        var dashboard: KeyCreatedDashboard?
        if scopes.contains(.dashboard) {
            let networks: [DashboardNetworkScope] = [.lan, .tailscale]
            dashboard = AppControlListeners.dashboardGuide(
                enabled: services.dashboardEnabled, urls: services.dashboardRemoteURLs,
                networks: networks.map { AppControlListeners.reach(services.dashboardNetworkStatus($0)) })
        }
        let peerGuide = scopes.contains(.peer)
            ? AppControlListeners.peerGuide(sharingOn: peer.enabled && (services.peerNetwork.lan || services.peerNetwork.tailscale))
            : nil
        let result = KeyCreatedResult(key: KeyRow(created.summary), secret: created.secret,
                                      dashboard: dashboard, peer: peerGuide)
        return .ok(result.json)
    }

    /// Safe to repeat: the store's `revokeIfNeeded` answers a name left only
    /// on keys that are already revoked (an agent retrying after a timeout)
    /// with that key, and `KeyChangeResult` says `changed: false` and
    /// "already revoked". A name no key ever had is still not found (exit 6).
    func revokeKey(_ args: [String: Any]) -> ControlReply {
        let name = AppControlArgs.string(args, "name") ?? ""
        do {
            return .ok(KeyChangeResult(try services.revokeAccessKey(name: name)).json)
        } catch let error as AccessKeyError {
            return .failure(.from(error))
        } catch {
            return .failure(.failed("store_unavailable", "The key list could not be saved."))
        }
    }

    func renameKey(_ args: [String: Any]) -> ControlReply {
        do {
            let renamed = try services.renameAccessKey(from: AppControlArgs.string(args, "old") ?? "",
                                                       to: AppControlArgs.string(args, "new") ?? "")
            return .ok(KeyChangeResult(key: KeyRow(renamed)).json)
        } catch let error as AccessKeyError {
            return .failure(.from(error))
        } catch {
            return .failure(.failed("store_unavailable", "The key list could not be saved."))
        }
    }

    // MARK: - Other Mac

    /// Both addresses are checked before either is saved, with the same
    /// rules as `settings set` (IP addresses only; a bare IPv6 address is
    /// stored bracketed, the form the app connects with).
    func setPeerAddress(_ args: [String: Any]) async -> ControlReply {
        switch machineTarget(args) {
        case .failure(let failure): return .failure(failure)
        case .success(let connection?): return await setAdditionalAddress(connection, args)
        case .success(nil): break
        }
        func parsed(_ key: String, _ id: String) -> Result<String?, ControlFailure> {
            guard let text = AppControlArgs.string(args, key) else { return .success(nil) }
            guard let spec = SettingsCatalog.spec(id) else { return .failure(Self.unknownSetting(id)) }
            switch SettingsCatalog.parse(text, for: spec) {
            case .failure(let failure): return .failure(failure)
            case .success(.string(let address)): return .success(address)
            case .success: return .failure(.usage("invalid_value", "\(id) takes an IP address."))
            }
        }
        let lan: String?
        let tailscale: String?
        switch (parsed("lan", "network.other-mac.lan-address"), parsed("tailscale", "network.other-mac.tailscale-address")) {
        case (.failure(let failure), _), (_, .failure(let failure)): return .failure(failure)
        case (.success(let first), .success(let second)): (lan, tailscale) = (first, second)
        }
        guard lan != nil || tailscale != nil else {
            return .failure(.usage("missing_option", "peer address needs --lan IP, --tailscale IP, or both."))
        }
        // #222: the same save as Settings, refused for a machine already listed.
        let changed: Bool
        switch Self.addressSaveReply(await peers.saveAddresses(connectionID: PeerConnectionList.primaryID,
                                                               lan: lan, tailscale: tailscale)) {
        case .failure(let failure): return .failure(failure)
        case .success(let saved): changed = saved
        }
        return .ok(PeerAddressResult(lanAddress: peer.lanAddress, tailscaleAddress: peer.address, changed: changed).json)
    }

    /// #222: what one `PeerConnections.saveAddresses` answer means for a
    /// command: changed or not, or why nothing was saved.
    static func addressSaveReply(_ save: PeerConnections.AddressSave) -> Result<Bool, ControlFailure> {
        switch save {
        case .unchanged: return .success(false)
        case .saved: return .success(true)
        case .refused(let message): return .failure(.usage("machine_already_listed", message + ". Nothing was saved."))
        case .superseded:
            return .failure(.refused("machine_changed", "This machine's addresses were changed again while this command checked them. Nothing was saved by it."))
        case .removed:
            return .failure(.usage("unknown_machine", "That machine was removed while its addresses were checked. peer machines lists them."))
        }
    }

    /// The key the OTHER Mac created for this one, saved in the same Keychain
    /// item Settings › Other Mac uses. Saving the key already stored is a
    /// no-op (`changed: false`).
    func setPeerKey(_ args: [String: Any]) -> ControlReply {
        switch machineTarget(args) {
        case .failure(let failure): return .failure(failure)
        case .success(let connection?): return setAdditionalKey(connection, args)
        case .success(nil): break
        }
        let secret = (AppControlArgs.string(args, "secret") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !secret.isEmpty else {
            return .failure(.usage("secret_required", "No key arrived. Pipe it on standard input: pbpaste | visualizer peer key set"))
        }
        if services.peerTokenStored, services.peerAccessToken == secret {
            return .ok(PeerKeyResult(stored: true, changed: false).json)
        }
        guard (16...512).contains(secret.utf8.count) else {
            return .failure(.usage("invalid_value", "The key from the first machine is 16 to 512 characters long."))
        }
        guard services.savePeerToken(secret) else {
            return .failure(.failed("key_not_saved", services.peerTokenError ?? "The key from the first machine could not be saved."))
        }
        return .ok(PeerKeyResult(stored: services.peerTokenStored, changed: true).json)
    }

    func removePeerKey(_ args: [String: Any]) -> ControlReply {
        switch machineTarget(args) {
        case .failure(let failure): return .failure(failure)
        case .success(let connection?): return removeAdditionalKey(connection)
        case .success(nil): break
        }
        guard services.peerTokenStored else { return .ok(PeerKeyResult(stored: false, changed: false).json) }
        guard services.removePeerToken() else {
            return .failure(.failed("key_not_removed", services.peerTokenError ?? "The key from the first machine could not be removed."))
        }
        return .ok(PeerKeyResult(stored: services.peerTokenStored, changed: true).json)
    }

    // MARK: - Providers

    func providerDirectory() -> ControlReply {
        let result = Self.providerDirectorySnapshot(scanner: scanner)
        return .ok(result.json, partial: result.coverage != .available)
    }

    /// Both Settings and the CLI project the same in-memory values. Export
    /// already uses DisplayPreferences. Don't load them before that point.
    static func providerDirectorySnapshot(scanner: SessionScanner) -> ProviderDirectoryResult {
        let ready = scanner.hasPublishedLocalSnapshot
        let prefs = ready ? DisplayPreferences.shared : nil
        let readers = BalanceRefreshCoordinator.readers
        let accounts = ProviderDirectory.macAccounts(
            claude: .claude(scanner.claudeQuotaReadHealth),
            codex: .codex(scanner.collectedCodexAccounts),
            glm: .openCode(prefs?.glmConnectorToggles, receipt: scanner.glmCapacityReceipt?.state),
            kimi: .openCode(prefs?.kimiConnectorToggles, receipt: scanner.kimiCapacityReceipt?.state),
            nous: Self.nousState(readers?.nous.signInState),
            deepSeek: readers.map { reader in
                switch reader.deepSeek.credentialState {
                case .stored: return .stored
                case .missing: return .missing
                case .unavailable: return .unavailable
                }
            } ?? .unknown,
            openRouter: readers.map { reader in
                switch reader.openRouter.credentialState {
                case .stored: return .stored
                case .missing: return .missing
                case .unavailable: return .unavailable
                }
            } ?? .unknown)
        return ProviderDirectoryResult(
            coverage: ready ? .available : .unavailable,
            observations: ready ? scanner.allSessions.compactMap(Self.directoryObservation) : [],
            accounts: accounts)
    }

    static func directoryObservation(_ session: ClaudeSession) -> ProviderDirectory.Observation? {
        guard session.liveRosterStatus != "dead", session.hermesConversation?.kind != .placeholder else { return nil }
        return .init(tool: session.provider,
                     recordedBackend: session.runtimeProviderIsConfiguredOnly ? nil : session.runtimeProvider)
    }

    static func nousState(_ state: NousPortalAccountCoordinator.SignInState?) -> ProviderDirectory.State {
        switch state {
        case .signedIn: return .signedIn
        case .signedOut: return .signedOut
        case .expired: return .expired
        case .unknown, nil: return .unknown
        }
    }

    func providerRows() -> [ProviderRow] {
        let deepSeek = DeepSeekBalanceCoordinator.shared
        let openRouter = OpenRouterAccountCoordinator.shared
        let nous = NousPortalAccountCoordinator.shared
        let prefs = DisplayPreferences.shared

        let deepSeekConnected = deepSeek.credentialState == .stored
        var deepSeekError: String?
        if case .unavailable(let reason) = deepSeek.credentialState { deepSeekError = reason }
        if deepSeekConnected, deepSeek.observation == nil, !deepSeek.isRefreshing { deepSeekError = deepSeek.message }

        let openRouterConnected = openRouter.credentialState == .stored
        var openRouterError: String?
        if case .unavailable(let reason) = openRouter.credentialState { openRouterError = reason }
        if openRouterConnected, openRouter.credits == nil, !openRouter.isRefreshing { openRouterError = openRouter.message }

        let nousState: NousPortalProviderRow.SignInState
        switch nous.signInState {
        case .unknown: nousState = .unknown
        case .signedOut: nousState = .signedOut
        case .signedIn: nousState = .signedIn
        case .expired: nousState = .expired
        }
        let glmOn = prefs.glmCapacityConnectorDisclosureAccepted && prefs.glmCapacityConnectorEnabled
            && prefs.glmCapacityConnectorDisplayEnabled
        let kimiOn = prefs.kimiCapacityConnectorDisclosureAccepted && prefs.kimiCapacityConnectorEnabled
            && prefs.kimiCapacityConnectorDisplayEnabled
        let glm = scanner.glmCapacityObservation
        let kimi = scanner.kimiCapacityObservation

        return [
            ProviderRow(id: "deepseek", name: "DeepSeek", connected: deepSeekConnected, kind: "balance",
                        balance: deepSeek.observation.map { observation in
                            observation.balances.map { CLIAmount(currency: $0.currency, total: AppControlMoney.decimalText($0.total)) }
                        },
                        limitsSummary: nil, lastCheckedAt: deepSeek.observation?.observedAt, error: deepSeekError,
                        signInCommand: nil),
            ProviderRow(id: "openrouter", name: "OpenRouter", connected: openRouterConnected, kind: "balance",
                        balance: openRouter.credits.map { [CLIAmount(currency: "USD", total: AppControlMoney.decimalText($0.balance))] },
                        limitsSummary: nil, lastCheckedAt: openRouter.credits?.observedAt, error: openRouterError,
                        signInCommand: nil),
            // #113: the same Connected / Checking… / Not checked yet / Not
            // connected / Sign-in expired as Settings › Providers.
            NousPortalProviderRow.row(state: nousState, isRefreshing: nous.isRefreshing,
                                      balanceUSD: nous.balance.map { AppControlMoney.decimalText($0.balance) },
                                      lastCheckedAt: nous.balance?.observedAt, message: nous.message,
                                      signInCommand: NousPortalLogin.signInCommand),
            ProviderRow(id: "glm", name: "GLM Coding Plan", connected: glmOn, kind: "limits", balance: nil,
                        limitsSummary: glmOn ? Self.limitsSummary(glm) : nil, lastCheckedAt: glmOn ? glm?.observedAt : nil,
                        error: glmOn ? glm?.lastSafeErrorCode : nil, signInCommand: nil),
            ProviderRow(id: "kimi", name: "Kimi Code", connected: kimiOn, kind: "limits", balance: nil,
                        limitsSummary: kimiOn ? Self.limitsSummary(kimi) : nil, lastCheckedAt: kimiOn ? kimi?.observedAt : nil,
                        error: kimiOn ? kimi?.lastSafeErrorCode : nil, signInCommand: nil),
        ]
    }

    static func limitsSummary(_ observation: SubscriptionCapacityObservation?) -> String? {
        guard let observation else { return "Not read yet." }
        guard !observation.windows.isEmpty else { return "No limits in the last reading (\(observation.state.rawValue))." }
        return observation.windows.map { "\($0.limitName ?? $0.limitID) \($0.usedPercent)%" }.joined(separator: " · ")
    }

    func listProviders() -> ControlReply {
        .ok(ProvidersResult(providers: providerRows()).json)
    }

    /// Saves a DeepSeek API key or an OpenRouter management key in this
    /// Mac's Keychain, exactly as Settings › Providers does (which also reads
    /// the balance at once). The key already stored is never read back to
    /// compare, so a save always counts as a change.
    func setProviderKey(_ args: [String: Any]) -> ControlReply {
        let provider = AppControlArgs.string(args, "provider") ?? ""
        let secret = (AppControlArgs.string(args, "secret") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !secret.isEmpty else {
            return .failure(.usage("secret_required", "No key arrived. Pipe it on standard input, or use --from-file PATH."))
        }
        switch provider {
        case "deepseek":
            let coordinator = DeepSeekBalanceCoordinator.shared
            guard coordinator.save(apiKey: secret) else {
                return .failure(.failed("key_not_saved", coordinator.message ?? "The DeepSeek key could not be saved."))
            }
        case "openrouter":
            let coordinator = OpenRouterAccountCoordinator.shared
            guard coordinator.save(managementKey: secret) else {
                return .failure(.failed("key_not_saved", coordinator.message ?? "The OpenRouter key could not be saved."))
            }
        default:
            return .failure(.usage("invalid_value", "providers key set takes deepseek or openrouter."))
        }
        return providerChange(provider, changed: true)
    }

    func removeProviderKey(_ args: [String: Any]) -> ControlReply {
        let provider = AppControlArgs.string(args, "provider") ?? ""
        switch provider {
        case "deepseek":
            let coordinator = DeepSeekBalanceCoordinator.shared
            guard coordinator.credentialState != .missing else { return providerChange(provider, changed: false) }
            coordinator.deleteCredential()
            guard coordinator.credentialState == .missing else {
                return .failure(.failed("key_not_removed", coordinator.message ?? "The DeepSeek key could not be removed."))
            }
        case "openrouter":
            let coordinator = OpenRouterAccountCoordinator.shared
            guard coordinator.credentialState != .missing else { return providerChange(provider, changed: false) }
            coordinator.deleteCredential()
            guard coordinator.credentialState == .missing else {
                return .failure(.failed("key_not_removed", coordinator.message ?? "The OpenRouter key could not be removed."))
            }
        default:
            return .failure(.usage("invalid_value", "providers key remove takes deepseek or openrouter."))
        }
        return providerChange(provider, changed: true)
    }

    private func providerChange(_ provider: String, changed: Bool) -> ControlReply {
        guard let row = providerRows().first(where: { $0.id == provider }) else {
            return .failure(.usage("invalid_value", "Unknown provider."))
        }
        return .ok(ProviderChangeResult(provider: row, changed: changed).json)
    }

    /// What `providers refresh` takes; anything else is a usage error rather
    /// than a refresh of nothing.
    static let refreshableProviders: Set<String> = ["deepseek", "openrouter", "nous", "all"]

    /// Reads the balances again now, through the same refresh as the
    /// Settings Refresh buttons, and answers when the reads finish (Nous can
    /// take up to about 40 seconds when Hermes renews the sign-in).
    func refreshProviders(_ args: [String: Any]) async -> ControlReply {
        let which = AppControlArgs.string(args, "provider") ?? "all"
        guard Self.refreshableProviders.contains(which) else {
            return .failure(.usage("invalid_value", "providers refresh takes deepseek, openrouter, nous or all; got \"\(which.prefix(40))\"."))
        }
        let deepSeek = DeepSeekBalanceCoordinator.shared
        let openRouter = OpenRouterAccountCoordinator.shared
        let nous = NousPortalAccountCoordinator.shared
        if which == "all" || which == "deepseek", deepSeek.credentialState != .missing { deepSeek.refresh() }
        if which == "all" || which == "openrouter", openRouter.credentialState != .missing {
            openRouter.refresh()
            openRouter.refreshKeys()
        }
        if which == "all" || which == "nous" {
            nous.refresh()
            nous.refreshSpend()
        }
        let deadline = Date().addingTimeInterval(45)
        while Date() < deadline,
              deepSeek.isRefreshing || openRouter.isRefreshing || openRouter.isRefreshingKeys || nous.isRefreshing {
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return listProviders()
    }

    // MARK: - Monthly spending limits

    func budgetRows() -> [BudgetRow] {
        let coordinator = UsageProviderBudgetCoordinator.shared
        return coordinator.budgets.map { budget in
            var spent: String?
            if case .matched(let display)? = coordinator.currentMonthSpendEvidence(forProviderRoute: budget.providerRouteID) {
                spent = AppControlMoney.usd(fromDisplay: display)
            }
            return BudgetRow(route: budget.providerRouteID,
                             monthlyLimitUSD: AppControlMoney.usd(micros: budget.monthlyLimitMicroUSD),
                             spentThisMonthUSD: spent)
        }
    }

    func listBudgets() -> ControlReply {
        let coordinator = UsageProviderBudgetCoordinator.shared
        if let reason = coordinator.unreadableReason {
            return .failure(.unavailable("budgets_unreadable", "The spending-limits file could not be read (\(reason)); fix it in Settings › Usage & reports."))
        }
        return .ok(BudgetsResult(budgets: budgetRows()).json)
    }

    func setBudget(_ args: [String: Any]) -> ControlReply {
        let coordinator = UsageProviderBudgetCoordinator.shared
        let text = AppControlArgs.string(args, "usd") ?? ""
        guard let micros = AppControlMoney.micros(fromUSD: text), micros <= UsageProviderBudget.maximumMonthlyMicroUSD else {
            return .failure(.usage("invalid_value", "budgets set takes an amount in US dollars such as 25 or 12.50."))
        }
        let raw = AppControlArgs.string(args, "route") ?? ""
        guard !AccessKeyStore.nameLooksLikeSecret(raw) else {
            return .failure(.usage("invalid_value", "A provider route must not be a key or token."))
        }
        let route: String
        do {
            route = try UsageProviderBudget(providerRouteID: raw, monthlyLimitMicroUSD: micros).providerRouteID
        } catch {
            return .failure(.usage("invalid_value", "The route is not valid. Use the provider route Usage reports shows, such as nous-portal."))
        }
        if coordinator.budget(forProviderRoute: route)?.monthlyLimitMicroUSD == micros {
            return .ok(BudgetChangeResult(route: route, budget: budgetRows().first { $0.route == route }, changed: false).json)
        }
        guard coordinator.setBudget(providerRouteID: route, monthlyLimitMicroUSD: micros) else {
            return .failure(.refused("budget_not_saved", "The spending limit was not saved (\(coordinator.lastSaveFailedReason ?? "unknown reason"))."))
        }
        return .ok(BudgetChangeResult(route: route, budget: budgetRows().first { $0.route == route }, changed: true).json)
    }

    func removeBudget(_ args: [String: Any]) -> ControlReply {
        let coordinator = UsageProviderBudgetCoordinator.shared
        let raw = AppControlArgs.string(args, "route") ?? ""
        guard !AccessKeyStore.nameLooksLikeSecret(raw),
              let route = try? UsageProviderBudget(providerRouteID: raw, monthlyLimitMicroUSD: 0).providerRouteID else {
            return .failure(.usage("invalid_value", "The route is not valid. Use a provider route, never a key or token."))
        }
        guard coordinator.budget(forProviderRoute: route) != nil else {
            return .ok(BudgetChangeResult(route: route, budget: nil, changed: false).json)
        }
        guard coordinator.removeBudget(providerRouteID: route) else {
            return .failure(.refused("budget_not_saved", "The spending limit was not removed (\(coordinator.lastSaveFailedReason ?? "unknown reason"))."))
        }
        return .ok(BudgetChangeResult(route: route, budget: nil, changed: true).json)
    }

    // MARK: - Self-hosted names

    private var storedNames: [String: String] {
        UserDefaults.standard.dictionary(forKey: SelfHostedNameRules.defaultsKey) as? [String: String] ?? [:]
    }

    func listNames() -> ControlReply {
        let rows = storedNames.sorted { $0.key < $1.key }.map { NameRow(host: $0.key, name: $0.value) }
        return .ok(NamesResult(names: rows).json)
    }

    /// Same rules as Settings › Connections › Self-hosted names: a private
    /// address (a .local name or a private IP) and a name of 1–64 characters.
    func setName(_ args: [String: Any]) -> ControlReply {
        let rawHost = AppControlArgs.string(args, "host") ?? ""
        let rawName = AppControlArgs.string(args, "name") ?? ""
        // Metadata is saved in plain text and returned by read commands.
        // Apply the key-name secret checks before either persistence or reply,
        // including requests sent directly to the control socket, not the CLI.
        guard !AccessKeyStore.nameLooksLikeSecret(rawHost), !AccessKeyStore.nameLooksLikeSecret(rawName) else {
            return .failure(.usage("invalid_value", "A server address or display name must not be a key or token."))
        }
        guard let host = SelfHostedNameRules.host(rawHost), !AccessKeyStore.nameLooksLikeSecret(host) else {
            return .failure(.usage("invalid_value", "names set takes your own server's address on a private network, for example http://server.local:8000."))
        }
        guard let name = SelfHostedNameRules.name(rawName) else {
            return .failure(.usage("invalid_value", "The name must be 1 to 64 characters."))
        }
        var names = storedNames
        let changed = names[host] != name
        if changed {
            names[host] = name
            UserDefaults.standard.set(names, forKey: SelfHostedNameRules.defaultsKey)
            // An open Self-hosted names page reloads instead of writing its
            // older list back on its next change.
            SettingsChangeNotice.post(SettingsChangeNotice.selfHostedNames)
        }
        return .ok(NameChangeResult(host: host, name: NameRow(host: host, name: name), changed: changed).json)
    }

    func removeName(_ args: [String: Any]) -> ControlReply {
        let raw = AppControlArgs.string(args, "host") ?? ""
        guard !AccessKeyStore.nameLooksLikeSecret(raw), let host = SelfHostedNameRules.host(raw),
              !AccessKeyStore.nameLooksLikeSecret(host) else {
            return .failure(.usage("invalid_value", "Use your server's address on a private network, never a key or token."))
        }
        var names = storedNames
        guard names.removeValue(forKey: host) != nil else {
            return .ok(NameChangeResult(host: host, name: nil, changed: false).json)
        }
        UserDefaults.standard.set(names, forKey: SelfHostedNameRules.defaultsKey)
        SettingsChangeNotice.post(SettingsChangeNotice.selfHostedNames)
        return .ok(NameChangeResult(host: host, name: nil, changed: true).json)
    }
}
