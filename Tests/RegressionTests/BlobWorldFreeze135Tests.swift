import Foundation
import ClaudeVisualizerCore

// Issue #135: in 1.5.20 a visible Blob World window froze until it was
// clicked. Once the page's frame loop sleeps (#127) and the app's windows stop
// changing, WebKit treats an unfocused page as visually idle: its DOM timers
// are throttled and its Web Content process may nap, so the page's 1.5 s
// /state poll could not deliver a change until a click made the window active.
// The app now tells the page to fetch whenever it publishes a Blob World
// change. The page side (working blobs keep the loop awake, the fetch on the
// host signal) is counted frame by frame in Tests/BlobWorldWeb/freeze-135.test.js.

private func freezeExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: Blob World freeze (#135): \(message)\n", stderr)
        exit(1)
    }
}

private func testFreeze135HostSignalRule() {
    freezeExpect(BlobWorldRuntimePolicy.hostSignalsStateChange(windowVisible: true, windowOccluded: false, viewHidden: false),
                 "a visible window is told, focused or not (the rule never reads key or active state)")
    freezeExpect(!BlobWorldRuntimePolicy.hostSignalsStateChange(windowVisible: true, windowOccluded: true, viewHidden: false),
                 "a fully covered window is not woken for a fetch")
    freezeExpect(!BlobWorldRuntimePolicy.hostSignalsStateChange(windowVisible: false, windowOccluded: false, viewHidden: false),
                 "a closed or minimised window is not woken")
    freezeExpect(!BlobWorldRuntimePolicy.hostSignalsStateChange(windowVisible: true, windowOccluded: false, viewHidden: true),
                 "a hidden view (collapsed pane) is not woken")
    freezeExpect(BlobWorldRuntimePolicy.hostStateChangedEvent == "blob-world-state",
                 "the page listens for blob-world-state (lifecycle.js HOST_STATE_CHANGED_EVENT)")
    freezeExpect(BlobWorldRuntimePolicy.hostStateChangedScript == "window.dispatchEvent(new Event('blob-world-state'))",
                 "the host dispatches the page event")
}

private func testFreeze135AppIsWired() {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func source(_ path: String) -> String {
        (try? sourceText(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
    }

    let view = source("visualizer/visualizer/ClaudeVisualizer/Views/BlobWorldView.swift")
    freezeExpect(view.contains("name: BlobWorldRuntimePolicy.stateChangedNotification,"),
                 "the Blob World web view's coordinator observes the state notification")
    if let signal = view.range(of: "func signalStateChanged() {"),
       let rule = view.range(of: "BlobWorldRuntimePolicy.hostSignalsStateChange(", range: signal.upperBound..<view.endIndex),
       let occlusion = view.range(of: "occlusionState.contains(.visible)", range: signal.upperBound..<view.endIndex),
       let script = view.range(of: "evaluateJavaScript(BlobWorldRuntimePolicy.hostStateChangedScript", range: signal.upperBound..<view.endIndex) {
        freezeExpect(rule.lowerBound < script.lowerBound && occlusion.lowerBound < script.lowerBound,
                     "the coordinator checks visibility and occlusion before it signals")
        let body = view[signal.upperBound..<script.lowerBound]
        freezeExpect(!body.contains("isKeyWindow") && !body.contains("isActive") && !body.contains("isMainWindow"),
                     "an unfocused window is signalled like a focused one")
    } else {
        freezeExpect(false, "the coordinator signals the page through the shared rule")
    }

    let exporter = source("visualizer/visualizer/ClaudeVisualizer/Services/ExternalStateExporter.swift")
    if let write = exporter.range(of: "try? SecureAtomicFileWriter.write(namedData, to: blobWorldOutputURL)"),
       let post = exporter.range(of: "NotificationCenter.default.post(name: BlobWorldRuntimePolicy.stateChangedNotification, object: nil)") {
        freezeExpect(write.lowerBound < post.lowerBound, "the exporter posts after Blob World's snapshot is written")
    } else {
        freezeExpect(false, "the exporter posts the Blob World state notification")
    }

    let services = source("visualizer/visualizer/ClaudeVisualizer/Services/ExternalServices.swift")
    if let push = services.range(of: "private func pushPeerBlobFeedToServer() {"),
       let post = services.range(of: "defer { NotificationCenter.default.post(name: BlobWorldRuntimePolicy.stateChangedNotification, object: nil) }",
                                 range: push.upperBound..<services.endIndex),
       let clear = services.range(of: "blobWorldScene.clearPeerFeed()", range: push.upperBound..<services.endIndex) {
        freezeExpect(post.lowerBound < clear.lowerBound, "every peer feed push (set or clear) posts the notification")
    } else {
        freezeExpect(false, "the peer feed push posts the Blob World state notification")
    }
}

func runBlobWorldFreeze135Tests() {
    testFreeze135HostSignalRule()
    testFreeze135AppIsWired()
    print("Blob World freeze (#135) checks passed")
}
