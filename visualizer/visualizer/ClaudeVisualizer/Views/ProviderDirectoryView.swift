import SwiftUI
import ClaudeVisualizerCore
import TicToolsTheme

/// Settings › Providers (#209): one page per provider or tool, holding
/// everything about it. A tool's own sign-in never opens a key field or a
/// second authentication flow.
enum ProviderPage: String, CaseIterable, Hashable, Identifiable {
    case claude, codex, hermes, opencode, antigravity
    case glm, kimi, nous, deepSeek, openRouter

    var id: String { rawValue }

    var title: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .hermes: "Hermes"
        case .opencode: "OpenCode"
        case .antigravity: "Antigravity"
        case .glm: "GLM Coding Plan"
        case .kimi: "Kimi Code"
        case .nous: "Nous Portal"
        case .deepSeek: "DeepSeek"
        case .openRouter: "OpenRouter"
        }
    }

    var icon: String {
        switch self {
        case .claude, .codex, .opencode, .antigravity: "terminal"
        case .hermes: "person.2"
        case .glm, .kimi: "gauge.with.dots.needle.33percent"
        case .nous: "person.badge.key"
        case .deepSeek, .openRouter: "creditcard"
        }
    }

    /// The coding tool whose sessions this page counts, if any.
    var tool: SessionProvider? {
        switch self {
        case .claude: .claude
        case .codex: .codex
        case .hermes: .hermes
        case .opencode: .opencode
        case .antigravity: .antigravity
        default: nil
        }
    }

    /// The folder kind a person can choose for this tool, if any.
    var folderKind: SourceRegistry.Kind? {
        switch self {
        case .claude: .claude
        case .codex: .codex
        case .hermes: .hermes
        case .opencode: .opencode
        default: nil
        }
    }

    /// The account reader behind this page, if any.
    var feature: ProviderDirectory.Feature? {
        switch self {
        case .claude: .claudeLimits
        case .codex: .codexLimits
        case .glm: .glmLimits
        case .kimi: .kimiLimits
        case .nous: .nousPortal
        case .deepSeek: .deepSeekBalance
        case .openRouter: .openRouterBalance
        case .hermes, .opencode, .antigravity: nil
        }
    }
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
        case .claudeLimits: .claude
        case .codexLimits: .codex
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
        case .missing: return "No saved key was found. Add one below."
        default: break
        }
        if readFailed {
            return balanceKey ? "The key is saved. Check the balance details before retrying."
                : "Check that Hermes is available, then choose Check now."
        }
        switch account.state {
        case .unknown: return nil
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
            return "Approve only visualizer for this item in Keychain Access, then choose Retry."
        case .stale, .unavailable:
            return account.source == .openCodeKey
                ? "Wait for the next check. If this persists, check your plan in OpenCode."
                : "The reader retries automatically. Check Diagnostics if this persists."
        case .disabled: return nil
        case .unsupported, .observed, .stored, .signedIn: return nil
        }
    }

    var detail: String {
        [source, guidance].compactMap { $0 }.map { VisualizerLocalization.text($0) }.joined(separator: "\n")
    }
}

/// One row of the Providers list: a status word and, where useful, the main
/// reading. Built from plain values, so the list renders with synthetic data
/// without creating a reader.
struct ProviderListRow: Identifiable, Equatable {
    let page: ProviderPage
    let status: SettingsStatus
    var reading: String? = nil
    var inUse = true

    var id: ProviderPage { page }

    /// One row per page, in list order. `folders` is each tool folder's
    /// health; `readings` the main reading per page (limits, balance).
    static func rows(directory: ProviderDirectoryResult,
                     accounts: [ProviderAccountPresentation],
                     folders: [SourceRegistry.Kind: SourceRegistry.Health] = [:],
                     readings: [ProviderPage: String] = [:]) -> [ProviderListRow] {
        ProviderPage.allCases.map { page in
            let account = accounts.first { $0.page == page }
            let sessions = page.tool.map { tool in
                directory.activity.filter { $0.tool == tool }.reduce(0) { $0 + $1.sessions }
            } ?? 0
            let folderFound = page.folderKind.flatMap { folders[$0] } == .found
            let sessionText = sessions > 0 ? sessionCount(sessions) : nil
            let status: SettingsStatus
            if let account, page.tool == nil || account.account.state != .unknown {
                status = account.status
            } else if sessions > 0 {
                status = SettingsStatus(text: "In use", tone: .good)
            } else if folderFound {
                status = SettingsStatus(text: "Found", tone: .off)
            } else {
                status = SettingsStatus(text: "Not found", tone: .off)
            }
            let accountInUse: Bool = {
                guard let account else { return false }
                switch account.account.state {
                case .unknown, .unsupported, .disabled, .missing, .signedOut: return account.readFailed
                default: return true
                }
            }()
            return ProviderListRow(page: page, status: status,
                                   reading: readings[page] ?? sessionText,
                                   inUse: sessions > 0 || folderFound || accountInUse)
        }
    }

    static func sessionCount(_ count: Int) -> String {
        VisualizerLocalization.format(count == 1 ? "%@ session" : "%@ sessions",
                                      VisualizerLocalization.argument(count.formatted()))
    }
}

/// Settings › Providers: every provider and tool, one row each; a click opens
/// its page. Providers with nothing to show sit in a collapsed group.
struct ProviderDirectoryView: View {
    let rows: [ProviderListRow]
    let select: (ProviderPage) -> Void

    var body: some View {
        let used = rows.filter(\.inUse)
        let unused = rows.filter { !$0.inUse }
        VStack(alignment: .leading, spacing: 14) {
            if !used.isEmpty {
                SettingsGroup {
                    ForEach(used) { row in
                        if row.page != used.first?.page { SettingsRowDivider() }
                        providerRow(row)
                    }
                }
            }
            if !unused.isEmpty {
                SettingsGroup {
                    SettingsDisclosureRow(title: "Not in use", summary: unused.count.formatted(),
                                          initiallyExpanded: used.isEmpty) {
                        ForEach(unused) { row in
                            if row.page != unused.first?.page { SettingsRowDivider() }
                            providerRow(row)
                        }
                    }
                }
            }
        }
    }

    private func providerRow(_ row: ProviderListRow) -> some View {
        SettingsNavigationRow(title: VisualizerLocalization.text(row.page.title), detail: row.reading,
                              icon: row.page.icon, status: row.status) {
            select(row.page)
        }
    }
}

/// The recorded backend of a session, as a readable name.
enum ProviderBackendName {
    static func name(_ backend: ProviderDirectory.Backend) -> String {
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
}
