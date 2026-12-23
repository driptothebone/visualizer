import ClaudeVisualizerCore
import SwiftUI
import TicToolsTheme

/// Shared production surface, also rendered with fixture values by the visual harness.
struct StorageHistorySettingsGroup: View {
    let storageBytes: Int64?
    let backupCount: Int
    let busy: Bool
    let clear: () -> Void
    let restore: () -> Void
    let download: () -> Void
    let pickImport: () -> Void
    let dropImport: (URL) -> Void

    var body: some View {
        SettingsGroup(title: String(localized: "App data", bundle: VisualizerLocalization.bundle), note: String(localized: "Visualizer's data in ~/Library/Application Support/visualizer", bundle: VisualizerLocalization.bundle)) {
            SettingsControlRow(title: String(localized: "Size on disk", bundle: VisualizerLocalization.bundle)) {
                Text(storageBytes.map {
                    VisualizerLocalization.format(backupCount == 1 ? "%@ including %@ usage backup" : "%@ including %@ usage backups",
                                                  ByteCountFormatter.string(fromByteCount: $0, countStyle: .file),
                                                  VisualizerLocalization.argument(backupCount))
                } ?? String(localized: "Calculating…", bundle: VisualizerLocalization.bundle))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }
            SettingsRowDivider()
            SettingsControlRow(title: String(localized: "Usage history", bundle: VisualizerLocalization.bundle)) {
                Button(String(localized: "Clear history…", bundle: VisualizerLocalization.bundle), action: clear).settingsActionButton()
            }
            SettingsRowDivider()
            SettingsControlRow(title: String(localized: "Download backup", bundle: VisualizerLocalization.bundle)) {
                Button(String(localized: "Download backup…", bundle: VisualizerLocalization.bundle), action: download).settingsActionButton()
            }
            SettingsRowDivider()
            SettingsControlRow(title: String(localized: "Import backup", bundle: VisualizerLocalization.bundle)) {
                Button(String(localized: "Import backup…", bundle: VisualizerLocalization.bundle), action: pickImport).settingsActionButton()
            }
            .dropDestination(for: URL.self) { urls, _ in
                guard !busy, urls.count == 1, let url = urls.first, url.isFileURL else { return false }
                dropImport(url)
                return true
            }
            SettingsRowDivider()
            SettingsControlRow(title: String(localized: "Last clear or import", bundle: VisualizerLocalization.bundle)) {
                Button(String(localized: "Restore last backup", bundle: VisualizerLocalization.bundle), action: restore)
                    .disabled(backupCount == 0)
                    .settingsActionButton()
            }
            if busy { SettingsNote(String(localized: "Working on usage history…", bundle: VisualizerLocalization.bundle)) }
        }
        .disabled(busy)
    }
}

/// Settings › Storage (#209): app data and backups, the full re-check, and
/// Blob World achievements. Plain values and closures, so a test renders the
/// exact page with fixture values.
struct StorageSettingsPage: View {
    let storageBytes: Int64?
    let backupCount: Int
    let busy: Bool
    let message: String?
    let error: String?
    /// #205 `history.recheck`.
    let recheck: Binding<PeerUsageFrozenDays.Recheck>
    let achievements: [BlobWorldAchievement]
    let clear: () -> Void
    let restore: () -> Void
    let download: () -> Void
    let pickImport: () -> Void
    let dropImport: (URL) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            StorageHistorySettingsGroup(storageBytes: storageBytes, backupCount: backupCount, busy: busy,
                                        clear: clear, restore: restore, download: download,
                                        pickImport: pickImport, dropImport: dropImport)
            if let message { SettingsNote(message) }
            if let error { SettingsNote(error, tint: .orange) }

            SettingsGroup {
                SettingsControlRow(title: String(localized: "Full re-check", bundle: VisualizerLocalization.bundle)) { stacked in
                    ThemedMenuPicker(String(localized: "Full re-check", bundle: VisualizerLocalization.bundle),
                                     selection: recheck,
                                     options: PeerUsageFrozenDays.Recheck.allCases.map { ($0, $0.title) },
                                     allowsCompression: stacked)
                }
                SettingsRowDivider()
                SettingsDisclosureRow(
                    title: String(localized: "Achievements", bundle: VisualizerLocalization.bundle),
                    summary: achievements.isEmpty ? String(localized: "None yet", bundle: VisualizerLocalization.bundle) : "\(achievements.count)"
                ) {
                    if achievements.isEmpty {
                        SettingsNote(String(localized: "None yet", bundle: VisualizerLocalization.bundle))
                    } else {
                        ForEach(Array(achievements.reversed().enumerated()), id: \.offset) { _, entry in
                            VStack(alignment: .leading, spacing: 3) {
                                Text("100 SUB-AGENTS · \(entry.sessionName)").font(.callout).fontWeight(.medium)
                                Text("\(entry.provider) · \(entry.date.formatted(date: .abbreviated, time: .shortened)) · \(entry.count)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }

            SettingsGuide(topics: [
                (String(localized: "Backups", bundle: VisualizerLocalization.bundle),
                 String(localized: "A dated backup is saved before clearing and before importing, so Restore last backup can undo either. Importing adds missing usage and keeps newer records. A backup file can also be dropped on Import backup. Source logs and display settings are never changed.", bundle: VisualizerLocalization.bundle)),
                (String(localized: "Full re-check", bundle: VisualizerLocalization.bundle),
                 String(localized: "Finished days are reused for the usage shared with other machines. A full re-check rebuilds it from the whole history and logs any difference.", bundle: VisualizerLocalization.bundle)),
            ])
        }
    }
}
