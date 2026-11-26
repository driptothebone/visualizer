// Headless before/after renders of the access-key settings (agent-cli lane).
//
// It renders the PRODUCTION views (AccessKeysSettingsView, the create sheet,
// the Web dashboard and Other Mac key rows, the access log row) with fixture
// values, next to frozen copies of the rows they replaced
// (BeforeAccessTokenViews.swift), in the Standard and Retro themes, offscreen
// at 2x. No app, no live listener, no live key list, no Keychain: the keys come
// from a throwaway key list in a private temp folder this process removes, and
// the secret shown in the create sheet is a fake fixture value.
//
// Compiled and run by scripts/test_access_keys_visual.sh, which passes the
// output folder and the repository root.
import AppKit
import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

@main
struct AccessKeysVisualHarness {
    /// The settings page column: the 520pt dashboard window minus the 166pt
    /// sidebar and its divider.
    static let pageWidth: CGFloat = 353
    /// A fixed clock, so every relative time and expiry reads the same each run.
    static let now = Date(timeIntervalSince1970: 1_790_000_000)
    /// A made-up key in the generated shape. It opens nothing.
    static let fixtureSecret = "vz-k7mq2x-9tdr4h-a3wn8e-p5vc6j"

    @MainActor static func main() throws {
        guard CommandLine.arguments.count == 3 else { fatalError("Pass the output folder and the repository root") }
        let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let repo = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        _ = NSApplication.shared
        TicToolsPixelFont.register(at: repo.appendingPathComponent("visualizer/visualizer/BlobWorldWeb/vendor/PressStart2P-Regular.ttf"))

        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("visualizer-agentcli-visual-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }

        let keys = try fixtureKeys(in: scratch.appendingPathComponent("keys", isDirectory: true))
        let events = fixtureEvents(log: scratch.appendingPathComponent("access-log/events.json"))
        var written: [String] = []
        for theme in [VisualTheme.standard, .retro] {
            written.append(try render(page(connectionPage(BeforeWebDashboardSection())), theme: theme, name: "before-\(theme.rawValue)-web-dashboard", to: output))
            written.append(try render(page(connectionPage(BeforeOtherMacSection())), theme: theme, name: "before-\(theme.rawValue)-other-mac", to: output))
            written.append(try render(page(connectionsList(keys)), theme: theme, name: "after-\(theme.rawValue)-connections", to: output))
            written.append(try render(page(accessKeysPage(keys)), theme: theme, name: "after-\(theme.rawValue)-access-keys", to: output))
            written.append(try render(createSheet(shownOnce: false), theme: theme, name: "after-\(theme.rawValue)-create-key-form", to: output, width: nil))
            written.append(try render(createSheet(shownOnce: true), theme: theme, name: "after-\(theme.rawValue)-create-key", to: output, width: nil))
            written.append(try render(page(afterWebDashboard), theme: theme, name: "after-\(theme.rawValue)-web-dashboard", to: output))
            written.append(try render(page(afterOtherMac), theme: theme, name: "after-\(theme.rawValue)-other-mac", to: output))
            written.append(try render(page(accessLog(events)), theme: theme, name: "after-\(theme.rawValue)-access-log", to: output))
        }
        written.forEach { print($0) }
    }

    // MARK: Fixtures

    /// A real key list in the scratch folder, built on a stepped clock: one
    /// key in use from a phone, a legacy import used from the local network,
    /// one with an expiry ahead, one expired, and one revoked (not listed).
    static func fixtureKeys(in directory: URL) throws -> [AccessKeySummary] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        var clock = now.addingTimeInterval(-40 * 86_400)
        let store = AccessKeyStore(directory: directory, now: { clock })
        _ = try store.create(name: "old-laptop", scopes: [.peer], expiresAt: clock.addingTimeInterval(30 * 86_400))
        clock = now.addingTimeInterval(-20 * 86_400)
        let legacyToken = "fixture-shared-token-for-screens"
        try store.importLegacy(token: legacyToken, kind: .peer)
        clock = now.addingTimeInterval(-2 * 86_400)
        let phone = try store.create(name: "phone", scopes: [.dashboard], expiresAt: nil)
        clock = now.addingTimeInterval(-86_400)
        _ = try store.create(name: "kitchen-pi", scopes: [.dashboard, .peer], expiresAt: clock.addingTimeInterval(90 * 86_400))
        _ = try store.create(name: "spare", scopes: [.dashboard], expiresAt: nil)
        try store.revoke(name: "spare")
        clock = now.addingTimeInterval(-3_600)
        if let identity = store.verify(legacyToken, scope: .peer).identity {
            store.recordUse(identity, clientKind: "lan", listener: "peer")
        }
        clock = now.addingTimeInterval(-120)
        if let identity = store.verify(phone.secret, scope: .dashboard).identity {
            store.recordUse(identity, clientKind: "tailscale", listener: "dashboard")
        }
        clock = now
        store.flush()
        let listed = store.list()
        precondition(listed.map(\.name) == ["old-laptop", "legacy-shared-token", "phone", "kitchen-pi"],
                     "fixture keys: \(listed.map(\.name))")
        return listed
    }

