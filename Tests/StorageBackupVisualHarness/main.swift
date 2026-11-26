import AppKit
import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

@main
struct StorageBackupVisualHarness {
    @MainActor static func main() throws {
        guard CommandLine.arguments.count == 3 else { fatalError("Pass output directory and repository root") }
        let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let repo = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        _ = NSApplication.shared
        TicToolsPixelFont.register(at: repo.appendingPathComponent("visualizer/visualizer/BlobWorldWeb/vendor/PressStart2P-Regular.ttf"))
        for theme in [VisualTheme.standard, .retro] {
            for before in [true, false] {
                let surface = VStack(alignment: .leading, spacing: 14) {
                    Text("Storage").themedText(.heading)
                    if before {
                        BeforeStorageView()
                    } else {
                        StorageHistorySettingsGroup(storageBytes: 2457600, backupCount: 2, busy: false,
                            clear: {}, restore: {}, download: {}, pickImport: {}, dropImport: { _ in })
                        SettingsGroup {
                            SettingsDisclosureRow(title: "Achievements", detail: "Blob World milestones", summary: "None yet") {
                                SettingsNote("None yet")
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(14)
                .frame(width: 353, height: 540)
                .themeRoot(brand: .visualizer, theme: theme, allowsSweep: false)
                .background(theme.isRetro ? CRTPalette.floor : Color(nsColor: .windowBackgroundColor))
                let host = NSHostingView(rootView: surface)
                host.frame = CGRect(x: 0, y: 0, width: 353, height: 540)
                let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: theme.isRetro ? .darkAqua : .aqua)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.4))
                host.layoutSubtreeIfNeeded()
                guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { fatalError("No bitmap") }
                host.cacheDisplay(in: host.bounds, to: bitmap)
                guard let png = bitmap.representation(using: .png, properties: [:]) else { fatalError("No PNG") }
                let file = output.appendingPathComponent("\(before ? "before" : "after")-\(theme.rawValue).png")
                try png.write(to: file)
                print(file.path)
            }
        }
    }
}
