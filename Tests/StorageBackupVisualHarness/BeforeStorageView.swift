// Frozen production Storage surface before #73; fixture values, no live services.
import SwiftUI
import ClaudeVisualizerCore
struct BeforeStorageView: View {
    @State private var clearHistoryDraft = ""
    @State private var showClearHistoryConfirmation = false
    let storageBytes: Int64? = 2457600
    let usageBackupCount = 2
    @State private var storageError: String?
    let achievements: [BlobWorldAchievement] = []
    var body: some View { storageSettings }
    private func refreshStorageSize() {}
    private func reloadWeeklyAccumulators() {}
    private func restoreFixture() throws -> Bool { false }
    private var storageSettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsGroup(title: "App data", note: "Visualizer's data in ~/Library/Application Support/visualizer") {
                SettingsControlRow(title: "Size on disk") {
                    Text(storageBytes.map { "\(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)) including \(usageBackupCount) usage \(usageBackupCount == 1 ? "backup" : "backups")" } ?? "Calculating…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
                SettingsRowDivider()
                SettingsControlRow(title: "Usage history", detail: "A dated backup is saved before clearing. Source logs and display settings stay untouched.") {
                    Button("Clear history…") { clearHistoryDraft = ""; showClearHistoryConfirmation = true }
                        .settingsActionButton()
                }
                SettingsRowDivider()
                SettingsControlRow(title: "Undo the last clear") {
                    Button("Restore last backup") {
                        do {
                            if try restoreFixture() {
                                reloadWeeklyAccumulators()
                                refreshStorageSize()
                                storageError = nil
                            }
                        } catch {
                            storageError = "Could not restore backup: \(error.localizedDescription)"
                        }
                    }
                    .disabled(usageBackupCount == 0)
                    .settingsActionButton()
                }
            }
            if let storageError { SettingsNote(storageError, tint: .orange) }

            SettingsGroup {
                SettingsDisclosureRow(
                    title: "Achievements",
                    detail: "Blob World milestones",
                    summary: achievements.isEmpty ? "None yet" : "\(achievements.count)"
                ) {
                    if achievements.isEmpty {
                        SettingsNote("None yet")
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
    }

}
