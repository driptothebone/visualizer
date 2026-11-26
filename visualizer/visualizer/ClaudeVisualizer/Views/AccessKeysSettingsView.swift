import SwiftUI
import TicToolsTheme
import AppKit
import ClaudeVisualizerCore

// Settings › Connections › Access keys (agent-cli lane).
//
// A key is how ANOTHER device proves it may use one of this Mac's listeners:
// a phone signing in to the web dashboard, the other Mac reading this one.
// This page lists the keys (never a secret), creates one, renames and revokes
// one, and holds the "Require a key from this Mac too" switch.
//
// The page takes plain values and closures, not the services controller, so
// the visual harness renders this exact production surface with fixture keys
// (Tests/AccessKeysVisualHarness). Settings wires the closures to
// `ExternalServicesController`, the one owner of the key list.
//
// The secret a new key gets is shown ONCE, in the create sheet. It lives in
// that sheet's view state only, from the moment the key is created until the
// sheet closes, and is never written, logged or shown anywhere else.

/// What the page can ask the key list to do. Each call throws the key list's
/// own `AccessKeyError`, whose message is already plain English.
struct AccessKeysSettingsActions {
    var create: (_ name: String, _ scopes: [AccessKeyScope], _ expiresAt: Date?) throws -> AccessKeysCreatedSecret
    var revoke: (_ name: String) throws -> Void
    var rename: (_ old: String, _ new: String) throws -> Void
    var setRequireKeyOnThisMac: (_ on: Bool) -> Void
}

/// A freshly created key as the create sheet shows it, secret included.
/// Built once from the key list's answer; the sheet drops it when it closes.
struct AccessKeysCreatedSecret {
    let name: String
    let scopes: [AccessKeyScope]
    let expiresAt: Date?
    let secret: String
    /// Where a phone can open the dashboard now (dashboard keys only).
    let reach: AccessKeysDashboardReach?

    init(name: String, scopes: [AccessKeyScope], expiresAt: Date?, secret: String, reach: AccessKeysDashboardReach?) {
        self.name = name
        self.scopes = scopes
        self.expiresAt = expiresAt
        self.secret = secret
        self.reach = scopes.contains(.dashboard) ? reach : nil
    }

    init(_ created: AccessKeyCreated, reach: AccessKeysDashboardReach?) {
        self.init(name: created.summary.name, scopes: created.summary.scopes,
                  expiresAt: created.summary.expiresAt, secret: created.secret, reach: reach)
    }
}

/// The dashboard addresses another device can open right now, or why there
/// are none yet. Built from the listener's own closed reasons, so Settings,
/// this page and `visualizer network status` say the same thing.
struct AccessKeysDashboardReach: Equatable {
    let urls: [ListenerURL]
    let reasons: [String]

    /// `dashboardEnabled` is the switch; `dashboardRunning` whether it is
    /// listening now; `dashboardFailure` why it could not start. Off, couldn't
    /// start and still starting each get their own words.
    static func make(dashboardEnabled: Bool, dashboardRunning: Bool, dashboardFailure: String?,
                     urls: [ListenerURL], statuses: [ListenerNetworkStatus]) -> AccessKeysDashboardReach {
        guard dashboardEnabled else {
            return AccessKeysDashboardReach(urls: [], reasons: [
                String(localized: "The web dashboard is off. Turn it on under Connections › Web dashboard, then turn on Local network or Tailscale.", bundle: VisualizerLocalization.bundle)
            ])
        }
        guard dashboardRunning else {
            if let dashboardFailure {
                let detail = dashboardFailure.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
                return AccessKeysDashboardReach(urls: [], reasons: [
                    VisualizerLocalization.format("The web dashboard is on but couldn't start (%@). See Connections › Web dashboard.", VisualizerLocalization.argument(detail))
                ])
            }
            return AccessKeysDashboardReach(urls: [], reasons: [
                String(localized: "The web dashboard is still starting. Its addresses show under Connections › Web dashboard once it runs.", bundle: VisualizerLocalization.bundle)
            ])
        }
        var reasons: [String] = []
        for status in statuses where status.wanted && !status.open {
            guard let reason = status.closedReason, reason != .switchOff else { continue }
            reasons.append("\(AccessKeysWording.networkName(status.network)): \(reason.message)")
        }
        if urls.isEmpty && !statuses.contains(where: \.wanted) {
            reasons.append(String(localized: "Other devices can't reach it yet. Turn on Local network or Tailscale under Connections › Web dashboard.", bundle: VisualizerLocalization.bundle))
        }
        return AccessKeysDashboardReach(urls: urls, reasons: reasons)
    }
}

