import Foundation
#if !CODEX_IDENTITY_STANDALONE_PROBE
import ClaudeVisualizerCore
#endif

private func codexInstallationExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        fputs("FAIL: Codex installation identity: \(message)\n", stderr)
        exit(1)
    }
}

func runCodexInstallationIdentityTests() {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("codex-installation-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    func file(_ relative: String, executable: Bool = true) throws -> URL {
        let url = root.appendingPathComponent(relative)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("synthetic identity fixture".utf8).write(to: url)
        try fm.setAttributes([.posixPermissions: executable ? 0o700 : 0o600], ofItemAtPath: url.path)
        return url
    }
    func trusted(_ url: URL) -> Bool {
        CodexProcessIdentityRules.isTrustedExecutablePath(url.path, homeDirectory: root.path)
    }
    do {
        // Exact package shape captured from the affected machine. No executable
        // is launched; the test never reads a real installation or transcript.
        let daemon = try file(".codex/packages/app-server-daemon/releases/0.162.1-aarch64-apple-darwin/bin/codex")
        codexInstallationExpect(trusted(daemon), "the captured app-server-daemon release must be recognized")
        let olderDaemon = try file(".codex/packages/app-server-daemon/releases/0.162.0-aarch64-apple-darwin/bin/codex")
        codexInstallationExpect(trusted(olderDaemon), "an already-running older daemon release survives an update")
        let standalone = try file(".codex/packages/standalone/releases/fixture/bin/codex")
        codexInstallationExpect(trusted(standalone), "standalone release recognition remains unchanged")
        let current = root.appendingPathComponent(".codex/packages/standalone/current/bin/codex")
        try fm.createDirectory(at: current.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: current, withDestinationURL: standalone)
        codexInstallationExpect(trusted(current), "the existing configured launcher still resolves correctly")

        for relative in [
            "arbitrary/bin/codex",
            ".codex/packages/other-package/releases/fixture/bin/codex",
            ".codex/packages/app-server-daemon-extra/releases/fixture/bin/codex",
            ".codex/packages/app-server-daemon/releases/fixture/extra/bin/codex",
            ".codex/packages/app-server-daemon/releases/fixture/codex",
            ".codex/packages/app-server-daemon/releases/fixture/bin/not-codex",
            ".codex/packages/app-server-daemon/cache/fixture/bin/codex",
        ] {
            let lookalike = try file(relative)
            codexInstallationExpect(!trusted(lookalike), "reject package/path lookalike: \(relative)")
        }
        let nonExecutable = try file(".codex/packages/app-server-daemon/releases/no-execute/bin/codex", executable: false)
        codexInstallationExpect(!trusted(nonExecutable), "a non-executable release file is not trusted")
        let directory = root.appendingPathComponent(".codex/packages/app-server-daemon/releases/directory/bin/codex")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        codexInstallationExpect(!trusted(directory), "a directory named codex is not an executable")
        let missing = root.appendingPathComponent(".codex/packages/app-server-daemon/releases/missing/bin/codex")
        codexInstallationExpect(!trusted(missing), "a missing release executable is not trusted")
        let outside = try file("outside/bin/codex")
        let escape = root.appendingPathComponent(".codex/packages/app-server-daemon/releases/escape/bin/codex")
        try fm.createDirectory(at: escape.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: escape, withDestinationURL: outside)
        codexInstallationExpect(!trusted(escape), "a release symlink escaping the canonical package root is rejected")
        let rootLink = root.appendingPathComponent(".codex/packages/app-server-daemon/releases/linked-release")
        try fm.createSymbolicLink(at: rootLink, withDestinationURL: outside.deletingLastPathComponent().deletingLastPathComponent())
        codexInstallationExpect(!trusted(rootLink.appendingPathComponent("bin/codex")), "a release-directory symlink escaping the root is rejected")
    } catch {
        codexInstallationExpect(false, "isolated fixture setup failed: \(error)")
    }
    print("Codex installation identity checks passed: daemon/standalone releases and narrow trust boundary")
}
