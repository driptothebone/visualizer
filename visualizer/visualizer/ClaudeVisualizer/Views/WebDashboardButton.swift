import ClaudeVisualizerCore
import SwiftUI

/// Open the locally served dashboard only after its listener is ready.
/// The icon remains discoverable while off and points to Settings.
struct WebDashboardButton: View {
    let services: ExternalServicesController

    var body: some View {
        Button {
            services.openDashboardInBrowser()
        } label: {
            Image(systemName: services.dashboardReachable ? "globe" : "network.slash")
                .font(.subheadline)
                .foregroundStyle(services.dashboardReachable ? .secondary : .tertiary)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!services.dashboardReachable)
        .help(services.dashboardReachable ? String(localized: "Open the web dashboard on this Mac", bundle: VisualizerLocalization.bundle) : String(localized: "Turn on Web dashboard in Settings", bundle: VisualizerLocalization.bundle))
        .accessibilityLabel(services.dashboardReachable ? String(localized: "Open web dashboard", bundle: VisualizerLocalization.bundle) : String(localized: "Web dashboard off", bundle: VisualizerLocalization.bundle))
    }
}
