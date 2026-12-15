import SwiftUI
import ClaudeVisualizerCore
import TicToolsTheme

/// Only these five features have settings here. A tool's own sign-in never
/// opens a key field or a second authentication flow.
enum ProviderPage {
    case deepSeek, openRouter, nous, glm, kimi
}

/// Display copy comes from closed enums. The optional readers can keep an
/// earlier success after a failed request, so distinguish the last attempt
/// from the saved key or sign-in without passing through an error string.
struct ProviderAccountPresentation {
    let account: ProviderAccountRow
    var checking = false
    var readFailed = false
    /// The person chose Retry for this key in this Settings window (#123).
    /// Only then is a result reported as recovered or still unavailable.
    var retried = false

    var page: ProviderPage? {
        switch account.feature {
        case .claudeLimits, .codexLimits: nil
        case .glmLimits: .glm
        case .kimiLimits: .kimi
        case .nousPortal: .nous
        case .deepSeekBalance: .deepSeek
        case .openRouterBalance: .openRouter
        }
    }

    var title: String {
        switch account.feature {
        case .claudeLimits: "Claude limits"
        case .codexLimits: "Codex limits"
        case .glmLimits: "GLM Coding Plan limits"
        case .kimiLimits: "Kimi Code limits"
        case .nousPortal: "Nous Portal"
        case .deepSeekBalance: "DeepSeek balance"
        case .openRouterBalance: "OpenRouter balance"
        }
    }

    var source: String {
        switch account.source {
        case .toolSignIn:
            account.feature == .claudeLimits ? "Claude Code sign-in" : "Sign-in managed by Codex, Hermes or OpenCode"
        case .openCodeKey:
            account.feature == .glmLimits ? "OpenCode key · experimental" : "OpenCode key"
        case .dedicatedHermesSignIn: "Separate Hermes sign-in for visualizer"
        case .savedAPIKey: "Optional API key in Keychain"
        case .savedManagementKey: "Optional management key in Keychain"
        case .codexRollout: "Local Codex log"
        case .none: "No account reader"
        }
    }

    var icon: String {
        switch account.source {
        case .savedAPIKey, .savedManagementKey: "key"
        case .dedicatedHermesSignIn: "person.badge.key"
        default: "gauge.with.dots.needle.33percent"
        }
    }

    private var balanceKey: Bool {
        account.source == .savedAPIKey || account.source == .savedManagementKey
    }

    /// An optional balance key that exists but this build may not read yet.
    var keyNeedsApproval: Bool { balanceKey && account.state == .unavailable }

    /// Never offered while a read is running, so one tap is one request.
    var canRetryKey: Bool { keyNeedsApproval && !checking }

    /// The item's name as Keychain Access lists it (its service).
    var keychainItem: String? {
        switch account.feature {
        case .deepSeekBalance: DeepSeekCredentialStore.service
        case .openRouterBalance: OpenRouterManagementKeyStore.service
        default: nil
        }
    }

    /// What the last person-initiated retry found. `nil` before any retry,
    /// so an automatic state is never presented as a retry result.
    var retryOutcome: BalanceKeyRetry.Outcome? {
        guard retried, balanceKey else { return nil }
        if checking { return .checking }
        switch account.state {
        case .unavailable: return .stillUnavailable
        case .missing: return .missing
        case .stored: return readFailed ? .readFailed : .recovered
        default: return nil
        }
    }

    var status: SettingsStatus {
        if checking { return SettingsStatus(text: "Checking…", tone: .off) }
        if readFailed { return SettingsStatus(text: "Read failed", tone: .warning) }
        switch retryOutcome {
        case .recovered: return SettingsStatus(text: "Key read again", tone: .good)
        case .stillUnavailable: return SettingsStatus(text: "Still can't read key", tone: .warning)
        default: break
        }
        switch account.state {
        case .unknown:
            return SettingsStatus(text: account.feature == .nousPortal ? "Not checked yet" : "Unknown", tone: .off)
        case .unsupported: return SettingsStatus(text: "Not supported", tone: .off)
        case .disabled: return SettingsStatus(text: "Disabled", tone: .off)
        case .missing:
            return balanceKey ? SettingsStatus(text: "No key saved", tone: .off)
                : SettingsStatus(text: "No credential found", tone: .warning)
        case .unavailable:
            return SettingsStatus(text: balanceKey ? "Key can't be read" : "Unavailable", tone: .warning)
        case .stored: return SettingsStatus(text: "Key saved", tone: .off)
        case .signedIn: return SettingsStatus(text: "Signed in", tone: .good)
        case .signedOut: return SettingsStatus(text: "Not signed in", tone: .off)
        case .expired: return SettingsStatus(text: "Sign-in expired", tone: .problem)
        case .authenticationRequired:
            return SettingsStatus(text: account.source == .openCodeKey ? "Check plan key" : "Sign-in needed", tone: .problem)
        case .observed: return SettingsStatus(text: "Limits read", tone: .good)
        case .stale: return SettingsStatus(text: "Out of date", tone: .warning)
        }
    }

