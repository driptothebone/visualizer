@testable import ClaudeVisualizerCore
import Foundation
import XCTest

/// #194 review: a status-line capture counts for the primary Claude account
/// only when its session ran in the primary Claude folder (Claude Code's
/// `transcript_path`), and an inherited folder T3 Code's settings declare is
/// T3 Code's, wherever it is. Synthetic folders and captures only.
final class T3ClaudeCaptures194Tests: XCTestCase {
    private var root: URL!
    private var home: URL { root.appendingPathComponent("home", isDirectory: true) }
    private var conventional: URL { home.appendingPathComponent(".claude", isDirectory: true) }
    private var providers: URL { home.appendingPathComponent(".t3/userdata/providers", isDirectory: true) }
    private var t3Claude: URL { providers.appendingPathComponent("claude-instance", isDirectory: true) }
    private var captures: URL { root.appendingPathComponent("captures", isDirectory: true) }
    private var legacyCaptures: URL { root.appendingPathComponent("legacy-captures", isDirectory: true) }
    private var settingsFile: URL { home.appendingPathComponent(".t3/userdata/settings.json") }
    private let now = Date()
    /// The current status-line command, as a release installs it.
    private let releaseHook = "bash \"$HOME/Library/Application Support/visualizer/capture-rates.sh\""