/// The plain words the key rows use. One place, so a row, the create sheet and
/// the Connections list cannot describe one key two ways.
enum AccessKeysWording {
    /// The expiry choices, as the CLI's own `--expires` spellings: the sheet
    /// parses them with `AccessKeyExpiry`, exactly as `visualizer keys create`.
    static let expiryChoices: [(label: String, token: String)] = [
        (String(localized: "Never", bundle: VisualizerLocalization.bundle), "never"), ("30 days", "30d"), ("90 days", "90d"), ("1 year", "365d"),
    ]

    static func scopes(_ scopes: [AccessKeyScope]) -> String {
        scopes.sorted().map { VisualizerLocalization.text($0.title) }.joined(separator: " · ")
    }

    static func keyCount(_ count: Int) -> String {
        count == 1 ? "1 key" : "\(count) keys"
    }

    static func networkName(_ network: DashboardNetworkScope) -> String {
        ServerAccessLogPresentation.networkName(network.rawValue)
    }

    static func day(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .omitted)
    }

    /// "Created 1 Oct 2026".
    static func created(_ key: AccessKeySummary) -> String {
        VisualizerLocalization.format("Created %@", VisualizerLocalization.argument(day(key.createdAt)))
    }

    /// "Never expires", "Expires 30 Dec 2026" or "Expired 2 Sep 2026".
    static func expiry(_ key: AccessKeySummary, now: Date) -> String {
        guard let expiresAt = key.expiresAt else { return String(localized: "Never expires", bundle: VisualizerLocalization.bundle) }
        return expiresAt <= now ? VisualizerLocalization.format("Expired %@", VisualizerLocalization.argument(day(expiresAt))) : VisualizerLocalization.format("Expires %@", VisualizerLocalization.argument(day(expiresAt)))
    }

    /// "Last used 2 min ago · Tailscale", or "Not used yet". A key that opens
    /// more than one place also says which one it last opened.
    static func lastUse(_ key: AccessKeySummary, now: Date) -> String {
        guard let used = key.lastUsedAt else { return String(localized: "Not used yet", bundle: VisualizerLocalization.bundle) }
        var parts = [VisualizerLocalization.format("Last used %@", VisualizerLocalization.argument(ServerAccessLogPresentation.relativeTime(used, now: now)))]
        if let kind = key.lastClientKind { parts.append(ServerAccessLogPresentation.networkName(kind)) }
        if key.scopes.count > 1, let listener = key.lastListener {
            parts.append(ServerAccessLogPresentation.listenerName(listener))
        }
        return parts.joined(separator: " · ")
    }

    /// The Connections list's status for the Access keys row.
    static func listStatus(_ keys: [AccessKeySummary], now: Date) -> SettingsStatus {
        let active = keys.filter { $0.state(at: now) == .active }.count
        guard active > 0 else { return SettingsStatus(text: String(localized: "No keys", bundle: VisualizerLocalization.bundle), tone: .off) }
        return SettingsStatus(text: keyCount(active), tone: .good)
    }

    /// The scopes no active key covers ("Web dashboard and Other Mac").
    static func uncoveredScopes(_ keys: [AccessKeySummary], now: Date) -> [AccessKeyScope] {
        AccessKeyScope.allCases.filter { scope in
            !keys.contains { $0.state(at: now) == .active && $0.scopes.contains(scope) }
        }
    }

    /// The key list says "dashboard or peer" (the CLI's words);
    /// here the choices are the switches' own names.
    static let noScopesMessage = String(localized: "Choose at least one of Web dashboard or Other machines.", bundle: VisualizerLocalization.bundle)

    /// What a Legacy key was imported from. The old dashboard token became a
    /// key that opens the Web dashboard; the old Other Mac shared token one
    /// that opens Other Mac.
    static func legacyHelp(_ key: AccessKeySummary) -> String {
        key.scopes.contains(.dashboard)
            ? String(localized: "Imported once from the old dashboard token an older Visualizer used.", bundle: VisualizerLocalization.bundle)
            : String(localized: "Imported once from the old shared token an older Visualizer used.", bundle: VisualizerLocalization.bundle)
    }

    static func errorMessage(_ error: Error) -> String {
        if let error = error as? AccessKeyError, error == .noScopes { return noScopesMessage }
        return (error as? AccessKeyError)?.message ?? error.localizedDescription
    }
}