    /// Access log events recorded through the real log, in its own file.
    static func fixtureEvents(log: URL) -> [ServerAccessEvent] {
        let accessLog = ServerAccessLog(url: log)
        accessLog.record(listener: "api", client: "127.0.0.1", route: "request", status: 200,
                         auth: .sameMac, now: now.addingTimeInterval(-3_000))
        accessLog.record(listener: "peer", client: "192.168.1.20", route: "state_or_report", status: 403,
                         key: "old-laptop", auth: .expired, now: now.addingTimeInterval(-2_400))
        accessLog.record(listener: "dashboard", client: "100.64.0.99", route: "page", status: 303,
                         auth: .missing, now: now.addingTimeInterval(-900))
        accessLog.record(listener: "dashboard", client: "100.64.0.99", route: "login", status: 403,
                         auth: .wrong, now: now.addingTimeInterval(-600))
        accessLog.record(listener: "dashboard", client: "100.64.0.99", route: "login", status: 429,
                         now: now.addingTimeInterval(-540))
        accessLog.record(listener: "dashboard", client: "100.64.0.42", route: "state_or_report", status: 200,
                         key: "phone", auth: .session, now: now.addingTimeInterval(-120))
        let events = accessLog.recent()
        // Cancels the log's delayed write; the scratch folder is removed at the end.
        accessLog.clear()
        return events
    }

    static let tailscaleOpen = ListenerNetworkStatus(network: .tailscale, wanted: true,
                                                     addresses: ["100.64.0.17"], closedReason: nil)
    static let tailscaleNoKey = ListenerNetworkStatus(network: .tailscale, wanted: true,
                                                      addresses: [], closedReason: .noKey)
    static let lanOff = ListenerNetworkStatus(network: .lan, wanted: false, addresses: [], closedReason: .switchOff)

    // MARK: After surfaces

    /// The Connections list as Settings builds it, with the new Access keys row.
    @MainActor static func connectionsList(_ keys: [AccessKeySummary]) -> some View {
        SettingsGroup {
            SettingsNavigationRow(title: "Other machines", detail: "Sessions and usage from your other machines",
                                  icon: "laptopcomputer.and.arrow.down",
                                  status: SettingsStatus(text: "Connected", tone: .good)) {}
            SettingsRowDivider()
            SettingsNavigationRow(title: "Web dashboard", detail: "This dashboard in a browser",
                                  icon: "globe", status: SettingsStatus(text: "Running", tone: .good)) {}
            SettingsRowDivider()
            SettingsNavigationRow(title: "Blob World", detail: "Your sessions as animated blobs",
                                  icon: "circle.hexagongrid.fill", status: SettingsStatus(text: "Off", tone: .off)) {}
            SettingsRowDivider()
            SettingsNavigationRow(title: "Agent access", detail: "The visualizer command, for you in Terminal and for agents on this Mac",
                                  icon: "terminal", status: SettingsStatus(text: "Linked", tone: .good)) {}
            SettingsRowDivider()
            SettingsNavigationRow(title: "Access keys", detail: "Keys your phone, other Mac or scripts connect with",
                                  icon: "key", status: AccessKeysWording.listStatus(keys, now: now)) {}
            SettingsRowDivider()
            SettingsNavigationRow(title: "Self-hosted names", detail: "Names for your own model servers",
                                  icon: "server.rack") {}
        }
    }