    var guidance: String? {
        if checking { return nil }
        switch retryOutcome {
        case .recovered: return "The saved key can be read again and the balance was updated."
        case .stillUnavailable:
            return "visualizer still can't read this key. In Keychain Access, check that visualizer is listed under Access Control for this item, then retry."
        case .missing: return "No saved key was found. Add one in this provider's details."
        default: break
        }
        if readFailed {
            return balanceKey ? "The key is saved. Check the balance details before retrying."
                : "Check that Hermes is available, then choose Check now."
        }
        switch account.state {
        case .unknown:
            switch account.source {
            case .dedicatedHermesSignIn: return "Choose Check now to verify the sign-in."
            case .toolSignIn: return "No clear result yet. Check Diagnostics if this persists."
            case .openCodeKey: return "Waiting for a limit reading."
            default: return nil
            }
        case .expired, .authenticationRequired, .signedOut, .missing:
            switch account.source {
            case .toolSignIn:
                if account.state == .missing && account.feature == .claudeLimits { return "Check your account in Claude Code." }
                return account.feature == .claudeLimits ? "Sign in again in Claude Code."
                    : "Sign in again in the tool that manages this account."
            case .openCodeKey: return "Check the plan key in OpenCode."
            case .dedicatedHermesSignIn: return "Use the Terminal command, approve in your browser, then choose Check now."
            default: return nil
            }
        case .unavailable where balanceKey:
            return "Approve only visualizer for this item in Keychain Access, then choose Retry in Providers."
        case .stale, .unavailable:
            return account.source == .openCodeKey
                ? "Wait for the next check. If this persists, check your plan in OpenCode."
                : "The reader retries automatically. Check Diagnostics if this persists."
        case .disabled: return "Review Details before enabling limits."
        case .unsupported, .observed, .stored, .signedIn: return nil
        }
    }

    var detail: String {
        [source, guidance].compactMap { $0 }.map { VisualizerLocalization.text($0) }.joined(separator: "\n")
    }
}

/// #123: after an update, macOS can stop this build from reading a saved
/// balance key until the person approves it in Keychain Access. A retry only
/// repeats each reader's existing non-interactive read; it never asks for or
/// grants access, and never touches the stored key.
@MainActor
protocol BalanceKeyRereading: AnyObject {
    /// The key exists but the last data read was refused.
    var keyNeedsApproval: Bool { get }
    var isRefreshing: Bool { get }
    /// The reader's own refresh: reads the key without UI, then the balance.
    func refresh()
}

extension DeepSeekBalanceCoordinator: BalanceKeyRereading {
    var keyNeedsApproval: Bool {
        if case .unavailable = credentialState { return true }
        return false
    }
}

extension OpenRouterAccountCoordinator: BalanceKeyRereading {
    /// Only the management key. Hermes profile spend has its own keys and
    /// its own refresh, which a retry never starts.
    var keyNeedsApproval: Bool {
        if case .unavailable = credentialState { return true }
        return false
    }
}

enum BalanceKeyRetry {
    enum Outcome: Equatable {
        case checking, recovered, stillUnavailable, missing, readFailed
    }

    /// The optional balance keys that currently need approval and are not
    /// already being read, in overview order. Nothing else is ever a target.
    static func targets(_ accounts: [ProviderAccountPresentation]) -> [ProviderPage] {
        accounts.filter(\.canRetryKey).compactMap(\.page)
    }

    /// Re-checks each reader at the moment of the tap, so a stale overview or
    /// a double tap never starts a second read or retries a healthy reader.
    /// Returns the pages whose read actually started.
    @MainActor
    @discardableResult
    static func run(_ pages: [ProviderPage], deepSeek: BalanceKeyRereading,
                    openRouter: BalanceKeyRereading) -> [ProviderPage] {
        var started: [ProviderPage] = []
        for page in [ProviderPage.deepSeek, .openRouter] where pages.contains(page) {
            let reader = page == .deepSeek ? deepSeek : openRouter
            guard reader.keyNeedsApproval, !reader.isRefreshing else { continue }
            reader.refresh()
            started.append(page)
        }
        return started
    }
}

