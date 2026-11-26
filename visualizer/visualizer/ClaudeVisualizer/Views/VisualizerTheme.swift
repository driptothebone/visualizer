import SwiftUI
import AppKit
import TicToolsTheme

// MARK: - Visualizer on the suite theme kit
//
// The look itself — Retro CRT (the default) and Standard (opt-in), the
// backdrop, glass, refresh sweep, wordmark, pixel headings, HUD brackets,
// buttons, switches, pickers, fields, list rows and the Appearance settings —
// lives in the vendored kit (`Sources/TicToolsTheme`, a copy of the suite's
// theme kit; never edit it here). Every surface root applies
// `.themeRoot(brand: .visualizer)`.
//
// This file holds only what Visualizer adds on top of the kit:
// - the Standard fonts its headings always used (`themedText(.heading,
//   standard:)` keeps them pixel-identical in Standard);
// - its severity meters: the limit bars and session context bars keep their
//   Standard capsule (or native `ProgressView`) and their unfocused-window
//   grey, and draw the kit's 3pt-lit / 1pt-dark block segments in Retro;
// - its window chrome, which hides the title text in BOTH themes (#61).
//
// The three colour channels (OperationalStyle) are untouched: the accent
// (`TicToolsBrand.visualizer`, #E24BFF) is brand / focus chrome only.

extension Font {
    /// The Standard font of a dashboard or Settings section title.
    static let sectionTitle = Font.subheadline.weight(.semibold)
    /// The Standard font of a small panel title (overview panels, report
    /// panels, popover provider names).
    static let panelTitle = Font.caption.weight(.semibold)
}

// MARK: - Meters

/// The limit-bar track/fill shape: the Standard capsule, or a square-cornered
/// bar under Retro (block meters have no rounded ends).
struct ThemedBarShape: Shape {
    let retro: Bool

    func path(in rect: CGRect) -> Path {
        retro ? Rectangle().path(in: rect) : Capsule().path(in: rect)
    }
}

/// A thin severity meter (s127, owner: "the session bars should be the little
/// square blocks too"): the SAME track + fill the limit bars use —
/// `ThemedBarShape` + `retroMeterFill` — so Standard draws exactly the capsule
/// it always drew and Retro draws square block segments in the bar's own
/// severity colour. `desaturatesWhenInactive` mirrors the limit bars' unfocused
/// grey; `minimumFill` keeps a sliver visible for tiny readings.
struct ThemedMeterBar: View {
    @Environment(\.visualTheme) private var theme
    @Environment(\.controlActiveState) private var controlActiveState
    let fraction: Double
    let color: Color
    var trackOpacity: Double = 0.18
    var minimumFill: CGFloat = 0
    var desaturatesWhenInactive = true

    private var isDimmed: Bool { desaturatesWhenInactive && controlActiveState != .key }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                ThemedBarShape(retro: theme.isRetro)
                    .fill(Color.secondary.opacity(trackOpacity))
                ThemedBarShape(retro: theme.isRetro)
                    .fill(isDimmed ? Color.secondary.opacity(0.5) : color)
                    .retroMeterFill(glow: isDimmed ? .clear : color)
                    .frame(width: max(minimumFill, geo.size.width * CGFloat(min(max(fraction, 0), 1))))
            }
        }
    }
}

/// A session row's context bar. Standard keeps the native `ProgressView` it has
/// always used (the kit's `ThemedMeter` does the same), and Retro hides it
/// (opacity 0, so it keeps its layout slot and accessibility value) under a
/// `ThemedMeterBar`, which also greys out with the window. The ProgressView is
/// never behind an `if`, so flipping the theme does not change its identity.
struct ThemedContextProgress: View {
    @Environment(\.visualTheme) private var theme
    let value: Double
    let tint: Color

    /// Retro meter thickness: the kit meter's 5pt, a hair thicker than the 4pt
    /// limit bars, matching the native bar's visual weight on a session row.
    static let retroHeight: CGFloat = 5

    var body: some View {
        ProgressView(value: value)
            .tint(tint)
            .opacity(theme.isRetro ? 0 : 1)
            .overlay {
                if theme.isRetro {
                    ThemedMeterBar(fraction: value, color: tint, trackOpacity: 0.2)
                        .frame(height: Self.retroHeight)
                }
            }
    }
}

private struct RetroMeterFillModifier: ViewModifier {
    @Environment(\.visualTheme) private var theme
    let glow: Color

    func body(content: Content) -> some View {
        if theme.isRetro {
            // The kit's block segments (3pt lit, 1pt dark) with a soft bloom
            // in the bar's OWN severity colour: the channel keeps its hue.
            content
                .mask {
                    Canvas { context, size in
                        var blocks = Path()
                        var x: CGFloat = 0
                        while x < size.width {
                            blocks.addRect(CGRect(x: x, y: 0, width: min(3, size.width - x), height: size.height))
                            x += 4
                        }
                        context.fill(blocks, with: .color(.black))
                    }
                }
                .shadow(color: glow.opacity(0.7), radius: 3)
        } else {
            content
        }
    }
}

extension View {
    /// Retro block-segment + glow treatment for a meter's filled portion.
    func retroMeterFill(glow: Color) -> some View {
        modifier(RetroMeterFillModifier(glow: glow))
    }
}

// MARK: - Window chrome

/// The kit's window chrome (`ThemedWindowChrome`) plus one Visualizer rule:
/// the title text is hidden in BOTH themes (#61) — the header right below
/// already names the app. The window keeps its title for the Window menu,
/// Mission Control and VoiceOver. Retro makes the title bar transparent over
/// the kit's floor colour; Standard keeps the system bar.
struct VisualizerWindowChrome: NSViewRepresentable {
    let theme: VisualTheme

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        apply(to: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        apply(to: nsView)
    }

    private func apply(to view: NSView) {
        let retro = theme.isRetro
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.titlebarAppearsTransparent = retro
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = retro ? .none : .automatic
            window.backgroundColor = retro ? NSColor(CRTPalette.floor) : .windowBackgroundColor
        }
    }
}
