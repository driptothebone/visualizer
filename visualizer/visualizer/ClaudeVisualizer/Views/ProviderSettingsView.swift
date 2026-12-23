import AppKit
import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

/// Settings › Providers (#209): the list, then one page per provider or tool
/// with everything about it — account state and its fix, key, limit bars,
/// spending limit, folders and profiles. Nothing about a provider lives on
/// another page.
///
/// Opening the list must never initialize one of the account services: it
/// reads only the readers that already run. A provider's page may.
struct ProviderSettingsView: View {
    let scanner: SessionScanner
    @State private var selectedProvider: ProviderPage?
    /// Keys the person chose to retry while Settings is open (#123).
    @State private var retriedKeys: Set<ProviderPage> = []
    /// Bumped when a folder is chosen or reset, so the folder rows reread.
    @State private var folderRevision = 0
    private var prefs: DisplayPreferences { .shared }

    var body: some View {
        // Receipt getters are not observable themselves. Follow the scanner's
        // corresponding local publications, never the peer-merged gauges.
        let _ = scanner.publishedGLMCapacityObservation
        let _ = scanner.publishedKimiCapacityObservation
        let _ = folderRevision
        let directory = AppControlHost.providerDirectorySnapshot(scanner: scanner)
        let accounts = directory.accounts.map { presentation(for: $0) }
        let registry = SourceRegistry.current
        let rows = ProviderListRow.rows(directory: directory, accounts: accounts,
                                        folders: folderHealth(registry), readings: listReadings)
        if let selectedProvider, let row = rows.first(where: { $0.page == selectedProvider }) {
            VStack(alignment: .leading, spacing: 14) {
                SettingsBackRow(title: String(localized: "Providers", bundle: VisualizerLocalization.bundle)) {
                    withAnimation(.snappy(duration: 0.15)) { self.selectedProvider = nil }
                }
                ProviderPageView(
                    model: model(for: selectedProvider, row: row, directory: directory,
                                 account: accounts.first { $0.page == selectedProvider }, registry: registry),
                    actions: actions(for: selectedProvider)
                )
                .id(selectedProvider)
            }
        } else {
            VStack(alignment: .leading, spacing: 14) {
                ProviderDirectoryView(rows: rows) { provider in
                    withAnimation(.snappy(duration: 0.15)) { selectedProvider = provider }
                }
                UsageProviderBudgetsSettingsView(excludedRoutes: ProviderSpendingLimit.ownPageRoutes)
            }
        }
    }

    // MARK: List

    private func folderHealth(_ registry: SourceRegistry) -> [SourceRegistry.Kind: SourceRegistry.Health] {
        Dictionary(uniqueKeysWithValues: SourceRegistry.Kind.allCases.map { ($0, registry.primary($0).health) })
    }

    /// The main reading per row, from data already published and from
    /// running readers only.
    private var listReadings: [ProviderPage: String] {
        var readings: [ProviderPage: String] = [:]
        readings[.claude] = ProviderReadings.limits(fiveHour: scanner.rateLimits?.fiveHour, weekly: scanner.rateLimits?.sevenDay)
        readings[.codex] = ProviderReadings.limits(fiveHour: scanner.sharedCodexRateLimits?.fiveHour,
                                                   weekly: scanner.sharedCodexRateLimits?.sevenDay)
        if let readers = BalanceRefreshCoordinator.readers {
            if let balance = readers.deepSeek.observation?.balances.first {
                readings[.deepSeek] = balance.total.formatted(.currency(code: balance.currency))
            }
            if let credits = readers.openRouter.credits {
                readings[.openRouter] = credits.balance.formatted(.currency(code: "USD"))
            }
            if readers.nous.signInState == .signedIn, let balance = readers.nous.balance {
                readings[.nous] = balance.balance.formatted(.currency(code: "USD"))
            }
        }
        return readings
    }

    /// Runs only from a Retry button. Without running readers there is
    /// nothing to retry, and none is created here.
    private func retryKeys(_ pages: [ProviderPage]) {
        guard let readers = BalanceRefreshCoordinator.readers else { return }
        retriedKeys.formUnion(BalanceKeyRetry.run(pages, deepSeek: readers.deepSeek, openRouter: readers.openRouter))
    }

