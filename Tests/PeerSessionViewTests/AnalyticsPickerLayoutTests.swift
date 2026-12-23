import AppKit
import SwiftUI
import XCTest
import ClaudeVisualizerCore
@_spi(Rendering) import TicToolsTheme
@testable import ClaudeVisualizer

/// Real Analytics controls, synthetic history, no scanner/task/live preferences.
/// The folder CI uploads as its "renders" artifact, if set.
let ciRenderDirectory = ProcessInfo.processInfo.environment["VISUALIZER_RENDER_DIR"]
    .map { URL(fileURLWithPath: $0).standardizedFileURL.path }

final class AnalyticsPickerLayoutTests: XCTestCase {
    private let longProfile = "gamma-builder-sol-fast-with-a-deliberately-long-development-profile-name 12"
    private let longTool = "fixture-tool-with-a-deliberately-long-development-tool-name 12"
    private let hostname = "fixture-hostname-with-a-deliberately-long-development-machine-name"
    private let peer = "fixture-peer-with-a-deliberately-long-development-machine-name 12"
    private var baseline: Bool { ProcessInfo.processInfo.environment["VISUALIZER_ANALYTICS_BASELINE"] == "1" }

    private func fixture(short: Bool) throws -> DesktopUsageAnalytics {
        let day: [String: Any] = ["day": "2026-10-27", "total": [100, 1], "provider": [[0, 100, 1]]]
        let dimensions: [String: Any] = [
            "provider": ["series": [["key": "openai", "label": "OpenAI", "slot": 0]]],
            "machine": ["series": [["key": "local", "label": "This Mac", "slot": 0],
                                     ["key": "peer", "label": short ? "Laptop" : peer, "slot": 1]]]
        ]
        let slice: [String: Any] = ["dimensions": dimensions, "metrics": ["tokens", "facts"],
                                  "days": [day], "weeks": [], "firstDay": "2026-10-27", "lastDay": "2026-10-27"]
        var document = slice
        document["machines"] = ["local": ["days": [day], "weeks": []], "peer": ["days": [day], "weeks": []]]
        document["filters"] = [
            "tool": ["tool": ["label": short ? "Hermes" : longTool, "document": slice]],
            "profile": ["profile": ["label": short ? "builder" : longProfile, "document": slice],
                        "fast": ["label": "gamma-builder-sol-fast", "document": slice],
                        "numbered": ["label": "Gamma-builder-sol-fast 12", "document": slice]]
        ]
        return try DesktopUsageAnalytics(data: JSONSerialization.data(withJSONObject: document),
                                         localMachineName: short ? "Studio" : hostname)
    }

