import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

// MARK: - Detachable Blob World window (round 2, #25)
//
// Owner: "We were talking about having a detachable window also." Blob World can
// open in its own resizable macOS window (`Window` scene `BlobWorldRuntimePolicy
// .windowID` in App.swift). One live scene at a time (#25): while the window is
// open, the dashboard's Blob World row shows a short "open in its own window"
// note with Show window / Reattach instead of a second web view, so the app never
// runs two Phaser scenes (twice the CPU/GPU) for the same world.

/// Whether the detached window is on screen. Set only by the window's own
/// appear/disappear, so it can never claim a window that is not there.
@MainActor
@Observable
final class BlobWorldWindowState {
    static let shared = BlobWorldWindowState()
    var isDetached = false
}

/// "Hide idle" and, right next to it, "Hide names" (round 2, #24) — one
/// definition for the dashboard pane, the full page and the detached window, so
/// the three surfaces cannot drift. Both are remembered through `@AppStorage`
/// keys owned by `BlobWorldRuntimePolicy`; each caller holds its own storage.
struct BlobWorldDisplayToggles: View {
    @Binding var awakeOnly: Bool
    @Binding var hideNames: Bool
    var font: Font = .body

    var body: some View {
        Button {
            awakeOnly.toggle()
        } label: {
            Label(
                awakeOnly ? String(localized: "Show idle", bundle: VisualizerLocalization.bundle) : String(localized: "Hide idle", bundle: VisualizerLocalization.bundle),
                systemImage: awakeOnly ? "moon.zzz.fill" : "moon.zzz"
            )
            .font(font)
        }
        .buttonStyle(.themed)
        .accessibilityLabel(awakeOnly ? String(localized: "Show idle sessions in Blob World", bundle: VisualizerLocalization.bundle) : String(localized: "Hide idle sessions in Blob World", bundle: VisualizerLocalization.bundle))

        Button {
            hideNames.toggle()
        } label: {
            Label(
                hideNames ? String(localized: "Show names", bundle: VisualizerLocalization.bundle) : String(localized: "Hide names", bundle: VisualizerLocalization.bundle),
                systemImage: hideNames ? "tag.slash.fill" : "tag"
            )
            .font(font)
        }
        .buttonStyle(.themed)
        .accessibilityLabel(hideNames ? String(localized: "Show names in Blob World", bundle: VisualizerLocalization.bundle) : String(localized: "Hide names in Blob World", bundle: VisualizerLocalization.bundle))
    }
}

/// The detached window's content. `scene` is the live `BlobWorldView`; the
/// header and placeholder are plain SwiftUI so they render in both themes.
struct BlobWorldDetachedContent<SceneContent: View>: View {
    let isReachable: Bool
    let failure: String?
    @Binding var awakeOnly: Bool
    @Binding var hideNames: Bool
    let onRefresh: () -> Void
    let onReattach: () -> Void
    @ViewBuilder let scene: () -> SceneContent

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Blob World")
                    .themedText(.heading)
                    .lineLimit(1)
                    .layoutPriority(1)
                Text(isReachable ? String(localized: "Running", bundle: VisualizerLocalization.bundle) : String(localized: "Off", bundle: VisualizerLocalization.bundle))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 8)

                // Labels give way to icons when the window is narrow, so the
                // controls never truncate into "Hid…".
                ViewThatFits(in: .horizontal) {
                    controls(iconOnly: false)
                    controls(iconOnly: true)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 44)

            Divider()

            if isReachable {
                scene()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .crtGlassExclusion()
            } else {
                ThemedEmptyState(String(localized: "Blob World isn't running.", bundle: VisualizerLocalization.bundle), message: String(localized: "Turn it on in Settings › Connections.", bundle: VisualizerLocalization.bundle),
                                 systemImage: "circle.hexagongrid")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .help(failure ?? String(localized: "Blob World isn't running.", bundle: VisualizerLocalization.bundle))
            }
        }
        .frame(
            minWidth: BlobWorldRuntimePolicy.windowMinimumSize.width,
            maxWidth: .infinity,
            minHeight: BlobWorldRuntimePolicy.windowMinimumSize.height,
            maxHeight: .infinity
        )
    }

    @ViewBuilder
    private func controls(iconOnly: Bool) -> some View {
        HStack(spacing: 12) {
            BlobWorldDisplayToggles(awakeOnly: $awakeOnly, hideNames: $hideNames)
            Button(action: onRefresh) {
                Label(String(localized: "Refresh", bundle: VisualizerLocalization.bundle), systemImage: "arrow.clockwise")
            }
            .buttonStyle(.themed)
            .help(String(localized: "Reload the Blob World scene", bundle: VisualizerLocalization.bundle))
            Button(action: onReattach) {
                Label(String(localized: "Reattach", bundle: VisualizerLocalization.bundle), systemImage: "rectangle.portrait.and.arrow.forward")
            }
            .buttonStyle(.themed)
            .help(String(localized: "Close this window and show Blob World in the dashboard again", bundle: VisualizerLocalization.bundle))
            .accessibilityLabel(String(localized: "Reattach Blob World to the dashboard", bundle: VisualizerLocalization.bundle))
        }
        .labelStyle(BlobWorldControlLabelStyle(iconOnly: iconOnly))
        .controlSize(.small)
        .fixedSize()
    }
}