    private func presentation(for account: ProviderAccountRow) -> ProviderAccountPresentation {
        var item = ProviderAccountPresentation(account: account)
        item.retried = item.page.map(retriedKeys.contains) ?? false
        guard let readers = BalanceRefreshCoordinator.readers else { return item }
        switch account.feature {
        case .deepSeekBalance where account.state == .stored:
            let reader = readers.deepSeek
            item.checking = reader.isRefreshing
            let emptyBalance = reader.observation.map { !$0.isAvailable || $0.balances.isEmpty } ?? false
            item.readFailed = !item.checking && (reader.message != nil || emptyBalance)
        case .openRouterBalance where account.state == .stored:
            item.checking = readers.openRouter.isRefreshing
            item.readFailed = !item.checking && readers.openRouter.message != nil
        case .nousPortal:
            item.checking = readers.nous.isRefreshing
            item.readFailed = account.state != .expired && readers.nous.message != nil
        default: break
        }
        return item
    }

    // MARK: One page

    private var deepSeek: DeepSeekBalanceCoordinator { .shared }
    private var openRouter: OpenRouterAccountCoordinator { .shared }
    private var nous: NousPortalAccountCoordinator { .shared }
    private var budgets: UsageProviderBudgetCoordinator { .shared }

    private func model(for page: ProviderPage, row: ProviderListRow, directory: ProviderDirectoryResult,
                       account: ProviderAccountPresentation?, registry: SourceRegistry) -> ProviderPageModel {
        var model = ProviderPageModel(page: page, status: row.status, guidance: account?.guidance)
        if let tool = page.tool {
            model.activity = directory.activity.filter { $0.tool == tool }
                .map { ProviderActivityLine(backend: ProviderBackendName.name($0.backend), sessions: $0.sessions) }
        }
        if let kind = page.folderKind {
            model.folders = ProviderFolderLine.lines(registry.all(kind).filter { $0.profileName == nil })
        }
        switch page {
        case .claude:
            model.limitBars = [
                ProviderToggle(title: String(localized: "5-hour limit", bundle: VisualizerLocalization.bundle),
                               isOn: binding(\.showClaudeFiveHourRow)),
                ProviderToggle(title: String(localized: "Weekly limit", bundle: VisualizerLocalization.bundle),
                               isOn: binding(\.showClaudeWeeklyRow)),
                ProviderToggle(title: String(localized: "Fable 5 weekly limit", bundle: VisualizerLocalization.bundle),
                               isOn: binding(\.showClaudeFableRow)),
            ]
            model.guide = [ProviderGuide.hiddenBars]
        case .codex:
            model.limitBars = [
                ProviderToggle(title: String(localized: "5-hour limit", bundle: VisualizerLocalization.bundle),
                               isOn: binding(\.showCodexFiveHourRow)),
                ProviderToggle(title: String(localized: "Weekly limit", bundle: VisualizerLocalization.bundle),
                               isOn: binding(\.showCodexWeeklyRow)),
            ]
            model.guide = [ProviderGuide.hiddenBars]
        case .hermes:
            model.profiles = registry.sources.filter { $0.kind == .hermes && $0.profileName != nil }
                .map { ProviderProfileLine(name: $0.profileName ?? $0.label, health: ProviderFolderLine.healthText($0.health)) }
            model.guide = [ProviderGuide.greyHermesRow]
        case .opencode, .antigravity:
            break
        case .glm:
            model.connector = ProviderConnector(
                accepted: prefs.glmCapacityConnectorDisclosureAccepted,
                disclosure: GLMQuotaDisclosure.activation,
                isOn: connectorBinding(glm: true))
        case .kimi:
            model.connector = ProviderConnector(
                accepted: prefs.kimiCapacityConnectorDisclosureAccepted,
                disclosure: KimiQuotaDisclosure.activation,
                isOn: connectorBinding(glm: false))
        case .nous:
            model.limitBars = [
                ProviderToggle(title: String(localized: "Usage-window limits", bundle: VisualizerLocalization.bundle),
                               isOn: binding(\.showNousGauges)),
            ]
            if nous.signInState == .signedIn, let balance = nous.balance {
                model.balances = [ProviderBalanceLine(title: balanceTitle(account),
                                                      amount: balance.balance.formatted(.currency(code: "USD")))]
            }
            model.nous = ProviderNousState(
                showSignIn: nous.signInState != .signedIn,
                signInOpen: !(account?.readFailed ?? false) && (nous.signInState == .signedOut || nous.signInState == .expired),
                checking: nous.isRefreshing,
                message: nous.signInState == .expired ? nil : nous.message)
        case .deepSeek:
            if let observation = deepSeek.observation {
                if observation.isAvailable, !observation.balances.isEmpty {
                    model.balances = observation.balances.map { balance in
                        ProviderBalanceLine(
                            title: balanceTitle(account),
                            amount: balance.total.formatted(.currency(code: balance.currency)),
                            help: VisualizerLocalization.format("Granted %@ · topped up %@",
                                balance.granted.formatted(.currency(code: balance.currency)),
                                balance.toppedUp.formatted(.currency(code: balance.currency))))
                    }
                } else {
                    model.balanceMissing = true
                }
            }
            model.key = keyState(account: account, saved: deepSeek.credentialState != .missing,
                                 refreshing: deepSeek.isRefreshing, message: deepSeek.message,
                                 placeholder: "DeepSeek API key")
            model.spending = spending(route: "deepseek")
            model.guide = [ProviderGuide.keychainApproval]
        case .openRouter:
            if let credits = openRouter.credits {
                var help = ""
                if let bought = credits.totalCredits, let used = credits.totalUsage {
                    help = VisualizerLocalization.format("Credits %@ · used %@", bought.formatted(.currency(code: "USD")),
                                                         used.formatted(.currency(code: "USD")))
                }
                model.balances = [ProviderBalanceLine(title: balanceTitle(account),
                                                      amount: credits.balance.formatted(.currency(code: "USD")), help: help)]
            }
            model.key = keyState(account: account, saved: openRouter.credentialState != .missing,
                                 refreshing: openRouter.isRefreshing || openRouter.isRefreshingKeys,
                                 message: openRouter.message, placeholder: "OpenRouter management key")
            model.keyProfiles = openRouter.keyProfiles.map(HermesOpenRouterKeys.displayName(forProfile:))
            model.spending = spending(route: "openrouter")
            model.guide = [ProviderGuide.openRouterKey, ProviderGuide.keychainApproval]
        }
        return model
    }

