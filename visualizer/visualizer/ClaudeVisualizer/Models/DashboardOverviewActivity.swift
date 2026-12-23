import Foundation
import ClaudeVisualizerCore

/// App-only, display-only projection. Callers supply PeerStateClient.visibleSessions,
/// never its retained snapshot. Counts and both density modes share these entries.
struct DashboardOverviewActivity {
    struct ID: Hashable {
        let machine: String
        let session: String
    }

    struct Entry: Identifiable {
        let id: ID
        let name: String
        let machineLabel: String?
        let hasActiveWork: Bool
        let availabilityLabel: String
        let activeAgents: Int
        let taskStartedAt: Date?
        let agentsStartedAt: Date?
        let localSession: ClaudeSession?
        let hasExactT3Title: Bool
    }

    static let panelRowCap = 5
    let entries: [Entry]
    /// The wire has no complete-child-coverage marker. Even an empty decoded
    /// list may have lost children upstream; remote totals are always reported
    /// lower bounds, not an assertion of an exact machine-wide zero.
    /// Local sources without operational authority are incomplete as well.
    let hasReportedAgentCoverage: Bool
    var tasks: [Entry] { entries.filter(\.hasActiveWork) }
    var agentBranches: [Entry] { entries.filter { $0.activeAgents > 0 } }
    var activeAgentCount: Int { entries.reduce(0) { $0 + $1.activeAgents } }
    var taskRows: [Entry] { Array(tasks.prefix(Self.panelRowCap)) }
    var agentRows: [Entry] { Array(agentBranches.prefix(Self.panelRowCap)) }
    var agentCountText: String {
        hasReportedAgentCoverage
            ? Self.format("%@ known", VisualizerLocalization.argument(activeAgentCount))
            : "\(activeAgentCount)"
    }
    func summary(alertCount: Int) -> String {
        let key: String
        switch (activeAgentCount == 1, alertCount == 1) {
        case (true, true): key = "%@ tasks · %@ agent · %@ local alert"
        case (true, false): key = "%@ tasks · %@ agent · %@ local alerts"
        case (false, true): key = "%@ tasks · %@ agents · %@ local alert"
        case (false, false): key = "%@ tasks · %@ agents · %@ local alerts"
        }
        return Self.format(key, VisualizerLocalization.argument(tasks.count), agentCountText,
                           VisualizerLocalization.argument(alertCount))
    }

    static func alertLabel(count: Int) -> String {
        text(count == 1 ? "Alert · this Mac" : "Alerts · this Mac")
    }

    static var coverageText: String {
        text("Agent activity may be incomplete")
    }

    /// New overview copy belongs to the app resource bundle, not Core's bundle.
    static func text(_ key: String) -> String {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle.main
        #endif
        return String(localized: String.LocalizationValue(key), bundle: bundle)
    }

    static func format(_ key: String, _ arguments: String...) -> String {
        String(format: text(key), locale: Locale.current, arguments: arguments)
    }

    /// #94: one machine read besides the first, with its own identity (keys
    /// its entries apart from every other machine's) and machine tag.
    struct PeerMachine {
        let identity: String
        let label: String
        let sessions: [PeerSession]
    }

