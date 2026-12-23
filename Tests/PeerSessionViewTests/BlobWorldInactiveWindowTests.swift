import AppKit
import Darwin
import Network
import WebKit
import XCTest
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

final class BlobWorldInactiveWindowTests: XCTestCase {
    @MainActor
    func testAsleepSceneRendersInAnInactiveWindow() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VISUALIZER_BLOB_WORLD_WINDOW_TEST"] == "1",
                          "Requires a macOS desktop with a visible test window")
        let app = NSApplication.shared
        let priorPolicy = app.activationPolicy()
        XCTAssertTrue(app.setActivationPolicy(.accessory))
        defer { _ = app.setActivationPolicy(priorPolicy) }
        let screen = try XCTUnwrap(NSScreen.main)
        // An XCTest process does not run NSApplication.run(). WindowServer
        // posts visibility changes to AppKit's event queue, not directly to
        // the run loop. Dispatch those events just as the app does.
        let events = Task { @MainActor in
            while !Task.isCancelled {
                for _ in 0..<40 {
                    guard let event = app.nextEvent(matching: .any, until: .distantPast, inMode: .default, dequeue: true) else { break }
                    app.sendEvent(event)
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        defer { events.cancel() }
        let previousWebKitPIDs = try webKitPIDs()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // Use the bundled page and Phaser. Add a postrender probe to the
        // temporary copy so the sample counts rendered frames, not timer calls.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let webRoot = directory.appendingPathComponent("web")
        try FileManager.default.copyItem(at: root.appendingPathComponent("visualizer/visualizer/BlobWorldWeb"), to: webRoot)
        let mainURL = webRoot.appendingPathComponent("main.js")
        let source = try String(contentsOf: mainURL, encoding: .utf8)
        let gameStart = "game = new Phaser.Game(config);"
        XCTAssertTrue(source.contains(gameStart))
        let probe = """
          window.fixtureClock = () => (game.renderer.type === Phaser.WEBGL ? "WebGL" : "Canvas")
              + (game.scene.getScene("BlobScene").idle?.pageClock ? " page" : " native");
          window.fixtureFrames = 0;
          game.events.on("postrender", () => { window.fixtureFrames = game.getFrame(); });
          window.fixtureSample = () => {
            const scene = game.scene.getScene("BlobScene");
            const nodes = [...scene.nodes.values()];
            return { frames: window.fixtureFrames,
              polling: scene.client.timer != null && !scene.client.paused,
              reduced: scene.reducedMotion,
              sleepers: nodes.filter(view => view.node.status === "available").length,
              positions: JSON.stringify(nodes.map(view => [view.container.x, view.container.y, view.body.scaleX]))
            };
          };
        """
        try source.replacingOccurrences(of: gameStart, with: gameStart + "\n" + probe)
            .write(to: mainURL, atomically: true, encoding: .utf8)
        let state = directory.appendingPathComponent("state.json")
        let sessions: [[String: Any]] = (1...6).map { index in
            [
                "id": "fixture-\(index)", "displayName": "Fixture \(index)",
                "provider": "claude", "status": "available", "contextFraction": 0.3, "children": []
            ]
        }
        let payload: [String: Any] = ["schemaVersion": 1,
                                     "generatedAt": ISO8601DateFormatter().string(from: Date().addingTimeInterval(300)),
                                     "sessions": sessions]
        try JSONSerialization.data(withJSONObject: payload).write(to: state)
        let server = try BlobWorldHTTPServer(port: 0, webRoot: webRoot, statePath: state)
        defer { server.stop() }
        let ready = expectation(description: "Fixture HTTP listener ready")
        server.start(onReady: { ready.fulfill() }, onFailure: { error in
            XCTFail("Fixture HTTP listener failed: \(error)")
            ready.fulfill()
        })
        await fulfillment(of: [ready], timeout: 10)
        let port = try XCTUnwrap(server.listener.port?.rawValue)

        // Both clocks use this test window. It never becomes key or activates
        // the app, the same condition as a detached window on a second display.
        var energyPaused = false
        let coordinator = BlobWorldView.Coordinator(pausesDisplay: { energyPaused })
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = BlobWorldView.makeWebView(configuration: configuration, coordinator: coordinator)
        let frame = NSRect(x: screen.visibleFrame.midX - 450, y: screen.visibleFrame.midY - 310, width: 900, height: 620)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .miniaturizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: NSRect(origin: .zero, size: frame.size))
        let document = NSView(frame: NSRect(x: 0, y: 0, width: frame.width, height: 2 * frame.height))
        scroll.documentView = document
        view.frame = NSRect(origin: .zero, size: frame.size)
        document.addSubview(view)
        window.contentView = scroll
        scroll.contentView.scroll(to: .zero)
        app.deactivate()
        window.orderFrontRegardless()
        defer { window.close(); coordinator.detach() }

        // Approve only the fixture URL in this test delegate. Production
        // navigation remains restricted to Blob World's fixed listener.
        let loaded = expectation(description: "Fixture page loaded")
        let navigation = FixtureNavigation(coordinator: coordinator, loaded: loaded)
        view.navigationDelegate = navigation
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/?compact=auto"))
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        let (_, page) = try await client.data(from: url)
        let response = try XCTUnwrap(page as? HTTPURLResponse)
        guard response.statusCode == 200 else {
            XCTFail("The isolated Blob World listener returned HTTP \(response.statusCode) for its own page")
            return
        }
        coordinator.recordLoad(url: url, reloadToken: 0)
        view.load(URLRequest(url: url))
        await fulfillment(of: [loaded], timeout: 20)
        defer { view.navigationDelegate = nil }
        try await Task.sleep(for: .seconds(5))
        let initial = try await sample(view)
        checkVisible(window, app: app)
        guard initial.sleepers == 6, initial.polling else {
            XCTFail("Scene did not start: sleepers=\(initial.sleepers) polling=\(initial.polling) "
                    + "window=\(window.isVisible) occlusion=\(window.occlusionState.rawValue) "
                    + "view=\(view.visibleRect) screen=\(window.screen != nil)")
            return
        }
        // On a shared desktop a browser or an installed app can already
        // have active WebKit processes. Do not charge those to the fixture.
        let helpers = try webKitPIDs().subtracting(previousWebKitPIDs)
        XCTAssertFalse(helpers.isEmpty, "A new nonpersistent web view must have a renderer")

        // Compare the same scene with the clock and polling suspended.
        coordinator.detach()
        try await Task.sleep(for: .seconds(2))
        let baseline = try await measure(view, window: window, app: app, helpers: helpers)

        coordinator.attach(to: view)
        coordinator.webView(view, didFinish: nil)
        try await Task.sleep(for: .seconds(3))
        let animated = try await measure(view, window: window, app: app, helpers: helpers)
        print(String(format: "Blob World inactive window: baseline %d frames over %.1f s, %.2f%% CPU; animated %d frames over %.1f s, %.2f%% CPU",
                     baseline.frames, baseline.seconds, baseline.cpu, animated.frames, animated.seconds, animated.cpu))
        XCTAssertEqual(baseline.frames, 0)
        let clock = try await view.evaluateJavaScript("window.fixtureClock?.()")
        print("Blob World frame source", clock as? String ?? "unknown")
        let running = try await sample(view)
        XCTAssertTrue(running.polling)
        if initial.reduced {
            XCTAssertEqual(animated.frames, 0, "Reduce Motion redraws only on input or changed data")
        } else {
            XCTAssertTrue((4.75...5.25).contains(Double(animated.frames) / animated.seconds))
            XCTAssertGreaterThan(animated.changedSamples, 9, "Blobs still move across the entire minute")
        }
        XCTAssertLessThanOrEqual(animated.cpu, 5, "Average host and WebKit CPU percentage of one core")

        // A covered window can still have a visible WKWebView hierarchy.
        let cover = NSWindow(contentRect: window.frame.insetBy(dx: -8, dy: -8),
                             styleMask: [.borderless], backing: .buffered, defer: false)
        cover.isReleasedWhenClosed = false
        cover.backgroundColor = .black
        cover.level = .floating
        cover.orderFrontRegardless()
        defer { cover.close() }
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(window.occlusionState.contains(.visible))
        try await checkStopped(view)
        cover.orderOut(nil)

        try await Task.sleep(for: .seconds(1))
        checkVisible(window, app: app)
        let resumed = try await sample(view)
        XCTAssertTrue(resumed.polling)
        try await Task.sleep(for: .seconds(1))
        let current = try await sample(view).frames
        if !initial.reduced { XCTAssertGreaterThan(current, resumed.frames) }

        scroll.contentView.scroll(to: NSPoint(x: 0, y: frame.height - 1))
        XCTAssertTrue(view.hasVisibleContent, "A partially visible scene stays alive")
        scroll.contentView.scroll(to: NSPoint(x: 0, y: frame.height))
        XCTAssertFalse(view.hasVisibleContent)
        try await checkStopped(view)
        scroll.contentView.scroll(to: .zero)
        XCTAssertTrue(view.hasVisibleContent)
        let afterScroll = try await sample(view).frames
        try await Task.sleep(for: .seconds(1))
        let afterReturn = try await sample(view)
        XCTAssertTrue(afterReturn.polling)
        if !initial.reduced { XCTAssertGreaterThan(afterReturn.frames, afterScroll) }

        energyPaused = true
        NotificationCenter.default.post(name: EnergySaverRules.displayPauseChangedNotification, object: nil)
        try await checkStopped(view)
        // Simulate the callback without killing any process. While
        // paused the page stays down. On return a real navigation must
        // restore the same scene without requiring a click.
        coordinator.webViewWebContentProcessDidTerminate(view)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(navigation.loads, 1)
        energyPaused = false
        NotificationCenter.default.post(name: EnergySaverRules.displayPauseChangedNotification, object: nil)
        await fulfillment(of: [navigation.reloaded], timeout: 15)
        XCTAssertEqual(view.url, url)
        try await Task.sleep(for: .seconds(3))
        let recovered = try await sample(view)
        XCTAssertTrue(recovered.polling)
        XCTAssertEqual(recovered.sleepers, 6)
        try await Task.sleep(for: .seconds(1))
        let later = try await sample(view)
        if !initial.reduced { XCTAssertGreaterThan(later.frames, recovered.frames) }
        XCTAssertEqual(navigation.loads, 2)
        window.orderOut(nil)
        try await checkStopped(view)
        withExtendedLifetime(navigation) {}
    }

    @MainActor
    private func checkVisible(_ window: NSWindow, app: NSApplication) {
        XCTAssertTrue(window.isVisible && window.occlusionState.contains(.visible))
        XCTAssertFalse(window.isKeyWindow)
        XCTAssertFalse(app.isActive)
    }

    @MainActor
    private func checkStopped(_ view: WKWebView) async throws {
        try await Task.sleep(for: .milliseconds(250))
        let before = try await sample(view)
        XCTAssertFalse(before.polling)
        try await Task.sleep(for: .seconds(1))
        let after = try await sample(view)
        XCTAssertFalse(after.polling)
        XCTAssertEqual(after.frames, before.frames)
    }

    @MainActor
    private func sample(_ view: WKWebView) async throws -> (
        frames: Int, sleepers: Int, positions: String, polling: Bool, reduced: Bool
    ) {
        let result = try await view.evaluateJavaScript("typeof window.fixtureSample === 'function' ? window.fixtureSample() : null")
        if result == nil || result is NSNull {
            let state = try await view.evaluateJavaScript("JSON.stringify({page:document.readyState, engine:typeof Phaser, canvas:!!document.querySelector('canvas')})")
            XCTFail("The native page did not start the fixture scene (\(state as? String ?? "unknown state"))")
        }
        let values = try XCTUnwrap(result as? [String: Any])
        return (try XCTUnwrap(values["frames"] as? Int), try XCTUnwrap(values["sleepers"] as? Int),
                try XCTUnwrap(values["positions"] as? String), try XCTUnwrap(values["polling"] as? Bool),
                try XCTUnwrap(values["reduced"] as? Bool))
    }

    @MainActor
    private func measure(_ view: WKWebView, window: NSWindow, app: NSApplication, helpers: Set<Int32>) async throws
        -> (frames: Int, seconds: Double, cpu: Double, changedSamples: Int) {
        let first = try await sample(view)
        let startCPU = try cpuTimes(helpers)
        let startTime = ProcessInfo.processInfo.systemUptime
        var previous = first
        var changedSamples = 0
        for _ in 0..<12 {
            try await Task.sleep(for: .seconds(5))
            checkVisible(window, app: app)
            let current = try await sample(view)
            XCTAssertEqual(current.sleepers, 6)
            if current.frames > previous.frames && current.positions != previous.positions {
                changedSamples += 1
            }
            previous = current
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - startTime
        let endCPU = try cpuTimes(helpers)
        let cpuSeconds = endCPU.reduce(0.0) { total, entry in
            total + max(0, entry.value - (startCPU[entry.key] ?? 0))
        }
        return (previous.frames - first.frames, elapsed, 100 * cpuSeconds / elapsed, changedSamples)
    }

    // WebKit helpers are launchd services, so host-only CPU would miss the
    // renderer. Take the difference around creation of the private web view.
    private func webKitPIDs() throws -> Set<Int32> {
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-ax", "-o", "pid=", "-o", "comm="]
        let pipe = Pipe()
        ps.standardOutput = pipe
        try ps.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()
        XCTAssertEqual(ps.terminationStatus, 0)
        let webKitPIDs = String(decoding: output, as: UTF8.self).split(separator: "\n").compactMap { line -> Int32? in
            let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard fields.count == 2, fields[1].contains("com.apple.WebKit.") else { return nil }
            return Int32(fields[0])
        }
        return Set(webKitPIDs)
    }

    private func cpuTimes(_ helpers: Set<Int32>) throws -> [Int32: Double] {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let secondsPerTick = Double(timebase.numer) / Double(timebase.denom) / 1e9
        var times: [Int32: Double] = [:]
        for pid in helpers.union([getpid()]) {
            var usage = rusage_info_v2()
            let status = withUnsafeMutablePointer(to: &usage) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
                }
            }
            if status == 0 {
                times[pid] = (Double(usage.ri_user_time) + Double(usage.ri_system_time)) * secondsPerTick
            }
        }
        XCTAssertNotNil(times[getpid()])
        XCTAssertGreaterThan(times.count, 1, "Include WebKit processes in the CPU sample")
        return times
    }
}

@MainActor
private final class FixtureNavigation: NSObject, WKNavigationDelegate {
    let coordinator: BlobWorldView.Coordinator
    let loaded: XCTestExpectation
    let reloaded = XCTestExpectation(description: "Visible scene recovered")
    private(set) var loads = 0

    init(coordinator: BlobWorldView.Coordinator, loaded: XCTestExpectation) {
        self.coordinator = coordinator
        self.loaded = loaded
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        coordinator.webView(webView, didFinish: navigation)
        loads += 1
        if loads == 1 { loaded.fulfill() } else { reloaded.fulfill() }
    }
}