    private func balanceTitle(_ account: ProviderAccountPresentation?) -> String {
        (account?.readFailed ?? false) || account?.account.state == .unavailable
            ? VisualizerLocalization.text("Last known balance") : VisualizerLocalization.text("Balance")
    }

    private func keyState(account: ProviderAccountPresentation?, saved: Bool, refreshing: Bool,
                          message: String?, placeholder: String) -> ProviderKeyState {
        ProviderKeyState(placeholder: placeholder, saved: saved,
                         blocked: account?.keyNeedsApproval ?? false,
                         canRetry: account?.canRetryKey ?? false,
                         keychainItem: account?.keychainItem,
                         refreshing: refreshing,
                         message: message,
                         messageIsSuccess: message.map { $0.contains("saved") || $0.contains("removed") } ?? false)
    }

    private func spending(route: String) -> ProviderSpendingLimit {
        let budget = budgets.budgets.first { $0.providerRouteID == route }
        var spend: String?
        if let budget {
            switch budgets.currentMonthSpendEvidence(forProviderRoute: route) {
            case .matched(let actualDisplay):
                spend = VisualizerLocalization.format("%@ this month", VisualizerLocalization.argument(actualDisplay))
            case .noMatchingActualSpend: spend = VisualizerLocalization.text("No spending yet")
            case .unavailable: spend = VisualizerLocalization.text("Spending couldn't be read")
            case .loading, nil: spend = nil
            }
        }
        return ProviderSpendingLimit(
            route: route,
            monthlyLimit: budget.map { SpendingLimitInput.formatUSD($0.monthlyLimitMicroUSD) },
            spend: spend,
            error: budgets.stateNeedsAttention
                ? VisualizerLocalization.text("The spending-limits file couldn't be read, so editing is paused. Nothing was reset.")
                : budgets.lastSaveFailedReason.map { VisualizerLocalization.format("Couldn't save that change: %@", VisualizerLocalization.argument($0)) })
    }

    private func binding(_ path: ReferenceWritableKeyPath<DisplayPreferences, Bool>) -> Binding<Bool> {
        Binding(get: { prefs[keyPath: path] }, set: { prefs[keyPath: path] = $0 })
    }

