import Foundation
import ClaudeVisualizerCore

/// #200 on the Mac: a folder's repository counts for saved usage only from
/// when the folder became that repository's. A linked worktree's start is
/// the newest write of its `.git` file and of Git's `commondir` and `gitdir`
/// (read through Darwin's `st_mtimespec` here), which must lead back to it;
/// a saved record moves saved usage only up to its last walk (new usage
/// read later keeps it); a record from
/// before #200 shows nothing on its own; the previous build still reads a
/// record this one saves. Real Git, in this test's own folder under
/// `/var/tmp`; public API only. The Linux side, with the transcript repair,
/// is `Tests/CollectorLinuxTests/LinuxFolderRecordTime200Tests.swift`.
func runFolderRecordTime200Tests() {
    func check(_ value: Bool, _ message: String) {
        if !value { fputs("FAIL #200: \(message)\n", stderr); exit(1) }
    }
    let fm = FileManager.default
    // Outside any repository and outside the folders labelled `tmp`.
    let work = URL(fileURLWithPath: "/var/tmp/visualizer-200-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: work) }
    let base = Date()
    func ago(_ hours: Double) -> Date { base.addingTimeInterval(-hours * 3600) }
    func ms(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }
    do {
        try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let home = work.appendingPathComponent("home", isDirectory: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: false)
        /// Git itself, isolated from the machine's and user's configuration.
        @discardableResult
        func git(_ arguments: [String], in directory: URL) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["git", "-c", "user.name=visualizer-tests", "-c", "user.email=tests@example.invalid",
                                 "-c", "commit.gpgsign=false", "-c", "init.defaultBranch=main"] + arguments
            process.currentDirectoryURL = directory
            process.environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
                                   "HOME": home.path, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "LC_ALL": "C"]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if process.terminationStatus != 0 { throw NSError(domain: "git " + (arguments.first ?? ""), code: Int(process.terminationStatus)) }
            return String(decoding: data, as: UTF8.self)
        }
        func repository(_ name: String) throws -> URL {
            let repo = work.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: repo, withIntermediateDirectories: false)
            try git(["init", "-q"], in: repo)
            try git(["commit", "-q", "--allow-empty", "-m", "fixture"], in: repo)
            return repo
        }
        /// Dates the files `git worktree add` writes for `folder`.
        func date(_ folder: URL, at time: Date) throws {
            let text = try String(contentsOf: folder.appendingPathComponent(".git"), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            check(text.hasPrefix("gitdir: /"), "fixture: a linked worktree's .git file")
            let admin = URL(fileURLWithPath: String(text.dropFirst("gitdir: ".count)))
            for file in [folder.appendingPathComponent(".git"), admin.appendingPathComponent("commondir"),
                         admin.appendingPathComponent("gitdir")] {
                try fm.setAttributes([.modificationDate: time], ofItemAtPath: file.path)
            }
        }
        func addWorktree(of repo: URL, at folder: URL, addedAt: Date?) throws {
            try fm.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
            try git(["worktree", "add", "-q", "-b", "b-\(UUID().uuidString.prefix(8))", folder.path], in: repo)
            if let addedAt { try date(folder, at: addedAt) }
        }
        func resolver() -> UsageProjectResolver {
            UsageProjectResolver(homeDirectory: home, terminalHomes: [], temporaryRoots: [], skippedRoots: [],
                                 t3Worktrees: T3WorktreeProjects(home: home))
        }

        let a = try repository("a-repo"), b = try repository("b-repo")

        // A folder A used, then B: B's name only for what ran after B's worktree.
        let reused = work.appendingPathComponent("worktrees/fix-1", isDirectory: true)
        try addWorktree(of: a, at: reused, addedAt: ago(72))
        try git(["worktree", "remove", "--force", reused.path], in: a)
        try addWorktree(of: b, at: reused, addedAt: ago(24))
        let live = resolver()
        check(live.durableAnswer(forWorkingDirectory: reused.path, seenAt: ms(ago(48))) == .newer,
              "A's session is not moved to B, whose worktree came later")
        check(live.durableAnswer(forWorkingDirectory: reused.path, seenAt: ms(ago(12))) == .repository("b-repo"),
              "B's own session moves")
        check(live.durableAnswer(forWorkingDirectory: reused.path, seenAt: nil) == .unproven,
              "a session with no time moves nothing")
        check(live.projectID(forWorkingDirectory: reused.path, at: ms(ago(48))) == nil,
              "an old line read late keeps its folder name")
        check(live.projectID(forWorkingDirectory: reused.path, at: ms(ago(12))) == "b-repo", "a newer line is B's")
        check(live.projectID(forWorkingDirectory: reused.path) == "b-repo", "an undated lookup still answers")
        check(live.projectID(forSessionDirectory: reused.path, at: ms(ago(48))) == nil,
              "a session's old line, with no T3 Code proof, keeps its folder name")

        // Its saved record, after the folder is gone: the same, up to when it was walked.
        let records = live.recordedRepositories
        check(records.values.contains { $0.name == "b-repo" && $0.linkedSinceMs != nil && $0.seenMs != nil },
              "the walk records when the folder became B's and when it was seen")
        try git(["worktree", "remove", "--force", reused.path], in: b)
        let restarted = resolver()
        restarted.restoreRecordedRepositories(records)
        check(restarted.durableAnswer(forWorkingDirectory: reused.path, seenAt: ms(ago(12))) == .repository("b-repo"),
              "a saved record moves a session it covers")
        check(restarted.durableAnswer(forWorkingDirectory: reused.path, seenAt: ms(ago(48))) == .newer,
              "a saved record does not move an older one")
        check(restarted.durableAnswer(forWorkingDirectory: reused.path, seenAt: ms(base) + 3_600_000) == .unproven,
              "nor one after it was last seen")
        check(restarted.projectID(forWorkingDirectory: reused.path, at: ms(base) + 3_600_000) == "b-repo",
              "new usage read after a restart keeps a removed worktree's repository")
        check(restarted.projectID(forWorkingDirectory: reused.path, at: ms(ago(48))) == nil,
              "but not from before the worktree was added")

        // A record saved before #200 has no time: it shows nothing on its own.
        if let (key, value) = records.first(where: { $0.value.name == "b-repo" }) {
            let old = resolver()
            old.restoreRecordedRepositories([key: UsageProjectResolver.RepositoryIdentity(
                commonDirectoryID: value.commonDirectoryID, name: value.name)])
            check(old.durableAnswer(forWorkingDirectory: reused.path, seenAt: ms(ago(12))) == .unproven,
                  "an old record with no time moves nothing")
        } else {
            check(false, "fixture: B's record")
        }

        // A worktree used the day it was added moves; a moved or copied one never moves older usage.
        let today = work.appendingPathComponent("worktrees/fix-2", isDirectory: true)
        try addWorktree(of: a, at: today, addedAt: nil)
        let now = Int64(Date().timeIntervalSince1970 * 1000) + 1
        check(resolver().durableAnswer(forWorkingDirectory: today.path, seenAt: now) == .repository("a-repo"),
              "a worktree used on the day it was added moves")
        let moved = work.appendingPathComponent("worktrees/fix-3", isDirectory: true)
        try addWorktree(of: a, at: moved, addedAt: ago(72))
        let movedTo = work.appendingPathComponent("worktrees/fix-3-moved", isDirectory: true)
        try git(["worktree", "move", moved.path, movedTo.path], in: a)
        check(resolver().durableAnswer(forWorkingDirectory: movedTo.path, seenAt: ms(ago(48))) == .newer,
              "a moved worktree counts from its move")
        let copied = work.appendingPathComponent("worktrees/fix-4", isDirectory: true)
        try fm.copyItem(at: movedTo, to: copied)
        check(resolver().durableAnswer(forWorkingDirectory: copied.path, seenAt: now) == .unproven,
              "a copy of a worktree is not the worktree Git knows")

        // The previous build reads what this one saves: the new fields are extra keys.
        struct Previous: Codable { let commonDirectoryID: String; let name: String; let ownMarker: Bool? }
        let saved = try JSONEncoder().encode(records)
        let read = try JSONDecoder().decode([String: Previous].self, from: saved)
        check(read.count == records.count && read.values.contains { $0.name == "b-repo" },
              "the previous build decodes this build's records")
    } catch {
        check(false, "fixture: \(error)")
    }
    print("#200 folder record time checks passed")
}
