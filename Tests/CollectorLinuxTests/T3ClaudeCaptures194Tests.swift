@testable import ClaudeVisualizerCore
import Foundation
@testable import VisualizerCollectorKit
import XCTest

/// #194 review: a status-line capture counts for the primary Claude account
/// only when its session ran in the primary Claude folder (Claude Code's
/// `transcript_path`). A `CLAUDE_CONFIG_DIR` or `CODEX_HOME` outside T3 Code's
/// own provider folders stays the primary folder, as in 1.5.38, even when T3
/// Code's settings also declare it. Synthetic folders and captures only.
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

    func testNewestLinkedQuotaUsesOneKnownAccountAndSeparatesTwoProvenAccounts() {
        let reset = now.addingTimeInterval(3600)
        func remote(_ percent: Int, age: TimeInterval, account: String?) -> PeerRateLimits {
            PeerRateLimits(weekly: PeerRateWindow(usagePercent: percent, reportedPercent: percent, resetsAt: reset,
                observedAt: now.addingTimeInterval(-age), isStale: false), weeklyAccountFingerprint: account)
        }
        let local = RateLimits(sevenDay: .init(usedPercentage: 47, resetsAt: reset, windowType: .sevenDay,
                                               observedAt: now.addingTimeInterval(-120)))
        let first = ("Fixture Mac", remote(48, age: 90, account: "account-a"))
        let second = ("Fixture Linux", remote(49, age: 40, account: nil))
        let third = ("Another fixture Linux", remote(52, age: 15, account: nil))
        let sharedAccount = PeerRules.quotaGroups(local: local, fingerprint: nil, linked: [first, second, third], now: now)
        XCTAssertEqual(sharedAccount.limits?.sevenDay?.usedPercentage, 52)
        XCTAssertTrue(sharedAccount.others.isEmpty)
        let different = ("Different account", remote(61, age: 20, account: "account-b"))
        let provenAccounts = PeerRules.quotaGroups(local: local, fingerprint: "account-a",
                                                   linked: [first, second, third, different], now: now)
        XCTAssertEqual(provenAccounts.limits?.sevenDay?.usedPercentage, 48)
        XCTAssertEqual(provenAccounts.others.count, 1)
        XCTAssertEqual(provenAccounts.others.first?.limits.sevenDay?.usedPercentage, 61)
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
        XCTAssertEqual(chosen.others, [], "~/.claude leads to the chosen folder: not another folder")
        XCTAssertTrue(chosen.counts(transcriptPath: viaLink))
        XCTAssertTrue(ownership.counts(transcriptPath: home.appendingPathComponent("elsewhere/projects/-p/x.jsonl").path),
                      "a folder visualizer does not read, with no other folder known: as in 1.5.38")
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

    // MARK: A folder T3 Code's settings declare, and the environment

    private func sourcesSummary(_ registry: SourceRegistry, _ kind: SourceRegistry.Kind) -> [String] {
        registry.all(kind).map { "\($0.id)|\($0.provenance.rawValue)|\($0.root.standardizedFileURL.path)" }
    }

    private var claudeWork: URL { home.appendingPathComponent("claude-work", isDirectory: true) }
    private var codexWork: URL { home.appendingPathComponent("codex-work", isDirectory: true) }

    /// `~/.claude` and `~/.codex`, plus a standalone Claude and Codex home
    /// outside T3 Code's tree that a T3 Code instance also uses.
    private func declaredWorkHomes() throws {
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(claudeWork)
        try makeFolder(home.appendingPathComponent(".codex/sessions"))
        try makeFolder(codexWork.appendingPathComponent("sessions"))
        try writeT3Settings([
            "claude-work": ["driver": "claudeAgent", "config": ["homePath": "~/claude-work"]],
            "codex-work": ["driver": "codex", "config": ["homePath": "~/codex-work"]],
        ])
    }

    /// Review 2: a person exported `CLAUDE_CONFIG_DIR` and `CODEX_HOME` for
    /// a standalone home in a normal shell, and also pointed a T3 Code
    /// instance at it. Both stay the primary folders, as in 1.5.38: the
    /// identity, the limits and the status line follow them.
    func testAnExportedHomeThatT3CodeAlsoDeclaresStaysPrimary() throws {
        try declaredWorkHomes()
        let exported = registry(environment: ["CLAUDE_CONFIG_DIR": claudeWork.path, "CODEX_HOME": codexWork.path])
        let claude = exported.primary(.claude)
        XCTAssertEqual(claude.root.standardizedFileURL.path, claudeWork.standardizedFileURL.path)
        XCTAssertEqual(claude.provenance, .environment)
        XCTAssertEqual(claude.claudeIdentityURL?.standardizedFileURL.path,
                       claudeWork.appendingPathComponent(".claude.json").standardizedFileURL.path, "its own sign-in")
        XCTAssertEqual(exported.primary(.codex).root.standardizedFileURL.path, codexWork.standardizedFileURL.path)
        XCTAssertEqual(exported.primary(.codex).provenance, .environment)
        for kind in SourceRegistry.t3Kinds {
            XCTAssertEqual(exported.t3Sources(kind).count, 0, "the primary folder is not listed again (\(kind))")
        }
        XCTAssertEqual(HookProvisioningRules.statusLineFolder(in: exported)?.standardizedFileURL.path,
                       claudeWork.standardizedFileURL.path, "the person's own folder, as in 1.5.38")

        // Captures from both Claude homes: the default home's is fresher.
        try writeCapture(session: "work", transcriptPath: try transcript(in: claudeWork, session: "work"),
                         weekly: 82, fiveHour: 60, age: 120)
        try writeCapture(session: "default", transcriptPath: try transcript(in: conventional, session: "default"),
                         weekly: 19, fiveHour: 5, apiMilliseconds: 9_000, age: 5)
        var reader = Reader()
        XCTAssertEqual(ClaudeCaptureOwnership(registry: exported).others, [conventional.standardizedFileURL.path],
                       "~/.claude, not the primary folder here, is a known other folder (its own sign-in)")
        let reading = try reader.round(captures, ownership: ClaudeCaptureOwnership(registry: exported))
        XCTAssertEqual(reading.limits?.sevenDay?.usedPercentage, 82, "the exported home's own reading")
        XCTAssertEqual(reading.limits?.fiveHour?.usedPercentage, 60)
    }

    /// The same declared homes without the variable: `~/.claude` and
    /// `~/.codex` are primary, the declared ones are read as T3 Code's, never
    /// written to, and their captures are not the default account's.
    func testTheSameDeclaredHomeWithoutTheVariableIsT3Codes() throws {
        try declaredWorkHomes()
        let finder = registry()
        XCTAssertEqual(finder.primary(.claude).root.standardizedFileURL.path, conventional.standardizedFileURL.path)
        XCTAssertEqual(finder.primary(.claude).provenance, .conventional)
        XCTAssertEqual(finder.primary(.codex).root.standardizedFileURL.path,
                       home.appendingPathComponent(".codex").standardizedFileURL.path)
        XCTAssertEqual(finder.t3Sources(.claude).map { $0.root.standardizedFileURL.path }, [claudeWork.standardizedFileURL.path])
        XCTAssertEqual(finder.t3Sources(.codex).map { $0.root.standardizedFileURL.path }, [codexWork.standardizedFileURL.path])
        XCTAssertEqual(HookProvisioningRules.statusLineFolder(in: finder)?.standardizedFileURL.path,
                       conventional.standardizedFileURL.path, "never the declared folder")

        try writeCapture(session: "default", transcriptPath: try transcript(in: conventional, session: "default"),
                         weekly: 19, age: 120)
        try writeCapture(session: "work", transcriptPath: try transcript(in: claudeWork, session: "work"),
                         weekly: 82, fiveHour: 60, apiMilliseconds: 9_000, age: 5)
        var reader = Reader()
        XCTAssertEqual(try reader.round(captures, ownership: ClaudeCaptureOwnership(registry: finder)).limits?.sevenDay?.usedPercentage,
                       19, "the declared folder's fresher capture is not the default account's")
    }

    /// An inherited folder inside T3 Code's provider folders still never
    /// becomes primary, whether its settings declare it or not, and a launch
    /// from Finder and one from T3 Code read the same folders.
    func testAnInheritedFolderInsideT3CodesTreeStaysT3Codes() throws {
        let t3Codex = providers.appendingPathComponent("codex-instance", isDirectory: true)
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(t3Claude)
        try makeFolder(home.appendingPathComponent(".codex/sessions"))
        try makeFolder(t3Codex.appendingPathComponent("sessions"))
        let inheritedEnvironment = ["CLAUDE_CONFIG_DIR": t3Claude.path, "CODEX_HOME": t3Codex.path]
        for declared in [false, true] {
            if declared {
                try writeT3Settings([
                    "claude-instance": ["driver": "claudeAgent", "config": ["homePath": t3Claude.path]],
                    "codex-instance": ["driver": "codex", "config": ["homePath": t3Codex.path]],
                ])
            }
            let inherited = registry(environment: inheritedEnvironment)
            XCTAssertEqual(inherited.primary(.claude).root.standardizedFileURL.path, conventional.standardizedFileURL.path)
            XCTAssertEqual(inherited.primary(.claude).provenance, .conventional)
            XCTAssertEqual(inherited.primary(.codex).provenance, .conventional)
            XCTAssertEqual(inherited.t3Sources(.claude).map { $0.root.standardizedFileURL.path }, [t3Claude.standardizedFileURL.path])
            XCTAssertEqual(inherited.t3Sources(.codex).map { $0.root.standardizedFileURL.path }, [t3Codex.standardizedFileURL.path])
            if declared {
                let finder = registry()
                for kind in SourceRegistry.t3Kinds {
                    XCTAssertEqual(sourcesSummary(inherited, kind), sourcesSummary(finder, kind), "\(kind)")
                }
            }
            XCTAssertEqual(HookProvisioningRules.statusLineFolder(in: inherited)?.standardizedFileURL.path,
                           conventional.standardizedFileURL.path)
        }
        try writeCapture(session: "default", transcriptPath: try transcript(in: conventional, session: "default"),
                         weekly: 19, age: 120)
        try writeCapture(session: "t3", transcriptPath: try transcript(in: t3Claude, session: "t3"),
                         weekly: 82, apiMilliseconds: 9_000, age: 5)
        var reader = Reader()
        let ownership = ClaudeCaptureOwnership(registry: registry(environment: inheritedEnvironment))
        XCTAssertEqual(try reader.round(captures, ownership: ownership).limits?.sevenDay?.usedPercentage, 19)
    }

    /// A folder chosen in Settings wins over the variable and over T3 Code's
    /// settings; the status line follows it, except under `~/.t3`.
    func testASettingsChoiceWinsOverEverything() throws {
        try declaredWorkHomes()
        let mine = home.appendingPathComponent("claude-mine", isDirectory: true)
        let mineCodex = home.appendingPathComponent("codex-mine", isDirectory: true)
        try makeClaudeFolder(mine)
        try makeFolder(mineCodex.appendingPathComponent("sessions"))

        let chosen = registry(environment: ["CLAUDE_CONFIG_DIR": mine.path, "CODEX_HOME": mineCodex.path],
                              overrides: [.claude: claudeWork, .codex: codexWork])
        XCTAssertEqual(chosen.primary(.claude).provenance, .userSetting)
        XCTAssertEqual(chosen.primary(.claude).root.standardizedFileURL.path, claudeWork.standardizedFileURL.path)
        XCTAssertEqual(chosen.primary(.codex).provenance, .userSetting)
        XCTAssertEqual(chosen.primary(.codex).root.standardizedFileURL.path, codexWork.standardizedFileURL.path)
        XCTAssertEqual(chosen.t3Sources(.claude).count, 0, "the chosen folder is not listed twice")
        XCTAssertEqual(chosen.t3Sources(.codex).count, 0)
        XCTAssertEqual(HookProvisioningRules.statusLineFolder(in: chosen)?.standardizedFileURL.path,
                       claudeWork.standardizedFileURL.path)

        // A variable naming a folder T3 Code does not declare is still an override.
        let own = registry(environment: ["CLAUDE_CONFIG_DIR": mine.path])
        XCTAssertEqual(own.primary(.claude).provenance, .environment)
        XCTAssertEqual(own.primary(.claude).root.standardizedFileURL.path, mine.standardizedFileURL.path)
        XCTAssertEqual(own.t3Sources(.claude).map { $0.root.standardizedFileURL.path }, [claudeWork.standardizedFileURL.path])

        // A folder under ~/.t3 chosen in Settings is read, never written to.
        try makeClaudeFolder(t3Claude)
        let inside = registry(overrides: [.claude: t3Claude])
        XCTAssertEqual(inside.primary(.claude).provenance, .userSetting)
        XCTAssertNil(HookProvisioningRules.statusLineFolder(in: inside))
    }

    /// Review 2, follow-up 1: the Linux live readers and the ledger pick the
    /// same primary Claude and Codex folders, for an exported home outside
    /// T3 Code's tree (declared or not) and an inherited one inside it.
    func testTheLinuxLiveReadersAndTheLedgerPickTheSamePrimaryFolders() throws {
        try declaredWorkHomes()
        let t3Codex = providers.appendingPathComponent("codex-instance", isDirectory: true)
        try makeClaudeFolder(t3Claude)
        try makeFolder(t3Codex.appendingPathComponent("sessions"))
        let cases: [(String, [String: String], claude: URL, codex: URL)] = [
            ("no variable", [:], conventional, home.appendingPathComponent(".codex")),
            ("exported, declared by T3 Code", ["CLAUDE_CONFIG_DIR": claudeWork.path, "CODEX_HOME": codexWork.path],
             claudeWork, codexWork),
            ("inherited, inside T3 Code's tree", ["CLAUDE_CONFIG_DIR": t3Claude.path, "CODEX_HOME": t3Codex.path],
             conventional, home.appendingPathComponent(".codex")),
        ]
        for (name, environment, claudeExpected, codexExpected) in cases {
            let readers = CollectorReaders.standard(environment: environment, homeURL: home, machineID: "m194")
            let bases = readers.map { ($0 as? T3NamedCollector)?.base ?? $0 }
            let live = try XCTUnwrap(bases.compactMap { $0 as? ClaudeCodeCollector }.first, name)
            let liveCodex = try XCTUnwrap(bases.compactMap { $0 as? CodexCollector }.first, name)
            let ledger = CollectorUsageLedger.sources(environment: environment, homeURL: home)
            XCTAssertEqual(live.claudeRoot.standardizedFileURL.path, claudeExpected.standardizedFileURL.path, name)
            XCTAssertEqual(ledger.primary(.claude).root.standardizedFileURL.path, claudeExpected.standardizedFileURL.path, name)
            XCTAssertEqual(liveCodex.codexRoot.standardizedFileURL.path, codexExpected.standardizedFileURL.path, name)
            XCTAssertEqual(ledger.primary(.codex).root.standardizedFileURL.path, codexExpected.standardizedFileURL.path, name)
        }
    }

    // MARK: Nested and linked Claude homes (review 4)

    /// Runs the capture script as released (unchanged since 1.5.38) with a
    /// synthetic payload, as Claude Code's status line does, in the
    /// synthetic home. Returns the capture folder.
    @discardableResult
    private func runReleasedCaptureScript(session: String, transcriptPath: String, weekly: Int) throws -> URL {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/capture-rates.sh")
        let payload: [String: Any] = [
            "session_id": session, "transcript_path": transcriptPath,
            "rate_limits": ["five_hour": ["used_percentage": 12, "resets_at": Int(now.timeIntervalSince1970) + 3_600],
                            "seven_day": ["used_percentage": weekly, "resets_at": Int(now.timeIntervalSince1970) + 3 * 86_400]],
            "cost": ["total_api_duration_ms": 1_000],
        ]
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        let input = Pipe()
        process.standardInput = input
        try process.run()
        input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: payload))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return home.appendingPathComponent("Library/Application Support/visualizer", isDirectory: true)
    }

    /// Review 4: a separate Claude folder inside `~/.claude`, chosen in
    /// Settings, while a T3 Code instance uses `~/.claude` itself. Every
    /// capture from the chosen folder still counts (37%, as in 1.5.38); with no
    /// T3 Code entry and with a sibling T3 Code folder too.
    func testAnInnerPrimaryWithAnOuterT3HomeKeepsItsReadings() throws {
        let inner = conventional.appendingPathComponent("inner", isDirectory: true)
        let sibling = home.appendingPathComponent("claude-sibling", isDirectory: true)
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(inner)
        try makeClaudeFolder(sibling)
        let folder = try runReleasedCaptureScript(session: "inner", transcriptPath: try transcript(in: inner, session: "inner"),
                                                  weekly: 37)
        let settings: [[String: Any]] = [
            ["outer": ["driver": "claudeAgent", "config": ["homePath": "~/.claude"]]],
            [:],
            ["sibling": ["driver": "claudeAgent", "config": ["homePath": "~/claude-sibling"]]],
        ]
        for instances in settings {
            try writeT3Settings(instances)
            let registry = registry(overrides: [.claude: inner])
            XCTAssertEqual(registry.primary(.claude).root.standardizedFileURL.path, inner.standardizedFileURL.path)
            var reader = Reader()
            XCTAssertEqual(try reader.round(folder, ownership: ClaudeCaptureOwnership(registry: registry)).limits?.sevenDay?.usedPercentage,
                           37, "\(instances.keys.sorted())")
        }
        // The outer folder's own session never counts for the inner account.
        try writeT3Settings(["outer": ["driver": "claudeAgent", "config": ["homePath": "~/.claude"]]])
        let ownership = ClaudeCaptureOwnership(registry: registry(overrides: [.claude: inner]))
        XCTAssertEqual(ownership.others, [conventional.standardizedFileURL.path])
        XCTAssertFalse(ownership.counts(transcriptPath: try transcript(in: conventional, session: "outer")))
    }

    func testAT3HomeNestedInThePrimaryStaysExcluded() throws {
        let nested = conventional.appendingPathComponent("t3-nested", isDirectory: true)
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(nested)
        try writeT3Settings(["nested": ["driver": "claudeAgent", "config": ["homePath": nested.path]]])
        let ownership = ClaudeCaptureOwnership(registry: registry())
        XCTAssertFalse(ownership.counts(transcriptPath: try transcript(in: nested, session: "t3")))
        XCTAssertTrue(ownership.counts(transcriptPath: try transcript(in: conventional, session: "main")))
    }

    func testThreeNestedHomesEachKeepTheirOwnCaptures() throws {
        let middle = conventional.appendingPathComponent("middle", isDirectory: true)
        let deep = middle.appendingPathComponent("deep", isDirectory: true)
        for folder in [conventional, middle, deep] { try makeClaudeFolder(folder) }
        try writeT3Settings([
            "outer": ["driver": "claudeAgent", "config": ["homePath": conventional.path]],
            "deep": ["driver": "claudeAgent", "config": ["homePath": deep.path]],
        ])
        let ownership = ClaudeCaptureOwnership(registry: registry(overrides: [.claude: middle]))
        XCTAssertTrue(ownership.counts(transcriptPath: try transcript(in: middle, session: "m")))
        XCTAssertFalse(ownership.counts(transcriptPath: try transcript(in: conventional, session: "o")))
        XCTAssertFalse(ownership.counts(transcriptPath: try transcript(in: deep, session: "d")))
    }

    /// The primary folder is a link; a T3 Code folder sits inside its real
    /// folder; a transcript spelled through the real path is that folder's.
    func testALinkedPrimaryWithANestedT3HomeSpelledThroughTheRealPath() throws {
        let real = home.appendingPathComponent("claude-real", isDirectory: true)
        try makeClaudeFolder(real)
        try FileManager.default.createSymbolicLink(at: conventional, withDestinationURL: real)
        let nestedViaLink = conventional.appendingPathComponent("t3-nested", isDirectory: true)
        try makeClaudeFolder(nestedViaLink)
        let nestedReal = real.appendingPathComponent("t3-nested", isDirectory: true)
        let spelledReal = try transcript(in: nestedReal, session: "t3")
        for declared in [false, true] {
            try writeT3Settings(declared ? ["nested": ["driver": "claudeAgent", "config": ["homePath": nestedViaLink.path]]] : [:])
            let ownership = ClaudeCaptureOwnership(registry: registry())
            // Declared, it is T3 Code's and never counts in either spelling.
            // Not declared, it is a folder visualizer does not know, and none
            // other is known: it counts, as in 1.5.38.
            XCTAssertEqual(ownership.counts(transcriptPath: spelledReal), !declared, "declared: \(declared)")
            XCTAssertEqual(ownership.counts(transcriptPath: nestedViaLink.appendingPathComponent("projects/-srv-fixture/t3.jsonl").path),
                           !declared)
            XCTAssertTrue(ownership.counts(transcriptPath: try transcript(in: conventional, session: "main")), "through the link")
            XCTAssertTrue(ownership.counts(transcriptPath: real.appendingPathComponent("projects/-srv-fixture/main.jsonl").path),
                          "through the real path")
        }
    }

    /// A known folder outside `~/.t3` whose `projects` links back to the
    /// primary one: its transcripts are its own, never the primary account's.
    func testAnotherHomeWhoseProjectsLinkBackNeverCounts() throws {
        let other = home.appendingPathComponent("claude-other", isDirectory: true)
        try makeClaudeFolder(conventional)
        try makeFolder(other)
        try FileManager.default.createSymbolicLink(at: other.appendingPathComponent("projects"),
                                                   withDestinationURL: conventional.appendingPathComponent("projects"))
        try writeT3Settings(["other": ["driver": "claudeAgent", "config": ["homePath": other.path]]])
        let ownership = ClaudeCaptureOwnership(registry: registry())
        XCTAssertEqual(ownership.others, [other.standardizedFileURL.path])
        let shared = try transcript(in: conventional, session: "shared")
        XCTAssertTrue(ownership.counts(transcriptPath: shared))
        XCTAssertFalse(ownership.counts(transcriptPath: other.appendingPathComponent("projects/-srv-fixture/shared.jsonl").path))
    }

    /// A path of another shape: the deepest known folder that holds it.
    /// Review 5: another home named through a link, its `projects` linked to
    /// the primary's, the transcript spelled through the home's real path.
    func testAnotherHomeSpelledThroughItsRealPathNeverCounts() throws {
        try makeClaudeFolder(conventional)
        let shared = try transcript(in: conventional, session: "shared")
        let real = home.appendingPathComponent("work-real", isDirectory: true)
        try makeFolder(real.appendingPathComponent("sessions", isDirectory: true))
        try FileManager.default.createSymbolicLink(at: real.appendingPathComponent("projects"),
                                                   withDestinationURL: conventional.appendingPathComponent("projects"))
        let alias = home.appendingPathComponent("work-alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
        try writeT3Settings(["work": ["driver": "claudeAgent", "config": ["homePath": alias.path]]])
        let ownership = ClaudeCaptureOwnership(registry: registry())
        XCTAssertEqual(ownership.others.count, 1)
        for spelling in [alias, real] {
            let path = spelling.appendingPathComponent("projects/-srv-fixture/shared.jsonl").path
            XCTAssertTrue(FileManager.default.fileExists(atPath: path), "precondition: the link leads to the primary")
            XCTAssertFalse(ownership.counts(transcriptPath: path), "another account's folder, however it is spelled")
            XCTAssertFalse(ownership.counts(transcriptPath: spelling.appendingPathComponent("projects/shared.jsonl").path),
                           "another layout: the same")
        }
        XCTAssertTrue(ownership.counts(transcriptPath: shared), "the primary's own capture still counts")
    }

    /// The same when `~/.t3` itself is a link: its real path is T3 Code's too,
    /// for a folder visualizer does not list.
    func testALinkedT3FolderSpelledThroughItsRealPathNeverCounts() throws {
        try makeClaudeFolder(conventional)
        let shared = try transcript(in: conventional, session: "shared")
        let realT3 = home.appendingPathComponent("t3-real", isDirectory: true)
        let inside = realT3.appendingPathComponent("userdata/providers/claude-instance", isDirectory: true)
        try makeFolder(inside)
        try FileManager.default.createSymbolicLink(at: inside.appendingPathComponent("projects"),
                                                   withDestinationURL: conventional.appendingPathComponent("projects"))
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".t3"), withDestinationURL: realT3)
        let ownership = ClaudeCaptureOwnership(registry: registry())
        for spelling in [t3Claude, inside] {
            let path = spelling.appendingPathComponent("projects/-srv-fixture/shared.jsonl").path
            XCTAssertTrue(FileManager.default.fileExists(atPath: path), "precondition")
            XCTAssertFalse(ownership.counts(transcriptPath: path))
        }
        XCTAssertTrue(ownership.counts(transcriptPath: shared))
    }

    /// A chosen folder that is a link into T3 Code's folder stays the primary.
    func testAPrimaryThatLinksIntoT3CodesFolderStillCounts() throws {
        try makeClaudeFolder(t3Claude)
        try FileManager.default.createSymbolicLink(at: conventional, withDestinationURL: t3Claude)
        let ownership = ClaudeCaptureOwnership(registry: registry())
        XCTAssertTrue(ownership.counts(transcriptPath: try transcript(in: conventional, session: "a")))
    }

    func testAPathOfAnotherShapeGoesToTheDeepestKnownHome() throws {
        let inner = conventional.appendingPathComponent("inner", isDirectory: true)
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(inner)
        try writeT3Settings(["outer": ["driver": "claudeAgent", "config": ["homePath": conventional.path]]])
        let ownership = ClaudeCaptureOwnership(registry: registry(overrides: [.claude: inner]))
        XCTAssertTrue(ownership.counts(transcriptPath: inner.appendingPathComponent("transcripts/a.jsonl").path))
        XCTAssertTrue(ownership.counts(transcriptPath: inner.appendingPathComponent("projects/a.jsonl").path))
        XCTAssertFalse(ownership.counts(transcriptPath: conventional.appendingPathComponent("transcripts/a.jsonl").path))
        let alone = ClaudeCaptureOwnership(registry: registry())
        XCTAssertTrue(alone.counts(transcriptPath: conventional.appendingPathComponent("inner/transcripts/a.jsonl").path),
                      "no other known folder: inside the primary, as before")
    }

    /// The deliberate choice: a capture from a Claude folder visualizer does
    /// not know counts while it knows no other one (as in 1.5.38), nested in
    /// the primary or beside it; with a T3 Code folder known it never does.
    func testAnUnknownFolderCountsOnlyWhileNoOtherFolderIsKnown() throws {
        let nestedUnknown = conventional.appendingPathComponent("work", isDirectory: true)
        let siblingUnknown = home.appendingPathComponent("claude-unknown", isDirectory: true)
        let t3Sibling = home.appendingPathComponent("claude-t3", isDirectory: true)
        for folder in [conventional, nestedUnknown, siblingUnknown, t3Sibling] { try makeClaudeFolder(folder) }
        let nested = try transcript(in: nestedUnknown, session: "n")
        let sibling = try transcript(in: siblingUnknown, session: "s")
        let main = try transcript(in: conventional, session: "m")

        let alone = ClaudeCaptureOwnership(registry: registry())
        XCTAssertEqual(alone.others, [])
        XCTAssertTrue(alone.counts(transcriptPath: nested), "nested, no other folder known: as in 1.5.38")
        XCTAssertTrue(alone.counts(transcriptPath: sibling), "beside it, no other folder known: as in 1.5.38")
        XCTAssertTrue(alone.counts(transcriptPath: main))

        try writeT3Settings(["t3": ["driver": "claudeAgent", "config": ["homePath": t3Sibling.path]]])
        let withT3 = ClaudeCaptureOwnership(registry: registry())
        XCTAssertEqual(withT3.others, [t3Sibling.standardizedFileURL.path])
        XCTAssertFalse(withT3.counts(transcriptPath: nested), "a separate config folder can be another account")
        XCTAssertFalse(withT3.counts(transcriptPath: sibling))
        XCTAssertTrue(withT3.counts(transcriptPath: main), "the primary folder's own capture still counts")

        try writeCapture(session: "main", transcriptPath: main, weekly: 19, age: 120)
        try writeCapture(session: "nested", transcriptPath: nested, weekly: 60, apiMilliseconds: 5_000, age: 10)
        try writeCapture(session: "sibling", transcriptPath: sibling, weekly: 70, apiMilliseconds: 6_000, age: 5)
        var reader = Reader()
        XCTAssertEqual(try reader.round(captures, ownership: withT3).limits?.sevenDay?.usedPercentage, 19,
                       "the primary's own reading stays")
    }

    /// A transcript under `~/.t3` never counts, even with no other folder
    /// known (a T3 Code folder visualizer does not list, or one missing now).
    func testAT3TranscriptNeverCountsEvenWithNoOtherFolderKnown() throws {
        try makeClaudeFolder(conventional)
        let ownership = ClaudeCaptureOwnership(registry: registry())
        XCTAssertEqual(ownership.others, [])
        XCTAssertFalse(ownership.counts(transcriptPath: t3Claude.appendingPathComponent("projects/-p/x.jsonl").path),
                       "a T3 Code folder that is missing now")
        XCTAssertFalse(ownership.counts(transcriptPath: home.appendingPathComponent(".t3/elsewhere/projects/-p/x.jsonl").path))
        XCTAssertFalse(ownership.counts(transcriptPath: home.appendingPathComponent(".t3/elsewhere/odd/x.jsonl").path),
                       "a path of another shape too")
    }

    /// A folder that becomes known between two polls makes every capture be
    /// judged again: the unknown folder's capture stops counting.
    func testAFolderBecomingKnownBetweenPollsIsJudgedAgain() throws {
        let other = home.appendingPathComponent("claude-other", isDirectory: true)
        try makeClaudeFolder(conventional)
        try makeClaudeFolder(other)
        try writeCapture(session: "main", transcriptPath: try transcript(in: conventional, session: "main"), weekly: 19, age: 120)
        try writeCapture(session: "other", transcriptPath: try transcript(in: other, session: "other"),
                         weekly: 82, apiMilliseconds: 9_000, age: 5)
        var reader = Reader()
        let before = ClaudeCaptureOwnership(registry: registry())
        XCTAssertEqual(try reader.round(captures, ownership: before).limits?.sevenDay?.usedPercentage, 82,
                       "unknown and nothing else known: counted, as in 1.5.38")
        XCTAssertFalse(try reader.round(captures, ownership: before).changed)
        try writeT3Settings(["other": ["driver": "claudeAgent", "config": ["homePath": other.path]]])
        let after = ClaudeCaptureOwnership(registry: registry())
        XCTAssertNotEqual(after, before)
        let judged = try reader.round(captures, ownership: after)
        XCTAssertTrue(judged.changed)
        XCTAssertEqual(judged.limits?.sevenDay?.usedPercentage, 19)
    }
}