    @MainActor static func accessKeysPage(_ keys: [AccessKeySummary]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsBackRow(title: "Connections") {}
            AccessKeysSettingsView(keys: keys, requireKeyOnThisMac: false, now: now, actions: noActions)
        }
    }

    static let noActions = AccessKeysSettingsActions(
        create: { _, _, _ in throw AccessKeyError.storeUnavailable },
        revoke: { _ in }, rename: { _, _ in }, setRequireKeyOnThisMac: { _ in }
    )

    @MainActor static func createSheet(shownOnce: Bool) -> some View {
        let reach = AccessKeysDashboardReach.make(
            dashboardEnabled: true, dashboardRunning: true, dashboardFailure: nil,
            urls: [ListenerURL(network: .tailscale, url: URL(string: "http://100.64.0.17:8077/")!)],
            statuses: [lanOff, tailscaleOpen]
        )
        return AccessKeysCreateSheet(
            existingNames: [],
            create: noActions.create,
            close: {},
            shownOnce: shownOnce
                ? AccessKeysCreatedSecret(name: "phone", scopes: [.dashboard], expiresAt: nil,
                                          secret: fixtureSecret, reach: reach)
                : nil
        )
    }

    /// The Web dashboard page as Settings builds it, in the incident's state:
    /// Tailscale switched on, no dashboard key yet, so Tailscale stays closed.
    @MainActor static var afterWebDashboard: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsBackRow(title: "Connections") {}
            SettingsGroup {
                SettingsSwitchRow(title: "Web dashboard",
                                  detail: "View this dashboard in a browser on this Mac at http://localhost:8077",
                                  status: SettingsStatus(text: "Running", tone: .good), icon: "globe", isOn: .constant(true))
                SettingsRowDivider()
                SettingsControlRow(title: "Open it now") {
                    Button("Open in browser") {}.settingsActionButton()
                }
            }
            SettingsGroup(title: "Other devices", note: "Off unless you turn one on.") {
                SettingsSwitchRow(title: "Local network (Wi-Fi/LAN)", detail: "Allow other devices on your local network",
                                  icon: "wifi", isOn: .constant(false))
                SettingsRowDivider()
                SettingsSwitchRow(title: "Tailscale", detail: "Allow devices on your Tailscale network",
                                  icon: "network", isOn: .constant(true))
                SettingsRowDivider()
                DashboardKeysRow(count: 0, networkWanted: true) {}
            }
            ForEach(ConnectionKeyNotes.closedNetworks([lanOff, tailscaleNoKey],
                                                      noKeyHint: ConnectionKeyNotes.dashboardNoKeyHint), id: \.self) { note in
                SettingsNote(note, tint: .orange)
            }
        }
    }

    /// The Other Mac page as Settings builds it: paired over Tailscale, the
    /// key from the other Mac saved, one key accepted from it.
    @MainActor static var afterOtherMac: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsBackRow(title: "Connections") {}
            SettingsGroup {
                SettingsSwitchRow(title: "Other machines",
                                  detail: "See the other Mac's sessions here and share this Mac's with it",
                                  status: SettingsStatus(text: "Connected", tone: .good),
                                  icon: "laptopcomputer.and.arrow.down", isOn: .constant(true))
            }
            SettingsGroup(title: "Reaching the other Mac", note: "Local network is tried first; Tailscale is used if it cannot connect.") {
                SettingsControlRow(title: "Local network") {
                    Text("192.168.1.20").font(.callout).foregroundStyle(.secondary)
                }
                SettingsRowDivider()
                SettingsControlRow(title: "Tailscale") {
                    Text("100.64.0.42").font(.callout).foregroundStyle(.secondary)
                }
                SettingsRowDivider()
                SettingsControlRow(title: "Change the other Mac's addresses") {
                    Button("Set addresses…") {}.settingsActionButton()
                }
                SettingsRowDivider()
                OtherMacOutboundKeyRow(stored: true, save: { _ in }, remove: {}, initiallyExpanded: true)
            }
            SettingsGroup(title: "Share this Mac", note: "How the other Mac may reach this one.") {
                SettingsSwitchRow(title: "Local network", detail: "Allow this Mac to share with other devices on your Wi-Fi or wired network.",
                                  status: SettingsStatus(text: "Off", tone: .off), icon: "wifi", isOn: .constant(false))
                SettingsRowDivider()
                SettingsSwitchRow(title: "Tailscale", detail: "Allow this Mac to share over your private Tailscale network.",
                                  status: SettingsStatus(text: "On", tone: .good), icon: "network", isOn: .constant(true))
                SettingsRowDivider()
                OtherMacAcceptedKeysRow(count: 1) {}
            }
            ForEach(ConnectionKeyNotes.closedNetworks([lanOff, tailscaleOpen],
                                                      noKeyHint: ConnectionKeyNotes.otherMacNoKeyHint), id: \.self) { note in
                SettingsNote(note, tint: .orange)
            }
            SettingsNote(ConnectionKeyNotes.pairing)
            SettingsNote("Sharing on: 100.64.0.17")
            SettingsNote("Sharing this Mac's sessions and usage with the other Mac.")
        }
    }

    /// Connections › Access log, opened, as Settings builds it.
    @MainActor static func accessLog(_ events: [ServerAccessEvent]) -> some View {
        SettingsGroup(title: "Access log", note: "Recent dashboard and Other machines requests on this Mac") {
            SettingsDisclosureRow(title: "Requests", icon: "list.bullet.rectangle",
                                  summary: ServerAccessLogPresentation.summary(events, now: now),
                                  initiallyExpanded: true) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Button("Refresh") {}.settingsActionButton()
                        Button("Clear") {}.settingsActionButton()
                        Spacer()
                    }
                    .padding(.vertical, 4)
                    ForEach(Array(events.enumerated()), id: \.offset) { _, event in
                        AccessLogEventRow(event: event, now: now)
                    }
                }
            }
        }
    }

    // MARK: Rendering

    /// A connection's page as Settings frames it: the way back, then its groups.
    @MainActor static func connectionPage<Content: View>(_ content: Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsBackRow(title: "Connections") {}
            content
        }
    }

    /// The Settings page column: "Connections" over the page, as in the window.
    @MainActor static func page<Content: View>(_ content: Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connections")
                .themedText(.heading)
            content
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: pageWidth, alignment: .topLeading)
    }

    /// Renders `content` at its natural height, offscreen, at 2x.
    @MainActor static func render<Content: View>(_ content: Content, theme: VisualTheme, name: String,
                                                 to output: URL, width: CGFloat? = pageWidth) throws -> String {
        let surface = content
            .fixedSize(horizontal: width == nil, vertical: true)
            .themeRoot(brand: .visualizer, theme: theme, allowsSweep: false)
            .background(theme.isRetro ? CRTPalette.floor : Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: surface)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width ?? 400, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: theme.isRetro ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        var size = host.fittingSize
        if let width { size.width = width }
        host.frame = CGRect(origin: .zero, size: size)
        window.setContentSize(size)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        host.layoutSubtreeIfNeeded()
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { fatalError("No bitmap for \(name)") }
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { fatalError("No PNG for \(name)") }
        let file = output.appendingPathComponent("\(name).png")
        try png.write(to: file)
        return file.path
    }
}
