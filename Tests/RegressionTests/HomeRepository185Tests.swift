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
    } catch {
        check(false, "fixture: \(error)")
    }
    print("#185 home folder repository checks passed")
}
