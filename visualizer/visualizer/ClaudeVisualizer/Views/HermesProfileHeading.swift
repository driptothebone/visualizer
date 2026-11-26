import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

/// The same explicit metadata drives local and remote profile grouping. Labels,
/// CWD and row ordering never stand in for identity; row IDs stay unchanged.
enum HermesProfilePresentation {
    private static func ordered<Row>(_ rows: [Row], snapshot: (Row) -> LiveSessionSnapshot.Row) -> [Row] {
        let indexed = Dictionary(rows.map { (snapshot($0).provider + ":" + snapshot($0).id, $0) }, uniquingKeysWith: { a, _ in a })
        return LiveSessionSnapshot(rows: rows.map(snapshot)).orderedRows.compactMap { indexed[$0.provider + ":" + $0.id] }
    }
    struct Heading {
        let profileID: String
        let title: String
        let count: Int
        let unresolvedCount: Int
    }

    struct Section<Row>: Identifiable {
        let id: String
        let rows: [Row]
        let heading: Heading?
        let aggregate: Row?
    }

    struct Plan<Row> {
        let rows: [Row]
        let headings: [String: Heading]
        let sections: [Section<Row>]

        /// Provider counts describe top-level rows; expanded conversations are detail.
        var summaryRows: [Row] {
            sections.flatMap { section in
                section.aggregate.map { [$0] } ?? section.rows
            }
        }
    }

    static func plan(_ sessions: [ClaudeSession]) -> Plan<ClaudeSession> {
        makePlan(ordered(sessions, snapshot: \.liveSnapshot), metadata: { $0.provider == .hermes ? $0.hermesConversation : nil }, aggregate: aggregate)
    }

    static func plan(_ sessions: [PeerSession]) -> Plan<PeerSession> {
        makePlan(ordered(sessions, snapshot: \.liveSnapshot), metadata: { $0.provider == "hermes" ? $0.hermesConversation : nil }, aggregate: aggregate)
    }

    private static func makePlan<Row: Identifiable>(_ rows: [Row], metadata: (Row) -> HermesConversationMetadata?, aggregate: ([Row], Heading) -> Row?) -> Plan<Row> where Row.ID == String {
        let groups = HermesConversationMetadata.grouped(rows, metadata: metadata)
        var headings: [String: Heading] = [:]
        for group in groups {
            guard let scope = group.metadata, let first = group.rows.first else { continue }
            let kinds = group.rows.compactMap { metadata($0)?.kind }
            let conversations = kinds.filter { $0 == .conversation }.count
            let unresolved = kinds.filter { $0 == .unresolved }.count
            guard conversations + unresolved > 1 else { continue }
            headings[first.id] = Heading(profileID: scope.profileID, title: scope.profileLabel, count: conversations + unresolved, unresolvedCount: unresolved)
        }
        return Plan(rows: groups.flatMap { $0.rows }, headings: headings,
                    sections: groups.compactMap { group in
                        guard let first = group.rows.first else { return nil }
                        let heading = headings[first.id]
                        return Section(id: group.metadata?.profileID ?? first.id, rows: group.rows, heading: heading,
                                       aggregate: heading.flatMap { aggregate(group.rows, $0) })
                    })
    }