private struct BlobWorldControlLabelStyle: LabelStyle {
    let iconOnly: Bool

    func makeBody(configuration: Configuration) -> some View {
        if iconOnly {
            configuration.icon
        } else {
            Label(configuration)
        }
    }
}

/// What the dashboard's Blob World row shows while the scene lives in its own
/// window: one line saying so, and the two ways back.
struct BlobWorldDetachedPlaceholder: View {
    let onShowWindow: () -> Void
    let onReattach: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "macwindow.on.rectangle")
                .foregroundStyle(.secondary)
            Text(String(localized: "Blob World is open in its own window.", bundle: VisualizerLocalization.bundle))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            Button(action: onShowWindow) {
                Label(String(localized: "Show window", bundle: VisualizerLocalization.bundle), systemImage: "macwindow")
                    .font(.caption)
            }
            .buttonStyle(.themed)
            .fixedSize()
            Button(action: onReattach) {
                Label(String(localized: "Reattach", bundle: VisualizerLocalization.bundle), systemImage: "rectangle.portrait.and.arrow.forward")
                    .font(.caption)
            }
            .buttonStyle(.themed)
            .fixedSize()
            .accessibilityLabel(String(localized: "Reattach Blob World to the dashboard", bundle: VisualizerLocalization.bundle))
        }
        .controlSize(.small)
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }
}

/// The detached window's root, wired to the app's services. Kept thin: the
/// content above holds the layout.
struct BlobWorldWindowView: View {
    let services: ExternalServicesController
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var reloadRevision = 0
    @State private var windowState = BlobWorldWindowState.shared
    @AppStorage(BlobWorldRuntimePolicy.awakeOnlyDefaultsKey) private var awakeOnly = BlobWorldRuntimePolicy.awakeOnlyByDefault
    @AppStorage(BlobWorldRuntimePolicy.hideNamesDefaultsKey) private var hideNames = BlobWorldRuntimePolicy.hideNamesByDefault
    @AppStorage(VisualTheme.defaultsKey) private var visualTheme: VisualTheme = .defaultTheme

    var body: some View {
        BlobWorldDetachedContent(
            isReachable: services.blobWorldReachable,
            failure: services.blobWorldFailure,
            awakeOnly: $awakeOnly,
            hideNames: $hideNames,
            onRefresh: {
                services.refreshStatuses()
                reloadRevision &+= 1
            },
            onReattach: { dismissWindow(id: BlobWorldRuntimePolicy.windowID) }
        ) {
            BlobWorldView(
                adaptiveLayout: true,
                awakeOnly: awakeOnly,
                hideNames: hideNames,
                reloadToken: reloadRevision
            )
        }
        // The scene paints its own CRT and carves itself out of the glass
        // (`crtGlassExclusion`); the window stays still (no sweep).
        .themeRoot(brand: .visualizer, allowsSweep: false)
        .background(VisualizerWindowChrome(theme: visualTheme))
        .onAppear {
            windowState.isDetached = true
            services.refreshStatuses()
        }
        .onDisappear {
            windowState.isDetached = false
        }
    }
}
