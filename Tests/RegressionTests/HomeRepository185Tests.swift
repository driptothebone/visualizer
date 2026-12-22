import Foundation
import ClaudeVisualizerCore

/// #185 on the Mac: a home folder that is itself a Git repository is not the
/// project of the folders under it. The Linux side is
/// `Tests/CollectorLinuxTests/LinuxHomeRepository185Tests.swift`.
func runHomeRepository185Tests() {
    func check(_ value: Bool, _ message: String) {
        if !value { fputs("FAIL #185: \(message)\n", stderr); exit(1) }
    }
    do {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("home185-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let home = root.appendingPathComponent("alex", isDirectory: true)
        let notes = home.appendingPathComponent("scratch/notes", isDirectory: true)
        let app = home.appendingPathComponent("code/app", isDirectory: true)
        for folder in [home.appendingPathComponent(".git/objects"), notes, app.appendingPathComponent(".git/objects"), app.appendingPathComponent("src")] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        func resolver(home: URL) -> UsageProjectResolver {
            UsageProjectResolver(homeDirectory: home, terminalHomes: [], temporaryRoots: [])
        }
        let fresh = resolver(home: home)
        check(fresh.projectID(forWorkingDirectory: notes.path) == nil, "a plain folder under a tracked home has no project")
        check(fresh.projectID(forWorkingDirectory: home.path) == nil, "the home folder itself has no project")
        check(fresh.projectID(forRecordedRepositoryRoot: home.path) == nil, "the home folder recorded as a repository root has no project")
        check(fresh.knownProject("alex") == nil, "the home repository is never registered")
        check(fresh.projectID(forWorkingDirectory: app.appendingPathComponent("src").path) == "app", "a repository under a tracked home keeps its project")
        // `/var` and `/private/var` are one folder on a Mac.
        let resolved = notes.path.hasPrefix("/private/") ? String(notes.path.dropFirst("/private".count)) : "/private" + notes.path
        if fm.fileExists(atPath: resolved) {
            check(resolver(home: home).projectID(forWorkingDirectory: resolved) == nil, "home under its other spelling is still home")
        }
        // Records restored from an older build no longer answer.
        let older = resolver(home: root.appendingPathComponent("other"))
        check(older.projectID(forWorkingDirectory: notes.path) == "alex", "fixture: an older build recorded the home repository")
        let restored = resolver(home: home)
        restored.restoreRecordedRepositories(older.recordedRepositories)
        check(restored.projectID(forWorkingDirectory: notes.path) == nil, "a record from an older build no longer answers")
        // A linked worktree of the home repository outside home keeps its
        // saved record after `git worktree remove`.
        let worktree = root.appendingPathComponent("srv/dotfiles-feature", isDirectory: true)
        let admin = home.appendingPathComponent(".git/worktrees/dotfiles-feature", isDirectory: true)
        for folder in [admin, worktree.appendingPathComponent("src")] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("../..\n".utf8).write(to: admin.appendingPathComponent("commondir"))
        try Data("gitdir: \(admin.path)\n".utf8).write(to: worktree.appendingPathComponent(".git"))
        let saved = resolver(home: home)
        check(saved.projectID(forWorkingDirectory: worktree.appendingPathComponent("src").path) == "alex", "fixture: the live worktree of the home repository")
        try fm.removeItem(at: worktree)
        try fm.removeItem(at: admin)
        let reopened = resolver(home: home)
        reopened.restoreRecordedRepositories(saved.recordedRepositories)
        check(reopened.projectID(forWorkingDirectory: worktree.appendingPathComponent("src").path) == "alex", "a removed worktree of the home repository outside home keeps its saved record")
        check(reopened.repositoryIdentity(forWorkingDirectory: worktree.appendingPathComponent("src").path) != nil, "a removed worktree of the home repository outside home keeps its saved identity")
        check(reopened.projectID(forWorkingDirectory: notes.path) == nil, "a plain folder under home still has no project")
        // The same inside home, from the release's record alone (no record of
        // home itself: no walk ever ended there), and beside a plain folder's
        // record while Git still lists the worktree.
        let inside = home.appendingPathComponent("worktrees/dotfiles-inside", isDirectory: true)
        let insideAdmin = home.appendingPathComponent(".git/worktrees/dotfiles-inside", isDirectory: true)
        let insideSource = inside.appendingPathComponent("src")
        for folder in [insideAdmin, insideSource, notes] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        try Data("../..\n".utf8).write(to: insideAdmin.appendingPathComponent("commondir"))
        try Data("\(inside.path)/.git\n".utf8).write(to: insideAdmin.appendingPathComponent("gitdir"))
        try Data("gitdir: \(insideAdmin.path)\n".utf8).write(to: inside.appendingPathComponent(".git"))
        let release = resolver(home: root.appendingPathComponent("homes/other"))
        check(release.projectID(forWorkingDirectory: insideSource.path) == "alex", "fixture: the release records the worktree inside home")
        let onlyWorktree = release.recordedRepositories
        check(release.projectID(forWorkingDirectory: notes.path) == "alex", "fixture: the release records the plain folder too")
        let updated = resolver(home: home)
        updated.restoreRecordedRepositories(release.recordedRepositories)
        let kept = updated.recordedRepositories
        try fm.removeItem(at: inside)
        try fm.removeItem(at: insideAdmin)
        for records in [onlyWorktree, kept] {
            let later = resolver(home: home)
            later.restoreRecordedRepositories(records)
            check(later.projectID(forWorkingDirectory: insideSource.path) == "alex", "a removed worktree of the home repository inside home keeps its saved record")
            check(later.projectID(forWorkingDirectory: notes.path) == nil, "beside it, a plain folder under home still has no project")
        }
        let unexplained = resolver(home: home)
        unexplained.restoreRecordedRepositories(release.recordedRepositories)
        check(unexplained.projectID(forWorkingDirectory: insideSource.path) == nil, "a record nothing explains gives no project")
    } catch {
        check(false, "fixture: \(error)")
    }
    print("#185 home folder repository checks passed")
}
