import SwiftUI
import AppKit
import ClaudeVisualizerCore

/// Local-only paths. Never included in state/peer/dashboard diagnostics.
struct SourceDiagnosticsView: View {
    @State private var revision = 0

    var body: some View {
        let _ = revision
        let registry = SourceRegistry.current
        SettingsGroup(title: "Tool folders", note: "Detection uses tool environment settings and conventional folders. T3 Code's own Claude and Codex folders are read too, never written. After changing a folder, restart visualizer to reconnect all readers.") {
            ForEach(registry.sources) { source in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(source.label).font(.caption.bold())
                        Spacer()
                        Text(source.health.rawValue).font(.caption).foregroundStyle(.secondary)
                        if source.profileName == nil && source.provenance != .t3Provider {
                            Button("Choose folder…") { choose(source.kind) }
                                .font(.caption)
                            if source.provenance == .userSetting {
                                Button("Reset") {
                                    UserDefaults.standard.removeObject(forKey: "sources.\(source.kind.rawValue).root")
                                    revision += 1
                                }.font(.caption)
                            }
                        }
                    }
                    Text(source.root.path).font(.caption2).foregroundStyle(.secondary)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }.padding(.vertical, 4)
            }
        }
    }

    private func choose(_ kind: SourceRegistry.Kind) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose the \(kind.rawValue) data folder. Existing tool files are read only."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        UserDefaults.standard.set(url.path, forKey: "sources.\(kind.rawValue).root")
        revision += 1
    }
}