    @MainActor
    private func snapshot<V: View>(_ content: V, width: CGFloat = 520) throws -> (NSBitmapImageRep, CGFloat) {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let host = NSHostingView(rootView: content.frame(width: width)
            .fixedSize(horizontal: false, vertical: true).padding(.vertical, 12))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 800),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        defer { window.contentView = nil; window.close() }
        window.contentView = host // Never shown or activated.
        host.setFrameSize(NSSize(width: width, height: 800))
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        let fittingWidth = host.fittingSize.width
        host.setFrameSize(NSSize(width: width, height: host.fittingSize.height))
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return (bitmap, fittingWidth)
    }

    private func pixels(_ image: NSBitmapImageRep) throws -> Data {
        let bytes = try XCTUnwrap(image.bitmapData)
        var result = Data()
        for row in 0..<image.pixelsHigh {
            result.append(bytes.advanced(by: row * image.bytesPerRow), count: image.pixelsWide * image.bitsPerPixel / 8)
        }
        return result
    }

    private func outputDirectory() throws -> URL? {
        guard let path = ProcessInfo.processInfo.environment["VISUALIZER_ANALYTICS_RENDER_DIR"] else { return nil }
        let output = URL(fileURLWithPath: path).standardizedFileURL
        let scratch = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? "").standardizedFileURL
        // CI names its artifact folder explicitly (VISUALIZER_RENDER_DIR).
        let allowed = output.path.hasPrefix(scratch.path + "/") || output.path == ciRenderDirectory
        XCTAssertTrue(allowed)
        guard allowed else { return nil }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        return output
    }

    @MainActor
    func testAnalyticsAtDashboardWidthAndShortNameParity() throws {
        let output = try outputDirectory()
        var manifest: [[String: Any]] = []
        for theme in VisualTheme.allCases {
            let defaults = isolatedDefaults("analytics-layout")
            defaults.set(theme.rawValue, forKey: VisualTheme.defaultsKey)
            for scenario in ["short", "none", "local", "peer", "profile", "numbered", "tool-and-profile"] {
                let short = scenario == "short"
                let selection = DesktopUsageAnalytics.Selection(metric: .tokens,
                    machine: short || scenario == "local" ? "local" : (scenario == "peer" ? "peer" : nil),
                    tool: scenario == "tool-and-profile" || short ? "tool" : nil,
                    profile: ["profile", "tool-and-profile", "short"].contains(scenario) ? "profile" :
                        (scenario == "numbered" ? "numbered" : nil))
                let model = UsageAnalyticsModel(fixture: try fixture(short: short), selection: selection,
                                               clock: { Date(timeIntervalSince1970: 1_793_145_600) })
                var frames: [String: CGRect] = [:]
                func content() -> some View {
                    UsageAnalyticsView(model: model)
                        .onPreferenceChange(AnalyticsPickerFrames.self) { frames = $0 }
                        .frame(maxWidth: 520)
                        .fixedSize(horizontal: false, vertical: true)
                        .background(theme == .standard ? Color.white : Color.clear)
                        .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false)
                        .environment(\.colorScheme, theme == .standard ? .light : .dark)
                        .defaultAppStorage(defaults)
                }
                let (image, fittingWidth) = try snapshot(content())
                let (repeatImage, _) = try snapshot(content())
                let actual = try pixels(image)
                XCTAssertEqual(actual, try pixels(repeatImage), "repeat-render determinism: \(theme)/\(scenario)")
                XCTAssertEqual(Set(frames.keys), Set(["Range", "Grain", "Refresh", "Machine", "Tool", "Model", "Profile", "Project", "Show", "Group by"]), "geometry must actually report")
                if !baseline {
                    XCTAssertLessThanOrEqual(fittingWidth, 520.01, "\(theme)/\(scenario)")
                    for (title, frame) in frames {
                        XCTAssertGreaterThan(frame.width, 10, "\(title) must remain visible")
                        XCTAssertGreaterThanOrEqual(frame.minX, 15.99, "\(theme)/\(scenario)/\(title)")
                        XCTAssertLessThanOrEqual(frame.maxX, 504.01, "\(theme)/\(scenario)/\(title)")
                    }
                }
                let name = "analytics-\(theme.rawValue)-\(scenario)"
                if let output {
                    try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent(name + ".png"))
                    if short { try actual.write(to: output.appendingPathComponent(name + ".pixels")) }
                    manifest.append(["name": name, "fitting_width": fittingWidth,
                                     "pixel_width": image.pixelsWide, "pixel_height": image.pixelsHigh,
                                     "frames": frames.mapValues { NSStringFromRect($0) }])
                }
                if short, theme == .standard,
                   let before = ProcessInfo.processInfo.environment["VISUALIZER_ANALYTICS_PARITY_DIR"] {
                    let expected = try Data(contentsOf: URL(fileURLWithPath: before).appendingPathComponent(name + ".pixels"))
                    let changedBytes = zip(actual, expected).filter { $0 != $1 }.count + abs(actual.count - expected.count)
                    XCTAssertEqual(changedBytes, 0, "Standard short-name before/after differing bytes")
                    print("Standard short-name pixel parity: \(changedBytes) differing bytes; \(actual.count) bytes compared")
                }
            }
        }
        if let output {
            try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
                .write(to: output.appendingPathComponent("analytics-manifest.json"))
        }
    }

    /// #210: changing the range changes the grouping's choices (Hour, Day,
    /// Day/Week, Day/Week/Month) but no control moves or changes size.
    @MainActor
    func testControlsKeepTheirPlaceWhateverTheRange() throws {
        for theme in VisualTheme.allCases {
            let defaults = isolatedDefaults("analytics-210-layout")
            defaults.set(theme.rawValue, forKey: VisualTheme.defaultsKey)
            var reference: [String: CGRect]?
            for range in [DesktopUsageAnalytics.Range.sevenDays, .today, .thirtyDays, .all, .yesterday] {
                let model = UsageAnalyticsModel(fixture: try fixture(short: true),
                                               selection: DesktopUsageAnalytics.Selection(range: range, metric: .tokens),
                                               clock: { Date(timeIntervalSince1970: 1_793_145_600) })
                var frames: [String: CGRect] = [:]
                let view = UsageAnalyticsView(model: model)
                    .onPreferenceChange(AnalyticsPickerFrames.self) { frames = $0 }
                    .frame(maxWidth: 520)
                    .fixedSize(horizontal: false, vertical: true)
                    .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false)
                    .environment(\.colorScheme, theme == .standard ? .light : .dark)
                    .defaultAppStorage(defaults)
                _ = try snapshot(view)
                XCTAssertNotNil(frames["Grain"], "the grouping control is there for \(range) (\(theme))")
                if let reference {
                    for (title, frame) in reference {
                        XCTAssertEqual(frames[title], frame, "\(title) stays put for \(range) (\(theme))")
                    }
                } else {
                    reference = frames
                }
            }
        }
    }

    @MainActor
    func testSettingsLongProfileProjectRowProbe() throws {
        let output = try outputDirectory()
        for theme in VisualTheme.allCases {
            let defaults = isolatedDefaults("analytics-settings-probe")
            let content = SettingsControlRow(title: longProfile) {
                Menu("Fixture Project") { Button("None") {} }
                    .menuStyle(.borderlessButton)
                    .frame(maxWidth: 200, alignment: .trailing)
            }
            .padding(.horizontal, 16).frame(maxWidth: 488)
            .fixedSize(horizontal: false, vertical: true)
            .background(theme == .standard ? Color.white : Color.clear)
            .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false)
            .environment(\.colorScheme, theme == .standard ? .light : .dark)
            .defaultAppStorage(defaults)
            let (image, fittingWidth) = try snapshot(content, width: 488)
            XCTAssertLessThanOrEqual(fittingWidth, 488.01)
            if let output {
                try XCTUnwrap(image.representation(using: .png, properties: [:]))
                    .write(to: output.appendingPathComponent("settings-profile-\(theme.rawValue).png"))
            }
        }
    }

    @MainActor
    func testRetroOpenMenuPreview() throws {
        // The SPI paints the production panel without ordering any child window.
        let output = try outputDirectory()
        let defaults = isolatedDefaults("analytics-menu-preview")
        let content = ThemedMenuPicker("Profile", selection: .constant("profile"), options: [
            ("fast", "gamma-builder-sol-fast"), ("numbered", "Gamma-builder-sol-fast 12"), ("profile", longProfile)
        ], allowsCompression: true)
        .controlSize(.small)
        .environment(\.ticToolsMenuPreviewOpen, true)
        .frame(maxWidth: 488, alignment: .leading)
        .padding(16).frame(width: 520, height: 200, alignment: .topLeading)
        .themeRoot(brand: .visualizer, theme: .retro, crtSweepEnabled: false, allowsSweep: false)
        .environment(\.colorScheme, .dark)
        .defaultAppStorage(defaults)
        let (image, _) = try snapshot(content)
        if let output {
            try XCTUnwrap(image.representation(using: .png, properties: [:]))
                .write(to: output.appendingPathComponent("retro-open-profile.png"))
        }
    }
}
