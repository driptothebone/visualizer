import ClaudeVisualizerCore
import SwiftUI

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
                Text(storageBytes.map { "\(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)) including \(backupCount) usage \(backupCount == 1 ? "backup" : "backups")" } ?? String(localized: "Calculating…", bundle: VisualizerLocalization.bundle))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }
            SettingsRowDivider()
            SettingsControlRow(title: String(localized: "Usage history", bundle: VisualizerLocalization.bundle), detail: String(localized: "A dated backup is saved before clearing. Source logs and display settings stay untouched.", bundle: VisualizerLocalization.bundle)) {
                Button(String(localized: "Clear history…", bundle: VisualizerLocalization.bundle), action: clear).settingsActionButton()
            }
            SettingsRowDivider()
            SettingsControlRow(title: String(localized: "Download backup", bundle: VisualizerLocalization.bundle), detail: String(localized: "Save usage history to keep a copy or move it to another Mac.", bundle: VisualizerLocalization.bundle)) {
                Button(String(localized: "Download backup…", bundle: VisualizerLocalization.bundle), action: download).settingsActionButton()
            }
            SettingsRowDivider()
            SettingsControlRow(title: String(localized: "Import backup", bundle: VisualizerLocalization.bundle), detail: String(localized: "Choose or drop a Visualizer backup here. Adds missing usage and keeps newer records. Saves an undo backup first.", bundle: VisualizerLocalization.bundle)) {
                Button(String(localized: "Import backup…", bundle: VisualizerLocalization.bundle), action: pickImport).settingsActionButton()
            }
            .dropDestination(for: URL.self) { urls, _ in
                guard !busy, urls.count == 1, let url = urls.first, url.isFileURL else { return false }
                dropImport(url)
                return true
            }
            SettingsRowDivider()
            SettingsControlRow(title: String(localized: "Undo the last clear or import", bundle: VisualizerLocalization.bundle)) {
                Button(String(localized: "Restore last backup", bundle: VisualizerLocalization.bundle), action: restore)
                    .disabled(backupCount == 0)
                    .settingsActionButton()
            }
            if busy { SettingsNote(String(localized: "Working on usage history…", bundle: VisualizerLocalization.bundle)) }
        }
        .disabled(busy)
    }
}
