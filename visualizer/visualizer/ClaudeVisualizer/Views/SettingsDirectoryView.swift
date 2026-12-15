import SwiftUI
import TicToolsTheme
import AppKit
import UniformTypeIdentifiers
import ClaudeVisualizerCore

/// Settings, laid out like macOS System Settings (#65): a sidebar of pages on
/// the left, the selected page on the right. Each page is grouped rows, label
/// left and control right; anything an owner rarely needs sits behind a row
/// that opens a detail page or expands in place, collapsed by default.
struct SettingsDirectoryView: View {
    let scanner: SessionScanner
    let services: ExternalServicesController
    let peer: PeerStateClient
    /// #94: the machines read besides `peer` (Connections › Other machines).
    let peers: PeerConnections

    @AppStorage(UsageProjectAssignments.defaultsKey) private var projectAssignmentsText = ""
    @AppStorage(PeerUsageFrozenDays.Recheck.defaultsKey) private var historyRecheck: PeerUsageFrozenDays.Recheck = .standard
    @State private var projectProfiles: [String] = []
    @State private var knownProjects: [String] = []
    @State private var projectDraftProfile: String?
    @State private var projectDraft = ""
    @State private var showProjectDraft = false
    @State private var projectInventoryError: String?
    @State private var selectedDestination: SettingsDestination?
    /// Connections › one connection's detail page; nil shows the list.
    @State private var selectedConnection: ConnectionPage?
    /// The page Access keys was opened from, so its back row returns there.
    @State private var accessKeysReturn: ConnectionPage?
    @State private var keyCreationContext: AccessKeyCreationContext?
    @State private var showPeerAddressPrompt = false
    @State private var peerAddressDraft = ""
    @State private var peerLANAddressDraft = ""
    @State private var showClearHistoryConfirmation = false
    @State private var showClearAccessLogConfirmation = false
    @State private var accessEvents: [ServerAccessEvent] = []
    /// How many access events the opened log lists: a page at a time, so
    /// opening it never dumps a wall of 50 rows (#65).
    @State private var accessLogVisibleCount = SettingsDirectoryView.accessLogPageSize
    @State private var storageBytes: Int64?
    @State private var usageBackupCount = 0
    /// One usage-history task at a time, shared with the CLI's backup and
    /// clear commands: while either runs, this page shows its busy state.
    private var storageGate: StorageWorkGate { StorageWorkGate.shared }
    @State private var storageMessage: String?
    @State private var storageError: String?
    @State private var achievements: [BlobWorldAchievement] = []
    @Environment(\.visualTheme) private var visualTheme
    @Environment(\.ticToolsAccentChoice) private var accentChoice
    @Environment(\.colorScheme) private var colorScheme

    /// The sidebar pages. Provider budgets and project assignments share
    /// Usage & reports; the command-line tool lives inside Connections.
    private enum SettingsDestination: String, CaseIterable, Identifiable {
        // Owner 2026-10-09 suite order: Appearance first, everyday pages,
        // then rarely-opened setup pages.
        case display
        case providers
        case usage
        case notifications
        case connections
        case storage
        case diagnostics

        var id: String { rawValue }

        var title: String {
            switch self {
            case .display: String(localized: "Appearance", bundle: VisualizerLocalization.bundle)
            case .providers: String(localized: "Providers", bundle: VisualizerLocalization.bundle)
            case .notifications: String(localized: "Notifications", bundle: VisualizerLocalization.bundle)
            case .usage: String(localized: "Usage & reports", bundle: VisualizerLocalization.bundle)
            case .connections: String(localized: "Connections", bundle: VisualizerLocalization.bundle)
            case .diagnostics: String(localized: "Diagnostics", bundle: VisualizerLocalization.bundle)
            case .storage: String(localized: "Storage", bundle: VisualizerLocalization.bundle)
            }
        }

        /// The sidebar's one-line label; the page title keeps the full name.
        var sidebarTitle: String {
            self == .usage ? "Usage" : title
        }

        var detail: String {
            switch self {
            case .display: String(localized: "Theme, dashboard layout, sections and limit bars", bundle: VisualizerLocalization.bundle)
            case .providers: String(localized: "Local activity, account limits and balances", bundle: VisualizerLocalization.bundle)
            case .notifications: String(localized: "Alerts for limits, finished work and sessions", bundle: VisualizerLocalization.bundle)
            case .usage: String(localized: "Monthly spending limits and project assignments", bundle: VisualizerLocalization.bundle)
            case .connections: String(localized: "Other machines, web dashboard, Blob World and agent access", bundle: VisualizerLocalization.bundle)
            case .diagnostics: String(localized: "Where limit numbers come from, price list checks", bundle: VisualizerLocalization.bundle)
            case .storage: String(localized: "App data size and usage history", bundle: VisualizerLocalization.bundle)
            }
        }

        var icon: String {
            switch self {
            case .display: "rectangle.3.group"
            case .providers: "square.grid.2x2"
            case .notifications: "bell"
            case .usage: "chart.bar.doc.horizontal"
            case .connections: "point.3.connected.trianglepath.dotted"
            case .diagnostics: "stethoscope"
            case .storage: "internaldrive"
            }
        }
    }

    /// The connection detail pages reached from Connections.
    private enum ConnectionPage: String, Identifiable {
        case otherMac
        case webDashboard
        case blobWorld
        case agentAccess
        case accessKeys
        case selfHostedNames

        var id: String { rawValue }

        var title: String {
            switch self {
            case .otherMac: String(localized: "Other machines", bundle: VisualizerLocalization.bundle)
            case .webDashboard: String(localized: "Web dashboard", bundle: VisualizerLocalization.bundle)
            case .blobWorld: "Blob World"
            case .agentAccess: String(localized: "Agent access", bundle: VisualizerLocalization.bundle)
            case .accessKeys: String(localized: "Access keys", bundle: VisualizerLocalization.bundle)
            case .selfHostedNames: String(localized: "Self-hosted", bundle: VisualizerLocalization.bundle)
            }
        }
    }