    /// One human-facing switch per connector. Reading and displaying are one
    /// choice here; the old pair of switches made an enabled reader look hidden
    /// (or a visible row look broken).
    private func connectorBinding(glm: Bool) -> Binding<Bool> {
        Binding(
            get: {
                glm ? prefs.glmCapacityConnectorDisclosureAccepted && prefs.glmCapacityConnectorEnabled
                        && prefs.glmCapacityConnectorDisplayEnabled
                    : prefs.kimiCapacityConnectorDisclosureAccepted && prefs.kimiCapacityConnectorEnabled
                        && prefs.kimiCapacityConnectorDisplayEnabled
            },
            set: { enabled in
                if glm {
                    prefs.glmCapacityConnectorEnabled = enabled
                    prefs.glmCapacityConnectorDisplayEnabled = enabled
                } else {
                    prefs.kimiCapacityConnectorEnabled = enabled
                    prefs.kimiCapacityConnectorDisplayEnabled = enabled
                }
            }
        )
    }

    private func actions(for page: ProviderPage) -> ProviderPageActions {
        var actions = ProviderPageActions()
        actions.chooseFolder = { kind in chooseFolder(kind) }
        actions.resetFolder = { kind in
            UserDefaults.standard.removeObject(forKey: ProviderFolderLine.defaultsKey(kind))
            folderRevision += 1
        }
        actions.retryKey = { retryKeys([page]) }
        actions.setSpendingLimit = { route, microUSD in
            microUSD.map { budgets.setBudget(providerRouteID: route, monthlyLimitMicroUSD: $0) }
                ?? budgets.removeBudget(providerRouteID: route)
        }
        switch page {
        case .glm:
            actions.enableConnector = {
                prefs.glmCapacityConnectorDisclosureAccepted = true
                prefs.glmCapacityConnectorEnabled = true
                prefs.glmCapacityConnectorDisplayEnabled = true
            }
        case .kimi:
            actions.enableConnector = {
                prefs.kimiCapacityConnectorDisclosureAccepted = true
                prefs.kimiCapacityConnectorEnabled = true
                prefs.kimiCapacityConnectorDisplayEnabled = true
            }
        case .nous:
            actions.refresh = {
                nous.refresh()
                nous.refreshSpend()
            }
        case .deepSeek:
            actions.saveKey = { deepSeek.save(apiKey: $0) }
            actions.removeKey = { deepSeek.deleteCredential() }
            actions.refresh = { deepSeek.refresh() }
        case .openRouter:
            actions.saveKey = { openRouter.save(managementKey: $0) }
            actions.removeKey = { openRouter.deleteCredential() }
            actions.refresh = {
                openRouter.refresh()
                openRouter.refreshKeys()
            }
        case .claude, .codex, .hermes, .opencode, .antigravity:
            break
        }
        return actions
    }

    private func chooseFolder(_ kind: SourceRegistry.Kind) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = VisualizerLocalization.format("Choose the %@ data folder. Existing tool files are read only.",
                                                      VisualizerLocalization.argument(kind.rawValue))
        guard panel.runModal() == .OK, let url = panel.url else { return }
        UserDefaults.standard.set(url.path, forKey: ProviderFolderLine.defaultsKey(kind))
        folderRevision += 1
    }
}

// MARK: - The page, from plain values

/// Everything one provider page shows. Plain values and bindings, so a test
/// renders the exact page with synthetic data and no reader, Keychain or
/// settings store.
struct ProviderPageModel {
    let page: ProviderPage
    var status: SettingsStatus
    var guidance: String?
    var balances: [ProviderBalanceLine] = []
    /// The reader answered but reported no balance.
    var balanceMissing = false
    var key: ProviderKeyState?
    var limitBars: [ProviderToggle] = []
    var connector: ProviderConnector?
    var nous: ProviderNousState?
    var spending: ProviderSpendingLimit?
    var keyProfiles: [String] = []
    var folders: [ProviderFolderLine] = []
    var profiles: [ProviderProfileLine] = []
    var activity: [ProviderActivityLine] = []
    var guide: [(title: String, text: String)] = []
}

struct ProviderBalanceLine {
    let title: String
    let amount: String
    var help: String = ""
}

struct ProviderToggle {
    let title: String
    let isOn: Binding<Bool>
}

struct ProviderKeyState {
    let placeholder: String
    /// A key is saved (readable or not).
    let saved: Bool
    /// Saved, but this build may not read it until approved in Keychain Access.
    let blocked: Bool
    let canRetry: Bool
    let keychainItem: String?
    let refreshing: Bool
    let message: String?
    let messageIsSuccess: Bool
}

