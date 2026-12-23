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
        do {
            try await verifyInactiveWindow()
        } catch {
            let details = String(describing: error).split(separator: "\n").joined(separator: " ")
            XCTFail("Inactive Blob World fixture failed: \(details)")
        }
    }

    @MainActor
    private func verifyInactiveWindow() async throws {
        let app = NSApplication.shared
        let priorPolicy = app.activationPolicy()
        XCTAssertTrue(app.setActivationPolicy(.accessory))
        defer { _ = app.setActivationPolicy(priorPolicy) }
        if !app.isRunning { app.finishLaunching() }
        let screen = try XCTUnwrap(NSScreen.main)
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
          window.fixtureFrames = 0;
          game.events.on("postrender", () => { window.fixtureFrames = game.getFrame(); });
          window.fixtureSample = () => {
            const nodes = [...game.scene.getScene("BlobScene").nodes.values()];
            return { frames: window.fixtureFrames,
              renderer: game.renderer.type === Phaser.WEBGL ? "WebGL" : "Canvas",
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
        let preexistingProcesses = Set(cpuTimes().keys).subtracting([getpid()])
        var energyPaused = false
        let coordinator = BlobWorldView.Coordinator(pausesDisplay: { energyPaused })
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = BlobWorldView.makeWebView(configuration: configuration, coordinator: coordinator)
        let frame = NSRect(x: screen.visibleFrame.midX - 450, y: screen.visibleFrame.midY - 310, width: 900, height: 620)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .miniaturizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: NSRect(origin: .zero, size: frame.size))
        let document = NSView(frame: NSRect(x: 0, y: 0, width: frame.width, height: 3 * frame.height))
        scroll.documentView = document
        view.frame = NSRect(origin: .zero, size: frame.size)
        document.addSubview(view)
        window.contentView = scroll
        scroll.contentView.scroll(to: .zero)
        window.hidesOnDeactivate = false
        window.level = .floating
        window.orderFrontRegardless()
        if app.isActive { app.deactivate() }
        defer { window.close(); coordinator.detach() }
        try await waitForVisibility(window, app: app, occluded: false)

        // Approve only the fixture URL in this test delegate. Production
        // navigation remains restricted to Blob World's fixed listener.
        let loaded = expectation(description: "Fixture page loaded")
        let navigation = FixtureNavigation(coordinator: coordinator, loaded: loaded)
        view.navigationDelegate = navigation
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/?compact=auto"))
        let fixtureSession = URLSession(configuration: .ephemeral)
        defer { fixtureSession.invalidateAndCancel() }
        let (_, response) = try await fixtureSession.data(from: url)
        let status = try XCTUnwrap((response as? HTTPURLResponse)?.statusCode)
        XCTAssertEqual(status, 200, "The fixture server must accept its bound Host header")
        guard status == 200 else { return }

        view.load(URLRequest(url: url))
        await fulfillment(of: [loaded], timeout: 20)
        defer { view.navigationDelegate = nil }
        try await Task.sleep(for: .seconds(5))
        let initial = try await sample(view)
        XCTAssertEqual(initial.sleepers, 6)
        checkVisible(window, app: app)

        // Reproduce the old settled scene with its clock stopped and its
        // polling still enabled, using identical assets, data and window.
        coordinator.detach()
        try await Task.sleep(for: .seconds(2))
        let baseline = try await measure(view, window: window, app: app, excluding: preexistingProcesses)

        coordinator.attach(to: view)
        coordinator.webView(view, didFinish: nil)
        try await Task.sleep(for: .seconds(3))
        let animated = try await measure(view, window: window, app: app, excluding: preexistingProcesses)
        print(String(format: "Blob World inactive window: baseline %d frames over %.1f s, %.2f%% CPU; animated %d frames over %.1f s, %.2f%% CPU (%@)",
                     baseline.frames, baseline.seconds, baseline.cpu, animated.frames, animated.seconds, animated.cpu,
                     initial.renderer))
        XCTAssertEqual(baseline.frames, 0)
        XCTAssertTrue((6...8.5).contains(Double(animated.frames) / animated.seconds))
        XCTAssertGreaterThan(animated.changedSamples, 9, "Blobs still move across the entire minute")
        XCTAssertLessThanOrEqual(animated.cpu - baseline.cpu, 5,
                                 "Additional host and WebKit CPU for animation, as a percentage of one core")

        // A covered window can still have a visible WKWebView hierarchy.
        let cover = NSWindow(contentRect: window.frame.insetBy(dx: -8, dy: -8),
                             styleMask: [.borderless], backing: .buffered, defer: false)
        cover.isReleasedWhenClosed = false
        cover.backgroundColor = .black
        cover.level = .modalPanel
        cover.orderFrontRegardless()
        defer { cover.close() }
        try await waitForVisibility(window, app: app, occluded: true)
        try await checkStopped(view)
        cover.orderOut(nil)
        try await waitForVisibility(window, app: app, occluded: false)
        checkVisible(window, app: app)
        let resumed = try await sample(view).frames
        try await Task.sleep(for: .seconds(1))
        let current = try await sample(view).frames
        XCTAssertGreaterThan(current, resumed)

        let clip = scroll.contentView
        clip.setBoundsOrigin(NSPoint(x: 0, y: frame.height * 1.5))
        XCTAssertFalse(view.convert(view.bounds, to: clip).intersects(clip.bounds))
        try await checkStopped(view)
        clip.setBoundsOrigin(.zero)
        XCTAssertTrue(view.convert(view.bounds, to: clip).intersects(clip.bounds))
        let afterScroll = try await sample(view).frames
        try await Task.sleep(for: .seconds(1))
        let afterReturn = try await sample(view).frames
        XCTAssertGreaterThan(afterReturn, afterScroll)

        energyPaused = true
        NotificationCenter.default.post(name: EnergySaverRules.displayPauseChangedNotification, object: nil)
        try await checkStopped(view)
        energyPaused = false
        NotificationCenter.default.post(name: EnergySaverRules.displayPauseChangedNotification, object: nil)
        try await Task.sleep(for: .seconds(1))
        window.orderOut(nil)
        try await checkStopped(view)
        withExtendedLifetime(navigation) {}
    }

    @MainActor
    private func waitForVisibility(_ window: NSWindow, app: NSApplication, occluded: Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        // XCTest services its own run loop, but it doesn't consume AppKit's
        // window events. Drain that queue while waiting for WindowServer.
        repeat {
            while let event = app.nextEvent(matching: .any, until: .distantPast, inMode: .default, dequeue: true) {
                app.sendEvent(event)
            }
            app.updateWindows()
            if window.isVisible && window.occlusionState.contains(.visible) != occluded { return }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        struct WindowDidNotReachVisibility: Error, CustomStringConvertible {
            let description: String
        }
        throw WindowDidNotReachVisibility(description: "WindowServer did not report the expected occlusion state (isVisible=\(window.isVisible), occlusionState=\(window.occlusionState.rawValue), expectedOccluded=\(occluded))")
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
        let before = try await sample(view).frames
        try await Task.sleep(for: .seconds(1))
        let after = try await sample(view).frames
        XCTAssertEqual(after, before)
    }

    @MainActor
    private func sample(_ view: WKWebView) async throws -> (frames: Int, sleepers: Int, positions: String, renderer: String) {
        // Keep the bridge result a string and report the WebKit error at the
        // sampling boundary, including when the page failed to boot.
        let result: String = try await withCheckedThrowingContinuation { continuation in
            view.evaluateJavaScript("JSON.stringify(window.fixtureSample())") { value, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: value as? String ?? "")
                }
            }
        }
        let values = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])
        return (try XCTUnwrap(values["frames"] as? Int), try XCTUnwrap(values["sleepers"] as? Int),
                try XCTUnwrap(values["positions"] as? String), try XCTUnwrap(values["renderer"] as? String))
    }

    @MainActor
    private func measure(_ view: WKWebView, window: NSWindow, app: NSApplication,
                         excluding preexisting: Set<Int32>) async throws
        -> (frames: Int, seconds: Double, cpu: Double, changedSamples: Int) {
        let first = try await sample(view)
        let startCPU = cpuTimes().filter { !preexisting.contains($0.key) }
        XCTAssertTrue(startCPU.keys.contains { $0 != getpid() }, "Include the fixture's WebKit processes")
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
        let endCPU = cpuTimes().filter { !preexisting.contains($0.key) }
        let cpuSeconds = endCPU.reduce(0.0) { total, entry in
            total + max(0, entry.value - (startCPU[entry.key] ?? 0))
        }
        return (previous.frames - first.frames, elapsed, 100 * cpuSeconds / elapsed, changedSamples)
    }

    // WebKit helpers are launchd services, so host-only CPU would miss the
    // renderer. This probe runs in a dedicated CI login without other WK views.
    private func cpuTimes() -> [Int32: Double] {
        let byteCapacity = Int(proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0))
        var processes = [pid_t](repeating: 0, count: max(0, byteCapacity / MemoryLayout<pid_t>.stride + 128))
        let count = processes.withUnsafeMutableBytes { buffer in
            Int(proc_listpids(UInt32(PROC_ALL_PIDS), 0, buffer.baseAddress, Int32(buffer.count)))
                / MemoryLayout<pid_t>.stride
        }
        let webKitPIDs = processes.prefix(max(0, count)).filter { pid in
            guard pid > 0 else { return false }
            var name = [CChar](repeating: 0, count: 64)
            let length = name.withUnsafeMutableBufferPointer { buffer in
                proc_name(pid, buffer.baseAddress, UInt32(buffer.count))
            }
            return length > 0 && String(cString: name).hasPrefix("com.apple.WebKit.")
        }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let secondsPerTick = Double(timebase.numer) / Double(timebase.denom) / 1e9
        var times: [Int32: Double] = [:]
        for pid in webKitPIDs + [getpid()] {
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
        return times
    }
}

@MainActor
private final class FixtureNavigation: NSObject, WKNavigationDelegate {
    let coordinator: BlobWorldView.Coordinator
    let loaded: XCTestExpectation

    init(coordinator: BlobWorldView.Coordinator, loaded: XCTestExpectation) {
        self.coordinator = coordinator
        self.loaded = loaded
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        coordinator.webView(webView, didFinish: navigation)
        loaded.fulfill()
    }
}
