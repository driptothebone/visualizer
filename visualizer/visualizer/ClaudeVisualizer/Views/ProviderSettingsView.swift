import AppKit
import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

/// Opening the overview must never initialize one of the account services.
/// Only the five existing detail pages have controls that can request a read.
struct ProviderSettingsView: View {
    let scanner: SessionScanner
    @State private var selectedProvider: ProviderPage?
    /// Keys the person chose to retry while Settings is open (#123).
    @State private var retriedKeys: Set<ProviderPage> = []

    var body: some View {
        // Receipt getters are not observable themselves. Follow the scanner's
        // corresponding local publications, never the peer-merged gauges.
        let _ = scanner.publishedGLMCapacityObservation
        let _ = scanner.publishedKimiCapacityObservation
        let directory = AppControlHost.providerDirectorySnapshot(scanner: scanner)
        let accounts = directory.accounts.map { presentation(for: $0) }
        if let selectedProvider, let item = accounts.first(where: { $0.page == selectedProvider }) {
            VStack(alignment: .leading, spacing: 14) {
                SettingsBackRow(title: "Providers") {
                    withAnimation(.snappy(duration: 0.15)) { self.selectedProvider = nil }
                }
                ProviderDetailView(provider: selectedProvider, item: item)
            }
        } else {
            ProviderDirectoryView(directory: directory, accounts: accounts, retry: retryKeys) { provider in
                withAnimation(.snappy(duration: 0.15)) { selectedProvider = provider }
            }
        }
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
}

private struct ProviderDetailView: View {
    let provider: ProviderPage
    let item: ProviderAccountPresentation
    private var prefs: DisplayPreferences { .shared }
    @State private var deepSeekAPIKey = ""
    @State private var openRouterManagementKey = ""