// MARK: - The page

/// The originating page chooses the initial capability, not a network setting.
enum AccessKeyCreationContext: Hashable, Identifiable {
    case accessKeys
    case otherMac
    case webDashboard

    var id: Self { self }

    var initialScopes: Set<AccessKeyScope> {
        self == .otherMac ? [.peer] : [.dashboard]
    }
}

struct AccessKeysSettingsView: View {
    /// Active and expired keys; revoked keys are not listed.
    let keys: [AccessKeySummary]
    let requireKeyOnThisMac: Bool
    var creationContext: AccessKeyCreationContext = .accessKeys
    /// Set when the key file could not be read and was set aside.
    var recoveryNote: String? = nil
    var now = Date()
    let actions: AccessKeysSettingsActions

    @State private var showCreate = false
    @State private var renaming: String?
    @State private var renameDraft = ""
    @State private var revoking: String?
    @State private var actionError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsGroup(
                title: String(localized: "Access keys", bundle: VisualizerLocalization.bundle),
                note: String(localized: "Another device connects with a key. Each key opens only what you chose for it, and revoking one leaves the others working.", bundle: VisualizerLocalization.bundle)
            ) {
                if keys.isEmpty {
                    SettingsNote(String(localized: "No keys yet. LAN dashboard access and Other machines sharing need a key. The dashboard trusts Tailscale devices without a key by default.", bundle: VisualizerLocalization.bundle))
                        .padding(.vertical, 8)
                } else {
                    ForEach(Array(keys.enumerated()), id: \.element.name) { index, key in
                        if index > 0 { SettingsRowDivider() }
                        AccessKeysSettingsRow(key: key, now: now,
                                              rename: { renameDraft = key.name; renaming = key.name },
                                              revoke: { revoking = key.name })
                    }
                }
                SettingsRowDivider()
                SettingsControlRow(title: String(localized: "New key", bundle: VisualizerLocalization.bundle), detail: String(localized: "For a phone, another machine or a script", bundle: VisualizerLocalization.bundle)) {
                    Button(String(localized: "Create key…", bundle: VisualizerLocalization.bundle)) { showCreate = true }
                        .settingsActionButton()
                }
            }
            if let actionError { SettingsNote(actionError, tint: .orange) }
            if let recoveryNote { SettingsNote(recoveryNote, tint: .orange) }

            SettingsGroup(title: String(localized: "This Mac", bundle: VisualizerLocalization.bundle)) {
                SettingsSwitchRow(
                    title: String(localized: "Require a key from this Mac too", bundle: VisualizerLocalization.bundle),
                    detail: String(localized: "Apps and agents on this Mac must also send a key to the web dashboard and the Other machines listener.", bundle: VisualizerLocalization.bundle),
                    isOn: Binding(get: { requireKeyOnThisMac }, set: { actions.setRequireKeyOnThisMac($0) })
                )
            }
            SettingsNote(String(localized: "Off by default: this Mac needs no key to reach itself. This is not Other machines pairing, or a wall against software running as you. Blob World remains keyless on this Mac while it is on.", bundle: VisualizerLocalization.bundle))
            if requireKeyOnThisMac {
                let uncovered = AccessKeysWording.uncoveredScopes(keys, now: now)
                if !uncovered.isEmpty {
                    SettingsNote(VisualizerLocalization.format("No active key covers %@, so this Mac can't use %@ until you create one.", VisualizerLocalization.argument(uncovered.map(\.title).joined(separator: " or ")), VisualizerLocalization.argument(uncovered.count == 1 ? "it" : "them")),
                                 tint: .orange)
                }
            }
        }
        .sheet(isPresented: $showCreate) {
            AccessKeysCreateSheet(
                existingNames: Set(keys.map(\.name)),
                context: creationContext,
                create: actions.create,
                close: { showCreate = false }
            )
            .themeRoot(brand: .visualizer, allowsSweep: false)
        }
        .alert(VisualizerLocalization.format("Revoke \"%@\"?", VisualizerLocalization.argument(revoking ?? "")), isPresented: Binding(
            get: { revoking != nil }, set: { if !$0 { revoking = nil } }
        )) {
            Button(String(localized: "Revoke", bundle: VisualizerLocalization.bundle), role: .destructive) {
                guard let name = revoking else { return }
                do {
                    try actions.revoke(name)
                    actionError = nil
                } catch {
                    actionError = AccessKeysWording.errorMessage(error)
                }
                revoking = nil
            }
            Button(String(localized: "Cancel", bundle: VisualizerLocalization.bundle), role: .cancel) { revoking = nil }
        } message: {
            Text(VisualizerLocalization.format("Devices using \"%@\" lose access at their next request. Other keys keep working. This can't be undone.", VisualizerLocalization.argument(revoking ?? "")))
        }
        .alert(VisualizerLocalization.format("Rename \"%@\"", VisualizerLocalization.argument(renaming ?? "")), isPresented: Binding(
            get: { renaming != nil }, set: { if !$0 { renaming = nil } }
        )) {
            TextField(String(localized: "New name", bundle: VisualizerLocalization.bundle), text: $renameDraft)
            Button(String(localized: "Cancel", bundle: VisualizerLocalization.bundle), role: .cancel) { renaming = nil }
            Button(String(localized: "Rename", bundle: VisualizerLocalization.bundle)) {
                guard let old = renaming else { return }
                let new = renameDraft.trimmingCharacters(in: .whitespaces)
                do {
                    if new != old { try actions.rename(old, new) }
                    actionError = nil
                } catch {
                    actionError = AccessKeysWording.errorMessage(error)
                }
                renaming = nil
            }
        } message: {
            Text(String(localized: "Use a–z, 0–9, dots, dashes or underscores. Devices using the key keep working: only its name changes.", bundle: VisualizerLocalization.bundle))
        }
    }
}

