import Foundation
import ClaudeVisualizerCore

// Round 2 (owner, 2026-10-01), Blob World: the 100 celebration counts the TOTAL
// of shapes, crowded worlds shrink to fit, Blob World detaches into its own
// resizable window (#25), and "Hide names" sits next to "Hide idle" (#24). The
// scene's own behaviour is locked by the Node suite (Tests/BlobWorldWeb/
// round2.test.js); these checks lock the app side and the wiring between them.

private func blobRound2Expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func blobRound2Source(_ relative: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? sourceText(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}

private let blobRound2Views = "visualizer/visualizer/ClaudeVisualizer/Views/"

private func testBlobWorldHideNamesIsARememberedSwitchCarriedToTheScene() {
    let expect = blobRound2Expect
    expect(BlobWorldRuntimePolicy.hideNamesDefaultsKey == "blobWorldHideNames",
           "Hide names has its own remembered key")
    expect(!BlobWorldRuntimePolicy.hideNamesByDefault, "names show until the owner hides them")
    expect(BlobWorldRuntimePolicy.pageURL(compact: true, awakeOnly: true, hideNames: true).absoluteString
            == "http://127.0.0.1:7777/?compact=1&awake=1&names=0",
           "the pane URL carries Hide names as names=0")
    expect(BlobWorldRuntimePolicy.pageURL(compact: false, awakeOnly: false, hideNames: true).absoluteString
            == "http://127.0.0.1:7777/?names=0",
           "the full page URL carries Hide names on its own")
    expect(BlobWorldRuntimePolicy.pageURL(compact: true, awakeOnly: true).absoluteString
            == "http://127.0.0.1:7777/?compact=1&awake=1",
           "names on leaves the existing URL unchanged")

    // The same pair of controls, next to each other, on every in-app surface.
    let toggles = blobRound2Source(blobRound2Views + "BlobWorldWindowView.swift")
    let pair = toggles.components(separatedBy: "struct BlobWorldDisplayToggles").dropFirst().first?
        .components(separatedBy: "struct BlobWorldDetachedContent").first ?? ""
    let idleAt = pair.range(of: "awakeOnly ? \"Show idle\" : \"Hide idle\"")?.lowerBound
    let namesAt = pair.range(of: "hideNames ? \"Show names\" : \"Hide names\"")?.lowerBound
    expect(idleAt != nil && namesAt != nil && idleAt! < namesAt!,
           "Hide names sits right after Hide idle in the one shared control pair")
    let storage = "@AppStorage(BlobWorldRuntimePolicy.hideNamesDefaultsKey) private var"
    let pane = blobRound2Source(blobRound2Views + "DetailWindowView.swift")
    let page = blobRound2Source(blobRound2Views + "BlobWorldView.swift")
    for (name, text, variable) in [("dashboard pane", pane, "blobWorldHideNames"),
                                   ("full page", page, "hideNames"),
                                   ("detached window", toggles, "hideNames")] {
        expect(text.contains("\(storage) \(variable) = BlobWorldRuntimePolicy.hideNamesByDefault"),
               "the \(name) remembers Hide names through the shared key")
        expect(text.contains("BlobWorldDisplayToggles(")
                && (text.contains("hideNames: \(variable)") || text.contains("hideNames: $\(variable)")),
               "the \(name) shows the shared Hide idle / Hide names pair and passes the switch on")
    }
    expect(!page.contains("? \"Show names\" : \"Hide names\"") && !pane.contains("? \"Show names\" : \"Hide names\""),
           "no surface keeps its own copy of the Hide names button")
}

private func testBlobWorldDetachesIntoItsOwnResizableWindow() {
    let expect = blobRound2Expect
    expect(BlobWorldRuntimePolicy.windowID == "blob-world", "the window has a stable scene id")
    expect(BlobWorldRuntimePolicy.windowPageURL(awakeOnly: true, hideNames: false).absoluteString
            == "http://127.0.0.1:7777/?compact=auto&awake=1",
           "the window lets the scene pick compact or desktop metrics from its own size")
    expect(BlobWorldRuntimePolicy.windowPageURL(awakeOnly: false, hideNames: true).absoluteString
            == "http://127.0.0.1:7777/?compact=auto&names=0",
           "the window carries Hide names too")
    expect(BlobWorldRuntimePolicy.windowMinimumSize.width < BlobWorldRuntimePolicy.windowDefaultSize.width
            && BlobWorldRuntimePolicy.windowMinimumSize.height < BlobWorldRuntimePolicy.windowDefaultSize.height,
           "the window can shrink below its opening size")

    let app = blobRound2Source("visualizer/visualizer/ClaudeVisualizer/App.swift")
    let scene = app.components(separatedBy: "Window(\"Blob World\", id: BlobWorldRuntimePolicy.windowID)")
        .dropFirst().first ?? ""
    expect(!scene.isEmpty, "the app declares a Blob World window scene")
    expect(scene.contains("BlobWorldWindowView(services: services)"), "the window shows the live scene")
    expect(scene.contains(".windowResizability(.contentMinSize)"),
           "the window is resizable (not pinned to its content size like the dashboard)")
    expect(scene.contains("setBlobWorldWindowOpen(true)") && scene.contains("setBlobWorldWindowOpen(false)")
            && app.contains("detailWindowIsOpen: detailWindowIsOpen || blobWorldWindowIsOpen"),
           "while it is open the app behaves like a normal windowed app (Dock, ⌘-Tab)")

    let window = blobRound2Source(blobRound2Views + "BlobWorldWindowView.swift")
    let root = window.components(separatedBy: "struct BlobWorldWindowView: View").dropFirst().first ?? ""
    expect(root.contains("adaptiveLayout: true"), "the window asks for the adaptive layout")
    expect(root.contains("windowState.isDetached = true") && root.contains("windowState.isDetached = false"),
           "only the window itself marks Blob World detached")
    expect(root.contains("dismissWindow(id: BlobWorldRuntimePolicy.windowID)"), "Reattach closes the window")

    // One live scene at a time: while detached the pane shows a note, never a
    // second web view.
    let pane = blobRound2Source(blobRound2Views + "DetailWindowView.swift")
    let section = pane.components(separatedBy: "private var blobWorldSection: some View").dropFirst().first?
        .components(separatedBy: "private var blobWorldContent: some View").first ?? ""
    let placeholderAt = section.range(of: "if showBlobWorldSection && blobWorldWindow.isDetached {")?.lowerBound
    let liveAt = section.range(of: "blobWorldContent")?.lowerBound
    expect(placeholderAt != nil && liveAt != nil && placeholderAt! < liveAt!,
           "the detached state is checked before the pane would build its own scene")
    expect(section.contains("BlobWorldDetachedPlaceholder(") && section.contains("openWindow(id: BlobWorldRuntimePolicy.windowID)"),
           "the pane offers Show window / Reattach while detached, and an Own window button otherwise")
    expect(pane.contains("if detached { showFullBlobWorld = false }"),
           "detaching leaves the full-size page so two scenes never run")
    let page = blobRound2Source(blobRound2Views + "BlobWorldView.swift")
    expect(page.contains("private static let sharedDataStore = WKWebsiteDataStore.nonPersistent()")
            && page.contains("configuration.websiteDataStore = Self.sharedDataStore"),
           "every Blob World view shares one in-memory store, so a detach or reload does not replay the celebration")
}

private func testBlobWorldCelebrationCountsTheWholeWorld() {
    let expect = blobRound2Expect
    let scene = blobRound2Source("visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js")
    let layout = blobRound2Source("visualizer/visualizer/BlobWorldWeb/scenes/layout.js")
    expect(scene.contains("const total = totalShapeCount(layout);")
            && scene.contains("milestoneStep(total, this.milestoneCelebrated)"),
           "the celebration reads the total of every shape in the window")
    expect(!scene.contains("p.liveCount < 100") && !scene.contains("blobworld-100:${p.provider}"),
           "no single session lane can trigger it any more")
    expect(layout.contains("export const MILESTONE_TOTAL = 100;"), "the trigger is 100 shapes")
    let dashboard = blobRound2Source("dashboard/index.html")
    let awake = dashboard.range(of: "id=\"blobWorldAwake\"")?.lowerBound
    let names = dashboard.range(of: "id=\"blobWorldNames\"")?.lowerBound
    expect(awake != nil && names != nil && awake! < names!,
           "the web dashboard's Blob World bar has Hide names right after Hide sleepers")
}

func runBlobWorldRound2Tests() {
    testBlobWorldHideNamesIsARememberedSwitchCarriedToTheScene()
    testBlobWorldDetachesIntoItsOwnResizableWindow()
    testBlobWorldCelebrationCountsTheWholeWorld()
}
