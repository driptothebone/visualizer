import ClaudeVisualizerCore
import Foundation

private func labelExpect(_ value: @autoclosure () -> Bool, _ message: String) {
    guard value() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
}

/// Every provider's duplicate names become "name", "name 2", "name 3" — never
/// an opaque hash Blob World truncates to "#e2022ea2 S…".
func runSessionLabelDisambiguatorTests() {
    let t0 = Date(timeIntervalSince1970: 1_790_000_000)
    // Two Claude Code sessions in one folder, two Codex sessions, one unique.
    let items: [SessionLabelDisambiguator.Item] = [
        .init(key: "claude:b", label: "visualizer", startedAt: t0.addingTimeInterval(60)),
        .init(key: "claude:a", label: "visualizer", startedAt: t0),
        .init(key: "codex:x", label: "gamma", startedAt: t0),
        .init(key: "codex:y", label: "Gamma ", startedAt: t0.addingTimeInterval(5)),
        .init(key: "hermes:z", label: "Epsilon · plan", startedAt: nil),
    ]
    let labels = SessionLabelDisambiguator.labels(items)
    labelExpect(labels["claude:a"] == "visualizer" && labels["claude:b"] == "visualizer 2",
                "the earliest session keeps the plain name; later same-name sessions get an ordinal")
    labelExpect(labels["codex:x"] == "gamma" && labels["codex:y"] == "Gamma  2",
                "collision detection ignores case and surrounding whitespace")
    labelExpect(labels["hermes:z"] == "Epsilon · plan", "unique names are untouched")
    labelExpect(!labels.values.contains { $0.contains("#") }, "no hash appears in any label")
    // Stable: input order does not change the assignment.
    labelExpect(SessionLabelDisambiguator.labels(items.reversed()) == labels, "assignment is order-independent")
    // Missing start times fall back to key order deterministically.
    let undated = SessionLabelDisambiguator.ordinals([
        .init(key: "k2", label: "Same"), .init(key: "k1", label: "Same"), .init(key: "k3", label: "Same"),
    ])
    labelExpect(undated == ["k2": 2, "k3": 3], "undated collisions order by key")
    labelExpect(SessionLabelDisambiguator.ordinals([]).isEmpty, "empty input yields nothing")

    // #178: one machine's rows across tools, as the scanner and the Linux
    // collector number them. Exact T3 titles neither get nor cause a number.
    let live = SessionLabelDisambiguator.liveRowOrdinals([
        .init(provider: "claude", id: "same", name: "visualizer", keepsExactName: false, startedAt: t0.addingTimeInterval(9)),
        .init(provider: "codex", id: "same", name: "visualizer", keepsExactName: false, startedAt: t0.addingTimeInterval(5)),
        .init(provider: "opencode", id: "t3", name: "visualizer", keepsExactName: true, startedAt: t0),
    ])
    labelExpect(live == [SessionLabelDisambiguator.liveRowKey(provider: "claude", id: "same"): 2],
                "the later row of any tool is numbered, ids are per tool, a T3 title takes no part: \(live)")

    // Peer Blob World feed numbers same-name rows from the other Mac.
    let state = try! JSONDecoder().decode(PeerState.self, from: Data("""
    {"schemaVersion":1,"machineName":"Desk","sessions":[
      {"id":"p1","provider":"claude","displayName":"visualizer","status":"working","operationalState":"working"},
      {"id":"p2","provider":"claude","displayName":"visualizer","status":"working","operationalState":"working"}
    ]}
    """.utf8))
    let names = PeerBlobFeed.sessions(from: state).compactMap(\.displayName).sorted()
    labelExpect(names == ["visualizer", "visualizer 2"], "peer Blob World rows with one name are numbered: \(names)")
}