/// One key: name and badges, what it opens, its dates, its last use, and the
/// two actions. A static block with two real buttons, like any control row.
struct AccessKeysSettingsRow: View {
    let key: AccessKeySummary
    let now: Date
    let rename: () -> Void
    let revoke: () -> Void

    var body: some View {
        let expired = key.state(at: now) == .expired
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(key.name)
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    if key.origin == .legacy {
                        AccessKeysBadge(text: String(localized: "Legacy", bundle: VisualizerLocalization.bundle), tint: .secondary)
                            .help(AccessKeysWording.legacyHelp(key))
                    }
                    if expired {
                        AccessKeysBadge(text: String(localized: "Expired", bundle: VisualizerLocalization.bundle), tint: .orange)
                    }
                }
                detailLine(AccessKeysWording.scopes(key.scopes))
                detailLine(AccessKeysWording.created(key))
                detailLine(AccessKeysWording.expiry(key, now: now), tint: expired ? .orange : nil)
                detailLine(AccessKeysWording.lastUse(key, now: now))
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 4) {
                Button(String(localized: "Rename…", bundle: VisualizerLocalization.bundle), action: rename)
                    .settingsActionButton()
                    .accessibilityLabel(VisualizerLocalization.format("Rename %@", VisualizerLocalization.argument(key.name)))
                Button(String(localized: "Revoke…", bundle: VisualizerLocalization.bundle), action: revoke)
                    .settingsActionButton()
                    .accessibilityLabel(VisualizerLocalization.format("Revoke %@", VisualizerLocalization.argument(key.name)))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(VisualizerLocalization.format("Key %@", VisualizerLocalization.argument(key.name)))
    }

    private func detailLine(_ text: String, tint: Color? = nil) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(tint ?? Color.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A small outlined word beside a key's name ("Legacy", "Expired"). Square in
/// Retro, softly rounded in Standard, like the settings boxes.
struct AccessKeysBadge: View {
    let text: String
    let tint: Color
    @Environment(\.visualTheme) private var theme

    var body: some View {
        Text(text)
            .font(.caption2)
            .fontWeight(.medium)
            .foregroundStyle(tint)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .overlay(
                RoundedRectangle(cornerRadius: theme.isRetro ? 0 : 4, style: .continuous)
                    .strokeBorder(tint.opacity(0.6), lineWidth: 1)
            )
    }
}

// MARK: - Create sheet

/// Create key…: a name, what it opens and when it expires; then the secret,
/// shown once with Copy, and for a dashboard key the addresses to open on
/// the phone (or why the dashboard is not reachable yet).
struct AccessKeysCreateSheet: View {
    let existingNames: Set<String>
    let context: AccessKeyCreationContext
    let create: (_ name: String, _ scopes: [AccessKeyScope], _ expiresAt: Date?) throws -> AccessKeysCreatedSecret
    let close: () -> Void

    @State private var name = ""
    @State private var scopes: Set<AccessKeyScope> = [.dashboard]
    @State private var expiryToken = "never"
    @State private var failure: String?
    /// The only place the secret lives. Cleared on Done and whenever the
    /// sheet goes away, which drops the last reference to it.
    @State private var created: AccessKeysCreatedSecret?
    @State private var copied = false

    /// `shownOnce` exists for the visual harness, which renders the second
    /// step with a fake fixture secret; Settings never passes it.
    init(existingNames: Set<String>,
         context: AccessKeyCreationContext = .accessKeys,
         create: @escaping (_ name: String, _ scopes: [AccessKeyScope], _ expiresAt: Date?) throws -> AccessKeysCreatedSecret,
         close: @escaping () -> Void,
         shownOnce: AccessKeysCreatedSecret? = nil) {
        self.existingNames = existingNames
        self.context = context
        self.create = create
        self.close = close
        _created = State(initialValue: shownOnce)
        _scopes = State(initialValue: context.initialScopes)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let created {
                createdStep(created)
            } else {
                formStep
            }
        }
        .padding(20)
        .frame(width: 400, alignment: .topLeading)
        .onDisappear {
            created = nil
            copied = false
        }
    }

    // MARK: Step 1: the form

    private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }

    /// Why the name can't be used, checked as it is typed.
    private var nameProblem: String? {
        guard !trimmedName.isEmpty else { return nil }
        if !AccessKeyStore.isValidName(trimmedName) { return AccessKeyError.invalidName(trimmedName).message }
        if existingNames.contains(trimmedName) { return AccessKeyError.nameTaken(trimmedName).message }
        return nil
    }

    private var canCreate: Bool {
        !trimmedName.isEmpty && nameProblem == nil && !scopes.isEmpty
    }

    private var formStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(context == .otherMac
                    ? String(localized: "Create an Other machines key", bundle: VisualizerLocalization.bundle)
                    : String(localized: "Create an access key", bundle: VisualizerLocalization.bundle))
                    .themedText(.heading)
                SettingsNote(context == .otherMac
                    ? String(localized: "Created on this Mac so another machine can view it. Copy the key to that machine; this does not enable sharing.", bundle: VisualizerLocalization.bundle)
                    : String(localized: "Generate a random key, shown once with Copy. Paste it exactly on the device that will connect.", bundle: VisualizerLocalization.bundle))
            }

            SettingsGroup {
                SettingsControlRow(title: String(localized: "Name", bundle: VisualizerLocalization.bundle), detail: String(localized: "Name the device that will use this key", bundle: VisualizerLocalization.bundle)) {
                    TextField(context == .otherMac ? "other-mac" : "phone", text: $name)
                        .textFieldStyle(.themed)
                        .frame(width: 170)
                        .accessibilityLabel(String(localized: "Key name", bundle: VisualizerLocalization.bundle))
                }
            }
            if let nameProblem { SettingsNote(nameProblem, tint: .orange) }

            SettingsGroup {
                SettingsControlRow(title: String(localized: "What it opens", bundle: VisualizerLocalization.bundle)) {
                    Text(AccessKeysWording.scopes(scopes.sorted()))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                SettingsNote(String(localized: "A key grants access to the selected listeners. It does not turn on a feature or network, and cannot change settings.", bundle: VisualizerLocalization.bundle))
                    .padding(.bottom, 8)
                SettingsDisclosureRow(title: String(localized: "Key capabilities (advanced)", bundle: VisualizerLocalization.bundle)) {
                    scopeRow(.dashboard, detail: String(localized: "Sign in at /login from a phone or another computer's browser", bundle: VisualizerLocalization.bundle))
                    SettingsRowDivider()
                    scopeRow(.peer, detail: String(localized: "Lets your other machines read this Mac's sessions and usage", bundle: VisualizerLocalization.bundle))
                }
            }
            if scopes.isEmpty { SettingsNote(AccessKeysWording.noScopesMessage, tint: .orange) }

            SettingsGroup {
                SettingsControlRow(title: String(localized: "Expires", bundle: VisualizerLocalization.bundle)) {
                    ThemedMenuPicker(String(localized: "Expires", bundle: VisualizerLocalization.bundle), selection: $expiryToken,
                                     options: AccessKeysWording.expiryChoices.map { ($0.token, $0.label) })
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(String(localized: "Expires", bundle: VisualizerLocalization.bundle))
            }
            if let failure { SettingsNote(failure, tint: .orange) }

            HStack(spacing: 8) {
                Spacer()
                Button(String(localized: "Cancel", bundle: VisualizerLocalization.bundle), action: close)
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.themed)
                Button(String(localized: "Generate", bundle: VisualizerLocalization.bundle), action: createKey)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.themedProminent)
                    .disabled(!canCreate)
            }
        }
    }

    private func scopeRow(_ scope: AccessKeyScope, detail: String) -> some View {
        SettingsSwitchRow(
            title: VisualizerLocalization.text(scope.title),
            detail: detail,
            isOn: Binding(
                get: { scopes.contains(scope) },
                set: { on in if on { scopes.insert(scope) } else { scopes.remove(scope) } }
            )
        )
    }

    private func createKey() {
        guard canCreate else { return }
        let expiresAt: Date?
        switch AccessKeyExpiry.parse(expiryToken, now: Date()) {
        case .success(let date): expiresAt = date
        case .failure: failure = String(localized: "That expiry could not be read.", bundle: VisualizerLocalization.bundle); return
        }
        do {
            created = try create(trimmedName, scopes.sorted(), expiresAt)
            failure = nil
        } catch {
            failure = AccessKeysWording.errorMessage(error)
        }
    }

    // MARK: Step 2: the secret, once

    private func createdStep(_ key: AccessKeysCreatedSecret) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "Key created", bundle: VisualizerLocalization.bundle))
                    .themedText(.heading)
                SettingsNote("\(key.name) · \(AccessKeysWording.scopes(key.scopes)) · \(key.expiresAt.map { "Expires \(AccessKeysWording.day($0))" } ?? "Never expires")")
            }

            SettingsGroup {
                HStack(alignment: .center, spacing: 10) {
                    Text(key.secret)
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        // VoiceOver reads the label AND the key itself, which
                        // the person has to type on the other device.
                        .accessibilityLabel(String(localized: "New key", bundle: VisualizerLocalization.bundle))
                        .accessibilityValue(key.secret)
                    Spacer(minLength: 8)
                    // Return copies: the Create step's Return, pressed twice
                    // or held, lands here, never on Done.
                    Button(copied ? String(localized: "Copied", bundle: VisualizerLocalization.bundle) : String(localized: "Copy", bundle: VisualizerLocalization.bundle)) { copy(key.secret) }
                        .settingsActionButton()
                        .keyboardShortcut(.defaultAction)
                }
                .padding(.vertical, 10)
            }
            SettingsNote(String(localized: "Copy it now: it will not be shown again. Visualizer keeps only a fingerprint of it, so a lost key can't be recovered; revoke it and create a new one.", bundle: VisualizerLocalization.bundle),
                         tint: .orange)

            if let reach = key.reach {
                SettingsGroup(title: String(localized: "Open on your phone", bundle: VisualizerLocalization.bundle), note: String(localized: "Sign in at the address below with this key.", bundle: VisualizerLocalization.bundle)) {
                    if reach.urls.isEmpty {
                        SettingsNote(String(localized: "Not reachable from other devices yet.", bundle: VisualizerLocalization.bundle))
                            .padding(.vertical, 8)
                    } else {
                        ForEach(Array(reach.urls.enumerated()), id: \.offset) { index, address in
                            if index > 0 { SettingsRowDivider() }
                            SettingsControlRow(title: AccessKeysWording.networkName(address.network)) {
                                Text(address.url.absoluteString)
                                    .font(.system(.callout, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
                ForEach(reach.reasons, id: \.self) { reason in
                    SettingsNote(reason, tint: .orange)
                }
            }
            if key.scopes.contains(.peer) {
                SettingsNote(String(localized: "On the Mac that will view this one, paste this key under Connections › Other machines › Key created on that machine. Enable sharing here separately.", bundle: VisualizerLocalization.bundle))
            }

            HStack {
                Spacer()
                // No keyboard shortcut: closing drops the only copy of the
                // key, so it takes a deliberate click.
                Button(String(localized: "Done", bundle: VisualizerLocalization.bundle)) {
                    created = nil
                    copied = false
                    close()
                }
                .buttonStyle(.themedProminent)
            }
        }
    }

    /// Copies the key, marked concealed so clipboard history apps that honour
    /// the convention do not keep it.
    private func copy(_ secret: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(secret, forType: .string)
        pasteboard.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        copied = true
    }
}
