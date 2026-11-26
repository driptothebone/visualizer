import ClaudeVisualizerCore
import Foundation

private func conversationExpect(_ value: @autoclosure () -> Bool, _ message: String) {
    guard value() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
}


func runHermesLiveRosterTests() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func records(_ raw: [[String: Any]]) -> [HermesSessionRules.SessionRecord] {
        HermesSessionRules.decodeSQLiteSessionRows(try! JSONSerialization.data(withJSONObject: raw), fallbackProfileName: "delta")!
    }
    func row(_ id: String, age: Double, startAge: Double? = nil, endAge: Double? = nil,
             parent: String? = nil, source: String = "cli", working: Bool = false) -> [String: Any] {
        var raw: [String: Any] = ["id": id, "inputTokens": 1, "title": "Private title canary", "source": source,
            "startedAt": now.timeIntervalSince1970 - (startAge ?? age),
            "lastActivityAt": now.timeIntervalSince1970 - age]
        if let endAge { raw["endedAt"] = now.timeIntervalSince1970 - endAge }
        if let parent { raw["parentSessionID"] = parent }
        if working { raw["activityDescription"] = "working" }
        return raw
    }
    func rows(_ raw: [[String: Any]], routed: Set<String> = [], gateway: Bool = true,
              at: Date? = nil) -> [HermesSessionRules.ProfileRow] {
        HermesSessionRules.profileRows(profileName: "delta", gatewayRunning: gateway,
            sessions: records(raw), now: at ?? now, trackedProfiles: ["delta"], routedSessionIDs: routed)
    }
    for gateway in [true, false] {
        conversationExpect(rows([], gateway: gateway).isEmpty,
            "an empty or unreadable profile never creates a row, regardless of gateway state")
    }
    let profiles = Set((1...10).map { "profile-\($0)" })
    let roster = profiles.sorted().flatMap { name in
        let raw = ["profile-1", "profile-2", "profile-3"].contains(name)
            ? [row("live-" + name, age: 60, working: name == "profile-1")] : []
        let decoded = HermesSessionRules.decodeSQLiteSessionRows(
            try! JSONSerialization.data(withJSONObject: raw), fallbackProfileName: name)!
        return HermesSessionRules.profileRows(profileName: name, gatewayRunning: true,
            sessions: decoded, now: now, trackedProfiles: profiles)
    }
    let statuses = roster.map { $0.status == .working ? "working" : "available" }
    let counts = ExternalStateRules.counts(for: statuses)
    conversationExpect(roster.count == 3 && counts.total == 3 && counts.active == 1 && counts.available == 2,
        "ten profiles with three live conversations yield exactly three rows and three counted sessions")
    conversationExpect(SessionAvailabilityRules.providerSummary(ready: counts.available, working: counts.active)
        == "2 ready · 1 working", "Hermes heading uses the live publication's working/available split")
    let old = row("old", age: 100_000)
    let hidden = rows([old])
    conversationExpect(hidden.isEmpty, "old unclosed sessions produce no profile placeholder")
    conversationExpect(rows([old], routed: ["old"])[0].sessionID == "old", "quiet routed gateway session stays live")
    conversationExpect(rows([old], routed: ["old"], gateway: false).isEmpty,
        "routing alone without a running gateway cannot resurrect an old session")
    conversationExpect(rows([row("recent", age: 3599)], gateway: false)[0].sessionID == "recent",
        "CLI activity within one hour remains live without a gateway")
    conversationExpect(rows([row("stale", age: 3601)]).isEmpty, "unclosed CLI older than one hour is hidden")
    let ended = row("worker", age: 10, endAge: 119)
    conversationExpect(rows([ended], gateway: false)[0].status == .idle && rows([ended])[0].sessionID == "worker",
        "ended worker is idle during its two-minute grace, even without a gateway")
    conversationExpect(rows([ended], routed: ["worker"], at: now.addingTimeInterval(2)).isEmpty,
        "ended worker leaves after grace even if routing still references it")
    let child = row("child", age: 1, parent: "old", source: "subagent", working: true)
    conversationExpect(rows([old, child])[0].sessionID == "old", "working descendant keeps its old open parent live")
    let continued = row("continued", age: 100_000, startAge: 99_999, parent: "old")
    conversationExpect(rows([old, continued], routed: ["old"])[0].sessionID == "continued",
        "routing can match any continuation segment in the lineage")
    let one = rows([row("one", age: 1)])
    conversationExpect(one.map(\.displayName) == ["Delta"], "one live conversation uses the profile name without a number")
    let many = (1...5).map { row("root-\($0)", age: 1, startAge: Double(10_000 - $0 * 100)) }
    let numbered = rows(many.reversed() + [row("continuation", age: 1, startAge: 2, parent: "root-1")])
    conversationExpect(numbered.map(\.displayName) == (1...5).map { "Delta \($0)" }, "more than three sessions get unbounded one-based numbers")
    conversationExpect(numbered.map(\.logicalRootID) == (1...5).map { "root-\($0)" },
        "numbers sort by original root start, not current continuation, activity or input order")
    let ties = rows([row("z", age: 1), row("a", age: 1)])
    conversationExpect(ties.compactMap(\.sessionID) == ["a", "z"], "start-time ties use stable root IDs")
    conversationExpect(HermesSessionRules.routedSessionIDs(fromSQLiteJSON: Data(#"[{"sessionID":"a"},{"sessionID":"a"},{"sessionID":"b"}]"#.utf8)) == ["a", "b"], "routing decoder deduplicates every routing row")
    let localStatuses = ["working", "available", "dead", "dead"]
    let live = ExternalStateRules.liveRows(localStatuses, status: { $0 })
    let peers = localStatuses.enumerated().map { PeerSession(id: "row-\($0.offset)", status: $0.element, operationalState: $0.element == "working" ? "working" : "free") }
    let received = PeerRules.visibleSessions(peers)
    conversationExpect(live.count == received.count && ExternalStateRules.counts(for: live) == ExternalStateRules.counts(for: received.compactMap(\.status)),
        "sending and receiving roster/count paths share the live filter and exclude dead workers")
    let publication = ExternalStateRules.rosterForPublication(live: live)
    conversationExpect(!publication.sessions.contains("dead") && ExternalStateRules.counts(for: localStatuses).dead == 0,
        "dead roots are neither published nor counted")
    let scope = HermesConversationMetadata.make(machineID: "fixture", profileName: "delta", profileLabel: "Delta",
        kind: .conversation, ordinal: 5, title: "Private title canary")!
    let block = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(scope))
    let wire = try! JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "sessions": [
        ["id": HermesConversationRules.presentationID(machineID: "fixture", profileName: "delta", rootID: "root-5", segmentID: "root-5"),
         "provider": "hermes", "displayName": scope.rowName, "status": "available", "operationalState": "free", "hermesConversation": block]
    ]])
    for shareNames in [true, false] {
        let projected = try! NetworkStateProjection.encode(wire, keepDisplayNames: shareNames)
        let data = try! JSONSerialization.jsonObject(with: projected) as! [String: Any]
        let item = (data["sessions"] as! [[String: Any]])[0]
        let peer = try! JSONDecoder().decode(PeerSession.self, from: JSONSerialization.data(withJSONObject: item))
        let expected = shareNames ? "Delta 5" : "Hermes profile #" + scope.profileID.suffix(8) + " 5"
        conversationExpect(peer.name == expected && peer.hermesConversation?.ordinal == 5,
            "a filtered singleton keeps the sender's number on both privacy paths")
        conversationExpect(peer.hermesConversation?.title == (shareNames ? "Private title canary" : nil),
            "title is available only to name-sharing tooltips")
        conversationExpect(shareNames || !String(data: projected, encoding: .utf8)!.contains("Private title canary"),
            "privacy-off payload contains no title anywhere")
    }
    let legacy = try! JSONDecoder().decode(PeerSession.self, from: Data(#"{"id":"old-peer","provider":"hermes","displayName":"Legacy profile","status":"available"}"#.utf8))
    conversationExpect(legacy.name == "Legacy profile" && legacy.hermesConversation == nil, "older peer payload without new metadata still decodes")
    print("Hermes live roster, counts, numbering and privacy tests passed")
}


/// Optional metadata-only, read-only sanity input. Never reads message bodies.
private func hermesLiveSanityIfRequested() {
    guard let path = ProcessInfo.processInfo.environment["VISUALIZER_HERMES_LIVE_SANITY"] else { return }
    let data = try! Data(contentsOf: URL(fileURLWithPath: path))
    let profiles = try! JSONSerialization.jsonObject(with: data) as! [[String: Any]]
    for profile in profiles {
        let name = profile["profile"] as! String
        let records = HermesSessionRules.decodeSQLiteSessionRows(
            try! JSONSerialization.data(withJSONObject: profile["records"]!), fallbackProfileName: name)!
        let rows = HermesSessionRules.profileRows(profileName: name,
            gatewayRunning: profile["gatewayRunning"] as! Bool, sessions: records, now: Date(),
            trackedProfiles: [name], routedSessionIDs: Set(profile["routedIDs"] as! [String]))
        print("Live roster sanity: " + rows.map(\.displayName).joined(separator: ", "))
    }
}

func runHermesConcurrentConversationTests() {
    hermesLiveSanityIfRequested()
    runHermesLiveRosterTests()
    let now = Date(timeIntervalSince1970: 1_790_000_100)
    let data = try! JSONSerialization.data(withJSONObject: (1...3).map { index in
        ["id": "root-\(index)", "source": "telegram", "title": "Same title",
         "startedAt": 1_790_000_000.0, "lastActivityAt": 1_790_000_090.0,
         "contextWindowUsed": index * 1000, "model": "model-\(index)"] as [String: Any]
    })
    let records = HermesSessionRules.decodeSQLiteSessionRows(data, fallbackProfileName: "fixture-profile")!
    let rows = HermesSessionRules.profileRows(profileName: "fixture-profile", gatewayRunning: true,
                                               sessions: records, now: now, trackedProfiles: ["fixture-profile"])
    conversationExpect(rows.count == 3, "three independent roots must survive profile materialization (got \(rows.count))")
    conversationExpect(Set(rows.compactMap(\.sessionID)) == ["root-1", "root-2", "root-3"],
                       "root identity must not collapse identical titles")
    conversationExpect(Set(rows.compactMap(\.contextWindowUsed)) == [1000, 2000, 3000],
                       "each root preserves its own context observation")
    // Profile presentation is not capped at the three-root example. Shared
    // titles may not merge independent conversations.
    let crowdedData = try! JSONSerialization.data(withJSONObject: (1...10).map { index in
        ["id": "crowded-\(index)", "source": "telegram", "title": "Same title",
         "startedAt": 1_790_000_000.0, "lastActivityAt": 1_790_000_090.0,
         "contextWindowUsed": index * 500, "model": "model-\(index)"] as [String: Any]
    })
    let crowdedRecords = HermesSessionRules.decodeSQLiteSessionRows(crowdedData, fallbackProfileName: "fixture-profile")!
    let crowdedRows = HermesSessionRules.profileRows(profileName: "fixture-profile", gatewayRunning: true,
        sessions: crowdedRecords, now: now, trackedProfiles: ["fixture-profile"])
    conversationExpect(crowdedRows.count == 10 && Set(crowdedRows.compactMap(\.logicalRootID)).count == 10,
                       "ten roots survive duplicate titles without a display cap")
    let crowdedGroups = HermesConversationRules.resolve(profileName: "fixture-profile", records: crowdedRecords)
    let crowdedIDs = Set(crowdedGroups.map { $0.presentationID(machineID: "fixture-machine") })
    conversationExpect(crowdedIDs.count == 10 && Set(crowdedRows.compactMap(\.contextWindowUsed)).count == 10,
                       "a larger profile retains ten independent transport keys and context readings")
    conversationExpect(crowdedIDs == Set(HermesConversationRules.resolve(profileName: "fixture-profile", records: crowdedRecords.reversed())
        .map { $0.presentationID(machineID: "fixture-machine") }),
                       "restart/input order cannot replace any larger-profile conversation identity")
    let continuationData = try! JSONSerialization.data(withJSONObject: [
        ["id": "reset-a", "parentSessionID": "root-1", "source": "telegram", "startedAt": 1_790_000_020.0,
         "lastActivityAt": 1_790_000_095.0, "contextWindowUsed": 4000],
        ["id": "compressed-a", "parentSessionID": "reset-a", "source": "telegram", "startedAt": 1_790_000_030.0,
         "lastActivityAt": 1_790_000_099.0, "contextWindowUsed": 5000],
        ["id": "child-b", "parentSessionID": "root-2", "source": "subagent", "startedAt": 1_790_000_040.0],
        ["id": "grandchild-b", "parentSessionID": "child-b", "source": "subagent", "startedAt": 1_790_000_050.0]
    ])
    let continued = records + HermesSessionRules.decodeSQLiteSessionRows(continuationData, fallbackProfileName: "fixture-profile")!
    let groups = HermesConversationRules.resolve(profileName: "fixture-profile", records: continued)
    conversationExpect(groups.count == 3, "reset/compression segments must remain one logical root, not extra conversations")
    let a = groups.first { $0.rootID == "root-1" }!
    conversationExpect(a.current.id == "compressed-a" && a.segmentIDs == ["root-1", "reset-a", "compressed-a"],
                       "continuations retain their original identity and newest segment")
    let b = groups.first { $0.rootID == "root-2" }!
    conversationExpect(b.descendantIDs == ["child-b", "grandchild-b"] && a.descendantIDs.isEmpty,
                       "delegated child and grandchild belong only to root B")
    // Malformed or incomplete ancestry is unresolved, never guessed from
    // the shared title/profile or whichever row arrived first.
    let brokenData = try! JSONSerialization.data(withJSONObject: [
        ["id": "missing", "parentSessionID": "not-loaded", "source": "telegram", "startedAt": 100.0],
        ["id": "cycle-a", "parentSessionID": "cycle-b", "source": "telegram", "startedAt": 101.0],
        ["id": "cycle-b", "parentSessionID": "cycle-a", "source": "telegram", "startedAt": 102.0]
    ])
    let broken = HermesSessionRules.decodeSQLiteSessionRows(brokenData, fallbackProfileName: "fixture-profile")!
    conversationExpect(HermesConversationRules.resolve(profileName: "fixture-profile", records: broken).allSatisfy { !$0.isResolved },
                       "missing ancestors and cycles remain explicitly unresolved")
    let forward = groups.map { "\($0.rootID ?? "?"):\($0.current.id):\($0.descendantIDs.sorted())" }
    let backward = HermesConversationRules.resolve(profileName: "fixture-profile", records: continued.reversed())
        .map { "\($0.rootID ?? "?"):\($0.current.id):\($0.descendantIDs.sorted())" }
    conversationExpect(forward == backward, "reordering input cannot change roots/current segments/ownership")
    let duplicate = HermesConversationRules.resolve(profileName: "fixture-profile", records: records + [records[0]])
    conversationExpect(!duplicate.contains { $0.segmentIDs.contains(records[0].id) },
                       "conflicting/duplicate source IDs cannot silently choose a measurement")
    let continuedRows = HermesSessionRules.profileRows(profileName: "fixture-profile", gatewayRunning: true,
        sessions: continued, now: now, trackedProfiles: ["fixture-profile"])
    conversationExpect(continuedRows.count == 3 && continuedRows.contains { $0.sessionID == "compressed-a" && $0.contextWindowUsed == 5000 },
                       "actual row projection consumes the resolved current segment once")
    conversationExpect(HermesConversationRules.resolve(profileName: "another-profile", records: continued).isEmpty,
                       "same raw IDs never cross profile scope")
    conversationExpect(continuedRows.first { $0.sessionID == "compressed-a" }?.logicalRootID == "root-1",
                       "the actual scanner row carries the original stable root independently of its executing segment")
    let identity = a.presentationID(machineID: "fixture-machine-a")
    conversationExpect(identity != a.presentationID(machineID: "fixture-machine-b"), "machine identity scopes otherwise identical roots")
    let originalA = HermesConversationRules.resolve(profileName: "fixture-profile", records: records).first { $0.rootID == "root-1" }!
    conversationExpect(identity == originalA.presentationID(machineID: "fixture-machine-a"),
                       "continuation updates cannot replace the original root's presentation key")
    let renamedData = try! JSONSerialization.data(withJSONObject: [["id": "root-1", "source": "telegram",
        "title": "Completely changed", "startedAt": 1_790_000_000.0]])
    let renamed = HermesSessionRules.decodeSQLiteSessionRows(renamedData, fallbackProfileName: "fixture-profile")!
    conversationExpect(identity == HermesConversationRules.resolve(profileName: "fixture-profile", records: renamed)[0]
        .presentationID(machineID: "fixture-machine-a"), "title edits never replace identity")
    let otherProfile = HermesSessionRules.decodeSQLiteSessionRows(renamedData, fallbackProfileName: "different-profile")!
    conversationExpect(identity != HermesConversationRules.resolve(profileName: "different-profile", records: otherProfile)[0]
        .presentationID(machineID: "fixture-machine-a"), "profiles namespace identical raw IDs")
    let endedData = try! JSONSerialization.data(withJSONObject: [["id": "root-3", "source": "telegram",
        "startedAt": 1_790_000_000.0, "inputTokens": 1, "endedAt": 1_790_000_099.0]])
    let ended = HermesSessionRules.decodeSQLiteSessionRows(endedData, fallbackProfileName: "fixture-profile")!
    let afterEnd = HermesSessionRules.profileRows(profileName: "fixture-profile", gatewayRunning: true,
        sessions: Array(records.prefix(2)) + ended, now: now, trackedProfiles: ["fixture-profile"])
    conversationExpect(afterEnd.count == 3 && afterEnd.contains { $0.sessionID == "root-3" && $0.status == .idle },
                       "an ended independent root stays idle only during its two-minute grace")
    let unknownPeer = try! JSONDecoder().decode(PeerSession.self, from: Data(#"{"id":"retained-root","provider":"hermes","status":"unknown","operationalState":"unknown","contextUsed":1000}"#.utf8))
    conversationExpect(!PeerRules.isEngagedHermesProfile(unknownPeer),
                       "a retained context reading without operational authority cannot make a remote root in use")
    let groupWire: [String: Any] = ["id": "fixture-wire", "provider": "hermes",
        "hermesConversation": ["profileID": "hermes-profile-" + String(repeating: "a", count: 64),
                               "profileLabel": "Fixture", "kind": "conversation"]]
    let decodedGroup = try! JSONDecoder().decode(PeerSession.self,
        from: JSONSerialization.data(withJSONObject: groupWire))
    let keepsProfileBlock = Mirror(reflecting: decodedGroup).children.contains {
        $0.label == "hermesConversation" && !Mirror(reflecting: $0.value).children.isEmpty
    }
    conversationExpect(keepsProfileBlock,
                       "the actual peer decoder must retain an explicit opaque Hermes profile group")
    for badBlock in [
        ["profileID": "raw-backend-id", "profileLabel": "Fixture", "kind": "conversation"],
        ["profileID": "hermes-profile-" + String(repeating: "a", count: 64), "profileLabel": String(repeating: "x", count: 257), "kind": "conversation"],
        ["profileID": "hermes-profile-" + String(repeating: "a", count: 64), "profileLabel": "Fixture", "kind": "future-kind"]
    ] {
        var badWire = groupWire; badWire["hermesConversation"] = badBlock
        let retained = try! JSONDecoder().decode(PeerSession.self, from: JSONSerialization.data(withJSONObject: badWire))
        conversationExpect(retained.id == "fixture-wire" && retained.hermesConversation == nil,
                           "invalid/oversized/future grouping metadata loses only itself, never the root row")
    }
    let made = HermesConversationMetadata.make(machineID: "fixture-machine", profileName: "fixture-profile",
        profileLabel: "Fixture", kind: .conversation)
    conversationExpect(made?.profileID.hasPrefix("hermes-profile-") == true,
                       "production metadata construction yields an opaque machine/profile group")
    if let made {
        let renamed = HermesConversationMetadata.make(machineID: "fixture-machine", profileName: "fixture-profile",
            profileLabel: "Renamed", kind: .unresolved)
        conversationExpect(renamed?.profileID == made.profileID, "labels and row kinds cannot change profile group identity")
        conversationExpect(HermesConversationMetadata.make(machineID: "other-machine", profileName: "fixture-profile",
            profileLabel: "Fixture", kind: .conversation)?.profileID != made.profileID, "machine scopes profile identity")
        conversationExpect(HermesConversationMetadata.make(machineID: "fixture-machine", profileName: "other-profile",
            profileLabel: "Fixture", kind: .conversation)?.profileID != made.profileID, "profile names scope identity, not display labels")
        let wire = try! JSONEncoder().encode(made)
        conversationExpect((try! JSONDecoder().decode(HermesConversationMetadata.self, from: wire)) == made,
                           "producer metadata survives the actual wire codec")
        var first = PeerSession(id: "first", provider: "hermes", displayName: "Same")
        first.hermesConversation = made
        var third = PeerSession(id: "third", provider: "hermes", displayName: "Same")
        third.hermesConversation = renamed
        let legacy = PeerSession(id: "legacy", provider: "hermes", displayName: "Same")
        let grouped = HermesConversationMetadata.grouped([first, legacy, third]) { $0.hermesConversation }
        conversationExpect(grouped.count == 2 && grouped[0].rows.map(\.id) == ["first", "third"]
                           && grouped[1].rows.map(\.id) == ["legacy"],
                           "native grouping combines only explicit IDs while legacy rows stay independent")
        let fixtureID = HermesConversationRules.presentationID(machineID: "fixture-machine", profileName: "fixture-profile", rootID: "root-1", segmentID: "root-1")
        conversationExpect(made.rowLabel(conversationID: fixtureID, title: String(repeating: "same long title ", count: 8), multiple: true)
            == "Fixture", "legacy metadata without an ordinal falls back to the profile, never the title")
        conversationExpect(!made.rowLabel(conversationID: fixtureID, title: "Title", multiple: true).contains("#"),
                           "no hash discriminator in a concurrent row label")
        conversationExpect(made.rowLabel(conversationID: fixtureID, title: "  ", multiple: true) == "Fixture",
                           "an empty title falls back to the profile label")
        conversationExpect(made.rowLabel(conversationID: fixtureID, title: "Ignored title", multiple: false) == "Fixture",
                           "one-root labels retain the established profile-only presentation")
        let fixtureRows: [[String: Any]] = (1...3).map { index in
            var row: [String: Any] = ["provider": "hermes", "model": "fixture-model-\(index)"]
            row["id"] = HermesConversationRules.presentationID(machineID: "fixture-machine", profileName: "fixture-profile", rootID: "root-\(index)", segmentID: "root-\(index)")
            let scope = HermesConversationMetadata(profileID: made.profileID, profileLabel: made.profileLabel,
                kind: .conversation, ordinal: index, title: "Private fixture label")!
            row["displayName"] = scope.rowName
            row["status"] = index == 2 ? "working" : "available"
            row["operationalState"] = index == 2 ? "working" : "free"
            row["contextUsed"] = index * 1000
            row["contextLimit"] = 8192
            row["contextFraction"] = Double(index * 1000) / 8192
            let child: [String: Any] = ["id": "fixture-helper-b", "provider": "hermes", "displayName": "Fixture helper B",
                                        "role": "agent", "status": "dead", "model": "fixture-child-model"]
            row["children"] = index == 2 ? [child] : []
            row["hermesConversation"] = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(scope))
            row["timestamps"] = ["sourceObservedAt": "2026-10-24T12:34:56Z"]
            return row
        }
        let rawProjection: [String: Any] = ["schemaVersion": 1, "sessions": fixtureRows]
        let projectedBytes = try! NetworkStateProjection.encode(JSONSerialization.data(withJSONObject: rawProjection))
        let projected = try! JSONSerialization.jsonObject(with: projectedBytes) as! [String: Any]
        let projectedRows = projected["sessions"] as! [[String: Any]]
        conversationExpect(projectedRows.compactMap { $0["hermesConversation"] as? [String: Any] }.count == 3,
                           "actual network privacy projection must preserve bounded profile grouping")
        conversationExpect(projectedRows.compactMap { $0["id"] as? String } == fixtureRows.compactMap { $0["id"] as? String },
                           "already-opaque Hermes root identities cannot be re-salted by the transport process")
        conversationExpect(!String(data: projectedBytes, encoding: .utf8)!.contains("Private fixture label")
                           && !String(data: projectedBytes, encoding: .utf8)!.contains("\"profileLabel\":\"Fixture\""),
                           "default peer privacy withholds both root and profile labels")
        conversationExpect(Set(projectedRows.compactMap { $0["displayName"] as? String }).count == 3,
                           "generic same-profile roots remain distinguishable without sharing private names")
        let anonymousProfile = "Hermes profile #" + String(made.profileID.suffix(8))
        conversationExpect(projectedRows.compactMap { $0["displayName"] as? String } == (1...3).map { "\(anonymousProfile) \($0)" },
                           "privacy-safe generic labels are readable ordinals, not hash prefixes Blob World truncates")
        conversationExpect((projectedRows[0]["timestamps"] as? [String: Any])?["sourceObservedAt"] as? String == "2026-10-24T12:34:56Z",
                           "network projection preserves original source time, not the response clock")
        let directBytes = try! JSONEncoder().encode(DashboardStateDTO(legacyExport: JSONSerialization.data(withJSONObject: rawProjection)))
        let direct = try! JSONSerialization.jsonObject(with: directBytes) as! [String: Any]
        let directRows = direct["sessions"] as! [[String: Any]]
        conversationExpect(directRows.compactMap { $0["hermesConversation"] as? [String: Any] }.count == 3,
                           "dashboard DTO preserves bounded typed Hermes grouping")
        conversationExpect(directRows.compactMap { $0["id"] as? String } == fixtureRows.compactMap { $0["id"] as? String },
                           "direct dashboard projection keeps canonical root keys without process-local re-salting")
        for malformedID in ["raw-backend-id", "hermes-conversation-short", "hermes-conversation-" + String(repeating: "A", count: 64)] {
            var malformed = fixtureRows[0]; malformed["id"] = malformedID
            let bytes = try! NetworkStateProjection.encode(JSONSerialization.data(withJSONObject: ["sessions": [malformed]]))
            let row = (try! JSONSerialization.jsonObject(with: bytes) as! [String: Any])["sessions"] as! [[String: Any]]
            conversationExpect((row[0]["id"] as? String)?.hasPrefix("dashboard-") == true,
                               "raw, malformed and noncanonical IDs retain the existing private-ID projection")
        }
        var legacyRoot = fixtureRows[0]; legacyRoot.removeValue(forKey: "hermesConversation")
        let legacyRootBytes = try! NetworkStateProjection.encode(JSONSerialization.data(withJSONObject: ["sessions": [legacyRoot]]))
        let legacyRootRows = (try! JSONSerialization.jsonObject(with: legacyRootBytes) as! [String: Any])["sessions"] as! [[String: Any]]
        conversationExpect((legacyRootRows[0]["id"] as? String)?.hasPrefix("dashboard-") == true,
                           "canonical-looking IDs without valid scope do not bypass legacy privacy projection")
        let peerDecoder = JSONDecoder(); peerDecoder.dateDecodingStrategy = .iso8601
        let received = try! peerDecoder.decode(PeerSession.self, from: JSONSerialization.data(withJSONObject: projectedRows[0]))
        let keepsClock = received.timestamps.map { stamps in
            Mirror(reflecting: stamps).children.contains {
                $0.label == "sourceObservedAt" && !Mirror(reflecting: $0.value).children.isEmpty
            }
        } ?? false
        conversationExpect(keepsClock, "actual peer timestamp decoder retains source observation time")
        var badClock = projectedRows[0]
        badClock["timestamps"] = ["sourceObservedAt": "not-a-date"]
        let retainedAfterBadClock = try? peerDecoder.decode(PeerSession.self, from: JSONSerialization.data(withJSONObject: badClock))
        conversationExpect(retainedAfterBadClock?.id == received.id,
                           "invalid optional source time cannot discard an otherwise usable peer root")
        conversationExpect(received.timestamps?.sourceObservedAt == ISO8601DateFormatter().date(from: "2026-10-24T12:34:56Z"),
                           "decoded source time is the original observation")
        if let path = ProcessInfo.processInfo.environment["VISUALIZER_HERMES_WIRE_FIXTURE"] {
            let file = URL(fileURLWithPath: path).standardizedFileURL
            let scratch = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? "").standardizedFileURL
            conversationExpect(file.path.hasPrefix(scratch.path + "/"), "synthetic wire fixture stays in explicit task scratch")
            try! projectedBytes.write(to: file, options: .atomic)
        }
    }
    print("Hermes concurrent conversation tests passed")
}