    private var deepSeek: DeepSeekBalanceCoordinator { .shared }
    private var openRouter: OpenRouterAccountCoordinator { .shared }
    private var nous: NousPortalAccountCoordinator { .shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(VisualizerLocalization.text(item.title))
                .themedText(.heading, standard: .sectionTitle)
            SettingsStatusLine(status: item.status)
            if let guidance = item.guidance { SettingsNote(guidance) }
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

    private var balanceTitle: String {
        item.readFailed || item.account.state == .unavailable ? "Last known balance" : "Balance"
    }

    // MARK: DeepSeek

    private var deepSeekBlock: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let observation = deepSeek.observation {
                SettingsGroup {
                    if observation.isAvailable, !observation.balances.isEmpty {
                        ForEach(Array(observation.balances.enumerated()), id: \.offset) { index, balance in
                            if index > 0 { SettingsRowDivider() }
                            SettingsControlRow(title: balanceTitle) {
                                Text(currencyText(balance.total, currency: balance.currency))
                                    .font(.callout)
                                    .help(VisualizerLocalization.format("Granted %@ · topped up %@",
                                        currencyText(balance.granted, currency: balance.currency),
                                        currencyText(balance.toppedUp, currency: balance.currency)))
                            }
                        }
                    } else {
                        SettingsNote("DeepSeek didn't report a balance for this account.", tint: .orange)
                            .padding(.vertical, 8)
                    }
                }
            }

            keyGroup(
                title: deepSeek.credentialState == .missing ? "Add key" : "Replace key",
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
                        Button(VisualizerLocalization.text(deepSeek.isRefreshing ? "Refreshing…" : "Refresh")) {
                            deepSeek.refresh()
                        }
                        .disabled(deepSeek.isRefreshing)
                        .settingsActionButton()
                    }
                    SettingsRowDivider()
                    SettingsControlRow(title: "Remove the key from this Mac") {
                        Button(VisualizerLocalization.text("Remove key"), role: .destructive) {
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
                    SettingsControlRow(title: balanceTitle) {
                        Text(credits.balance.formatted(.currency(code: "USD")))
                            .font(.callout)
                            .help(openRouterCreditsHelp(credits))
                    }
                }
            }

            keyGroup(
                title: openRouter.credentialState == .missing ? "Add management key" : "Replace management key",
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
                        Button(VisualizerLocalization.text(openRouter.isRefreshing ? "Refreshing…" : "Refresh")) {
                            openRouter.refresh()
                            openRouter.refreshKeys()
                        }
                        // Per-key spend can refresh even without a management key.
                        .disabled(openRouter.isRefreshing || openRouter.isRefreshingKeys)
                        .settingsActionButton()
                    }
                    if openRouter.credentialState != .missing {
                        SettingsRowDivider()
                        SettingsControlRow(title: "Remove the key from this Mac") {
                            Button(VisualizerLocalization.text("Remove key"), role: .destructive) {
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
                    title: VisualizerLocalization.text("Spend per key"),
                    summary: openRouter.keyProfiles.isEmpty ? VisualizerLocalization.text("No Hermes keys")
                        : VisualizerLocalization.format(openRouter.keyProfiles.count == 1 ? "%@ Hermes profile" : "%@ Hermes profiles",
                                                        VisualizerLocalization.argument(openRouter.keyProfiles.count))
                ) {
                    if openRouter.keyProfiles.isEmpty {
                        SettingsNote("No Hermes profile has an OpenRouter key.")
                    } else {
                        SettingsNote(VisualizerLocalization.format(
                            "Per-key spend is read with the key already in each Hermes profile's .env (%@). Those keys are never copied or stored.",
                            openRouter.keyProfiles.map(HermesOpenRouterKeys.displayName(forProfile:)).joined(separator: ", ")))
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
                    Button(VisualizerLocalization.text(nous.isRefreshing ? "Checking…" : "Check now")) {
                        nous.refresh()
                        nous.refreshSpend()
                    }
                    .disabled(nous.isRefreshing)
                    .settingsActionButton()
                }
            }

            SettingsGroup {
                SettingsDisclosureRow(
                    title: VisualizerLocalization.text("Sign in"),
                    initiallyExpanded: !item.readFailed && (nous.signInState == .signedOut || nous.signInState == .expired)
                ) {
                    SettingsNote("Run this command in Terminal to open the browser for approval.")
                    signInCommand
                }
                SettingsRowDivider()
                SettingsDisclosureRow(title: VisualizerLocalization.text("About this sign-in")) {
                    SettingsNote(VisualizerLocalization.format(
                        "This sign-in belongs to Visualizer only (~/%@), so none of your Hermes agents change. Hermes itself renews it on each read.",
                        NousPortalLogin.homeRelativePath))
                }
            }

            if let message = nous.message, nous.signInState != .expired {
                SettingsNote(message)
            }
        }
    }

    private var signInCommand: some View {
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
        .padding(.vertical, 8)
    }

    private var nousStatusText: String {
        guard nous.signInState == .signedIn, let balance = nous.balance else { return "Check account" }
        return VisualizerLocalization.format(item.readFailed ? "Last known balance: %@" : "Balance: %@",
                                             balance.balance.formatted(.currency(code: "USD")))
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
                    title: VisualizerLocalization.text(switchTitle),
                    detail: VisualizerLocalization.text(switchDetail),
                    isOn: binding,
                    onValue: VisualizerLocalization.text("Shown"),
                    offValue: VisualizerLocalization.text("Hidden")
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
                    Button(VisualizerLocalization.text(enableTitle), action: enable)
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

    /// An unreadable item may still exist. Put access recovery first, while
    /// keeping an intentional key change available behind a disclosure.
    private func keyGroup<Content: View>(title: String, note: String, @ViewBuilder content: @escaping () -> Content) -> some View {
        SettingsGroup(title: item.account.state == .unavailable ? "Key access" : title, note: note) {
            if item.account.state == .unavailable {
                SettingsDisclosureRow(title: VisualizerLocalization.text(title)) { content() }
            } else {
                content()
            }
        }
    }

    /// A secure field and its Save button on one row. The field is cleared by
    /// the caller once the key is saved, so a key never stays on screen.
    private func keyEntryRow(placeholder: String, text: Binding<String>, save: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            SecureField(VisualizerLocalization.text(placeholder), text: text)
                .textFieldStyle(.themed)
                .onSubmit(save)
            Button(VisualizerLocalization.text("Save key"), action: save)
                .disabled(text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .settingsActionButton()
        }
        .padding(.vertical, 8)
    }

    private func openRouterCreditsHelp(_ credits: OpenRouterCreditsObservation) -> String {
        guard let bought = credits.totalCredits, let used = credits.totalUsage else { return "" }
        return VisualizerLocalization.format("Credits %@ · used %@", bought.formatted(.currency(code: "USD")),
                                             used.formatted(.currency(code: "USD")))
    }

    private func currencyText(_ value: Decimal, currency: String) -> String {
        value.formatted(.currency(code: currency))
    }
}