struct ProviderConnector {
    let accepted: Bool
    /// The Core-owned disclosure, shown verbatim before enabling.
    let disclosure: String
    let isOn: Binding<Bool>
}

struct ProviderNousState {
    let showSignIn: Bool
    let signInOpen: Bool
    let checking: Bool
    let message: String?
}

struct ProviderSpendingLimit {
    /// The routes whose limit is set on their provider's page, not in the list.
    static let ownPageRoutes: Set<String> = ["deepseek", "openrouter"]

    let route: String
    /// "$50.00", when a limit is set.
    let monthlyLimit: String?
    let spend: String?
    let error: String?
}

struct ProviderFolderLine: Identifiable {
    let id: String
    let kind: SourceRegistry.Kind
    let label: String
    let path: String
    let health: String
    /// Only a tool's main folder can be chosen; T3 Code's folders are read as found.
    let canChoose: Bool
    let isCustom: Bool

    static func defaultsKey(_ kind: SourceRegistry.Kind) -> String { "sources.\(kind.rawValue).root" }

    static func lines(_ sources: [SourceRegistry.Source]) -> [ProviderFolderLine] {
        sources.map { source in
            ProviderFolderLine(id: source.id, kind: source.kind, label: source.label, path: source.root.path,
                               health: healthText(source.health),
                               canChoose: source.provenance != .t3Provider,
                               isCustom: source.provenance == .userSetting)
        }
    }

    static func healthText(_ health: SourceRegistry.Health) -> String {
        switch health {
        case .found: String(localized: "Found", bundle: VisualizerLocalization.bundle)
        case .missing: String(localized: "Not found", bundle: VisualizerLocalization.bundle)
        case .permissionDenied: String(localized: "No permission", bundle: VisualizerLocalization.bundle)
        case .unsupportedFormat: String(localized: "Not a folder", bundle: VisualizerLocalization.bundle)
        }
    }
}

struct ProviderProfileLine: Identifiable {
    let name: String
    let health: String
    var id: String { name }
}

struct ProviderActivityLine: Identifiable {
    let backend: String
    let sessions: Int
    var id: String { backend }
}

struct ProviderPageActions {
    var chooseFolder: (SourceRegistry.Kind) -> Void = { _ in }
    var resetFolder: (SourceRegistry.Kind) -> Void = { _ in }
    var saveKey: (String) -> Bool = { _ in false }
    var removeKey: () -> Void = {}
    var refresh: () -> Void = {}
    var retryKey: () -> Void = {}
    var setSpendingLimit: (_ route: String, _ microUSD: Int64?) -> Bool = { _, _ in false }
    var enableConnector: () -> Void = {}
}

