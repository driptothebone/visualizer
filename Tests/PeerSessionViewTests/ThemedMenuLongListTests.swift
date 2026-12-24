import AppKit
import SwiftUI
import XCTest
import ClaudeVisualizerCore
@_spi(Rendering) import TicToolsTheme
@testable import ClaudeVisualizer

/// #203: the shared menu with a long list of long names, opened in a real
/// window while the view keeps re-rendering (the 3-second scanner does that
/// in the app). Synthetic names only. Pictures go to VISUALIZER_RENDER_DIR.
@MainActor
final class ThemedMenuLongListTests: XCTestCase {
    final class Ticker: ObservableObject {
        @Published var tick = 0
        @Published var open: String?
        @Published var selection = "option-250"
    }

    struct Harness: View {
        @ObservedObject var ticker: Ticker
        let options: [(value: String, label: String)]
        var atBottom = false

        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                Spacer(minLength: 0).frame(maxHeight: atBottom ? .infinity : 0)
                Text("Refresh \(ticker.tick)").font(.caption2)
                HStack(spacing: 5) {
                    Text("PROJECT").font(.caption2)
                    ThemedMenuPicker("Project", selection: $ticker.selection, options: options,
                                     openMenu: $ticker.open, allowsCompression: true)
                        .controlSize(.small)
                    Spacer(minLength: 0)
                }
                Spacer(minLength: 0).frame(maxHeight: atBottom ? 0 : .infinity)
            }
            .padding(16)
        }
    }

    static func longOptions(_ count: Int) -> [(value: String, label: String)] {
        (0..<count).map { index in
            ("option-\(index)", "fixture-project-\(index)-with-a-deliberately-long-synthetic-name-for-menu-tests-\(index % 7)")
        }
    }

    private var windows: [NSWindow] = []

    private func closeAll() {
        for window in windows {
            window.childWindows?.forEach { window.removeChildWindow($0); $0.orderOut(nil) }
            window.orderOut(nil)
            window.contentView = nil
        }
        windows.removeAll()
    }

    private func window<V: View>(_ content: V, theme: VisualTheme, size: NSSize) -> NSWindow {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let root = content
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(theme == .standard ? Color(nsColor: .windowBackgroundColor) : Color.clear)
            .themeRoot(brand: .visualizer, theme: theme, crtSweepEnabled: false, allowsSweep: false)
            .environment(\.colorScheme, theme == .standard ? .light : .dark)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 60, y: 60), size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: theme == .standard ? .aqua : .darkAqua)
        window.contentView = NSHostingView(rootView: root)
        window.orderFrontRegardless()
        windows.append(window)
        return window
    }

    private func pump(_ window: NSWindow, seconds: TimeInterval, tick: (() -> Void)? = nil) {
        let end = Date(timeIntervalSinceNow: seconds)
        repeat {
            tick?()
            // The window's own constraint and layout passes, like the display
            // cycle runs them (the reported crash was raised in one).
            window.updateConstraintsIfNeeded()
            window.layoutIfNeeded()
            window.contentView?.layoutSubtreeIfNeeded()
            for child in window.childWindows ?? [] {
                child.updateConstraintsIfNeeded()
                child.layoutIfNeeded()
                child.contentView?.layoutSubtreeIfNeeded()
                child.displayIfNeeded()
            }
            window.displayIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        } while Date() < end
    }

    /// How long a wait on an observed condition may take: far more than a
    /// loaded machine needs, so only a real failure reaches it.
    private static let patience: TimeInterval = 20

    /// Runs main-loop turns until `done` holds. False when it still does not
    /// after `patience`. A fast machine does not wait and a slow one gets
    /// the turns it needs (a CI runner under load takes over half a second
    /// for one turn of this window).
    private func pump(_ window: NSWindow, until done: () -> Bool) -> Bool {
        let end = Date(timeIntervalSinceNow: Self.patience)
        while !done() {
            guard Date() < end else { return false }
            pump(window, seconds: 0)
        }
        return true
    }

    /// Runs main-loop turns until `value` exists and was the same on three
    /// turns in a row, so layout has stopped moving it. Nil if it never is.
    private func settled<Value: Equatable>(_ window: NSWindow, _ value: () -> Value?) -> Value? {
        var last: Value?
        var steady = 0
        let reached = pump(window, until: {
            let now = value()
            steady = now != nil && now == last ? steady + 1 : 0
            last = now
            return steady >= 3
        })
        return reached ? last : nil
    }

    /// One click at `point` (window coordinates), handed to the application
    /// as built here, with a main-loop turn between press and release.
    ///
    /// #236: the click used to be posted to the application's event queue
    /// and read back from it. An event read from the queue gets its place in
    /// the window from where the window server has that window, and until
    /// the server has placed a window that was just ordered in (many turns
    /// on a loaded machine), the event reads as if the window sat in the
    /// screen's top-left corner. The press then lands that far from its
    /// target: beside the button (nothing opens), or on a native pop-up
    /// button, whose menu blocks the test for good. A real click comes from
    /// the window server, which places it itself.
    private func click(_ window: NSWindow, at point: NSPoint) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                         timestamp: ProcessInfo.processInfo.systemUptime,
                                                         windowNumber: window.windowNumber, context: nil,
                                                         eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            NSApplication.shared.sendEvent(event)
            pump(window, seconds: 0)
        }
    }

    private func outputDirectory() -> URL? {
        guard let path = ProcessInfo.processInfo.environment["VISUALIZER_RENDER_DIR"], !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The window's content with the open panel drawn where it really is.
    private func picture(_ window: NSWindow, name: String) throws {
        guard let output = outputDirectory(), let content = window.contentView else { return }
        let contentOnScreen = window.convertToScreen(content.convert(content.bounds, to: nil))
        let scale: CGFloat = 2
        let width = Int(contentOnScreen.width * scale), height = Int(contentOnScreen.height * scale)
        let canvas = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        canvas.size = contentOnScreen.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: canvas)
        NSColor(white: 0.03, alpha: 1).setFill()
        NSRect(origin: .zero, size: contentOnScreen.size).fill()
        func draw(_ view: NSView, at origin: NSPoint) throws {
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            bitmap.draw(in: NSRect(origin: origin, size: view.bounds.size), from: .zero, operation: .sourceOver,
                        fraction: 1, respectFlipped: true, hints: nil)
        }
        try draw(content, at: .zero)
        for child in window.childWindows ?? [] {
            guard let view = child.contentView else { continue }
            try draw(view, at: NSPoint(x: child.frame.minX - contentOnScreen.minX, y: child.frame.minY - contentOnScreen.minY))
        }
        NSGraphicsContext.restoreGraphicsState()
        try XCTUnwrap(canvas.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent(name + ".png"))
    }

    private func checkGeometry(_ window: NSWindow, _ label: String, rows: Int = 13) throws {
        let panel = try XCTUnwrap(ThemedMenuInspector.panel, "\(label): the panel is open")
        let button = try XCTUnwrap(ThemedMenuInspector.buttonFrame)
        let content = try XCTUnwrap(window.contentView)
        let inside = window.convertToScreen(content.convert(content.bounds, to: nil)).insetBy(dx: -0.5, dy: -0.5)
        XCTAssertTrue(inside.contains(panel.frame), "\(label): \(panel.frame) stays inside the window \(inside)")
        XCTAssertFalse(panel.frame.intersects(button.insetBy(dx: 1, dy: 1)), "\(label): the panel never covers its button")
        XCTAssertLessThanOrEqual(panel.frame.height, CGFloat(rows) * 20 + 8 + 29 + 1, "\(label): about a dozen rows at most")
        XCTAssertLessThanOrEqual(panel.frame.width, 460.5, "\(label): a comfortable width")
        XCTAssertGreaterThanOrEqual(panel.frame.width, button.width - 0.5, "\(label): at least as wide as the button")
    }

    /// Opening the menu with 500 long entries while the view re-renders must
    /// neither raise AppKit's "too many Update Constraints passes" exception
    /// (which quit the app: replacing the panel's root view inside its own
    /// layout pass) nor hang. Repeatedly, in both themes.
    func testSearchAcceptsPunctuationAndSpokenDigitsWithoutChangingTheLabel() {
        XCTAssertTrue(MenuSearchQuery("3Doodle").matches("three-doodle"))
        XCTAssertTrue(MenuSearchQuery("threedoodle").matches("3Doodle"))
        XCTAssertTrue(MenuSearchQuery("audiohub").matches("Audio-Hub"))
        XCTAssertTrue(MenuSearchQuery("Audio-hub").matches("audiohub"))
        XCTAssertTrue(MenuSearchQuery("cafe v2").matches("Café_v2"))
        XCTAssertTrue(MenuSearchQuery("haiku4.5").matches("Claude Haiku 4.5"))
        XCTAssertFalse(MenuSearchQuery("4.5").matches("Claude Haiku 5.5"))
        XCTAssertFalse(MenuSearchQuery("audio-hub index").matches("AudioHub"))
        XCTAssertFalse(MenuSearchQuery("-").matches("No project"))
    }

    func testOpeningAFiveHundredEntryMenuWhileReRenderingDoesNotCrash() throws {
        defer { closeAll() }
        for theme in VisualTheme.allCases {
            let ticker = Ticker()
            let window = window(Harness(ticker: ticker, options: Self.longOptions(500)), theme: theme,
                                size: NSSize(width: 520, height: 640))
            pump(window, seconds: 0.2)
            for round in 0..<3 {
                let started = Date()
                ticker.open = "Project"
                pump(window, seconds: 0.6) { ticker.tick += 1 }
                XCTAssertLessThan(Date().timeIntervalSince(started), 5, "\(theme) round \(round): opening stays quick")
                XCTAssertNotNil(ThemedMenuInspector.panel, "\(theme) round \(round): the themed panel opens")
                XCTAssertTrue(ThemedMenuInspector.isSearchable, "\(theme): a long list has a search field")
                try checkGeometry(window, "\(theme) round \(round)")
                ticker.open = nil
                pump(window, seconds: 0.1)
                XCTAssertNil(ThemedMenuInspector.panel, "\(theme) round \(round): closing closes the panel")
            }
        }
    }

    /// Measure the visible rows in the actual clip view. The model can
    /// highlight an item even when it is hundreds of rows off screen.
    private func assertSelectionVisible(_ panel: NSWindow, row: Int) throws {
        let scroll = try XCTUnwrap(list(in: panel))
        let document = try XCTUnwrap(scroll.documentView)
        let clip = scroll.documentVisibleRect
        let top = document.isFlipped ? clip.minY : document.bounds.maxY - clip.maxY
        // The small picker has four points of inset and 20-point rows.
        let y = CGFloat(4 + row * 20)
        XCTAssertLessThanOrEqual(top, y + 1, "selection above the clip")
        XCTAssertGreaterThanOrEqual(top + clip.height, y + 19, "selection below the clip")
    }

    /// Below the button in a wide window, above it in a narrow one, in both
    /// themes: inside the window, never over the button. Pictures for review.
    func testLongMenuPlacementAndPictures() throws {
        defer { closeAll() }
        for theme in VisualTheme.allCases {
            for (layout, size, atBottom) in [("below-wide", NSSize(width: 720, height: 560), false),
                                             ("above-narrow", NSSize(width: 420, height: 560), true)] {
                let ticker = Ticker()
                let window = window(Harness(ticker: ticker, options: Self.longOptions(500), atBottom: atBottom),
                                    theme: theme, size: size)
                pump(window, seconds: 0.2)
                ticker.open = "Project"
                pump(window, seconds: 0.5) { ticker.tick += 1 }
                try checkGeometry(window, "\(theme) \(layout)")
                let panel = try XCTUnwrap(ThemedMenuInspector.panel)
                let button = try XCTUnwrap(ThemedMenuInspector.buttonFrame)
                if atBottom {
                    XCTAssertGreaterThanOrEqual(panel.frame.minY, button.maxY, "\(theme) \(layout): opens above")
                } else {
                    XCTAssertLessThanOrEqual(panel.frame.maxY, button.minY, "\(theme) \(layout): opens below")
                }
                XCTAssertEqual(ThemedMenuInspector.highlightedLabel, Self.longOptions(500)[250].label,
                               "the current choice is highlighted when it opens")
                try assertSelectionVisible(panel, row: 250)
                try picture(window, name: "menu203-\(theme.rawValue)-\(layout)")
                if !atBottom {
                    ThemedMenuInspector.type("project-4")
                    pump(window, seconds: 0.3)
                    try picture(window, name: "menu203-\(theme.rawValue)-search")
                }
                ticker.open = nil
                pump(window, seconds: 0.1)
                ticker.selection = "option-499"
                ticker.open = "Project"
                pump(window, seconds: 0.35)
                XCTAssertEqual(ThemedMenuInspector.visibleLabels.count, 500)
                try assertSelectionVisible(XCTUnwrap(ThemedMenuInspector.panel), row: 499)
                ticker.open = nil
                pump(window, seconds: 0.1)
            }
        }
    }

    /// Typing filters, arrows and Return choose; Escape clears the search,
    /// then closes.
    func testSearchArrowsReturnAndEscape() throws {
        defer { closeAll() }
        for theme in VisualTheme.allCases {
            let ticker = Ticker()
            let options = Self.longOptions(300)
            let window = window(Harness(ticker: ticker, options: options), theme: theme, size: NSSize(width: 520, height: 600))
            pump(window, seconds: 0.2)
            ticker.open = "Project"
            pump(window, seconds: 0.3)
            ThemedMenuInspector.type("PROJECT-12")
            pump(window, seconds: 0.1)
            XCTAssertEqual(ThemedMenuInspector.visibleLabels, options.filter { $0.label.contains("project-12") }.map(\.label),
                           "\(theme): case-insensitive filter")
            XCTAssertEqual(ThemedMenuInspector.highlightedLabel, options[12].label, "\(theme): the first match is highlighted")
            ThemedMenuInspector.press(keyCode: 125)
            XCTAssertEqual(ThemedMenuInspector.highlightedLabel, options[120].label, "\(theme): Down moves within the matches")
            ThemedMenuInspector.press(keyCode: 51)  // Delete: "PROJECT-1"
            pump(window, seconds: 0.1)
            XCTAssertEqual(ThemedMenuInspector.visibleLabels.count, options.filter { $0.label.contains("project-1") }.count)
            ThemedMenuInspector.type("2")
            XCTAssertTrue(ThemedMenuInspector.press(keyCode: 36), "Return is handled")
            pump(window, seconds: 0.2)
            XCTAssertEqual(ticker.selection, "option-120", "\(theme): Return chooses the highlighted match")
            XCTAssertNil(ticker.open, "\(theme): choosing closes the menu")
            XCTAssertNil(ThemedMenuInspector.panel)

            ticker.open = "Project"
            pump(window, seconds: 0.3)
            ThemedMenuInspector.type("no such project")
            XCTAssertEqual(ThemedMenuInspector.visibleLabels, [])
            ThemedMenuInspector.press(keyCode: 53)
            XCTAssertEqual(ThemedMenuInspector.visibleLabels.count, options.count, "\(theme): Escape clears the search first")
            ThemedMenuInspector.press(keyCode: 53)
            pump(window, seconds: 0.2)
            XCTAssertNil(ticker.open, "\(theme): a second Escape closes")
            XCTAssertEqual(ticker.selection, "option-120", "\(theme): closing changes nothing")
        }
    }

    /// A short list keeps no search field; in Standard it stays the native
    /// menu (no themed panel).
    func testShortListsStayPlain() throws {
        defer { closeAll() }
        let options = (0..<5).map { ("option-\($0)", "Choice \($0)") }
        for theme in VisualTheme.allCases {
            let ticker = Ticker()
            ticker.selection = "option-2"
            let window = window(Harness(ticker: ticker, options: options), theme: theme, size: NSSize(width: 420, height: 320))
            pump(window, seconds: 0.2)
            ticker.open = "Project"
            pump(window, seconds: 0.3)
            if theme == .retro {
                XCTAssertNotNil(ThemedMenuInspector.panel, "Retro draws its own panel")
                XCTAssertFalse(ThemedMenuInspector.isSearchable, "no search field for five entries")
                try checkGeometry(window, "retro short", rows: 5)
                try picture(window, name: "menu203-retro-short")
            } else {
                XCTAssertNil(ThemedMenuInspector.panel, "Standard keeps the native menu for a short list")
            }
            ticker.open = nil
            pump(window, seconds: 0.1)
        }
    }

    // MARK: The real Analytics view

    private func analyticsFixture() throws -> DesktopUsageAnalytics {
        let day: [String: Any] = ["day": "2026-10-27", "total": [100, 1], "provider": [[0, 100, 1]]]
        let dimensions: [String: Any] = [
            "provider": ["series": [["key": "openai", "label": "OpenAI", "slot": 0]]],
            "machine": ["series": [["key": "local", "label": "This Mac", "slot": 0]]]
        ]
        let projects = (0..<300).map { index -> [String: Any] in
            ["key": "project-key-\(index)", "label": Self.longOptions(300)[index].label, "recent": [0]]
        }
        let profiles = (0..<20).map { index -> [String: Any] in
            ["key": "profile-key-\(index)", "label": "fixture-profile-\(index)", "archived": false, "recent": [0]]
        } + [["key": "profile-key-other", "label": "Other machine", "archived": false, "recent": [0]]]
        let document: [String: Any] = [
            "dimensions": dimensions, "metrics": ["tokens", "facts"], "days": [day], "weeks": [],
            "firstDay": "2026-10-27", "lastDay": "2026-10-27",
            "filterChoices": ["tool": [["key": "hermes", "label": "Hermes", "recent": [0]]],
                              "hermes": profiles, "project": projects,
                              "recentFrom": "2026-06-30", "recentTo": "2026-10-27"]
        ]
        return try DesktopUsageAnalytics(data: JSONSerialization.data(withJSONObject: document), localMachineName: "Studio")
    }

    /// The scrolling list inside an open panel, once it is laid out there.
    private func list(in panel: NSWindow) -> NSScrollView? {
        func find(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.documentVisibleRect.height > 50 { return scroll }
            for child in view.subviews {
                if let scroll = find(child) { return scroll }
            }
            return nil
        }
        return panel.contentView.flatMap(find)
    }

    /// The Analytics Project menu with 300 long names, opened by a click in
    /// both themes. One window at a time, and every step waits for what it
    /// needs to see instead of for a fixed time (#236).
    func testAnalyticsProjectMenuWithThreeHundredProjects() throws {
        for theme in VisualTheme.allCases {
            defer { closeAll() }
            let defaults = isolatedDefaults("menu203-analytics")
            defaults.set(theme.rawValue, forKey: VisualTheme.defaultsKey)
            let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let model = UsageAnalyticsModel(historyURL: fixture.appendingPathComponent("usage-history.json"),
                                            fixture: try analyticsFixture(), selection: .init(range: .all, metric: .tokens),
                                            clock: { Date(timeIntervalSince1970: 1_793_145_600) })
            XCTAssertEqual(model.filterMenus["project"]?.count, 301, "All projects plus 300")
            XCTAssertEqual(model.filterMenus["profile"]?.filter { $0.label == "Other machine" }.count, 1)
            let view = UsageAnalyticsView(model: model)
                .frame(maxWidth: 520)
                .defaultAppStorage(defaults)
            let window = window(view, theme: theme, size: NSSize(width: 520, height: 700))
            let button = try XCTUnwrap(settled(window) { ThemedMenuInspector.buttonFrame(in: window, title: "Project") },
                                       "\(theme): the Project button is laid out and stays where it is")
            XCTAssertTrue((10...48).contains(button.height), "Expected one button, got \(button)")
            // The window is not key and need not be: the test process may
            // not activate, and the button takes the first click.
            try click(window, at: NSPoint(x: button.midX, y: button.midY))
            XCTAssertTrue(pump(window, until: { ThemedMenuInspector.panel != nil }),
                          "\(theme) clicking Project at \(button) must open its menu")
            XCTAssertTrue(ThemedMenuInspector.isSearchable)
            XCTAssertEqual(ThemedMenuInspector.visibleLabels.count, 301)
            try checkGeometry(window, "analytics \(theme)")
            // The picture shows the list as it stays (its scroller takes its room a turn later).
            XCTAssertNotNil(settled(window) { ThemedMenuInspector.panel.flatMap(list(in:))?.contentView.bounds },
                            "\(theme): the open panel lays out its list")
            try picture(window, name: "menu203-analytics-\(theme.rawValue)-project")
            ThemedMenuInspector.type("project-299")
            XCTAssertTrue(pump(window, until: { ThemedMenuInspector.visibleLabels.count == 1 }),
                          "\(theme): typing leaves one project, not \(ThemedMenuInspector.visibleLabels.count)")
            ThemedMenuInspector.press(keyCode: 36)
            XCTAssertTrue(pump(window, until: { ThemedMenuInspector.panel == nil && model.selection.project == "project-key-299" }),
                          "\(theme): Return chooses the project and closes the menu, got \(String(describing: model.selection.project))")
        }
    }
}
