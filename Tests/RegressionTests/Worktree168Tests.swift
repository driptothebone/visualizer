import Foundation
import ClaudeVisualizerCore

/// #168 on the Mac: the automounter shortcut still applies. `/home`, `/net`
/// and `/Network` are autofs roots on macOS (each lookup waits ~0.15 s), and a
/// path there was imported from a Linux machine: it is never walked. The
/// Linux side (no root skipped, worktrees and checkouts under `/home` resolve)
/// is `Tests/CollectorLinuxTests/LinuxWorktreeProjectTests.swift`.
func runWorktree168MacTests() {
    func check(_ value: Bool, _ message: String) {
        if !value { fputs("FAIL #168: \(message)\n", stderr); exit(1) }
    }
    check(UsageProjectResolver.automountRoots == ["/home", "/net", "/Network"], "the macOS automounter roots")
    do {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("worktree168-\(UUID().uuidString)", isDirectory: true)
        let repo = root.appendingPathComponent("mac-repo", isDirectory: true)
        try fm.createDirectory(at: repo.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let resolver = UsageProjectResolver(homeDirectory: root, terminalHomes: [], temporaryRoots: [])
        check(resolver.projectID(forWorkingDirectory: repo.path) == "mac-repo", "a local repository resolves")
        // The same folder spelled under each root: refused before any disk
        // access, so no autofs wait.
        for top in UsageProjectResolver.automountRoots {
            check(resolver.projectID(forWorkingDirectory: top + "/.." + repo.path) == nil, "\(top) is not walked on the Mac")
            check(UsageProjectResolver.shared.projectID(forWorkingDirectory: top + "/.." + repo.path) == nil,
                  "\(top) is not walked by the shared resolver")
        }
    } catch {
        check(false, "fixture: \(error)")
    }
    print("#168 macOS resolver checks passed")
}
