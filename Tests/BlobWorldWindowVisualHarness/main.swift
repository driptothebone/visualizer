import Foundation
import SwiftUI
import TicToolsTheme
import AppKit
import ClaudeVisualizerCore

// Round 2 (#24/#25) visual harness: renders the PRODUCTION Blob World window
// content (BlobWorldDetachedContent), the shared Hide idle / Hide names pair and
// the dashboard's "open in its own window" note in both themes. The live web
// view cannot be captured offscreen, so the scene slot is filled with a real
// headless render of the scene at the same size (passed in as PNGs). It opens
// no app window on screen, launches nothing and reads no live data.
//
// Build: swiftc -I .build/debug -L .build/debug -lClaudeVisualizerCore -lsqlite3 \
//   Tests/BlobWorldWindowVisualHarness/main.swift \
//   visualizer/visualizer/ClaudeVisualizer/Views/{RetroTheme,BlobWorldView,BlobWorldWindowView}.swift
// Run:   <binary> <scene-png-dir> <output-dir> <repo-root>

/// Stand-in for the app's services object: only what the window root reads.
@MainActor
final class ExternalServicesController {
    var blobWorldReachable = true
    var blobWorldFailure: String?
    func refreshStatuses() {}
}

/// Stand-in for the dashboard's width lock (DetailWindowView.swift), which the
/// full Blob World page in BlobWorldView.swift references; unused here.
struct FixedWidthWindowAccessor: NSViewRepresentable {
    let width: CGFloat
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

@MainActor
func render<V: View>(_ view: V, size: CGSize, dark: Bool, to url: URL) throws {
    let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
    host.frame = CGRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    host.layoutSubtreeIfNeeded()
    guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { fatalError("no bitmap") }
    host.cacheDisplay(in: host.bounds, to: rep)
    guard let png = rep.representation(using: .png, properties: [:]) else { fatalError("no png") }
    try png.write(to: url)
    print(url.path)
}

@main
struct BlobWorldWindowVisualHarness {
    @MainActor static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 4 else { fatalError("Pass scene dir, output dir, repo root") }
        let scenes = URL(fileURLWithPath: args[1], isDirectory: true)
        let output = URL(fileURLWithPath: args[2], isDirectory: true)
        let repo = URL(fileURLWithPath: args[3], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        _ = NSApplication.shared
        TicToolsPixelFont.register(at: repo.appendingPathComponent("visualizer/visualizer/BlobWorldWeb/vendor/PressStart2P-Regular.ttf"))

        func scene(_ name: String, _ size: CGSize) -> some View {
            Image(nsImage: NSImage(contentsOf: scenes.appendingPathComponent(name)) ?? NSImage())
                .resizable()
                .frame(width: size.width, height: size.height)
        }
        func floor(_ theme: VisualTheme) -> Color {
            theme.isRetro ? CRTPalette.floor : Color(nsColor: .windowBackgroundColor)
        }

        for theme in [VisualTheme.retro, .standard] {
            let tag = theme.isRetro ? "retro" : "standard"
            // The detached window: big (labels) and small (icons only).
            for (name, size, sceneFile, hideNames) in [
                ("big-names", CGSize(width: 900, height: 620), "win-big-names.png", false),
                ("big-hidden-names", CGSize(width: 900, height: 620), "win-big-hidden.png", true),
                ("small-names", CGSize(width: 420, height: 320), "win-small-names.png", false),
            ] {
                let sceneSize = CGSize(width: size.width, height: size.height - 45)
                let view = BlobWorldDetachedContent(
                    isReachable: true, failure: nil,
                    awakeOnly: .constant(false), hideNames: .constant(hideNames),
                    onRefresh: {}, onReattach: {}
                ) { scene(sceneFile, sceneSize) }
                    .themeRoot(brand: .visualizer, theme: theme, allowsSweep: false)
                    .background(floor(theme))
                try render(view, size: size, dark: theme.isRetro,
                           to: output.appendingPathComponent("after-app-\(tag)-detached-window-\(name).png"))
            }
            // The dashboard's Blob World row: the controls (Hide idle, Hide
            // names, Own window, Open larger) over the pane, then the
            // detached note that replaces the pane while the window is open.
            for (name, hideNames, sceneFile) in [("names", false, "pane-names.png"), ("hidden-names", true, "pane-hidden.png")] {
                let pane = VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Spacer()
                        BlobWorldDisplayToggles(awakeOnly: .constant(true), hideNames: .constant(hideNames), font: .caption)
                        Button {} label: { Label("Own window", systemImage: "macwindow.badge.plus").font(.caption) }
                            .buttonStyle(.borderless)
                        Button {} label: { Label("Open larger", systemImage: "arrow.up.left.and.arrow.down.right").font(.caption) }
                            .buttonStyle(.borderless)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
                    scene(sceneFile, CGSize(width: 488, height: 420))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                }
                .padding(.top, 10)
                .themeRoot(brand: .visualizer, theme: theme, allowsSweep: false)
                .background(floor(theme))
                try render(pane, size: CGSize(width: 520, height: 470), dark: theme.isRetro,
                           to: output.appendingPathComponent("after-app-\(tag)-dashboard-pane-\(name).png"))
            }
            let note = BlobWorldDetachedPlaceholder(onShowWindow: {}, onReattach: {})
                .padding(.top, 12)
                .themeRoot(brand: .visualizer, theme: theme, allowsSweep: false)
                .background(floor(theme))
            try render(note, size: CGSize(width: 520, height: 44), dark: theme.isRetro,
                       to: output.appendingPathComponent("after-app-\(tag)-dashboard-pane-while-detached.png"))
        }
    }
}