/// The limits reading on a list row: "5-hour 42% · weekly 18%".
enum ProviderReadings {
    static func limits(fiveHour: RateLimits.RateWindow?, weekly: RateLimits.RateWindow?, now: Date = Date()) -> String? {
        var parts: [String] = []
        if let value = RateLimitDisplayValue(window: fiveHour, now: now).percentage {
            parts.append(VisualizerLocalization.format("5-hour %@", VisualizerLocalization.argument("\(value)%")))
        }
        if let value = RateLimitDisplayValue(window: weekly, now: now).percentage {
            parts.append(VisualizerLocalization.format("weekly %@", VisualizerLocalization.argument("\(value)%")))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// The collapsed help at the bottom of provider pages.
enum ProviderGuide {
    static let hiddenBars = (
        title: String(localized: "Hidden limit bars", bundle: VisualizerLocalization.bundle),
        text: String(localized: "A hidden bar comes back on its own when you get close to that limit.", bundle: VisualizerLocalization.bundle))
    static let greyHermesRow = (
        title: String(localized: "Why a Hermes row can be grey", bundle: VisualizerLocalization.bundle),
        text: String(localized: "A Hermes profile shows live status only when this Mac has seen it work. Profiles that run on another machine appear through Other machines instead.", bundle: VisualizerLocalization.bundle))
    static let keychainApproval = (
        title: String(localized: "Key can't be read after an update", bundle: VisualizerLocalization.bundle),
        text: String(localized: "In Keychain Access, search for the item named on this page and open it. Under Access Control, add only visualizer; don't allow all applications. Save the change, then choose Retry. Retry only reads the saved key again: it doesn't grant access or change the key.", bundle: VisualizerLocalization.bundle))
    static let openRouterKey = (
        title: String(localized: "Which key", bundle: VisualizerLocalization.bundle),
        text: String(localized: "The balance needs a management key (openrouter.ai › Settings › Management Keys). Spend per key is read with the key already in each Hermes profile; those keys are never copied or stored.", bundle: VisualizerLocalization.bundle))
}

/// The parsing and wording of a monthly dollar limit, shared by the provider
/// pages and the full list of limits.
enum SpendingLimitInput {
    /// Whole cents from the decimal input, then micro-USD. No binary floating
    /// point is ever persisted. Returns the amount, or why it can't be used.
    static func microUSD(_ text: String) -> (amount: Int64?, problem: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let dollars = Decimal(string: trimmed, locale: Locale(identifier: "en_US_POSIX")), dollars >= 0 else {
            return (nil, String(localized: "Enter a dollar amount of 0 or more, like 50.", bundle: VisualizerLocalization.bundle))
        }
        let cents = (dollars * 100 as NSDecimalNumber).rounding(accordingToBehavior: nil)
        let microUSD = cents.int64Value * 10_000
        guard microUSD >= 0, microUSD <= UsageProviderBudget.maximumMonthlyMicroUSD else {
            return (nil, String(localized: "That amount is too large.", bundle: VisualizerLocalization.bundle))
        }
        return (microUSD, nil)
    }

    static func formatUSD(_ microUSD: Int64) -> String {
        String(format: "$%.2f", Double(microUSD) / 1_000_000)
    }
}

/// One provider's page. Sections appear only when they apply.
struct ProviderPageView: View {
    let model: ProviderPageModel
    let actions: ProviderPageActions
    @State private var keyDraft = ""
    @State private var limitDraft = ""
    @State private var limitProblem: String?
    @State private var confirmRemoveKey = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if model.page == .glm || model.page == .kimi, let connector = model.connector {
                connectorGroup(connector)
            }
            if !model.balances.isEmpty || model.balanceMissing {
                balanceGroup
            }
            if let nous = model.nous { nousGroup(nous) }
            if let key = model.key { keyGroups(key) }
            if !model.limitBars.isEmpty { limitBarsGroup }
            if let spending = model.spending { spendingGroup(spending) }
            if !model.keyProfiles.isEmpty { keyProfilesGroup }
            if !model.profiles.isEmpty { profilesGroup }
            if !model.folders.isEmpty { foldersGroup }
            if !model.activity.isEmpty { activityGroup }
            if !model.guide.isEmpty { SettingsGuide(topics: model.guide) }
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(VisualizerLocalization.text(model.page.title))
                .themedText(.heading, standard: .sectionTitle)
            SettingsStatusLine(status: model.status)
            if let guidance = model.guidance {
                SettingsNote(guidance, tint: model.status.tone == .good || model.status.tone == .off ? nil : .orange)
            }
        }
        .padding(.horizontal, 2)
    }

    // MARK: Balance and key

    private var balanceGroup: some View {
        SettingsGroup {
            if model.balanceMissing {
                SettingsNote(model.page == .deepSeek ? "DeepSeek didn't report a balance for this account." : "No balance reported.",
                             tint: .orange)
                    .padding(.vertical, 8)
            }
            ForEach(Array(model.balances.enumerated()), id: \.offset) { index, balance in
                if index > 0 { SettingsRowDivider() }
                SettingsControlRow(title: balance.title) {
                    Text(balance.amount)
                        .font(.callout)
                        .help(balance.help)
                }
            }
        }
    }

    @ViewBuilder
    private func keyGroups(_ key: ProviderKeyState) -> some View {
        SettingsGroup(title: String(localized: "Key", bundle: VisualizerLocalization.bundle)) {
            if key.blocked {
                SettingsControlRow(title: VisualizerLocalization.text("Saved key"),
                                   detail: key.keychainItem.map { VisualizerLocalization.format("Keychain item: %@", $0) }) {
                    Button(VisualizerLocalization.text("Retry")) { actions.retryKey() }
                        .disabled(!key.canRetry)
                        .settingsActionButton()
                }
                SettingsRowDivider()
                SettingsDisclosureRow(title: VisualizerLocalization.text("Replace key")) { keyEntryRow(key) }
            } else if key.saved {
                SettingsControlRow(title: VisualizerLocalization.text("Saved in Keychain")) {
                    HStack(spacing: 6) {
                        Button(VisualizerLocalization.text(key.refreshing ? "Refreshing…" : "Refresh")) { actions.refresh() }
                            .disabled(key.refreshing)
                            .settingsActionButton()
                        Button(VisualizerLocalization.text("Remove…")) { confirmRemoveKey = true }
                            .settingsActionButton()
                    }
                }
                SettingsRowDivider()
                SettingsDisclosureRow(title: VisualizerLocalization.text("Replace key")) { keyEntryRow(key) }
            } else {
                keyEntryRow(key)
            }
        }
        .alert(VisualizerLocalization.text("Remove the key from this Mac?"), isPresented: $confirmRemoveKey) {
            Button(VisualizerLocalization.text("Remove key"), role: .destructive) {
                actions.removeKey()
                keyDraft = ""
            }
            Button(VisualizerLocalization.text("Cancel"), role: .cancel) {}
        }
        if let message = key.message {
            SettingsNote(message, tint: key.messageIsSuccess ? .green : nil)
        }
    }

    /// A secure field and its Save button. The field is cleared once the key
    /// is saved, so a key never stays on screen.
    private func keyEntryRow(_ key: ProviderKeyState) -> some View {
        let save = {
            if actions.saveKey(keyDraft) { keyDraft = "" }
        }
        return HStack(spacing: 8) {
            SecureField(VisualizerLocalization.text(key.placeholder), text: $keyDraft)
                .textFieldStyle(.themed)
                .onSubmit(save)
            Button(VisualizerLocalization.text("Save key"), action: save)
                .disabled(keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .settingsActionButton()
        }
        .padding(.vertical, 8)
    }

    private var keyProfilesGroup: some View {
        SettingsGroup {
            SettingsDisclosureRow(
                title: VisualizerLocalization.text("Spend per key"),
                summary: VisualizerLocalization.format(model.keyProfiles.count == 1 ? "%@ Hermes profile" : "%@ Hermes profiles",
                                                       VisualizerLocalization.argument(model.keyProfiles.count))
            ) {
                ForEach(model.keyProfiles, id: \.self) { profile in
                    Text(profile)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.vertical, 3)
                }
            }
        }
    }

    // MARK: Nous

    private func nousGroup(_ nous: ProviderNousState) -> some View {
        SettingsGroup {
            SettingsControlRow(title: VisualizerLocalization.text("Account")) {
                Button(VisualizerLocalization.text(nous.checking ? "Checking…" : "Check now")) { actions.refresh() }
                    .disabled(nous.checking)
                    .settingsActionButton()
            }
            if nous.showSignIn {
                SettingsRowDivider()
                SettingsDisclosureRow(title: VisualizerLocalization.text("Sign in"), initiallyExpanded: nous.signInOpen) {
                    VStack(alignment: .leading, spacing: 4) {
                        SettingsNote("Run this command in Terminal to open the browser for approval.")
                        HStack(spacing: 8) {
                            Text(NousPortalLogin.signInCommand)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            Button(VisualizerLocalization.text("Copy")) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(NousPortalLogin.signInCommand, forType: .string)
                            }
                            .settingsActionButton()
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
            if let message = nous.message {
                SettingsNote(message).padding(.bottom, 6)
            }
        }
    }

    // MARK: GLM and Kimi

    /// Before a connector is enabled: the required disclosure, verbatim, and
    /// a real enable button. After: one switch.
    private func connectorGroup(_ connector: ProviderConnector) -> some View {
        SettingsGroup {
            if connector.accepted {
                SettingsSwitchRow(
                    title: VisualizerLocalization.text("Read and show limits"),
                    isOn: connector.isOn,
                    onValue: VisualizerLocalization.text("Shown"),
                    offValue: VisualizerLocalization.text("Hidden")
                )
            } else {
                SettingsControlRow(title: VisualizerLocalization.text("Read and show limits")) {
                    Button(VisualizerLocalization.text("Enable"), action: actions.enableConnector)
                        .settingsActionButton()
                }
            }
            SettingsRowDivider()
            // The Core-owned disclosure, verbatim, one click away.
            SettingsDisclosureRow(title: VisualizerLocalization.text("Details")) {
                SettingsNote(connector.disclosure)
                    .textSelection(.enabled)
                    .padding(.vertical, 4)
            }
        }
    }

    // MARK: Limit bars

    private var limitBarsGroup: some View {
        SettingsGroup(title: String(localized: "Limit bars", bundle: VisualizerLocalization.bundle)) {
            ForEach(Array(model.limitBars.enumerated()), id: \.offset) { index, toggle in
                if index > 0 { SettingsRowDivider() }
                SettingsSwitchRow(
                    title: toggle.title,
                    isOn: toggle.isOn,
                    onValue: String(localized: "Shown", bundle: VisualizerLocalization.bundle),
                    offValue: String(localized: "Hidden", bundle: VisualizerLocalization.bundle)
                )
            }
        }
    }

    // MARK: Spending limit

    @ViewBuilder
    private func spendingGroup(_ spending: ProviderSpendingLimit) -> some View {
        SettingsGroup(title: String(localized: "Monthly spending limit", bundle: VisualizerLocalization.bundle)) {
            if let limit = spending.monthlyLimit {
                SettingsControlRow(title: VisualizerLocalization.format("%@ a month", VisualizerLocalization.argument(limit)),
                                   detail: spending.spend) {
                    Button(String(localized: "Remove", bundle: VisualizerLocalization.bundle)) {
                        _ = actions.setSpendingLimit(spending.route, nil)
                    }
                    .settingsActionButton()
                }
            } else {
                HStack(spacing: 8) {
                    TextField(String(localized: "USD per month", bundle: VisualizerLocalization.bundle), text: $limitDraft)
                        .textFieldStyle(.themed)
                    Button(String(localized: "Save", bundle: VisualizerLocalization.bundle)) {
                        let parsed = SpendingLimitInput.microUSD(limitDraft)
                        limitProblem = parsed.problem
                        if let amount = parsed.amount, actions.setSpendingLimit(spending.route, amount) { limitDraft = "" }
                    }
                    .disabled(limitDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                    .settingsActionButton()
                }
                .padding(.vertical, 8)
            }
        }
        if let problem = limitProblem ?? spending.error {
            SettingsNote(problem, tint: .red)
        }
    }

    // MARK: Folders, profiles, activity

    private var foldersGroup: some View {
        SettingsGroup(title: VisualizerLocalization.text(model.folders.count == 1 ? "Folder" : "Folders")) {
            ForEach(Array(model.folders.enumerated()), id: \.element.id) { index, folder in
                if index > 0 { SettingsRowDivider() }
                VStack(alignment: .leading, spacing: 4) {
                    SettingsControlRow(title: folderTitle(folder), detail: folder.health) {
                        if folder.canChoose {
                            HStack(spacing: 6) {
                                Button(String(localized: "Choose folder…", bundle: VisualizerLocalization.bundle)) {
                                    actions.chooseFolder(folder.kind)
                                }
                                .settingsActionButton()
                                if folder.isCustom {
                                    Button(String(localized: "Reset", bundle: VisualizerLocalization.bundle)) {
                                        actions.resetFolder(folder.kind)
                                    }
                                    .settingsActionButton()
                                }
                            }
                        }
                    }
                    Text(folder.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 6)
                }
            }
        }
    }

    /// A T3 Code folder drops the provider's name it repeats: "T3 Code · instance".
    private func folderTitle(_ folder: ProviderFolderLine) -> String {
        let prefix = "\(model.page.title) · "
        return folder.label.hasPrefix(prefix) ? String(folder.label.dropFirst(prefix.count)) : folder.label
    }

    private var profilesGroup: some View {
        SettingsGroup(title: String(localized: "Profiles", bundle: VisualizerLocalization.bundle)) {
            SettingsDisclosureRow(title: VisualizerLocalization.format(model.profiles.count == 1 ? "%@ profile" : "%@ profiles",
                                                                       VisualizerLocalization.argument(model.profiles.count))) {
                ForEach(model.profiles) { profile in
                    HStack(spacing: 8) {
                        Text(profile.name)
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 8)
                        Text(profile.health)
                            .themedText(.caption)
                            .fixedSize()
                    }
                    .padding(.vertical, 3)
                }
            }
        }
    }

    private var activityGroup: some View {
        SettingsGroup(title: String(localized: "Sessions on this Mac", bundle: VisualizerLocalization.bundle)) {
            ForEach(Array(model.activity.enumerated()), id: \.element.id) { index, line in
                if index > 0 { SettingsRowDivider() }
                SettingsControlRow(title: line.backend) {
                    Text(line.sessions.formatted())
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