    static func aggregate(_ rows: [ClaudeSession], _ heading: Heading) -> ClaudeSession? {
        guard var result = rows.max(by: { ($0.liveSnapshot.contextFraction ?? -1) < ($1.liveSnapshot.contextFraction ?? -1) }) else { return nil }
        result.displayNameOverride = "\(heading.title) · \(heading.count)"
        result.isAlive = rows.contains { $0.isAlive }
        result.labelOrdinal = nil
        result.hermesConversation = nil
        result.currentTaskIsActive = rows.contains { $0.liveRosterStatus == "working" }
        result.hasAuthoritativeOperationalStatus = result.currentTaskIsActive || rows.allSatisfy(\.hasAuthoritativeOperationalStatus)
        result.lastEntryDate = rows.compactMap { $0.liveSnapshot.lastActivityAt }.max()
        result.currentTaskStart = rows.compactMap(\.runTimerStart).min()
        result.subagents = Dictionary(rows.flatMap(\.subagents).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }).values.sorted { $0.id < $1.id }
        result.hookBlocks = []
        result.cacheVelocity = 0
        result.hasAuthoritativeTimeline = false
        return result
    }

    static func aggregate(_ rows: [PeerSession], _ heading: Heading) -> PeerSession? {
        guard let context = rows.max(by: { ($0.contextFraction ?? -1) < ($1.contextFraction ?? -1) }) else { return nil }
        let working = rows.contains { PeerRules.operationalAvailability($0) == .working }
        let children = rows.flatMap { $0.children ?? [] }
        let childCount = children.filter(\.isWorking).count
        let status = working ? "working" : (rows.allSatisfy { $0.status == "available" } ? "available" : "unknown")
        return PeerSession(id: heading.profileID, provider: "hermes", displayName: "\(heading.title) · \(heading.count)",
                           status: status, operationalState: ExternalStateRules.operationalState(rosterStatus: status, activeChildAgentCount: childCount),
                           model: context.model, contextUsed: context.contextUsed, contextLimit: context.contextLimit,
                           contextCapacitySource: context.contextCapacitySource, contextFraction: context.contextFraction,
                           timestamps: .init(lastActiveAt: rows.compactMap { $0.timestamps?.lastActiveAt }.max(), currentTaskStartedAt: rows.compactMap(\.runTimerStart).min()),
                           children: children)
    }

    static func compactLabel(for session: ClaudeSession, in sessions: [ClaudeSession]) -> String {
        session.displayName
    }

    static func ordered(_ sessions: [ClaudeSession]) -> [ClaudeSession] { plan(sessions).rows }

    static func heading(for session: ClaudeSession, in sessions: [ClaudeSession]) -> Heading? {
        plan(sessions).headings[session.id]
    }
}

/// Per-profile disclosure state is an app setting, separate from row recency.
enum ProfileExpansionSettings {
    static func key(_ profileID: String) -> String { "hermesProfileExpanded." + profileID }
    static func toggle(_ profileID: String, defaults: UserDefaults) {
        let key = key(profileID)
        defaults.set(!defaults.bool(forKey: key), forKey: key)
    }
}

/// The aggregate uses exactly the normal row renderer supplied by its surface.
/// No separate title typography, group border, padding or extra header height.
struct HermesProfileSection<Summary: View, Content: View>: View {
    let heading: HermesProfilePresentation.Heading?
    @ViewBuilder let summary: (Bool) -> Summary
    @ViewBuilder let content: () -> Content
    @AppStorage private var expanded: Bool

    init(heading: HermesProfilePresentation.Heading?, @ViewBuilder summary: @escaping (Bool) -> Summary,
         @ViewBuilder content: @escaping () -> Content) {
        self.heading = heading; self.summary = summary; self.content = content
        _expanded = AppStorage(wrappedValue: false, ProfileExpansionSettings.key(heading?.profileID ?? "none"))
    }

    var body: some View {
        VStack(spacing: 0) {
            if let heading {
                HermesProfileHeading(heading: heading, expanded: expanded, toggle: { expanded.toggle() }) {
                    summary(expanded)
                }
                if expanded { content().padding(.leading, 14) }
            } else {
                content()
            }
        }
    }
}

struct HermesProfileHeading<Summary: View>: View {
    let heading: HermesProfilePresentation.Heading
    let expanded: Bool
    let toggle: () -> Void
    @ViewBuilder let summary: () -> Summary

    var body: some View {
        Button(action: toggle) { summary().allowsHitTesting(false).contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(expanded ? "Collapse" : "Expand") \(heading.title) · \(heading.count) conversations")
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
    }
}