/// Receives only the privacy-bounded directory and presentation flags. The
/// same view can be rendered with synthetic data without creating a reader.
struct ProviderDirectoryView: View {
    let directory: ProviderDirectoryResult
    let accounts: [ProviderAccountPresentation]
    /// Person-initiated only: the overview never calls it on its own.
    var retry: ([ProviderPage]) -> Void = { _ in }
    let select: (ProviderPage) -> Void

    /// Blocked keys, plus keys a person retried so the result stays visible.
    var keyRetryItems: [ProviderAccountPresentation] {
        accounts.filter { $0.keyNeedsApproval || $0.retryOutcome != nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            keyRetryGroup
            SettingsGroup(title: "Local activity", note: "Sessions on this Mac do not confirm a sign-in.") {
                if let note = activityNote {
                    SettingsNote(note).padding(.vertical, 6)
                }
                if !directory.activity.isEmpty {
                    activityTable
                }
            }
            SettingsGroup(title: "Account readings", note: "Last known status. Opening this page does not refresh accounts.") {
                ForEach(accounts, id: \.account.feature) { item in
                    if item.account.feature != accounts.first?.account.feature { SettingsRowDivider() }
                    let title = VisualizerLocalization.text(item.title)
                    if let page = item.page {
                        SettingsNavigationRow(title: title, detail: item.detail, icon: item.icon, status: item.status) {
                            select(page)
                        }
                        .accessibilityValue(VisualizerLocalization.text(item.status.text))
                    } else {
                        SettingsControlRow(title: title, detail: item.detail, icon: item.icon) {
                            SettingsStatusLine(status: item.status)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }

    @ViewBuilder private var keyRetryGroup: some View {
        let items = keyRetryItems
        if !items.isEmpty {
            let targets = BalanceKeyRetry.targets(accounts)
            SettingsGroup(title: "Saved key access",
                          note: "After an update, macOS can stop visualizer from reading a saved balance key until you approve it on this Mac.") {
                SettingsNote("In Keychain Access, search for the item named below and open it. Under Access Control, add only visualizer; don't allow all applications. Save the change, then choose Retry. Retry only reads the saved key again: it doesn't grant access or change the key.")
                    .padding(.vertical, 6)
                ForEach(items, id: \.account.feature) { item in
                    SettingsRowDivider()
                    SettingsControlRow(
                        title: item.title,
                        detail: item.keychainItem.map { VisualizerLocalization.format("Keychain item: %@", $0) },
                        icon: "key"
                    ) {
                        HStack(spacing: 8) {
                            SettingsStatusLine(status: item.status)
                            if item.keyNeedsApproval, let page = item.page {
                                Button(VisualizerLocalization.text("Retry")) { retry([page]) }
                                    .disabled(!item.canRetryKey)
                                    .settingsActionButton()
                            }
                        }
                    }
                }
                if targets.count > 1 {
                    SettingsRowDivider()
                    SettingsControlRow(title: "Retry both saved keys") {
                        Button(VisualizerLocalization.text("Retry both")) { retry(targets) }
                            .settingsActionButton()
                    }
                }
            }
        }
    }

    var activityNote: String? {
        switch directory.coverage {
        case .unavailable: "Local activity is unavailable."
        case .partial: "Some activity may be missing or out of date."
        case .available: directory.activity.isEmpty ? "No local sessions observed." : nil
        }
    }

    private func backendName(_ backend: ProviderDirectory.Backend) -> String {
        switch backend {
        case .anthropic: "Anthropic"
        case .openai: "OpenAI"
        case .google: "Google"
        case .deepseek: "DeepSeek"
        case .openrouter: "OpenRouter"
        case .nous: "Nous"
        case .zai: "Z.ai"
        case .openaiCodex: "OpenAI Codex"
        case .nousPortal: "Nous Portal"
        case .zaiCodingPlan: "Z.ai Coding Plan"
        case .kimiCoding: "Kimi Coding"
        case .kimiCodePlan: "Kimi Code Plan Global"
        case .unknown: VisualizerLocalization.text("Unknown")
        }
    }

    private var activityTable: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
            GridRow {
                Text(VisualizerLocalization.text("Tool"))
                Text(VisualizerLocalization.text("Recorded backend"))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(VisualizerLocalization.text("Sessions")).gridColumnAlignment(.trailing)
            }
            .themedText(.caption)
            ForEach(Array(directory.activity.enumerated()), id: \.offset) { _, row in
                GridRow {
                    Text(ProviderOrderItem(rawValue: row.tool.rawValue)?.title ?? row.tool.rawValue)
                    Text(backendName(row.backend))
                        .foregroundStyle(.secondary)
                    Text(row.sessions.formatted()).monospacedDigit()
                }
                .accessibilityElement(children: .combine)
            }
        }
        .font(.callout)
        .padding(.vertical, 4)
    }
}
