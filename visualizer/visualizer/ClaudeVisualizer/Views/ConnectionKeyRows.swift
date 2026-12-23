import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

// The access-key rows on the Web dashboard and Other Mac pages, and one access
// log row (agent-cli lane). Plain values and closures in, like
// `AccessKeysSettingsView`, so the visual harness renders these production
// rows with fixture values.

/// The words for a listener's network that is wanted but not open.
enum ConnectionKeyNotes {
    /// Ready only means this Mac accepts reads, not that a remote display reads it.
    static func sharingStatus(_ statuses: [ListenerNetworkStatus], servingActive: Bool, failure: String?) -> SettingsStatus {
        if let failure {
            return SettingsStatus(text: String(localized: "Couldn't share", bundle: VisualizerLocalization.bundle), tone: .warning, help: failure)
        }
        let wanted = statuses.filter(\.wanted)
        guard !wanted.isEmpty else {
            return SettingsStatus(text: String(localized: "Off", bundle: VisualizerLocalization.bundle), tone: .off)
        }
        guard servingActive else {
            return SettingsStatus(text: String(localized: "Not ready", bundle: VisualizerLocalization.bundle), tone: .warning)
        }
        if let closed = wanted.first(where: { !$0.open }) {
            return SettingsStatus(text: VisualizerLocalization.text(closed.closedReason?.message ?? "Not ready"), tone: .warning)
        }
        return SettingsStatus(text: String(localized: "Ready", bundle: VisualizerLocalization.bundle), tone: .good)
    }
    /// One line per wanted network that is closed for a reason the owner can
    /// act on ("Tailscale is not open yet. Create a key first."), then one
    /// hint when a missing key is the reason. A network that is switched off,
    /// or a listener that is off (its own page says so), adds nothing.
    static func closedNetworks(_ statuses: [ListenerNetworkStatus], noKeyHint: String) -> [String] {
        var notes: [String] = []
        var missingKey = false
        for status in statuses where status.wanted && !status.open {
            guard let reason = status.closedReason, reason != .switchOff, reason != .listenerOff else { continue }
            if reason == .noKey { missingKey = true }
            notes.append(VisualizerLocalization.format("%@ is not open yet. %@", VisualizerLocalization.argument(AccessKeysWording.networkName(status.network)), VisualizerLocalization.argument(reason.message)))
        }
        if missingKey { notes.append(noKeyHint) }
        return notes
    }

    static let dashboardNoKeyHint = String(localized: "Another device signs in at /login with a key that opens the Web dashboard. Create one under Keys. Traffic is not encrypted.", bundle: VisualizerLocalization.bundle)
    static let otherMacNoKeyHint = String(localized: "Other machines read this Mac with a key that opens Other machines. Create one under Keys this Mac accepts.", bundle: VisualizerLocalization.bundle)

    /// Kept only in the collapsed compatibility disclosure.
    static let pairing = String(localized: "With visualizer 1.3.26, one key works both ways: create an Other machines key here, save it there as the shared token, and save the same key here as Key created on that machine. After both Macs update, use one key per direction.", bundle: VisualizerLocalization.bundle)

    /// "No dashboard keys · Manage…", "1 key · Manage…", "2 keys · Manage…".
    /// `noun` is "key" or "dashboard key"; the sentence is translated whole.
    static func manageText(count: Int, noun: String) -> String {
        let dashboard = noun == "dashboard key"
        let format = switch count {
        case 0: dashboard ? "No dashboard keys · Manage…" : "No keys · Manage…"
        case 1: dashboard ? "%@ dashboard key · Manage…" : "%@ key · Manage…"
        default: dashboard ? "%@ dashboard keys · Manage…" : "%@ keys · Manage…"
        }
        return VisualizerLocalization.format(format, VisualizerLocalization.argument(count))
    }

    /// The same as a status: green with a key, orange when a network waits for one.
    static func manageStatus(count: Int, noun: String, waiting: Bool) -> SettingsStatus {
        SettingsStatus(text: manageText(count: count, noun: noun), tone: count > 0 ? .good : (waiting ? .warning : .off))
    }
}

/// Web dashboard › Other devices › Keys: how many keys open the dashboard,
/// and the way to the Access keys page.
struct DashboardKeysRow: View {
    let count: Int
    /// A key-required network (LAN or opted-in Tailscale) is switched on.
    let networkWanted: Bool
    let manage: () -> Void

