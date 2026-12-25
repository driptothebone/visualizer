import XCTest
@_spi(LedgerOracle) import ClaudeVisualizerCore

/// #203: the Tool, Profile and Project menus never list an internal
/// identifier, fold the other machine's unnamed usage into one choice that
/// selects all of it, rank by usage and can leave out choices with no usage
/// in the chosen range. Synthetic names only.
final class AnalyticsMenuChoices203Tests: XCTestCase {
    static let lastDay = "2026-12-18"
    static let source = HermesLedgerMeasurementSource.sessionModelUsage
    static let otherSource = "f203-claude"
    static let sources = [source, otherSource]
    let now = AccountingCalendar.date(fromDayKey: AnalyticsMenuChoices203Tests.lastDay)!.addingTimeInterval(15 * 3600)

    static func opaque(_ digit: Character) -> String { "pu2-" + String(repeating: digit, count: 64) }

    struct Use {
        let profile: String?
        let project: String?
        let back: Int
        let tokens: Int64
        var tool: UsageHarness = .hermes
    }

    /// Two named local profiles (one used only two months ago), three of the
    /// other machine's unnamed profiles, a named project, two unnamed
    /// projects of the other machine and one whose folder name the privacy
    /// rules refuse to show.
    static let uses: [Use] = [
        Use(profile: "alpha", project: "repo-one", back: 0, tokens: 700),
        Use(profile: "alpha", project: "repo-one", back: 3, tokens: 300),
        Use(profile: "beta", project: "repo-one", back: 60, tokens: 5_000),
        Use(profile: opaque("a"), project: opaque("d"), back: 1, tokens: 100),
        Use(profile: opaque("b"), project: opaque("e"), back: 2, tokens: 200),
        Use(profile: opaque("c"), project: opaque("e"), back: 40, tokens: 400),
        Use(profile: nil, project: "task-runner", back: 5, tokens: 50, tool: UsageHarness(rawValue: "claudeCode")!),
        Use(profile: nil, project: "repo-one", back: 70, tokens: 80, tool: .codexCLI),
    ]

    private func withStore(_ body: (UsageLedgerStore) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vz203-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("usage-ledger.db").path
        let writer = try UsageLedgerStore(path: path)
        try writer.registerInstallation(installationID: "inst-desk", machineID: "machine-desk", createdAtMs: 0)
        // #205: both named folders are repositories found on disk.
        try writer.recordRepositoriesForTesting(["repo-one", "task-runner"])
        let facts = try Self.uses.enumerated().map { index, use -> UsageLedgerFact in
            let day = AccountingCalendar.dayKey(Self.lastDay, shiftedByDays: -use.back)!
            let ms = Int64(AccountingCalendar.date(fromDayKey: day)!.timeIntervalSince1970 * 1000) + 43_200_000
            return UsageLedgerFact(
                installationID: "inst-desk", measurementSource: use.tool == .hermes ? Self.source : Self.otherSource,
                sourceEventID: "e\(index)", sourceRevision: 1, harness: use.tool,
                profileID: use.profile, projectID: use.project, childSessionID: "s\(index)",
                provider: "openai", model: "gpt-5", billingClass: .meteredAPI, quality: .exactSourceRecorded,
                periodGrain: .day, dayKey: day,
                counts: .init(totalTokens: use.tokens, inputTokens: use.tokens, outputTokens: 0),
                money: [.init(kind: .estimatedAPI, amount: try MicroUSD(use.tokens * 10))], sourceAtMs: ms, observedAtMs: ms)
        }
        _ = try writer.apply(facts: facts, cursor: nil)
        writer.close()
        let store = try UsageLedgerStore.openReadOnly(path: path)
        defer { store.close() }
        try body(store)
    }

    private func build(_ store: UsageLedgerStore) throws -> DesktopUsageAnalytics {
        let built = try UsageHistoryDocument.build(store: store, measurementSources: Self.sources, localMachineID: "machine-desk",
                                                   now: now, projectAssignments: [:], projectGroups: [:], archivedProfiles: [])
        return try DesktopUsageAnalytics(data: built.json)
    }

    private func total(_ store: UsageLedgerStore, profile: String? = nil, project: String? = nil) throws -> Double {
        let read = try XCTUnwrap(UsageHistoryDocument.buildFiltered(
            store: store, measurementSources: Self.sources, localMachineID: "machine-desk", now: now,
            tool: nil, profile: profile, project: project, projectAssignments: [:], projectGroups: [:]))
        let document = try DesktopUsageAnalytics.chosenDocument(read.json)
        return document.present(.init(range: .all, metric: .tokens), now: now).rangeTotal
    }

