import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

/// Connections › Agent access (#192): the `visualizer` command-line tool.
///
/// visualizer links the tool into `~/.local/bin` by itself when it starts, so
/// there is no Install step. This page shows where it is, whether that folder
/// is on PATH, and lets the person remove it (remembered: launch does not
/// bring it back) or reinstall it. The read-only HTTP API that used to live on
/// this page is retired: the CLI answers the same questions.
struct CommandLineToolSettingsView: View {
    let coordinator: CommandLineToolCoordinator
    /// Off only in tests, which render the page without reading this Mac.
    var refreshesOnAppear = true

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingsGroup {
                SettingsControlRow(title: String(localized: "Command-line tool", bundle: VisualizerLocalization.bundle),
                                   icon: "terminal") {
                    HStack(spacing: 6) {
                        Button(String(localized: "Reinstall", bundle: VisualizerLocalization.bundle)) { coordinator.reinstall() }
                            .settingsActionButton()
                        Button(String(localized: "Remove", bundle: VisualizerLocalization.bundle)) { coordinator.remove() }
                            .settingsActionButton()
                            .disabled(!canRemove)
                    }
                }
                SettingsRowDivider()
                SettingsControlRow(title: String(localized: "Location", bundle: VisualizerLocalization.bundle)) {
                    Text(verbatim: CommandLineToolLink.displayPath)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
                SettingsRowDivider()
                SettingsControlRow(title: String(localized: "Status", bundle: VisualizerLocalization.bundle)) {
                    Text(statusLine)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                SettingsRowDivider()
                SettingsControlRow(title: "PATH") {
                    Text(pathLine)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let message = coordinator.message {
                SettingsNote(message)
            }
            SettingsGuide(topics: [
                (String(localized: "About the command-line tool", bundle: VisualizerLocalization.bundle),
                 String(localized: "visualizer links it each time it starts, unless you removed it here. Commands that share a secret or grant access need --yes, so an agent asks you first.", bundle: VisualizerLocalization.bundle)),
            ])
            .padding(.top, 8)
        }
        .onAppear { if refreshesOnAppear { coordinator.refresh() } }
    }

    /// Remove only touches visualizer's own link.
    private var canRemove: Bool {
        switch coordinator.state {
        case .linked, .otherCopy: return true
        case .missing, .foreign: return false
        }
    }

    private var statusLine: String {
        CommandLineToolLink.message(coordinator.state, removedByUser: coordinator.removedByUser,
                                    home: FileManager.default.homeDirectoryForCurrentUser)
    }

    private var pathLine: String {
        switch coordinator.onPath {
        case true?: return String(localized: "~/.local/bin is on your login shell's PATH.", bundle: VisualizerLocalization.bundle)
        case false?: return String(localized: "~/.local/bin is not on your login shell's PATH. Add it in your shell profile, or run the tool by its full path.", bundle: VisualizerLocalization.bundle)
        case nil where !coordinator.pathChecked: return String(localized: "Checking…", bundle: VisualizerLocalization.bundle)
        case nil: return String(localized: "Your login shell's PATH could not be read. In Terminal, visualizer cli status says whether ~/.local/bin is on it.", bundle: VisualizerLocalization.bundle)
        }
    }
}