    override func setUpWithError() throws {
        root = try LinuxFixtures.temporaryFolder()
        for folder in [home, captures, legacyCaptures] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(at: root) }
        root = nil
        super.tearDown()
    }

    // MARK: Helpers

    private func makeFolder(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    private func makeClaudeFolder(_ url: URL) throws {
        try makeFolder(url.appendingPathComponent("projects", isDirectory: true))
        try makeFolder(url.appendingPathComponent("sessions", isDirectory: true))
    }

    private func registry(environment: [String: String] = [:],
                          overrides: [SourceRegistry.Kind: URL] = [:]) -> SourceRegistry {
        SourceRegistry(environment: environment, homeURL: home, overrides: overrides)
    }

    private func transcript(in claudeFolder: URL, session: String) throws -> String {
        let folder = claudeFolder.appendingPathComponent("projects/-srv-fixture", isDirectory: true)
        try makeFolder(folder)
        let file = folder.appendingPathComponent("\(session).jsonl")
        try Data("{}\n".utf8).write(to: file)
        return file.path
    }

    /// One capture as the status-line command stores it: Claude Code's raw
    /// status-line JSON.
    @discardableResult
    private func writeCapture(session: String, transcriptPath: Any?, weekly: Int, fiveHour: Int = 10,
                              apiMilliseconds: Int = 1_000, age: TimeInterval, in folder: URL? = nil) throws -> URL {
        var payload: [String: Any] = [
            "session_id": session,
            "rate_limits": [
                "five_hour": ["used_percentage": fiveHour, "resets_at": Int(now.timeIntervalSince1970) + 3_600],
                "seven_day": ["used_percentage": weekly, "resets_at": Int(now.timeIntervalSince1970) + 3 * 86_400],
            ],
            "cost": ["total_api_duration_ms": apiMilliseconds],
        ]
        if let transcriptPath { payload["transcript_path"] = transcriptPath }
        let file = (folder ?? captures).appendingPathComponent("rate-limits-\(session).json")
        try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: file.path)
        return file
    }

    /// One round of the app's capture poll (ClaudeProviderScanService):
    /// recent files, the captures that count, then the merged reading.
    private struct Reader {
        var poll = ClaudeCapturePoll()
        var clock = ClaudeStatuslineRateLimits.ObservationClock()

        mutating func round(_ folder: URL, ownership: ClaudeCaptureOwnership,
                            readingsCountFrom: Date? = nil) throws -> (changed: Bool, limits: RateLimits?) {
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
                .filter { $0.hasPrefix("rate-limits") && $0.hasSuffix(".json") }
            var files: [String: Date] = [:]
            for name in names {
                let path = folder.appendingPathComponent(name).path
                files[path] = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
            }
            guard let counted = poll.countedFilesIfChanged(
                files, readingsCountFrom: readingsCountFrom, ownership: ownership,
                contents: { FileManager.default.contents(atPath: $0) }
            ) else { return (false, nil) }
            return (true, ClaudeStatuslineRateLimits.load(files: counted, clock: &clock, readingsCountFrom: readingsCountFrom))
        }
    }

    private func writeT3Settings(_ instances: [String: Any]) throws {
        try makeFolder(settingsFile.deletingLastPathComponent())
        try JSONSerialization.data(withJSONObject: ["providerInstances": instances], options: [.sortedKeys])
            .write(to: settingsFile)
    }

    // MARK: The reviewer's scenario

    /// An earlier release, started from a T3 Code shell, wrote the
    /// status-line command into T3 Code's Claude folder. That folder is
    /// signed in to another account. Its fresher 82% capture lands in the same
    /// folder as the standalone account's 19%: the standalone account stays
    /// at 19%, in the live reading and in the saved history after a reload.
    func testAReleaseWrittenHookInT3CodesFolderNeverFeedsTheStandaloneAccount() throws {
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(t3Claude)
        let t3Settings = t3Claude.appendingPathComponent("settings.json")
        let written = try JSONSerialization.data(withJSONObject: ["statusLine": ["type": "command", "command": releaseHook]],
                                                 options: [.sortedKeys])
        try written.write(to: t3Settings)

        // Finder launch and a launch inheriting T3 Code's folder agree: the
        // standalone folder is primary and nothing is written into T3's.
        for registry in [registry(), registry(environment: ["CLAUDE_CONFIG_DIR": t3Claude.path])] {
            XCTAssertEqual(registry.primary(.claude).root.standardizedFileURL.path, conventional.standardizedFileURL.path)
            XCTAssertFalse(HookProvisioningRules.mayWriteSettings(claudeFolder: t3Claude, home: home))
            XCTAssertTrue(HookProvisioningRules.mayWriteSettings(claudeFolder: registry.primary(.claude).root, home: home))
        }

        try writeCapture(session: "standalone", transcriptPath: try transcript(in: conventional, session: "standalone"),
                         weekly: 19, age: 120)
        try writeCapture(session: "t3-session", transcriptPath: try transcript(in: t3Claude, session: "t3-session"),
                         weekly: 82, fiveHour: 70, apiMilliseconds: 9_000, age: 5)

        var reader = Reader()
        let ownership = ClaudeCaptureOwnership(registry: registry(environment: ["CLAUDE_CONFIG_DIR": t3Claude.path]))
        let first = try reader.round(captures, ownership: ownership)
        XCTAssertTrue(first.changed)
        XCTAssertEqual(first.limits?.sevenDay?.usedPercentage, 19, "the standalone account's own reading")
        XCTAssertEqual(first.limits?.fiveHour?.usedPercentage, 10)

        // Saved, then reloaded as the app does at launch.
        let historyURL = root.appendingPathComponent("quota-history.json")
        let records = QuotaHistoryCapture.local(first.limits, provider: "claude", source: "statusline",
                                                account: "0123456789abcdef0123", now: now)
        try QuotaHistoryStore(url: historyURL, now: now).record(records, now: now)
        let reloaded = QuotaHistoryStore(url: historyURL, now: now)
            .read(scope: QuotaHistoryScope(provider: "claude", source: "statusline", profile: "local"),
                  account: "0123456789abcdef0123", since: nil, now: now)
        let weekly = reloaded.filter { $0.record.windowID == "weekly" }
        XCTAssertEqual(weekly.map(\.record.percentage), [19])
        XCTAssertTrue(weekly.allSatisfy(\.ownershipVerified))
        XCTAssertFalse(reloaded.contains { $0.record.percentage == 82 || $0.record.percentage == 70 })

        // T3 Code's session keeps writing: no change for the standalone account.
        try writeCapture(session: "t3-session", transcriptPath: try transcript(in: t3Claude, session: "t3-session"),
                         weekly: 85, fiveHour: 75, apiMilliseconds: 9_500, age: 1)
        XCTAssertFalse(try reader.round(captures, ownership: ownership).changed)
        // T3 Code's settings were left exactly as the release wrote them.
        XCTAssertEqual(try Data(contentsOf: t3Settings), written)
    }

    // MARK: The rule

    func testAPrimaryOnlyMachineReadsAsBefore() throws {
        try makeClaudeFolder(conventional)
        let ownership = ClaudeCaptureOwnership(registry: registry())
        XCTAssertEqual(ownership.others, [], "no other Claude folder")
        XCTAssertTrue(ownership.counts(transcriptPath: try transcript(in: conventional, session: "a")))
        XCTAssertTrue(ownership.counts(transcriptPath: nil), "no evidence and no other folder: counted, as before")
        XCTAssertTrue(ownership.counts(transcriptPath: 42))
        XCTAssertTrue(ownership.counts(transcriptPath: "relative/path.jsonl"))
        try writeCapture(session: "a", transcriptPath: try transcript(in: conventional, session: "a"), weekly: 30, age: 60)
        try writeCapture(session: "old-format", transcriptPath: nil, weekly: 40, age: 30)
        var reader = Reader()
        XCTAssertEqual(try reader.round(captures, ownership: ownership).limits?.sevenDay?.usedPercentage, 40,
                       "both captures still count, the newer wins")
    }

    func testALinkedPrimaryFolderStillCounts() throws {
        let real = home.appendingPathComponent("claude-real", isDirectory: true)
        try makeClaudeFolder(real)
        try FileManager.default.createSymbolicLink(at: conventional, withDestinationURL: real)
        let ownership = ClaudeCaptureOwnership(registry: registry())
        XCTAssertEqual(ownership.primaryReal, real.resolvingSymlinksInPath().path)
        let viaLink = try transcript(in: conventional, session: "a")
        let viaReal = real.appendingPathComponent("projects/-srv-fixture/a.jsonl").path
        XCTAssertTrue(ownership.counts(transcriptPath: viaLink))
        XCTAssertTrue(ownership.counts(transcriptPath: viaReal), "the real spelling of the primary folder")
        // A primary folder chosen by its real path, the transcript spelled through the link.
        let chosen = ClaudeCaptureOwnership(registry: registry(overrides: [.claude: real]))
        XCTAssertTrue(chosen.counts(transcriptPath: viaLink))
        XCTAssertFalse(ownership.counts(transcriptPath: home.appendingPathComponent("elsewhere/x.jsonl").path),
                       "a folder visualizer does not read is not the primary one")
    }

    func testAT3FolderWhoseProjectsLinkToThePrimaryNeverCounts() throws {
        try makeClaudeFolder(conventional)
        try makeFolder(t3Claude)
        try FileManager.default.createSymbolicLink(at: t3Claude.appendingPathComponent("projects"),
                                                   withDestinationURL: conventional.appendingPathComponent("projects"))
        try makeFolder(t3Claude.appendingPathComponent("sessions"))
        let ownership = ClaudeCaptureOwnership(registry: registry())
        XCTAssertEqual(ownership.others, [], "a linked projects folder is not discovered (links are not followed)")
        XCTAssertEqual(ownership.excludedTrees, [home.appendingPathComponent(".t3").standardizedFileURL.path])
        let shared = try transcript(in: conventional, session: "shared")
        XCTAssertTrue(ownership.counts(transcriptPath: shared))
        let throughT3 = t3Claude.appendingPathComponent("projects/-srv-fixture/shared.jsonl").path
        XCTAssertTrue(FileManager.default.fileExists(atPath: throughT3), "precondition: the link leads to the primary")
        XCTAssertFalse(ownership.counts(transcriptPath: throughT3),
                       "spelled in T3 Code's folder: possibly another account")
        // The same folder named in T3 Code's settings is listed, and still left out.
        try writeT3Settings(["linked": ["driver": "claudeAgent", "config": ["homePath": t3Claude.path]]])
        let declared = ClaudeCaptureOwnership(registry: registry())
        XCTAssertEqual(declared.others, [t3Claude.standardizedFileURL.path])
        XCTAssertFalse(declared.counts(transcriptPath: throughT3))
        XCTAssertTrue(declared.counts(transcriptPath: shared))
    }

    func testAMissingOrMalformedTranscriptPathWithT3Folders() throws {
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(t3Claude)
        let ownership = ClaudeCaptureOwnership(registry: registry())
        for value: Any? in [nil, 42, "", "relative/path.jsonl", ["nested": "x"], String(repeating: "/a", count: 3_000)] {
            XCTAssertFalse(ownership.counts(transcriptPath: value), "no usable evidence: left out (\(String(describing: value).prefix(40)))")
        }
        XCTAssertFalse(ownership.counts(data: Data("not json".utf8)))
        try writeCapture(session: "no-evidence", transcriptPath: nil, weekly: 90, age: 1)
        try writeCapture(session: "primary", transcriptPath: try transcript(in: conventional, session: "primary"),
                         weekly: 25, age: 60)
        var reader = Reader()
        XCTAssertEqual(try reader.round(captures, ownership: ownership).limits?.sevenDay?.usedPercentage, 25)
    }

    func testTheLegacyCaptureFolderIsFilteredToo() throws {
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(t3Claude)
        let ownership = ClaudeCaptureOwnership(registry: registry())
        try writeCapture(session: "primary", transcriptPath: try transcript(in: conventional, session: "primary"),
                         weekly: 19, age: 120, in: legacyCaptures)
        try writeCapture(session: "t3", transcriptPath: try transcript(in: t3Claude, session: "t3"),
                         weekly: 82, age: 5, in: legacyCaptures)
        var live = Reader()
        var legacy = Reader()
        XCTAssertNil(try live.round(captures, ownership: ownership).limits, "nothing in the live folder")
        XCTAssertEqual(try legacy.round(legacyCaptures, ownership: ownership).limits?.sevenDay?.usedPercentage, 19)
    }

    func testARoundWhereOnlyExcludedCapturesChangedIsNoChange() throws {
        try makeClaudeFolder(conventional)
        try writeCapture(session: "primary", transcriptPath: try transcript(in: conventional, session: "primary"),
                         weekly: 19, age: 120)
        try writeCapture(session: "old-format", transcriptPath: nil, weekly: 50, age: 100)
        var reader = Reader()
        let alone = ClaudeCaptureOwnership(registry: registry())
        XCTAssertEqual(try reader.round(captures, ownership: alone).limits?.sevenDay?.usedPercentage, 50,
                       "with no other Claude folder a capture without evidence counts")
        XCTAssertFalse(try reader.round(captures, ownership: alone).changed)

        // T3 Code's folder appears: the folder set changed, so the captures
        // are judged again and the one without evidence leaves.
        try makeClaudeFolder(t3Claude)
        let withT3 = ClaudeCaptureOwnership(registry: registry())
        XCTAssertNotEqual(withT3, alone)
        let regrouped = try reader.round(captures, ownership: withT3)
        XCTAssertTrue(regrouped.changed)
        XCTAssertEqual(regrouped.limits?.sevenDay?.usedPercentage, 19)

        // Only T3 Code's capture changes: no change, so nothing is blanked or saved again.
        let t3Transcript = try transcript(in: t3Claude, session: "t3")
        try writeCapture(session: "t3", transcriptPath: t3Transcript, weekly: 82, age: 5)
        XCTAssertFalse(try reader.round(captures, ownership: withT3).changed)
        try writeCapture(session: "t3", transcriptPath: t3Transcript, weekly: 83, age: 2)
        XCTAssertFalse(try reader.round(captures, ownership: withT3).changed)

        // The primary account's capture changes: delivered.
        try writeCapture(session: "primary", transcriptPath: try transcript(in: conventional, session: "primary"),
                         weekly: 21, apiMilliseconds: 2_000, age: 1)
        let fresh = try reader.round(captures, ownership: withT3)
        XCTAssertTrue(fresh.changed)
        XCTAssertEqual(fresh.limits?.sevenDay?.usedPercentage, 21)

        // A new primary folder chosen in Settings: judged again.
        let chosen = home.appendingPathComponent("claude-chosen", isDirectory: true)
        try makeClaudeFolder(chosen)
        let moved = try reader.round(captures, ownership: ClaudeCaptureOwnership(registry: registry(overrides: [.claude: chosen])))
        XCTAssertTrue(moved.changed)
        XCTAssertNil(moved.limits, "no capture comes from the chosen folder")
    }

    // MARK: An inherited folder T3 Code declares, outside its own tree

    private func sourcesSummary(_ registry: SourceRegistry, _ kind: SourceRegistry.Kind) -> [String] {
        registry.all(kind).map { "\($0.id)|\($0.provenance.rawValue)|\($0.root.standardizedFileURL.path)" }
    }

    func testAnInheritedFolderT3CodeDeclaresIsT3CodesAndBothLaunchesReadTheSame() throws {
        let claudeWork = home.appendingPathComponent("claude-work", isDirectory: true)
        let codexWork = home.appendingPathComponent("codex-work", isDirectory: true)
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(claudeWork)
        try makeFolder(home.appendingPathComponent(".codex/sessions"))
        try makeFolder(codexWork.appendingPathComponent("sessions"))
        try writeT3Settings([
            "claude-work": ["driver": "claudeAgent", "config": ["homePath": "~/claude-work"]],
            "codex-work": ["driver": "codex", "config": ["homePath": "~/codex-work"]],
        ])
        let finder = registry()
        let inherited = registry(environment: ["CLAUDE_CONFIG_DIR": claudeWork.path, "CODEX_HOME": codexWork.path])
        for kind in [SourceRegistry.Kind.claude, .codex] {
            XCTAssertEqual(sourcesSummary(inherited, kind), sourcesSummary(finder, kind), "\(kind)")
            XCTAssertEqual(inherited.primary(kind).provenance, .conventional, "\(kind)")
            XCTAssertEqual(inherited.t3Sources(kind).count, 1, "\(kind)")
        }
        XCTAssertEqual(inherited.primary(.claude).root.standardizedFileURL.path, conventional.standardizedFileURL.path)
        // The status line goes to the primary folder, never the declared one.
        XCTAssertNotEqual(inherited.primary(.claude).root.standardizedFileURL.path, claudeWork.standardizedFileURL.path)
        // A capture from the declared folder is not the primary account's.
        let ownership = ClaudeCaptureOwnership(registry: inherited)
        XCTAssertFalse(ownership.counts(transcriptPath: try transcript(in: claudeWork, session: "w")))
        XCTAssertTrue(ownership.counts(transcriptPath: try transcript(in: conventional, session: "p")))
    }

    func testASettingsChoiceStillWinsAndAnUndeclaredEnvironmentFolderIsAnOverride() throws {
        let claudeWork = home.appendingPathComponent("claude-work", isDirectory: true)
        let mine = home.appendingPathComponent("claude-mine", isDirectory: true)
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(claudeWork)
        try makeClaudeFolder(mine)
        try writeT3Settings(["claude-work": ["driver": "claudeAgent", "config": ["homePath": "~/claude-work"]]])

        let chosen = registry(environment: ["CLAUDE_CONFIG_DIR": claudeWork.path], overrides: [.claude: claudeWork])
        XCTAssertEqual(chosen.primary(.claude).provenance, .userSetting)
        XCTAssertEqual(chosen.primary(.claude).root.standardizedFileURL.path, claudeWork.standardizedFileURL.path)
        XCTAssertEqual(chosen.t3Sources(.claude).count, 0, "the chosen folder is not listed twice")

        let own = registry(environment: ["CLAUDE_CONFIG_DIR": mine.path])
        XCTAssertEqual(own.primary(.claude).provenance, .environment)
        XCTAssertEqual(own.primary(.claude).root.standardizedFileURL.path, mine.standardizedFileURL.path)
        XCTAssertEqual(own.t3Sources(.claude).map { $0.root.standardizedFileURL.path }, [claudeWork.standardizedFileURL.path])
    }
}
