import SwiftUI
import ClaudeVisualizerCore
import TicToolsTheme

/// Settings › Diagnostics (#209): every folder visualizer reads, read-only and
/// collapsed. A tool's folder is chosen on that tool's page in Providers.
/// Local-only paths: never included in state, peer or dashboard diagnostics.
struct SourceDiagnosticsView: View {
    var sources: [SourceRegistry.Source] = SourceRegistry.current.sources

    var body: some View {
        SettingsGroup(title: String(localized: "Detected folders", bundle: VisualizerLocalization.bundle)) {
            SettingsDisclosureRow(
                title: VisualizerLocalization.format(sources.count == 1 ? "%@ folder" : "%@ folders",
                                                     VisualizerLocalization.argument(sources.count)),
                summary: VisualizerLocalization.format("%@ found",
                                                       VisualizerLocalization.argument(sources.filter { $0.health == .found }.count))
            ) {
                ForEach(sources) { source in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text(source.label)
                                .font(.callout)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 8)
                            Text(ProviderFolderLine.healthText(source.health))
                                .themedText(.caption)
                                .fixedSize()
                        }
                        Text(source.root.path)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }
}