    init(local: [ClaudeSession], visiblePeerSessions: [PeerSession], peerIdentity: String, peerLabel: String,
         additionalPeers: [PeerMachine] = []) {
        var seen = Set<ID>()
        var result: [Entry] = []
        var hasIncompleteLocal = false
        for session in local where session.isAlive && session.endedAt == nil {
            let id = ID(machine: "local", session: session.id)
            guard seen.insert(id).inserted else { continue }
            let authoritative = session.hasAuthoritativeOperationalStatus
            hasIncompleteLocal = hasIncompleteLocal || !authoritative
            let children = authoritative ? session.subagents.filter { $0.isActive && !$0.didComplete } : []
            // Preserve the local branch-work predicate, including async workloads.
            var live = session
            live.subagents = authoritative ? session.subagents.filter { !$0.didComplete } : []
            if !authoritative { live.currentTaskIsActive = false }
            let name = Self.name(session.displayName, id: session.id, metadata: session.hermesConversation)
            // This is a display-only copy. Keep the existing local row renderer's
            // clocks/colors, but give it the same distinct name as the plan.
            live.displayNameOverride = name
            result.append(Entry(id: id, name: name, machineLabel: nil,
                hasActiveWork: live.hasActiveWork, availabilityLabel: live.liveSnapshot.availabilityLabel, activeAgents: children.count,
                taskStartedAt: live.runTimerStart,
                agentsStartedAt: children.compactMap(\.startDate).min(), localSession: live, hasExactT3Title: session.t3Title != nil))
        }
        var hasPeer = false
        // The first machine, then each other machine read here (#94), each
        // keyed by its own identity so their rows never merge or collide.
        let machines = [PeerMachine(identity: peerIdentity, label: peerLabel, sessions: visiblePeerSessions)] + additionalPeers
        var peerStarted: [ID: Date?] = [:]
        for machine in machines {
            for session in machine.sessions where !session.isDead && session.timestamps?.endedAt == nil && session.timestamps?.diedAt == nil {
                let id = ID(machine: "peer:" + machine.identity, session: session.id)
                if peerStarted[id] == nil { peerStarted[id] = session.timestamps?.startedAt }
                guard seen.insert(id).inserted else { continue }
                hasPeer = true
                let availability = PeerRules.operationalAvailability(session)
                let count = availability == .unavailable ? 0 : (session.children ?? []).filter(\.isWorking).count
                // Background shells or monitors alone keep the badge but are
                // no task, as on local rows (#42).
                let working = PeerRules.hasActiveWork(session)
                result.append(Entry(id: id, name: Self.name(session.name, id: session.id,
                    metadata: session.hermesConversation), machineLabel: machine.label,
                    hasActiveWork: working, availabilityLabel: session.liveSnapshot.availabilityLabel, activeAgents: count,
                    // Never substitute session start or retained context for activity.
                    taskStartedAt: working ? session.runTimerStart : nil, agentsStartedAt: nil, localSession: nil,
                    hasExactT3Title: session.hasExactT3Title))
            }
        }
        entries = Self.disambiguatePeers(result, peerStarted: peerStarted)
        hasReportedAgentCoverage = hasPeer || hasIncompleteLocal
    }

    private static func name(_ title: String, id: String, metadata: HermesConversationMetadata?) -> String {
        guard let metadata, metadata.kind != .placeholder else { return title }
        return metadata.rowName
    }

    /// Readable, collision-free names per machine: rows sharing one name get
    /// "name 2", "name 3". The scanner usually numbers local rows already;
    /// already-distinct names pass through unchanged, so this only catches
    /// collisions the scanner did not number (and every peer collision).
    private static func disambiguatePeers(_ entries: [Entry], peerStarted: [ID: Date?]) -> [Entry] {
        func startedAt(_ entry: Entry) -> Date? {
            if let local = entry.localSession { return local.startedAt }
            return peerStarted[entry.id] ?? nil
        }
        var labels: [String: String] = [:]
        for machine in Set(entries.map(\.id.machine)) {
            let group = entries.filter { $0.id.machine == machine && !$0.hasExactT3Title }
            labels.merge(SessionLabelDisambiguator.labels(group.map {
                .init(key: $0.id.machine + "\u{1F}" + $0.id.session, label: $0.name, startedAt: startedAt($0))
            }), uniquingKeysWith: { first, _ in first })
        }
        return entries.map { entry in
            guard let label = labels[entry.id.machine + "\u{1F}" + entry.id.session], label != entry.name else { return entry }
            var local = entry.localSession
            local?.displayNameOverride = label
            return Entry(id: entry.id, name: label, machineLabel: entry.machineLabel, hasActiveWork: entry.hasActiveWork, availabilityLabel: entry.availabilityLabel,
                         activeAgents: entry.activeAgents, taskStartedAt: entry.taskStartedAt,
                         agentsStartedAt: entry.agentsStartedAt, localSession: local, hasExactT3Title: entry.hasExactT3Title)
        }
    }
}