    private var currentDestination: SettingsDestination {
        selectedDestination ?? .display
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            pageHeader
            Divider()

            HStack(alignment: .top, spacing: 0) {
                directory
                    .frame(width: 166, alignment: .top)
                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    Text(currentDestination.title)
                        .themedText(.heading)
                    selectedPage(currentDestination)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }

            Divider()
            HStack {
                Text(VisualizerLocalization.format("Version %@", VisualizerLocalization.argument(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .alert(String(localized: "Machine addresses", bundle: VisualizerLocalization.bundle), isPresented: $showPeerAddressPrompt) {
            TextField(String(localized: "Local network IP (e.g. 192.168.1.20)", bundle: VisualizerLocalization.bundle), text: $peerLANAddressDraft)
            TextField(String(localized: "Tailscale IP (e.g. 100.64.0.42)", bundle: VisualizerLocalization.bundle), text: $peerAddressDraft)
            Button(String(localized: "Cancel", bundle: VisualizerLocalization.bundle), role: .cancel) {}
            Button(String(localized: "Save", bundle: VisualizerLocalization.bundle)) {
                // #222: refused when the machine is already in the list.
                let (lan, tailscale) = (peerLANAddressDraft, peerAddressDraft)
                Task { _ = await peers.saveAddresses(connectionID: PeerConnectionList.primaryID, lan: lan, tailscale: tailscale) }
            }
        } message: {
            Text(String(localized: "Enter that machine's IP addresses, not this Mac's. Both addresses must belong to the same computer. LAN is tried first, then Tailscale. Enable matching sharing on that machine.", bundle: VisualizerLocalization.bundle))
        }
        .sheet(item: $keyCreationContext) { context in
            AccessKeysCreateSheet(
                existingNames: Set(accessKeyListing.map(\.name)), context: context,
                create: { name, scopes, expiresAt in
                    let created = try services.createAccessKey(name: name, scopes: scopes, expiresAt: expiresAt)
                    return AccessKeysCreatedSecret(created, reach: dashboardReach)
                },
                close: { keyCreationContext = nil }
            )
            .themeRoot(brand: .visualizer, allowsSweep: false)
        }
        .alert(String(localized: "Clear usage history?", bundle: VisualizerLocalization.bundle), isPresented: $showClearHistoryConfirmation) {
            Button(String(localized: "Clear usage history", bundle: VisualizerLocalization.bundle), role: .destructive) {
                // The CLI may have started a backup or import while this
                // question was open.
                guard let pass = storageGate.begin("clearing usage history") else {
                    storageError = storageGate.busyNote
                    return
                }
                defer { storageGate.end(pass) }
                do {
                    try VisualizerStorage.clearUsageHistory(at: VisualizerStorage.liveDirectory)
                    reloadWeeklyAccumulators()
                    refreshStorageSize()
                    storageError = nil
                } catch {
                    storageError = VisualizerLocalization.format("Could not clear history: %@", VisualizerLocalization.argument(error.localizedDescription))
                }
            }
            Button(String(localized: "Cancel", bundle: VisualizerLocalization.bundle), role: .cancel) {}
        } message: {
            Text(String(localized: "Visualizer saves a dated backup first. This removes usage history and weekly reports. Source logs stay untouched.", bundle: VisualizerLocalization.bundle))
        }
        .confirmationDialog(String(localized: "Clear access log?", bundle: VisualizerLocalization.bundle), isPresented: $showClearAccessLogConfirmation) {
            Button(String(localized: "Clear access log", bundle: VisualizerLocalization.bundle), role: .destructive) {
                ServerAccessLog.shared.clear()
                accessEvents = ServerAccessLog.shared.recent()
            }
        } message: {
            Text(String(localized: "Removes recent dashboard and Other machines access events from this Mac.", bundle: VisualizerLocalization.bundle))
        }
    }

    private var pageHeader: some View {
        HStack(spacing: 8) {
            Text(String(localized: "Settings", bundle: VisualizerLocalization.bundle))
                .themedText(.heading)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    /// The sidebar icon: brand, not status — the root tint (Visualizer's
    /// accent, or the system accent when the owner chose it for Standard).
    /// On a Standard selection fill it takes the row text's colour.
    private func sidebarIconStyle(selected: Bool) -> AnyShapeStyle {
        guard selected, !visualTheme.isRetro else { return AnyShapeStyle(.tint) }
        if accentChoice == .system { return AnyShapeStyle(Color.white) }
        let fill = TicToolsBrand.visualizer.standardAccent(dark: colorScheme == .dark)
        let onFill: Color = TicToolsBrand.contrast(fill, RetroTitlePixels.floor) > TicToolsBrand.contrast(fill, .white)
            ? .black : .white
        return AnyShapeStyle(onFill)
    }

    /// The sidebar. Every row is a full-width button; the selected page is
    /// highlighted, like the System Settings sidebar.
    private var directory: some View {
        VStack(spacing: 2) {
            ForEach(visibleDestinations) { destination in
                let isSelected = destination == currentDestination
                Button {
                    withAnimation(.snappy(duration: 0.15)) {
                        selectedDestination = destination
                        selectedConnection = nil
                    }
                } label: {
                    // The kit's list row: Retro accent wash + 2pt accent bar,
                    // Standard the app's accent selection fill.
                    ThemedListRow(destination.sidebarTitle, isSelected: isSelected) {
                        Image(systemName: destination.icon)
                            .font(.callout)
                            .foregroundStyle(sidebarIconStyle(selected: isSelected))
                            .frame(width: 18)
                    } trailing: {
                        EmptyView()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .help(destination.detail)
                .accessibilityLabel(destination.title)
                .accessibilityHint(destination.detail)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        // 3pt: the kit's list row pads its own 10pt, and "Notifications"
        // must still fit the 166pt sidebar in the Retro monospace.
        .padding(.horizontal, 3)
        .padding(.vertical, 10)
    }

    /// Apple-team-signed build carries. The shipping ad-hoc build can only ever
    /// show its "unavailable" state, so the row stays out of the directory
    /// until a signed build exists. Every other page is a working control.
    private var visibleDestinations: [SettingsDestination] {
        SettingsDestination.allCases
    }

    @ViewBuilder
    private func selectedPage(_ destination: SettingsDestination) -> some View {
        switch destination {
        case .display:
            DisplaySettingsView()
        case .providers:
            ProviderSettingsView(scanner: scanner)
        case .notifications:
            NotificationSettingsView()
        case .usage:
            usageAndReports
        case .connections:
            connectionSettings
        case .diagnostics:
            diagnostics
        case .storage:
            storageSettings
        }
    }

    private var storageSettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            StorageHistorySettingsGroup(
                storageBytes: storageBytes, backupCount: usageBackupCount, busy: storageGate.isBusy,
                clear: { showClearHistoryConfirmation = true },
                restore: {
                    guard let pass = storageGate.begin("restoring a backup") else {
                        storageError = storageGate.busyNote
                        return
                    }
                    defer { storageGate.end(pass) }
                    do {
                        if try VisualizerStorage.restoreLastBackup(at: VisualizerStorage.liveDirectory) {
                            reloadWeeklyAccumulators()
                            refreshStorageSize()
                            storageError = nil
                            storageMessage = String(localized: "Usage history restored.", bundle: VisualizerLocalization.bundle)
                        }
                    } catch {
                        storageError = VisualizerLocalization.format("Could not restore backup: %@", VisualizerLocalization.argument(error.localizedDescription))
                    }
                },
                download: downloadUsageBackup,
                pickImport: chooseUsageBackup,
                dropImport: importUsageBackup
            )
            if let storageMessage { SettingsNote(storageMessage) }
            if let storageError { SettingsNote(storageError, tint: .orange) }

            // #205 `history.recheck`: how often the usage shared with other
            // machines is rebuilt from the whole history and compared.
            SettingsGroup {
                SettingsControlRow(title: String(localized: "Full re-check", bundle: VisualizerLocalization.bundle),
                                   detail: String(localized: "Finished days are reused for the usage shared with other machines. A full re-check rebuilds it from the whole history and logs any difference.", bundle: VisualizerLocalization.bundle)) {
                    ThemedMenuPicker(String(localized: "Full re-check", bundle: VisualizerLocalization.bundle),
                                     selection: $historyRecheck,
                                     options: PeerUsageFrozenDays.Recheck.allCases.map { ($0, $0.title) })
                }
            }

            SettingsGroup {
                SettingsDisclosureRow(
                    title: String(localized: "Achievements", bundle: VisualizerLocalization.bundle),
                    detail: String(localized: "Blob World milestones", bundle: VisualizerLocalization.bundle),
                    summary: achievements.isEmpty ? String(localized: "None yet", bundle: VisualizerLocalization.bundle) : "\(achievements.count)"
                ) {
                    if achievements.isEmpty {
                        SettingsNote(String(localized: "None yet", bundle: VisualizerLocalization.bundle))
                    } else {
                        ForEach(Array(achievements.reversed().enumerated()), id: \.offset) { _, entry in
                            VStack(alignment: .leading, spacing: 3) {
                                Text("100 SUB-AGENTS · \(entry.sessionName)").font(.callout).fontWeight(.medium)
                                Text("\(entry.provider) · \(entry.sessionID) · \(entry.date.formatted(date: .abbreviated, time: .shortened)) · \(entry.count)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
        }
        .task { refreshStorageSize() }
        // A CLI backup, import, restore or clear changes the size and the
        // backup count (the first backup enables Restore): measure again
        // whenever any usage-history task finishes, not only when the page
        // opens.
        .onChange(of: storageGate.finishedTasks) { _, _ in refreshStorageSize() }
    }

    private func downloadUsageBackup() {
        let panel = NSSavePanel()
        panel.title = String(localized: "Download usage backup", bundle: VisualizerLocalization.bundle)
        panel.nameFieldStringValue = UsageLedgerBackup.suggestedFilename()
        panel.allowedContentTypes = [UTType(filenameExtension: UsageLedgerBackup.fileExtension) ?? .data]
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            let label = Host.current().localizedName ?? String(localized: "This Mac", bundle: VisualizerLocalization.bundle)
            performStorageWork("saving a backup") {
                try UsageLedgerBackup.download(from: VisualizerStorage.liveDirectory, to: url, machineLabel: label)
                return String(localized: "Backup saved.", bundle: VisualizerLocalization.bundle)
            }
        }
    }

    private func chooseUsageBackup() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Import usage backup", bundle: VisualizerLocalization.bundle)
        panel.message = String(localized: "Choose a Visualizer backup. Your current history is backed up before importing.", bundle: VisualizerLocalization.bundle)
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            importUsageBackup(url)
        }
    }

    private func importUsageBackup(_ url: URL) {
        performStorageWork("importing a backup") {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let count = try UsageLedgerBackup.importBackup(url, into: VisualizerStorage.liveDirectory)
            return count == 0 ? "Backup checked. No new usage records to add."
                : VisualizerLocalization.format("Imported %@ usage %@. Restore last backup can undo this.", VisualizerLocalization.argument(count), VisualizerLocalization.argument(count == 1 ? "record" : "records"))
        }
    }

    /// Runs a slow usage-history task off the main thread while holding the
    /// shared storage gate; a second task (from here or from the CLI) is
    /// refused until it finishes.
    private func performStorageWork(_ activity: String, _ work: @escaping () throws -> String) {
        guard let pass = storageGate.begin(activity) else {
            storageError = storageGate.busyNote
            return
        }
        storageError = nil
        storageMessage = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try work() }
            DispatchQueue.main.async {
                storageGate.end(pass)
                switch result {
                case .success(let message):
                    storageMessage = message
                    scanner.ledgerIngestionObserver?()
                case .failure(let error): storageError = error.localizedDescription
                }
                refreshStorageSize()
            }
        }
    }

    private func refreshStorageSize() {
        do {
            storageBytes = try VisualizerStorage.size(at: VisualizerStorage.liveDirectory)
            usageBackupCount = try UsageHistoryArchive.backupCount(at: VisualizerStorage.liveDirectory)
            achievements = try BlobWorldAchievements.read(at: VisualizerStorage.liveDirectory)
        } catch {
            storageError = VisualizerLocalization.format("Could not measure storage: %@", VisualizerLocalization.argument(error.localizedDescription))
        }
    }

    private func reloadWeeklyAccumulators() {
        // The scanner holds decoded totals; otherwise its next tick could
        // write pre-clear values back over a cleared or restored archive.
        scanner.weeklyAccumulator = WeeklyAccumulator.load(provider: .claude)
        scanner.codexWeeklyAccumulator = WeeklyAccumulator.load(provider: .codex)
        scanner.hermesWeeklyAccumulator = WeeklyAccumulator.load(provider: .hermes)
        scanner.opencodeWeeklyAccumulator = WeeklyAccumulator.load(provider: .opencode)
    }

    /// Monthly spending limits and project assignments.
    private var usageAndReports: some View {
        VStack(alignment: .leading, spacing: 14) {
            UsageProviderBudgetsSettingsView()
            projectSettings
        }
    }

    private func setProject(_ project: String?, profile: String) {
        var assignments = UsageProjectAssignments.parse(projectAssignmentsText) ?? [:]
        assignments[profile.lowercased()] = project
        let text = UsageProjectAssignments.text(assignments)
        guard UsageProjectAssignments.parse(text) != nil else { return }
        projectAssignmentsText = text
        NotificationCenter.default.post(name: UsageProjectAssignments.didChange, object: nil)
    }

    private var projectSettings: some View {
        SettingsGroup(title: "Projects", note: "Assign a default project to a Hermes profile. A real Git working folder wins. Changes apply to all history, including named profiles from other machines.") {
            if let projectInventoryError { SettingsNote(projectInventoryError) }
            if projectProfiles.isEmpty { Text("No Hermes profiles recorded yet.").themedText(.caption) }
            ProjectSettingsEditor(profiles: projectProfiles, repositories: knownProjects)
        }
        .task {
            let ledgerPath = UsageReportCoordinator.liveLedgerPath
            let inventory = await Task.detached(priority: .utility) { () -> (profiles: [String], projects: [String])? in
                guard let store = try? UsageLedgerStore.openReadOnly(path: ledgerPath) else { return nil }
                defer { store.close() }
                return try? store.projectSettingsInventory(includeArchived: true)
            }.value
            if let inventory { projectProfiles = inventory.profiles; knownProjects = inventory.projects; projectInventoryError = nil }
            else { projectInventoryError = "The usage ledger is not available yet." }
        }
        .alert("Assign project", isPresented: $showProjectDraft) {
            TextField("Project name", text: $projectDraft)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                if let profile = projectDraftProfile { setProject(projectDraft, profile: profile) }
            }
            .disabled(UsageProjectAssignments.parse("profile=" + projectDraft) == nil)
        } message: { Text("Use a project name, not a path. No session or token data is changed.") }
    }

    /// Plan 9's native surface. The view model adds no rule: it projects the
    /// coordinator's published state and routes every row action back to the
    /// coordinator, which is the only thing here that can reach the Core's
    /// gated stores, the runtime and the socket layer.


    // MARK: - Connections

    /// A list of connections, each opening its own page, then the access log
    /// as one collapsed summary row (#65). Every connection is off until the
    /// owner turns it on on that page.
    @ViewBuilder
    private var connectionSettings: some View {
        switch selectedConnection {
        case .otherMac?:
            connectionPage(String(localized: "Other machines", bundle: VisualizerLocalization.bundle)) { otherMacSection }
        case .webDashboard?:
            connectionPage(String(localized: "Web dashboard", bundle: VisualizerLocalization.bundle)) { webDashboardSection }
        case .blobWorld?:
            connectionPage("Blob World") { blobWorldSection }
        case .agentAccess?:
            connectionPage(String(localized: "Agent access", bundle: VisualizerLocalization.bundle)) {
                CommandLineToolSettingsView(coordinator: services.commandLineTool)
            }
        case .accessKeys?:
            connectionPage(String(localized: "Access keys", bundle: VisualizerLocalization.bundle), back: accessKeysReturn) { accessKeysPage }
        case .selfHostedNames?:
            connectionPage(String(localized: "Self-hosted", bundle: VisualizerLocalization.bundle)) { SelfHostedNamesSettingsView() }
        case nil:
            connectionList
        }
    }

    private var connectionList: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsGroup {
                SettingsNavigationRow(title: String(localized: "Other machines", bundle: VisualizerLocalization.bundle), detail: String(localized: "Sessions and usage from your other machines", bundle: VisualizerLocalization.bundle),
                                      icon: "laptopcomputer.and.arrow.down", status: peerStatus) {
                    openConnection(.otherMac)
                }
                SettingsRowDivider()
                SettingsNavigationRow(title: String(localized: "Web dashboard", bundle: VisualizerLocalization.bundle), detail: String(localized: "This dashboard in a browser", bundle: VisualizerLocalization.bundle),
                                      icon: "globe", status: dashboardStatus) {
                    openConnection(.webDashboard)
                }
                SettingsRowDivider()
                SettingsNavigationRow(title: "Blob World", detail: String(localized: "Your sessions as animated blobs", bundle: VisualizerLocalization.bundle),
                                      icon: "circle.hexagongrid.fill", status: blobWorldStatus) {
                    openConnection(.blobWorld)
                }
                SettingsRowDivider()
                SettingsNavigationRow(title: String(localized: "Agent access", bundle: VisualizerLocalization.bundle), detail: String(localized: "The visualizer command for scripts and agents on this Mac", bundle: VisualizerLocalization.bundle),
                                      icon: "terminal", status: agentAccessStatus) {
                    openConnection(.agentAccess)
                }
                SettingsRowDivider()
                SettingsNavigationRow(title: String(localized: "Access keys", bundle: VisualizerLocalization.bundle), detail: String(localized: "Keys your phone, other machines or scripts connect with", bundle: VisualizerLocalization.bundle),
                                      icon: "key", status: AccessKeysWording.listStatus(accessKeyListing, now: Date())) {
                    openAccessKeys(from: nil)
                }
                SettingsRowDivider()
                SettingsNavigationRow(title: String(localized: "Self-hosted", bundle: VisualizerLocalization.bundle), detail: String(localized: "Detected machines, model names and optional prices", bundle: VisualizerLocalization.bundle),
                                      icon: "server.rack") {
                    openConnection(.selfHostedNames)
                }
            }
            accessLogSection
        }
    }

    private func openConnection(_ page: ConnectionPage) {
        withAnimation(.snappy(duration: 0.15)) { selectedConnection = page }
    }

    /// Access keys opens from the Connections list and from the Web dashboard
    /// and Other machines pages; its back row returns to where it was opened.
    private func openAccessKeys(from page: ConnectionPage?) {
        accessKeysReturn = page
        openConnection(.accessKeys)
    }

    /// A connection's page: the way back, then its groups. The first row
    /// names the connection, so the page adds no second title. `back` is the
    /// page to return to; nil returns to the Connections list.
    private func connectionPage<Content: View>(_ title: String, back: ConnectionPage? = nil,
                                               @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsBackRow(title: back?.title ?? String(localized: "Connections", bundle: VisualizerLocalization.bundle)) {
                withAnimation(.snappy(duration: 0.15)) { selectedConnection = back }
            }
            content()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    // MARK: Access keys

    /// Active and expired keys, never a secret. Reading `accessKeysRevision`
    /// ties the list to key changes, so the page refreshes on create, rename
    /// and revoke (from here or from the CLI).
    private var accessKeyListing: [AccessKeySummary] {
        _ = services.accessKeysRevision
        return services.accessKeyList()
    }

    /// The page itself is `AccessKeysSettingsView`; this wires its actions to
    /// the one key list. A new key's secret passes straight through to the
    /// create sheet's own state and is kept nowhere here.
    private var accessKeysPage: some View {
        AccessKeysSettingsView(
            keys: accessKeyListing,
            requireKeyOnThisMac: services.requireKeyOnThisMac,
            creationContext: accessKeysReturn == .otherMac ? .otherMac : (accessKeysReturn == .webDashboard ? .webDashboard : .accessKeys),
            recoveryNote: services.accessKeys.recoveryNote,
            now: Date(),
            actions: AccessKeysSettingsActions(
                create: { name, scopes, expiresAt in
                    let created = try services.createAccessKey(name: name, scopes: scopes, expiresAt: expiresAt)
                    // Read after the create: the listeners rebind before it returns.
                    return AccessKeysCreatedSecret(created, reach: dashboardReach)
                },
                revoke: { name in _ = try services.revokeAccessKey(name: name) },
                rename: { old, new in _ = try services.renameAccessKey(from: old, to: new) },
                setRequireKeyOnThisMac: { on in _ = services.setRequireKeyOnThisMac(on) }
            )
        )
    }

    /// Where a phone can open the dashboard now, or why it can't yet: off,
    /// couldn't start, or still starting are three different answers.
    private var dashboardReach: AccessKeysDashboardReach {
        AccessKeysDashboardReach.make(
            dashboardEnabled: services.dashboardEnabled,
            dashboardRunning: services.dashboardReachable,
            dashboardFailure: services.dashboardFailure,
            urls: services.dashboardRemoteURLs,
            statuses: [services.dashboardNetworkStatus(.lan), services.dashboardNetworkStatus(.tailscale)]
        )
    }

    /// #192: the command-line tool is on by default; the row says whether
    /// it is linked.
    private var agentAccessStatus: SettingsStatus {
        let tool = services.commandLineTool
        switch tool.state {
        case .linked:
            return SettingsStatus(text: String(localized: "On", bundle: VisualizerLocalization.bundle), tone: .good,
                                  help: CommandLineToolLink.displayPath)
        case .otherCopy, .foreign:
            return SettingsStatus(text: String(localized: "Another copy", bundle: VisualizerLocalization.bundle), tone: .warning)
        case .missing:
            return SettingsStatus(text: String(localized: "Off", bundle: VisualizerLocalization.bundle), tone: .off)
        }
    }

    @AppStorage("peerShareNames") private var peerShareNames = false

    /// Connections › Other machines (#138): the machines this Mac views, in
    /// ONE list (the first machine, the one connection every earlier build
    /// had, then each added one), each titled by its own name and platform;
    /// then how other machines may view this Mac. The stored keys, the wire
    /// and the switch are unchanged; only the order and the wording are new.
    private var otherMacSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsGroup {
                connectionRow(
                    title: String(localized: "Other machines", bundle: VisualizerLocalization.bundle),
                    detail: String(localized: "Enable connections with other machines. Choose each direction below; sharing needs its own network switches and key.", bundle: VisualizerLocalization.bundle),
                    icon: "laptopcomputer.and.arrow.down",
                    status: nil,
                    isOn: peerBinding
                )
            }
            SettingsGroup {
                Toggle("Share profile and project names with other machines", isOn: $peerShareNames)
                    .help("Off by default. Shares usage labels, never paths or raw session identities. Does not enable network access.")
            }
            if peer.enabled {
                firstMachineGroup
            }
            // #94: more machines to read, listed right after the first. Hidden
            // while the switch is off and none was added.
            if peer.enabled || !peers.additional.isEmpty {
                AdditionalMachinesSettings(peers: peers)
            }
            if peer.enabled {
                sharingGroup
                connectionDetailsGroup
            }
        }
    }

    /// The first machine this Mac views: where it is, and the key it gave
    /// this Mac (outbound). Titled like every added machine: its name, then
    /// its platform once a snapshot says which (`PeerMachineNaming`).
    @ViewBuilder
    private var firstMachineGroup: some View {
        SettingsGroup(title: PeerMachineNaming.listTitle(name: peer.displayLabel, platform: peer.state?.platform,
                                                         hasSnapshot: peer.state != nil),
                      note: String(localized: "LAN and Tailscale are alternative routes to this same machine. Allow LAN below does not fill in these destinations.", bundle: VisualizerLocalization.bundle)) {
            SettingsControlRow(title: String(localized: "Receiving", bundle: VisualizerLocalization.bundle)) {
                SettingsStatusLine(status: peerStatus)
            }
            PeerReadWarning(client: peer)
            SettingsRowDivider()
            SettingsControlRow(title: String(localized: "Name for this machine", bundle: VisualizerLocalization.bundle)) {
                TextField(String(localized: "e.g. Office Mac", bundle: VisualizerLocalization.bundle),
                          text: Binding(get: { peer.localName }, set: { peer.setLocalName($0) }))
                    .frame(maxWidth: 180)
                    .help(String(localized: "Shown on this Mac next to this machine's sessions and limits. Empty shows the name a Linux collector reports, else Other machine.", bundle: VisualizerLocalization.bundle))
                    .accessibilityLabel(String(localized: "Name for this machine", bundle: VisualizerLocalization.bundle))
            }
            SettingsRowDivider()
            SettingsControlRow(title: String(localized: "LAN IP", bundle: VisualizerLocalization.bundle)) {
                Text(peer.lanAddress.isEmpty ? String(localized: "Not entered", bundle: VisualizerLocalization.bundle) : peer.lanAddress)
                    .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            SettingsRowDivider()
            SettingsControlRow(title: String(localized: "Tailscale IP", bundle: VisualizerLocalization.bundle)) {
                Text(peer.address.isEmpty ? String(localized: "Not entered", bundle: VisualizerLocalization.bundle) : peer.address)
                    .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            SettingsRowDivider()
            SettingsControlRow(title: String(localized: "Change this machine's addresses", bundle: VisualizerLocalization.bundle)) {
                Button(String(localized: "Edit addresses…", bundle: VisualizerLocalization.bundle)) {
                    peerLANAddressDraft = peer.lanAddress
                    peerAddressDraft = peer.address
                    showPeerAddressPrompt = true
                }
                .settingsActionButton()
            }
            SettingsRowDivider()
            OtherMacOutboundKeyRow(
                stored: services.peerTokenStored,
                save: { _ = services.savePeerToken($0) },
                remove: { _ = services.removePeerToken() }
            )
            if services.peerTokenStored {
                SettingsControlRow(title: "Saved key access") {
                    Button(String(localized: "Retry saved key", bundle: VisualizerLocalization.bundle)) { _ = services.retrySavedPeerToken() }
                        .settingsActionButton()
                }
            }
        }
        if let error = services.peerTokenError { SettingsNote(error, tint: .orange) }
        AddressCheckNote(check: peers.addressChecks[PeerConnectionList.primaryID])
        // #139: one error only when every path failed; while one path
        // answers, a skipped path is a quiet detail line.
        if peer.freshness == .live, let note = peer.pathNote {
            SettingsNote(note)
        }
        if peer.freshness == .unreachable && peer.hasFinishedRound && peer.credentialProblem == nil && !peer.authenticationRefused && (!peer.address.isEmpty || !peer.lanAddress.isEmpty) {
            SettingsNote(
                String(localized: "No response from this machine. Make sure Visualizer or its collector is running there with sharing turned on.", bundle: VisualizerLocalization.bundle),
                tint: .orange
            )
            .help(peer.lastError ?? "")
        }
        if peer.authenticationRefused && peer.credentialProblem == nil, let error = peer.lastError {
            SettingsNote(error, tint: .orange)
        }
        if let usage = peer.usageSync, let text = usage.statusText {
            switch usage.status {
            case .failed, .peerNeedsUpdate:
                SettingsNote(text, tint: .orange)
            default: EmptyView()
            }
        }
    }

    /// Incoming access to this Mac: one switch, both directions (s113), so
    /// this half sits on the same page, after the machines this Mac views.
    @ViewBuilder
    private var sharingGroup: some View {
        SettingsGroup(title: String(localized: "Let other machines view this Mac", bundle: VisualizerLocalization.bundle), note: String(localized: "Incoming access to this Mac, independent of the machines above. Ready means this Mac can be read, not that another machine is displaying it.", bundle: VisualizerLocalization.bundle)) {
            SettingsControlRow(title: String(localized: "Sharing", bundle: VisualizerLocalization.bundle)) {
                SettingsStatusLine(status: ConnectionKeyNotes.sharingStatus(
                    [services.peerNetworkStatus(.lan), services.peerNetworkStatus(.tailscale)],
                    servingActive: services.peerServingActive,
                    failure: services.peerServingFailure ?? services.peerNetworkFailure))
            }
            SettingsRowDivider()
            SettingsSwitchRow(title: String(localized: "Allow LAN", bundle: VisualizerLocalization.bundle), detail: String(localized: "Allow this Mac to share with other devices on your Wi-Fi or wired network.", bundle: VisualizerLocalization.bundle),
                status: SettingsStatus(text: services.peerNetwork.lan ? String(localized: "On", bundle: VisualizerLocalization.bundle) : String(localized: "Off", bundle: VisualizerLocalization.bundle), tone: services.peerNetwork.lan ? .good : .off),
                icon: "wifi", isOn: Binding(get: { services.peerNetwork.lan }, set: { services.setPeerLAN($0) }),
                accessibilityName: String(localized: "Other machines local network", bundle: VisualizerLocalization.bundle))
            SettingsRowDivider()
            SettingsSwitchRow(title: String(localized: "Require approved device/key on LAN", bundle: VisualizerLocalization.bundle),
                detail: String(localized: "Optional protection for read-only sharing. Existing protected setups stay protected.", bundle: VisualizerLocalization.bundle),
                isOn: Binding(get: { services.peerNetwork.requireKeyOnLAN }, set: { services.setPeerRequireKeyOnLAN($0) }))
            SettingsRowDivider()
            SettingsSwitchRow(title: String(localized: "Allow Tailscale", bundle: VisualizerLocalization.bundle), detail: String(localized: "Allow this Mac to share over your private Tailscale network.", bundle: VisualizerLocalization.bundle),
                status: SettingsStatus(text: services.peerNetwork.tailscale ? String(localized: "On", bundle: VisualizerLocalization.bundle) : String(localized: "Off", bundle: VisualizerLocalization.bundle), tone: services.peerNetwork.tailscale ? .good : .off),
                icon: "network", isOn: Binding(get: { services.peerNetwork.tailscale }, set: { services.setPeerTailscale($0) }),
                accessibilityName: String(localized: "Other machines Tailscale", bundle: VisualizerLocalization.bundle))
            SettingsRowDivider()
            SettingsSwitchRow(title: String(localized: "Require approved device/key on Tailscale", bundle: VisualizerLocalization.bundle),
                detail: String(localized: "Optional protection for read-only sharing. Existing protected setups stay protected.", bundle: VisualizerLocalization.bundle),
                isOn: Binding(get: { services.peerNetwork.requireKeyOnTailscale }, set: { services.setPeerRequireKeyOnTailscale($0) }))
            SettingsRowDivider()
            SettingsSwitchRow(title: String(localized: "Share session names", bundle: VisualizerLocalization.bundle), detail: String(localized: "Share only approved safe labels with machines that view this Mac. Off keeps generic session names.", bundle: VisualizerLocalization.bundle),
                isOn: Binding(get: { services.peerShareSessionNames }, set: { services.setPeerShareSessionNames($0) }))
            SettingsRowDivider()
            SettingsControlRow(title: String(localized: "This Mac LAN address", bundle: VisualizerLocalization.bundle)) {
                Text(sharingAddress(.lan))
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            SettingsRowDivider()
            SettingsControlRow(title: String(localized: "This Mac Tailscale address", bundle: VisualizerLocalization.bundle)) {
                Text(sharingAddress(.tailscale))
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            SettingsRowDivider()
            SettingsControlRow(title: String(localized: "Key created on this Mac", bundle: VisualizerLocalization.bundle), detail: String(localized: "Give this key to the machine that will view this Mac", bundle: VisualizerLocalization.bundle)) {
                Button(String(localized: "Create key…", bundle: VisualizerLocalization.bundle)) { keyCreationContext = .otherMac }
                    .settingsActionButton()
            }
            SettingsRowDivider()
            OtherMacAcceptedKeysRow(count: peerKeyCount) {
                openAccessKeys(from: .otherMac)
            }
        }
        ForEach(ConnectionKeyNotes.closedNetworks(
            [services.peerNetworkStatus(.lan), services.peerNetworkStatus(.tailscale)],
            noKeyHint: ConnectionKeyNotes.otherMacNoKeyHint
        ), id: \.self) { note in
            SettingsNote(note, tint: .orange)
        }
        if services.peerNetwork.lan {
            SettingsNote(String(localized: "Local network sharing uses unencrypted HTTP. A key restricts who can read, but does not hide traffic on this network.", bundle: VisualizerLocalization.bundle), tint: .orange)
        }
        if let error = services.peerNetworkFailure { SettingsNote(error, tint: .orange) }
        // Pairing is two-way: the same switch also shares this Mac's
        // sessions with the peer. Surface that half's health here.
        if let failure = services.peerServingFailure {
            SettingsNote(String(localized: "This Mac can't share its sessions right now.", bundle: VisualizerLocalization.bundle), tint: .orange)
                .help(failure)
        }
    }

    private var connectionDetailsGroup: some View {
        SettingsGroup {
            SettingsDisclosureRow(title: String(localized: "Connection details", bundle: VisualizerLocalization.bundle)) {
                SettingsNote(String(localized: "Connected means a fresh snapshot from that machine reached this display. Usage refreshes separately. Local Blob World on/off does not stop Other machines sharing.", bundle: VisualizerLocalization.bundle))
                if let usage = peer.usageSync, let text = usage.statusText {
                    switch usage.status {
                    case .failed, .peerNeedsUpdate: EmptyView()
                    default: SettingsNote(text)
                    }
                }
                SettingsNote(VisualizerLocalization.format("Other machines port: %@", VisualizerLocalization.argument(PeerRules.appStatePort)))
            }
            SettingsRowDivider()
            SettingsDisclosureRow(title: String(localized: "Guided setup", bundle: VisualizerLocalization.bundle)) {
                SettingsNote(String(localized: "1. On the machine to view, enable Other machines (or run the Linux collector) and allow LAN or Tailscale. 2. Here, enter that machine's matching IP. 3. Check Receiving. If approved device/key protection is on there, create a peer key there and save it here. No Web dashboard is needed for this link.", bundle: VisualizerLocalization.bundle))
            }
            SettingsRowDivider()
            SettingsDisclosureRow(title: String(localized: "Older-version compatibility", bundle: VisualizerLocalization.bundle)) {
                SettingsNote(ConnectionKeyNotes.pairing)
            }
        }
    }

    /// Only addresses actually accepting peer reads, never a destination IP.
    private func sharingAddress(_ network: DashboardNetworkScope) -> String {
        let addresses = services.peerNetworkStatus(network).addresses
        return addresses.isEmpty
            ? String(localized: "Not listening", bundle: VisualizerLocalization.bundle)
            : addresses.joined(separator: ", ")
    }

    private var webDashboardSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsGroup {
                connectionRow(
                    title: String(localized: "Web dashboard", bundle: VisualizerLocalization.bundle),
                    detail: String(localized: "View this dashboard in a browser on this Mac at http://localhost:8077", bundle: VisualizerLocalization.bundle),
                    icon: "globe",
                    status: dashboardStatus,
                    isOn: dashboardBinding
                )
                if services.dashboardReachable {
                    SettingsRowDivider()
                    SettingsControlRow(title: String(localized: "Open it now", bundle: VisualizerLocalization.bundle)) {
                        Button(String(localized: "Open in browser", bundle: VisualizerLocalization.bundle)) { services.openDashboardInBrowser() }
                            .settingsActionButton()
                    }
                }
            }
            if let failure = services.dashboardFailure {
                SettingsNote(failure)
            }
            if services.dashboardEnabled {
                SettingsNote(String(localized: "Enable this only on the Mac hosting the browser dashboard. Another Mac viewing that dashboard does not need its own dashboard enabled.", bundle: VisualizerLocalization.bundle))
                SettingsGroup(title: String(localized: "Other devices", bundle: VisualizerLocalization.bundle), note: String(localized: "Off unless you turn one on.", bundle: VisualizerLocalization.bundle)) {
                    connectionRow(title: String(localized: "Local network (Wi-Fi/LAN)", bundle: VisualizerLocalization.bundle),
                                  detail: String(localized: "Allow other devices on your local network", bundle: VisualizerLocalization.bundle),
                                  icon: "wifi", status: nil,
                                  isOn: Binding(get: { services.dashboardNetwork.lan },
                                                set: { services.setDashboardLAN($0) }))
                    SettingsRowDivider()
                    SettingsSwitchRow(title: String(localized: "Require approved device/key on LAN", bundle: VisualizerLocalization.bundle),
                        detail: String(localized: "Optional protection for read-only sharing. Existing protected setups stay protected.", bundle: VisualizerLocalization.bundle),
                        isOn: Binding(get: { services.dashboardNetwork.requireKeyOnLAN }, set: { services.setDashboardRequireKeyOnLAN($0) }))
                    SettingsRowDivider()
                    connectionRow(title: "Tailscale",
                                  detail: String(localized: "Allow your tailnet devices without a key by default", bundle: VisualizerLocalization.bundle),
                                  icon: "network", status: nil,
                                  isOn: Binding(get: { services.dashboardNetwork.tailscale },
                                                set: { services.setDashboardTailscale($0) }))
                    SettingsRowDivider()
                    connectionRow(title: String(localized: "Require approved device/key on Tailscale", bundle: VisualizerLocalization.bundle),
                                  detail: String(localized: "Turn on if you share your tailnet", bundle: VisualizerLocalization.bundle),
                                  icon: "key", status: nil,
                                  isOn: Binding(get: { services.dashboardNetwork.requireKeyOnTailscale },
                                                set: { services.setDashboardRequireKeyOnTailscale($0) }))
                    SettingsRowDivider()
                    SettingsControlRow(title: String(localized: "New dashboard key", bundle: VisualizerLocalization.bundle)) {
                        Button(String(localized: "Create key…", bundle: VisualizerLocalization.bundle)) { keyCreationContext = .webDashboard }
                            .settingsActionButton()
                    }
                    SettingsRowDivider()
                    DashboardKeysRow(
                        count: dashboardKeyCount,
                        networkWanted: (services.dashboardNetwork.lan && services.dashboardNetwork.requireKeyOnLAN) ||
                            (services.dashboardNetwork.tailscale && services.dashboardNetwork.requireKeyOnTailscale)
                    ) {
                        openAccessKeys(from: .webDashboard)
                    }
                }
                if let failure = services.dashboardNetworkFailure {
                    SettingsNote(failure, tint: .orange)
                }
                // Each wanted network that is still closed says why, from the
                // listener's own reason ("Create a key first."); that reason
                // replaces the generic "no address" line below.
                let closedNotes = ConnectionKeyNotes.closedNetworks(
                    [services.dashboardNetworkStatus(.lan), services.dashboardNetworkStatus(.tailscale)],
                    noKeyHint: ConnectionKeyNotes.dashboardNoKeyHint
                )
                ForEach(closedNotes, id: \.self) { note in
                    SettingsNote(note, tint: .orange)
                }
                if services.dashboardNetwork.lan {
                    SettingsNote(String(localized: "Local network sharing uses unencrypted HTTP. A key restricts who can read, but does not hide traffic on this network.", bundle: VisualizerLocalization.bundle), tint: .orange)
                }
                if services.dashboardReachable {
                    if services.dashboardAddresses.isEmpty && closedNotes.isEmpty
                        && (services.dashboardNetwork.lan || services.dashboardNetwork.tailscale) {
                        SettingsNote(String(localized: "No matching network address is available yet.", bundle: VisualizerLocalization.bundle))
                    }
                    ForEach(services.dashboardAddresses, id: \.self) { address in
                        let host = address.contains(":") ? "[\(address)]" : address
                        Text(VisualizerLocalization.format("Open on another device: http://%@:8077/", VisualizerLocalization.argument(host)))
                            .font(.caption).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }

    private static let accessLogPageSize = 10
    /// The most the log lists here; the full log stays on disk.
    private static let accessLogLimit = 50

    /// One summary row ("124 events · last 2 min ago"), collapsed by default
    /// (#65: the always-open list of 50 machine lines was unreadable). Opened,
    /// it shows Refresh / Clear and the latest 10 readable two-line rows, with
    /// Show more for the next 10, up to 50.
    private var accessLogSection: some View {
        SettingsGroup(title: String(localized: "Access log", bundle: VisualizerLocalization.bundle), note: String(localized: "Recent dashboard and Other machines requests on this Mac", bundle: VisualizerLocalization.bundle)) {
            SettingsDisclosureRow(
                title: String(localized: "Requests", bundle: VisualizerLocalization.bundle),
                icon: "list.bullet.rectangle",
                summary: ServerAccessLogPresentation.summary(accessEvents, now: Date())
            ) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Button(String(localized: "Refresh", bundle: VisualizerLocalization.bundle)) { accessEvents = ServerAccessLog.shared.recent() }
                            .settingsActionButton()
                        Button(String(localized: "Clear", bundle: VisualizerLocalization.bundle)) { showClearAccessLogConfirmation = true }
                            .settingsActionButton()
                            .disabled(accessEvents.isEmpty)
                        Spacer()
                    }
                    .padding(.vertical, 4)
                    if accessEvents.isEmpty {
                        SettingsNote(String(localized: "No access events yet. Requests will appear here when a connection is used.", bundle: VisualizerLocalization.bundle))
                    } else {
                        let now = Date()
                        // One plain-English row per event: the key's name or the
                        // refusal reason over when and from where; refusals in orange.
                        ForEach(Array(accessEvents.prefix(min(accessLogVisibleCount, Self.accessLogLimit)).enumerated()), id: \.offset) { _, event in
                            AccessLogEventRow(event: event, now: now)
                        }
                        let listed = min(accessLogVisibleCount, Self.accessLogLimit, accessEvents.count)
                        if accessEvents.count > listed {
                            HStack(spacing: 8) {
                                SettingsNote(VisualizerLocalization.format("Showing the latest %@ of %@ events.", VisualizerLocalization.argument(listed), VisualizerLocalization.argument(accessEvents.count)))
                                if listed < Self.accessLogLimit {
                                    Button(String(localized: "Show more", bundle: VisualizerLocalization.bundle)) { accessLogVisibleCount += Self.accessLogPageSize }
                                        .settingsActionButton()
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
        }
        .onAppear {
            accessEvents = ServerAccessLog.shared.recent()
            accessLogVisibleCount = Self.accessLogPageSize
        }
    }

    private var blobWorldSection: some View {
        SettingsGroup {
            connectionRow(
                title: "Blob World",
                detail: String(localized: "An animated view of your sessions in the dashboard", bundle: VisualizerLocalization.bundle),
                icon: "circle.hexagongrid.fill",
                status: blobWorldStatus,
                isOn: blobWorldBinding
            )
            .help(VisualizerLocalization.format("Runs inside Visualizer on port %@", VisualizerLocalization.argument(services.blobWorldPort)))
            SettingsNote(String(localized: "This controls the local animation and keyless local state listener only. Turning it off does not stop Other machines sharing or the browser dashboard.", bundle: VisualizerLocalization.bundle))
            if services.blobWorldEnabled {
                SettingsRowDivider()
                connectionRow(
                    title: String(localized: "Other machines' blobs", bundle: VisualizerLocalization.bundle),
                    detail: String(localized: "Also show other machines' sessions as blobs", bundle: VisualizerLocalization.bundle),
                    icon: "laptopcomputer",
                    status: nil,
                    isOn: peerBlobsBinding
                )
            }
        }
    }

    /// Connection rows are the shared settings switch row: full-width button,
    /// mini switch, title over a plain detail, and a colored status line.
    private func connectionRow(
        title: String,
        detail: String,
        icon: String,
        status: SettingsStatus?,
        isOn: Binding<Bool>
    ) -> some View {
        SettingsSwitchRow(
            title: title,
            detail: detail,
            status: status,
            icon: icon,
            isOn: isOn
        )
    }

    /// Valid keys per listener. Reading `accessKeysRevision` ties the count to
    /// the key list, so the row updates when a key is created or revoked.
    private var dashboardKeyCount: Int {
        _ = services.accessKeysRevision
        return services.validAccessKeyCount(for: .dashboard)
    }

    private var peerKeyCount: Int {
        _ = services.accessKeysRevision
        return services.validAccessKeyCount(for: .peer)
    }

    private var dashboardStatus: SettingsStatus {
        guard services.dashboardEnabled else { return SettingsStatus(text: String(localized: "Off", bundle: VisualizerLocalization.bundle), tone: .off) }
        if services.dashboardReachable { return SettingsStatus(text: String(localized: "Running", bundle: VisualizerLocalization.bundle), tone: .good) }
        return SettingsStatus(text: String(localized: "Couldn't start", bundle: VisualizerLocalization.bundle), tone: .warning,
                              help: services.dashboardFailure ?? String(localized: "Dashboard is unavailable", bundle: VisualizerLocalization.bundle))
    }

    private var blobWorldStatus: SettingsStatus {
        let port = VisualizerLocalization.format("Built into Visualizer · port %@", VisualizerLocalization.argument(services.blobWorldPort))
        guard services.blobWorldEnabled else { return SettingsStatus(text: String(localized: "Off", bundle: VisualizerLocalization.bundle), tone: .off, help: port) }
        if services.blobWorldReachable { return SettingsStatus(text: String(localized: "Running", bundle: VisualizerLocalization.bundle), tone: .good, help: port) }
        if let failure = services.blobWorldFailure {
            return SettingsStatus(text: String(localized: "Couldn't start", bundle: VisualizerLocalization.bundle), tone: .warning, help: failure)
        }
        return SettingsStatus(text: String(localized: "Starting…", bundle: VisualizerLocalization.bundle), tone: .warning, help: port)
    }

    private var peerStatus: SettingsStatus {
        guard peer.enabled else { return SettingsStatus(text: String(localized: "Off", bundle: VisualizerLocalization.bundle), tone: .off) }
        if peer.address.isEmpty && peer.lanAddress.isEmpty { return SettingsStatus(text: String(localized: "No address set", bundle: VisualizerLocalization.bundle), tone: .warning) }
        if peer.addressIsInvalid { return SettingsStatus(text: String(localized: "Invalid IP address", bundle: VisualizerLocalization.bundle), tone: .warning) }
        if let problem = peer.credentialProblem {
            let title = services.peerTokenReadStatus == .missing ? String(localized: "Key needed", bundle: VisualizerLocalization.bundle)
                : services.peerTokenReadStatus == .approvalNeeded ? String(localized: "Keychain approval needed", bundle: VisualizerLocalization.bundle) : String(localized: "Saved key unavailable", bundle: VisualizerLocalization.bundle)
            return SettingsStatus(text: title, tone: .warning, help: problem.message)
        }
        if peer.authenticationRefused { return SettingsStatus(text: String(localized: "Key refused", bundle: VisualizerLocalization.bundle), tone: .warning, help: peer.lastError) }
        switch peer.freshness {
        case .live: return SettingsStatus(text: PeerPathRules.connectedText(via: peer.activeNetwork), tone: .good, help: peer.activeAddress)
        case .stale: return SettingsStatus(text: String(localized: "Out of date", bundle: VisualizerLocalization.bundle), tone: .warning, help: String(localized: "That machine answers, but its data stopped updating.", bundle: VisualizerLocalization.bundle))
        case .unreachable:
            guard peer.hasFinishedRound else { return SettingsStatus(text: String(localized: "Checking…", bundle: VisualizerLocalization.bundle), tone: .warning) }
            return SettingsStatus(text: String(localized: "Can't reach", bundle: VisualizerLocalization.bundle), tone: .warning, help: peer.lastError ?? peer.activeAddress)
        }
    }

    private var dashboardBinding: Binding<Bool> {
        Binding(get: { services.dashboardEnabled }, set: { _ in services.toggleDashboard() })
    }

    private var blobWorldBinding: Binding<Bool> {
        Binding(get: { services.blobWorldEnabled }, set: { _ in services.toggleBlobWorld() })
    }

    private var peerBlobsBinding: Binding<Bool> {
        Binding(get: { services.peerBlobsEnabled }, set: { _ in services.togglePeerBlobs() })
    }

    /// One switch, both directions (s113): poll the other Mac AND share this
    /// Mac's sessions with it.
    private var peerBinding: Binding<Bool> {
        Binding(get: { peer.enabled }, set: { _ in
            peer.toggle()
            services.setPeerServing(peer.enabled)
        })
    }

    // MARK: - Diagnostics

    /// Plain-language only (s113, owner: "make sure what is in the diagnostics
    /// actually makes sense"). This page answers exactly two questions a human
    /// asks: "where do the limit bars get their numbers?" (per provider,
    /// including Claude — the old page only explained Codex) and "why is a
    /// Hermes row sometimes grey?" — the second only when Hermes rows exist.
    private var diagnostics: some View {
        VStack(alignment: .leading, spacing: 14) {
            SourceDiagnosticsView()
            SettingsGroup(
                title: String(localized: "Where the limit numbers come from", bundle: VisualizerLocalization.bundle),
                note: String(localized: "Both Macs share the same subscriptions, so the newest reading from either Mac is shown on both.", bundle: VisualizerLocalization.bundle)
            ) {
                quotaSourceRow(provider: "Claude", detail: claudeQuotaSourceDescription)
                if let failure = scanner.claudeQuotaReadHealth?.failureCode {
                    SettingsRowDivider()
                    quotaSourceRow(provider: VisualizerLocalization.text("Local Claude reader"),
                                   detail: VisualizerLocalization.text(failure.message))
                }
                SettingsRowDivider()
                quotaSourceRow(provider: "Codex", detail: codexQuotaSourceDescription)
            }

            priceListSection

            if !scanner.hermesSessions.isEmpty {
                SettingsGroup {
                    SettingsDisclosureRow(title: String(localized: "Why a Hermes row can be grey", bundle: VisualizerLocalization.bundle)) {
                        SettingsNote(String(localized: "A Hermes profile shows live status only when this Mac has seen it work. Profiles that run on another machine appear through Other machines instead.", bundle: VisualizerLocalization.bundle))
                    }
                }
            }
        }
    }

    // MARK: Price list (s125)

    /// Flags from `PricingHealthMonitor`: models in use without a verified
    /// price, and disagreements with the models.dev catalogue. Every switch is
    /// here so each person chooses how loud this is — the owner wants flags;
    /// for most users a price flag only means "update Visualizer".
    private var priceListSection: some View {
        let monitor = scanner.pricingHealth
        return SettingsGroup(
            title: String(localized: "Price list checks", bundle: VisualizerLocalization.bundle),
            note: String(localized: "Costs for Claude and OpenAI models come from Visualizer's own price list. These checks say when it may be out of date. They never change a price.", bundle: VisualizerLocalization.bundle)
        ) {
            VStack(alignment: .leading, spacing: 4) {
                if monitor.issues.isEmpty {
                    SettingsNote(monitor.checkedAt == nil ? "Not checked yet." : "No flags — every model in use has a verified price.")
                } else {
                    ForEach(monitor.issues) { issue in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: issue.kind == .unpricedModel ? "exclamationmark.triangle.fill" : "tag")
                                .font(.caption)
                                .foregroundStyle(issue.kind == .unpricedModel ? Color.orange : Color.secondary)
                            Text(issue.summary)
                                .font(.caption)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                }
                if let checked = monitor.checkedAt {
                    Text(priceListStatusLine(monitor, checked: checked))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 8)
            SettingsRowDivider()
            SettingsDisclosureRow(title: String(localized: "Check settings", bundle: VisualizerLocalization.bundle), summary: monitor.checkUnpriced ? String(localized: "On", bundle: VisualizerLocalization.bundle) : String(localized: "Off", bundle: VisualizerLocalization.bundle)) {
                SettingsSwitchRow(
                    title: String(localized: "Flag models without a verified price", bundle: VisualizerLocalization.bundle),
                    detail: String(localized: "Offline check of the models your sessions use", bundle: VisualizerLocalization.bundle),
                    isOn: Binding(get: { monitor.checkUnpriced }, set: { monitor.checkUnpriced = $0 })
                )
                // The explanation sits under the row at full width: beside
                // the picker it was squeezed into a five-line column.
                VStack(alignment: .leading, spacing: 0) {
                    SettingsControlRow(title: String(localized: "Compare with models.dev", bundle: VisualizerLocalization.bundle)) {
                        ThemedMenuPicker(String(localized: "Compare with models.dev", bundle: VisualizerLocalization.bundle),
                                         selection: Binding(get: { monitor.catalogSource }, set: { monitor.catalogSource = $0 }),
                                         options: PricingHealthMonitor.CatalogSource.allCases.map { ($0, $0.title) })
                        .accessibilityLabel(String(localized: "Compare with the models.dev catalogue", bundle: VisualizerLocalization.bundle))
                    }
                    SettingsNote(String(localized: "OpenCode's copy stays offline. Download fetches models.dev at most every two weeks.", bundle: VisualizerLocalization.bundle))
                        .padding(.bottom, 7)
                }
                SettingsSwitchRow(
                    title: String(localized: "Notify me about new flags", bundle: VisualizerLocalization.bundle),
                    detail: String(localized: "One notification per new flag", bundle: VisualizerLocalization.bundle),
                    isOn: Binding(get: { monitor.notify }, set: { monitor.notify = $0 })
                )
            }
        }
    }

    private func priceListStatusLine(_ monitor: PricingHealthMonitor, checked: Date) -> String {
        var parts = [VisualizerLocalization.format("Checked %@", VisualizerLocalization.argument(checked.formatted(date: .omitted, time: .shortened)))]
        if monitor.catalogSource != .off {
            if let error = monitor.catalogError {
                parts.append(error)
            } else if let observed = monitor.catalogObservedAt {
                parts.append(VisualizerLocalization.format("catalogue from %@", VisualizerLocalization.argument(observed.formatted(date: .abbreviated, time: .omitted))))
            }
        }
        return parts.joined(separator: " · ")
    }

    private func quotaSourceRow(provider: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(provider)
                .font(.callout)
                .fontWeight(.medium)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }

    private var claudeQuotaSourceDescription: String {
        let local = scanner.rateLimits
        let hasLocal = [local?.fiveHour, local?.sevenDay, local?.fableWeekly].contains {
            RateLimitDisplayValue(window: $0).percentage != nil
        }
        let peerWindows = peer.rateLimits(provider: "claude")
        let peerEligible = scanner.sharedClaudePeerRateLimits != nil
        if hasLocal && peerEligible { return VisualizerLocalization.format("Claude sessions on this Mac, kept in sync with %@", VisualizerLocalization.argument(peer.displayLabel)) }
        if PeerRules.accountsDiffer(localFingerprint: scanner.claudeAccountFingerprint, peer: peerWindows) {
            let own = hasLocal ? String(localized: "Claude sessions on this Mac", bundle: VisualizerLocalization.bundle) : String(localized: "No reading yet on this Mac", bundle: VisualizerLocalization.bundle)
            return own + " · " + PeerRules.differentAccountNote(peer: peer.displayLabel, provider: "Claude")
        }
        if hasLocal { return String(localized: "Claude sessions on this Mac", bundle: VisualizerLocalization.bundle) }
        if peerEligible { return VisualizerLocalization.format("%@ — this Mac has no Claude readings of its own", VisualizerLocalization.argument(peer.displayLabel)) }
        return String(localized: "No reading yet — appears once a Claude session reports its limits", bundle: VisualizerLocalization.bundle)
    }

    private var codexQuotaSourceDescription: String {
        let updated = scanner.sharedCodexWeeklyQuotaFetchedAt
            .map { " · updated \($0.formatted(date: .omitted, time: .shortened))" } ?? ""
        let stale = (scanner.sharedCodexRateLimits?.sevenDay?.isStale(now: Date()) ?? false) ? String(localized: " · out of date", bundle: VisualizerLocalization.bundle) : ""
        let different = PeerRules.accountsDiffer(
            localFingerprint: scanner.codexWeeklyQuotaAccountFingerprint,
            peer: peer.rateLimits(provider: "codex")
        ) ? " · " + PeerRules.differentAccountNote(peer: peer.displayLabel, provider: "Codex") : ""
        guard let source = scanner.sharedCodexWeeklyQuotaSource else {
            if let failure = scanner.codexQuotaFailure { return failure.help + different }
            return scanner.hermesUsesCodex
                ? String(localized: "Hermes runs on the Codex account here, but no reading has arrived yet", bundle: VisualizerLocalization.bundle)
                : String(localized: "No reading yet — appears once Codex or Hermes runs on either Mac", bundle: VisualizerLocalization.bundle)
        }
        let origin: String
        if scanner.sharedCodexWeeklyQuotaIsFromPeer {
            origin = VisualizerLocalization.format("%@ — that machine saw the newest reading", VisualizerLocalization.argument(peer.displayLabel))
        } else if source.localizedCaseInsensitiveContains("hermes") {
            origin = String(localized: "Hermes' Codex account on this Mac", bundle: VisualizerLocalization.bundle)
        } else {
            origin = String(localized: "Codex sessions on this Mac", bundle: VisualizerLocalization.bundle)
        }
        let failure = scanner.codexQuotaFailure.map { " · " + $0.help } ?? ""
        return origin + updated + stale + different + failure
    }
}
