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

    var status: SettingsStatus {
        if checking { return SettingsStatus(text: "Checking…", tone: .off) }
        if readFailed { return SettingsStatus(text: "Read failed", tone: .warning) }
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
            return "Check access to this item in Keychain Access. If needed, approve only visualizer, then restart visualizer."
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

/// Receives only the privacy-bounded directory and presentation flags. The
/// same view can be rendered with synthetic data without creating a reader.
struct ProviderDirectoryView: View {
    let directory: ProviderDirectoryResult
    let accounts: [ProviderAccountPresentation]
    let select: (ProviderPage) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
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
