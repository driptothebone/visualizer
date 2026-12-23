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

    @AppStorage(PeerUsageFrozenDays.Recheck.defaultsKey) private var historyRecheck: PeerUsageFrozenDays.Recheck = .standard
    @State private var selectedDestination: SettingsDestination?
    @State private var showClearHistoryConfirmation = false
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

    /// The sidebar pages (#209): everything about one provider is on its page
    /// under Providers; profiles and projects have their own page; the
    /// command-line tool lives inside Connections.
    private enum SettingsDestination: String, CaseIterable, Identifiable {
        // Owner 2026-10-09 suite order: Appearance first, everyday pages,
        // then rarely-opened setup pages.
        case display
        case providers
        case projects
        case notifications
        case connections
        case storage
        case diagnostics

        var id: String { rawValue }

        var title: String {
            switch self {
            case .display: String(localized: "Appearance", bundle: VisualizerLocalization.bundle)
            case .providers: String(localized: "Providers", bundle: VisualizerLocalization.bundle)
            case .projects: String(localized: "Projects", bundle: VisualizerLocalization.bundle)
            case .notifications: String(localized: "Notifications", bundle: VisualizerLocalization.bundle)
            case .connections: String(localized: "Connections", bundle: VisualizerLocalization.bundle)
            case .diagnostics: String(localized: "Diagnostics", bundle: VisualizerLocalization.bundle)
            case .storage: String(localized: "Storage", bundle: VisualizerLocalization.bundle)
            }
        }

        var icon: String {
            switch self {
            case .display: "rectangle.3.group"
            case .providers: "square.grid.2x2"
            case .projects: "folder"
            case .notifications: "bell"
            case .connections: "point.3.connected.trianglepath.dotted"
            case .diagnostics: "stethoscope"
            case .storage: "internaldrive"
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
                    .frame(width: SettingsLayout.sidebarWidth, alignment: .top)
                Divider()
                // No page title: the sidebar already names the page (#209).
                selectedPage(currentDestination)
                    .padding(.horizontal, SettingsLayout.pagePadding)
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
                    }
                } label: {
                    // The kit's list row: Retro accent wash + 2pt accent bar,
                    // Standard the app's accent selection fill.
                    ThemedListRow(destination.title, isSelected: isSelected) {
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
                .accessibilityLabel(destination.title)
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
        case .projects:
            ProjectsSettingsView()
        case .notifications:
            NotificationSettingsView()
        case .connections:
            ConnectionsSettingsView(services: services, peer: peer, peers: peers)
        case .diagnostics:
            DiagnosticsSettingsView(quotaSources: quotaSources, pricing: scanner.pricingHealth)
        case .storage:
            storageSettings
        }
    }

    private var storageSettings: some View {
        StorageSettingsPage(
            storageBytes: storageBytes, backupCount: usageBackupCount, busy: storageGate.isBusy,
            message: storageMessage, error: storageError,
            recheck: $historyRecheck, achievements: achievements,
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

    // MARK: - Diagnostics

    /// Where each limit reading came from (s113), raw and per provider.
    private var quotaSources: [(provider: String, detail: String)] {
        var rows: [(provider: String, detail: String)] = [("Claude", claudeQuotaSourceDescription)]
        if let failure = scanner.claudeQuotaReadHealth?.failureCode {
            rows.append((VisualizerLocalization.text("Local Claude reader"), VisualizerLocalization.text(failure.message)))
        }
        rows.append(("Codex", codexQuotaSourceDescription))
        return rows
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