    func testMenusNeverListAnInternalIdentifierAndFoldTheOtherMachine() throws {
        try withStore { store in
            let analytics = try build(store)
            let profiles = analytics.filterOptions("profile", archivedProfiles: [])
            let projects = analytics.filterOptions("project", archivedProfiles: [])
            for option in profiles + projects {
                XCTAssertFalse(option.label.hasPrefix("pu2-"), option.label)
                XCTAssertFalse(option.label.contains("("), "no hash fragment in \(option.label)")
            }
            // Most usage first: beta (5,000) before alpha (1,000) before the fold (700).
            XCTAssertEqual(profiles.map(\.label), ["All profiles", "beta", "alpha", UsageHistoryDocument.otherMachineLabel])
            XCTAssertEqual(projects.map(\.label), ["All projects", "repo-one", UsageHistoryDocument.otherMachineLabel,
                                                   UsageHistoryDocument.unnamedLabel])

            // The fold selects all of the other machine's usage, not one id.
            let otherProfile = try XCTUnwrap(profiles.first { $0.label == UsageHistoryDocument.otherMachineLabel }?.key)
            XCTAssertEqual(try total(store, profile: otherProfile), 700)
            let otherProject = try XCTUnwrap(projects.first { $0.label == UsageHistoryDocument.otherMachineLabel }?.key)
            XCTAssertEqual(try total(store, project: otherProject), 700)
            let unnamed = try XCTUnwrap(projects.first { $0.label == UsageHistoryDocument.unnamedLabel }?.key)
            XCTAssertEqual(try total(store, project: unnamed), 50)
            // Both folds together: each pair of raw values, added once.
            XCTAssertEqual(try total(store, profile: otherProfile, project: otherProject), 700)
            let alpha = try XCTUnwrap(profiles.first { $0.label == "alpha" }?.key)
            XCTAssertEqual(try total(store, profile: alpha), 1_000)
        }
    }

    func testMenusLeaveOutChoicesWithoutUsageInTheRangeButKeepTheCurrentOne() throws {
        try withStore { store in
            let analytics = try build(store)
            func labels(_ kind: String, _ range: DesktopUsageAnalytics.Range, keeping: String? = nil) -> [String] {
                analytics.filterOptions(kind, archivedProfiles: [], range: range, now: now, keeping: keeping).map(\.label)
            }
            XCTAssertEqual(labels("profile", .today), ["All profiles", "alpha"])
            XCTAssertEqual(labels("profile", .yesterday), ["All profiles", UsageHistoryDocument.otherMachineLabel])
            XCTAssertEqual(labels("profile", .sevenDays), ["All profiles", "alpha", UsageHistoryDocument.otherMachineLabel])
            XCTAssertEqual(labels("profile", .ninetyDays), ["All profiles", "beta", "alpha", UsageHistoryDocument.otherMachineLabel])
            XCTAssertEqual(labels("profile", .all), ["All profiles", "beta", "alpha", UsageHistoryDocument.otherMachineLabel])
            let beta = try XCTUnwrap(analytics.filterOptions("profile", archivedProfiles: []).first { $0.label == "beta" }?.key)
            XCTAssertEqual(labels("profile", .today, keeping: beta), ["All profiles", "beta", "alpha"], "the current choice stays")
            XCTAssertEqual(labels("project", .sevenDays), ["All projects", "repo-one", UsageHistoryDocument.otherMachineLabel,
                                                           UsageHistoryDocument.unnamedLabel])
            XCTAssertEqual(labels("project", .today), ["All projects", "repo-one"])
            // Tools: Codex CLI was used 70 days ago only.
            XCTAssertEqual(Set(labels("tool", .thirtyDays)), ["All tools", "Hermes", "Claude Code"])
            XCTAssertEqual(Set(labels("tool", .ninetyDays)), ["All tools", "Hermes", "Claude Code", "Codex CLI"])
            XCTAssertEqual(labels("tool", .all).first, "All tools")
            XCTAssertEqual(labels("tool", .all).dropFirst().first, "Hermes", "most tokens first")
        }
    }

    /// An older document whose profile labels were raw `pu2-` ids lists none
    /// of them, and archived profiles stay out unless asked for.
    func testOlderDocumentsNeverShowPseudonymsAndArchivedKeepsItsMeaning() throws {
        let day: [String: Any] = ["day": Self.lastDay, "total": [100, 1]]
        let document: [String: Any] = [
            "dimensions": [:], "metrics": ["tokens", "facts"], "days": [day], "weeks": [],
            "firstDay": Self.lastDay, "lastDay": Self.lastDay,
            "filterChoices": ["tool": [], "project": [],
                              "hermes": [["key": "k-old", "label": Self.opaque("f")],
                                         ["key": ReadOnlyPseudonym.make("scope", raw: "gamma"), "label": "gamma", "archived": true],
                                         ["key": "k-delta", "label": "delta"]]]
        ]
        let analytics = try DesktopUsageAnalytics(data: JSONSerialization.data(withJSONObject: document))
        XCTAssertEqual(analytics.filterOptions("profile", archivedProfiles: ["gamma"]).map(\.label), ["All profiles", "delta"])
        XCTAssertEqual(analytics.filterOptions("profile", includeArchived: true, archivedProfiles: ["gamma"]).map(\.label),
                       ["All profiles", "gamma", "delta"])
        // No recorded activity: a range leaves nothing out.
        XCTAssertEqual(analytics.filterOptions("profile", archivedProfiles: [], range: .today, now: now).map(\.label),
                       ["All profiles", "gamma", "delta"])
    }
}