    var body: some View {
        SettingsNavigationRow(
            title: String(localized: "Keys", bundle: VisualizerLocalization.bundle),
            icon: "key",
            status: ConnectionKeyNotes.manageStatus(count: count, noun: "dashboard key", waiting: networkWanted),
            action: manage
        )
        .help(String(localized: "LAN and key-required Tailscale devices sign in at /login. Tailscale needs no key by default.", bundle: VisualizerLocalization.bundle))
    }
}

/// Other Mac › Share this Mac › Keys this Mac accepts. The count sits under
/// the title: beside it, the Retro font squeezed the title onto two lines. A
/// sharing network waiting for a key says so in an orange note below.
struct OtherMacAcceptedKeysRow: View {
    let count: Int
    let manage: () -> Void

    var body: some View {
        SettingsNavigationRow(
            title: String(localized: "Keys this Mac accepts", bundle: VisualizerLocalization.bundle),
            detail: ConnectionKeyNotes.manageText(count: count, noun: "key"),
            icon: "key",
            action: manage
        )
        .help(String(localized: "The keys that let other machines read this Mac: keys that open Other machines.", bundle: VisualizerLocalization.bundle))
    }
}

/// Other Mac › Key from the other Mac: the key the OTHER Mac created for this
/// one, sent when this Mac reads it. Typed into a secure field, cleared after
/// Save, never shown. Removing it asks first: the other Mac showed that key
/// once, so it cannot be read back, only replaced by a new one.
struct OtherMacOutboundKeyRow: View {
    let stored: Bool
    let save: (String) -> Void
    let remove: () -> Void
    /// The harness renders it opened; Settings starts it collapsed.
    var initiallyExpanded = false
    @State private var draft = ""
    @State private var confirmRemove = false

    static let removeWarning = String(localized: "This Mac stops reading that machine until you paste a new key.", bundle: VisualizerLocalization.bundle)

    var body: some View {
        SettingsDisclosureRow(
            title: String(localized: "Key created on that machine", bundle: VisualizerLocalization.bundle),
            icon: "key",
            summary: stored ? String(localized: "Saved", bundle: VisualizerLocalization.bundle) : String(localized: "None", bundle: VisualizerLocalization.bundle),
            initiallyExpanded: initiallyExpanded
        ) {
            // The field gets the full width: beside two buttons it was
            // squeezed until its placeholder was cut off.
            VStack(alignment: .leading, spacing: 6) {
                SecureField(String(localized: "Paste the key", bundle: VisualizerLocalization.bundle), text: $draft)
                    .textFieldStyle(.themed)
                    .accessibilityLabel(String(localized: "Key created on that machine", bundle: VisualizerLocalization.bundle))
                HStack(spacing: 8) {
                    Button(String(localized: "Save key", bundle: VisualizerLocalization.bundle)) { save(draft); draft = "" }
                        .disabled(draft.isEmpty)
                        .settingsActionButton()
                    if stored {
                        Button(String(localized: "Remove key…", bundle: VisualizerLocalization.bundle)) { confirmRemove = true }
                            .settingsActionButton()
                    }
                    Spacer(minLength: 0)
                }
                if !stored {
                    SettingsNote(String(localized: "Create an Other machines key on the machine you want to view, then paste it here. This is not a key created on this Mac.", bundle: VisualizerLocalization.bundle))
                }
            }
            .padding(.vertical, 4)
        }
        .alert(String(localized: "Remove the key from the other machine?", bundle: VisualizerLocalization.bundle), isPresented: $confirmRemove) {
            Button(String(localized: "Remove key", bundle: VisualizerLocalization.bundle), role: .destructive) { remove() }
            Button(String(localized: "Cancel", bundle: VisualizerLocalization.bundle), role: .cancel) {}
        } message: {
            Text(Self.removeWarning)
        }
    }
}

/// One access log row: who was asked and what came of it (with the key's name
/// or the refusal reason), then when, from where and what.
struct AccessLogEventRow: View {
    let event: ServerAccessEvent
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(ServerAccessLogPresentation.headline(event))
                .font(.callout)
                .foregroundStyle(Self.isRefusal(event) ? Color.orange : Color.primary)
            Text(ServerAccessLogPresentation.detail(event, now: now))
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .help(event.time.formatted(date: .abbreviated, time: .standard))
    }

    /// Orange for every refusal: a refused key (missing, wrong, expired,
    /// revoked, not allowed here) even when the answer was a redirect to the
    /// sign-in page, a 401/403, too many attempts (429), and as before any
    /// other failed request.
    static func isRefusal(_ event: ServerAccessEvent) -> Bool {
        if let outcome = event.outcome, !outcome.isGranted { return true }
        return event.status >= 400
    }
}
