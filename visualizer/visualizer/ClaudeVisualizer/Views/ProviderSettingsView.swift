import AppKit
import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

/// Settings › Providers (#65). One row per account Visualizer can connect to,
/// each saying whether it is connected; clicking a row opens that provider's
/// page to add, replace or remove its key (or, for Nous, to sign in). This
/// replaced the wall of key fields, buttons and notes that used to sit at the
/// bottom of Display. No key is ever displayed: the fields are secure, cleared
/// after saving, and the pages only ever say whether a key is stored.
struct ProviderSettingsView: View {
    @Bindable private var prefs = DisplayPreferences.shared
    @State private var deepSeek = DeepSeekBalanceCoordinator.shared
    @State private var deepSeekAPIKey = ""
    @State private var openRouter = OpenRouterAccountCoordinator.shared
    @State private var nous = NousPortalAccountCoordinator.shared
    @State private var openRouterManagementKey = ""
    @State private var selectedProvider: APIProvider?

    enum APIProvider: String, CaseIterable, Identifiable {
        case deepSeek
        case openRouter
        case nous
        case glm
        case kimi

        var id: String { rawValue }

        var title: String {
            switch self {
            case .deepSeek: "DeepSeek"
            case .openRouter: "OpenRouter"
            case .nous: "Nous Portal"
            case .glm: "GLM"
            case .kimi: "Kimi"
            }
        }

        var detail: String {
            switch self {
            case .deepSeek: "Prepaid balance"
            case .openRouter: "Prepaid balance and spend per key"
            case .nous: "Balance and spend per Hermes profile"
            case .glm: "Coding Plan limits · experimental"
            case .kimi: "Kimi Code limits"
            }
        }

        var icon: String {
            switch self {
            case .deepSeek, .openRouter: "key"
            case .nous: "person.badge.key"
            case .glm, .kimi: "gauge.with.dots.needle.33percent"
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let selectedProvider {
                SettingsBackRow(title: "Providers") {
                    withAnimation(.snappy(duration: 0.15)) { self.selectedProvider = nil }
                }
                providerPage(selectedProvider)
            } else {
                providerList
            }
        }
    }

    // MARK: - List

    private var providerList: some View {
        VStack(alignment: .leading, spacing: 14) {
            // The owner's "Add provider" list (#65): every account, its
            // connected state on the right, click one to add its key.
            SettingsGroup(
                title: "Add provider",
                note: "Click a provider to add its key. Keys stay in this Mac's Keychain and are never shown."
            ) {
                providerRow(.deepSeek)
                SettingsRowDivider()
                providerRow(.openRouter)
                SettingsRowDivider()
                providerRow(.nous)
            }
            SettingsGroup(
                title: "Coding plans",
                note: "Limits read with the key OpenCode already stores on this Mac."
            ) {
                providerRow(.glm)
                SettingsRowDivider()
                providerRow(.kimi)
            }
        }
    }

    private func providerRow(_ provider: APIProvider) -> some View {
        SettingsNavigationRow(
            title: provider.title,
            detail: provider.detail,
            icon: provider.icon,
            status: status(of: provider)
        ) {
            withAnimation(.snappy(duration: 0.15)) { selectedProvider = provider }
        }
    }

    /// Connected / Not connected, in the owner's words. "Connected" means a
    /// key (or sign-in) is stored and in use — never that one is displayed.
    private func status(of provider: APIProvider) -> SettingsStatus {
        switch provider {
        case .deepSeek:
            return keyStatus(stored: deepSeek.credentialState == .stored,
                             missing: deepSeek.credentialState == .missing)
        case .openRouter:
            return keyStatus(stored: openRouter.credentialState == .stored,
                             missing: openRouter.credentialState == .missing)
        case .nous:
            switch nous.signInState {
            case .signedIn: return SettingsStatus(text: "Connected", tone: .good)
            case .signedOut: return SettingsStatus(text: "Not connected", tone: .off)
            case .expired: return SettingsStatus(text: "Sign-in expired", tone: .warning)
            case .unknown: return SettingsStatus(text: nous.isRefreshing ? "Checking…" : "Not checked yet", tone: .off)
            }
        case .glm:
            return glmLimitsBinding.wrappedValue
                ? SettingsStatus(text: "Connected", tone: .good)
                : SettingsStatus(text: "Not connected", tone: .off)
        case .kimi:
            return kimiLimitsBinding.wrappedValue
                ? SettingsStatus(text: "Connected", tone: .good)
                : SettingsStatus(text: "Not connected", tone: .off)
        }
    }

    private func keyStatus(stored: Bool, missing: Bool) -> SettingsStatus {
        if stored { return SettingsStatus(text: "Connected", tone: .good) }
        if missing { return SettingsStatus(text: "Not connected", tone: .off) }
        // `unavailable`: the Keychain prompt was refused or failed.
        return SettingsStatus(text: "Key can't be read", tone: .warning,
                              help: "Click Refresh on this provider's page to be asked again.")
    }

    // MARK: - Detail pages

    @ViewBuilder
    private func providerPage(_ provider: APIProvider) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(provider.title)
                .themedText(.heading, standard: .sectionTitle)
            SettingsStatusLine(status: status(of: provider))
        }
        .padding(.horizontal, 2)
        switch provider {
        case .deepSeek: deepSeekBlock
        case .openRouter: openRouterBlock
        case .nous: nousBlock
        case .glm: glmBlock
        case .kimi: kimiBlock
        }
    }

    // MARK: DeepSeek

    private var deepSeekBlock: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let observation = deepSeek.observation {
                SettingsGroup {
                    if observation.isAvailable, !observation.balances.isEmpty {
                        ForEach(Array(observation.balances.enumerated()), id: \.offset) { index, balance in
                            if index > 0 { SettingsRowDivider() }
                            SettingsControlRow(title: "Balance") {
                                Text(currencyText(balance.total, currency: balance.currency))
                                    .font(.callout)
                                    .help("Granted \(currencyText(balance.granted, currency: balance.currency)) · topped up \(currencyText(balance.toppedUp, currency: balance.currency))")
                            }
                        }
                    } else {
                        SettingsNote("DeepSeek didn't report a balance for this account.", tint: .orange)
                            .padding(.vertical, 8)
                    }
                }
            }

            SettingsGroup(
                title: deepSeek.credentialState == .stored ? "Replace key" : "Add key",
                note: "Shows your DeepSeek account balance. The key stays in this Mac's Keychain."
            ) {
                keyEntryRow(placeholder: "DeepSeek API key", text: $deepSeekAPIKey) {
                    if deepSeek.save(apiKey: deepSeekAPIKey) {
                        deepSeekAPIKey = ""
                    }
                }
            }

            // With no key there is nothing to read or remove: no greyed-out
            // buttons, just the key field above.
            if deepSeek.credentialState != .missing {
                SettingsGroup {
                    SettingsControlRow(title: "Read the balance now") {
                        Button(deepSeek.isRefreshing ? "Refreshing…" : "Refresh") {
                            deepSeek.refresh()
                        }
                        // Also enabled after a refused keychain prompt (`unavailable`):
                        // automatic reads stop then, so Refresh is how to be asked again.
                        .disabled(deepSeek.isRefreshing)
                        .settingsActionButton()
                    }
                    SettingsRowDivider()
                    SettingsControlRow(title: "Remove the key from this Mac") {
                        Button("Remove key", role: .destructive) {
                            deepSeek.deleteCredential()
                            deepSeekAPIKey = ""
                        }
                        .settingsActionButton()
                    }
                }
            }

            if let message = deepSeek.message {
                SettingsNote(
                    message,
                    tint: message.contains("saved") || message.contains("removed") ? .green : nil
                )
            }
        }
    }

    // MARK: OpenRouter (s129, F-124)

    private var openRouterBlock: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let credits = openRouter.credits {
                SettingsGroup {
                    SettingsControlRow(title: "Balance") {
                        Text(credits.balance.formatted(.currency(code: "USD")))
                            .font(.callout)
                            .help(openRouterCreditsHelp(credits))
                    }
                }
            }

            SettingsGroup(
                title: openRouter.credentialState == .stored ? "Replace management key" : "Add management key",
                note: "Shows your OpenRouter account balance. Needs a management key (openrouter.ai › Settings › Management Keys); it stays in this Mac's Keychain."
            ) {
                keyEntryRow(placeholder: "OpenRouter management key", text: $openRouterManagementKey) {
                    if openRouter.save(managementKey: openRouterManagementKey) {
                        openRouterManagementKey = ""
                    }
                }
            }

            if openRouter.credentialState != .missing || !openRouter.keyProfiles.isEmpty {
                SettingsGroup {
                    SettingsControlRow(title: "Read the balance and spend now") {
                        Button(openRouter.isRefreshing ? "Refreshing…" : "Refresh") {
                            openRouter.refresh()
                            openRouter.refreshKeys()
                        }
                        // Also enabled after a refused keychain prompt, so Refresh is
                        // how to be asked again; with no management key it still
                        // re-reads the Hermes keys' spend.
                        .disabled(openRouter.isRefreshing || openRouter.isRefreshingKeys)
                        .settingsActionButton()
                    }
                    if openRouter.credentialState != .missing {
                        SettingsRowDivider()
                        SettingsControlRow(title: "Remove the key from this Mac") {
                            Button("Remove key", role: .destructive) {
                                openRouter.deleteCredential()
                                openRouterManagementKey = ""
                            }
                            .settingsActionButton()
                        }
                    }
                }
            }

            if let message = openRouter.message {
                SettingsNote(
                    message,
                    tint: message.contains("saved") || message.contains("removed") ? .green : nil
                )
            }

            SettingsGroup {
                SettingsDisclosureRow(
                    title: "Spend per key",
                    summary: openRouter.keyProfiles.isEmpty ? "No Hermes keys" : "\(openRouter.keyProfiles.count) Hermes \(openRouter.keyProfiles.count == 1 ? "profile" : "profiles")"
                ) {
                    if openRouter.keyProfiles.isEmpty {
                        SettingsNote("No Hermes profile has an OpenRouter key.")
                    } else {
                        SettingsNote("Per-key spend is read with the key already in each Hermes profile's .env (\(openRouter.keyProfiles.map(HermesOpenRouterKeys.displayName(forProfile:)).joined(separator: ", "))). Those keys are never copied or stored.")
                    }
                }
            }
        }
    }

    // MARK: Nous Portal (s131, F-126)

    /// Nous shows the balance only to its sign-in, never to an API key. The
    /// sign-in is Visualizer's own Hermes home, so no agent's profile changes;
    /// Hermes renews it on every read.
    private var nousBlock: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsGroup {
                SettingsControlRow(title: nousStatusText) {
                    Button(nous.isRefreshing ? "Checking…" : "Check now") {
                        nous.refresh()
                        nous.refreshSpend()
                    }
                    .disabled(nous.isRefreshing)
                    .settingsActionButton()
                }
            }

            SettingsGroup(
                title: "Sign in",
                note: "Nous shows the balance only to a signed-in account, not to API keys. Sign in once in Terminal; it opens your browser to approve."
            ) {
                HStack(spacing: 8) {
                    Text(NousPortalLogin.signInCommand)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(NousPortalLogin.signInCommand, forType: .string)
                    }
                    .settingsActionButton()
                }
                .padding(.vertical, 8)
                SettingsRowDivider()
                SettingsDisclosureRow(title: "About this sign-in") {
                    SettingsNote("This sign-in belongs to Visualizer only (~/\(NousPortalLogin.homeRelativePath)), so none of your Hermes agents change. Hermes itself renews it on each read.")
                }
            }

            if let message = nous.message {
                SettingsNote(message)
            }
        }
    }

    private var nousStatusText: String {
        switch nous.signInState {
        case .signedOut: return "Not signed in"
        case .expired: return "Sign-in expired"
        case .unknown: return nous.isRefreshing ? "Checking…" : "Signed in (not read yet)"
        case .signedIn:
            guard let balance = nous.balance else { return "Signed in" }
            return "Balance: \(balance.balance.formatted(.currency(code: "USD")))"
        }
    }

    // MARK: GLM and Kimi limit connectors

    private var glmBlock: some View {
        connectorBlock(
            accepted: prefs.glmCapacityConnectorDisclosureAccepted,
            summary: "Reads your GLM limits using the key OpenCode already stores. Unofficial source; may stop working.",
            disclosure: GLMQuotaDisclosure.activation,
            enableTitle: "Enable GLM limits",
            switchTitle: "Show GLM limits",
            switchDetail: "Updates about every 15 minutes. Unofficial source; may stop working.",
            binding: glmLimitsBinding
        ) {
            prefs.glmCapacityConnectorDisclosureAccepted = true
            prefs.glmCapacityConnectorEnabled = true
            prefs.glmCapacityConnectorDisplayEnabled = true
        }
    }

    private var kimiBlock: some View {
        connectorBlock(
            accepted: prefs.kimiCapacityConnectorDisclosureAccepted,
            summary: "Reads your Kimi limits from Kimi's own usage page using the key OpenCode already stores.",
            disclosure: KimiQuotaDisclosure.activation,
            enableTitle: "Enable Kimi limits",
            switchTitle: "Show Kimi limits",
            switchDetail: "Updates about every 15 minutes.",
            binding: kimiLimitsBinding
        ) {
            prefs.kimiCapacityConnectorDisclosureAccepted = true
            prefs.kimiCapacityConnectorEnabled = true
            prefs.kimiCapacityConnectorDisplayEnabled = true
        }
    }

    /// Before a connector is enabled: one plain line, the full required
    /// disclosure one click away, and a real enable button. After: one switch.
    private func connectorBlock(
        accepted: Bool,
        summary: String,
        disclosure: String,
        enableTitle: String,
        switchTitle: String,
        switchDetail: String,
        binding: Binding<Bool>,
        enable: @escaping () -> Void
    ) -> some View {
        SettingsGroup {
            if accepted {
                SettingsSwitchRow(
                    title: switchTitle,
                    detail: switchDetail,
                    isOn: binding,
                    onValue: "Shown",
                    offValue: "Hidden"
                )
            } else {
                SettingsNote(summary)
                    .padding(.vertical, 8)
            }
            SettingsRowDivider()
            // The Core-owned disclosure, verbatim, one click away.
            SettingsDisclosureRow(title: "Details") {
                SettingsNote(disclosure)
                    .textSelection(.enabled)
            }
            if !accepted {
                SettingsRowDivider()
                SettingsControlRow(title: "Read your limits") {
                    Button(enableTitle, action: enable)
                        .settingsActionButton()
                }
            }
        }
    }

    /// One human-facing switch per provider. Reading and displaying are one
    /// choice here; the old pair of switches made an enabled reader look hidden
    /// (or a visible row look broken) and forced the owner to understand an
    /// implementation detail before seeing a limit.
    private var glmLimitsBinding: Binding<Bool> {
        Binding(
            get: {
                prefs.glmCapacityConnectorDisclosureAccepted
                    && prefs.glmCapacityConnectorEnabled
                    && prefs.glmCapacityConnectorDisplayEnabled
            },
            set: { enabled in
                prefs.glmCapacityConnectorEnabled = enabled
                prefs.glmCapacityConnectorDisplayEnabled = enabled
            }
        )
    }

    private var kimiLimitsBinding: Binding<Bool> {
        Binding(
            get: {
                prefs.kimiCapacityConnectorDisclosureAccepted
                    && prefs.kimiCapacityConnectorEnabled
                    && prefs.kimiCapacityConnectorDisplayEnabled
            },
            set: { enabled in
                prefs.kimiCapacityConnectorEnabled = enabled
                prefs.kimiCapacityConnectorDisplayEnabled = enabled
            }
        )
    }

    // MARK: - Pieces

    /// A secure field and its Save button on one row. The field is cleared by
    /// the caller once the key is saved, so a key never stays on screen.
    private func keyEntryRow(placeholder: String, text: Binding<String>, save: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            SecureField(placeholder, text: text)
                .textFieldStyle(.themed)
                .onSubmit(save)
            Button("Save key", action: save)
                .disabled(text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .settingsActionButton()
        }
        .padding(.vertical, 8)
    }

    private func openRouterCreditsHelp(_ credits: OpenRouterCreditsObservation) -> String {
        guard let bought = credits.totalCredits, let used = credits.totalUsage else { return "" }
        return "Credits \(bought.formatted(.currency(code: "USD"))) · used \(used.formatted(.currency(code: "USD")))"
    }

    private func currencyText(_ value: Decimal, currency: String) -> String {
        value.formatted(.currency(code: currency))
    }
}
