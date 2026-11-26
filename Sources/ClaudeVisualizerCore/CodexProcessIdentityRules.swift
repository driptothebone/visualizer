import Foundation

public enum CodexProcessIdentityRules {
    public static func isTrustedExecutablePath(
        _ executablePath: String,
        homeDirectory: String,
        codexHome: String? = nil
    ) -> Bool {
        let root = codexHome ?? SourceRegistry(environment: [:], homeURL: URL(fileURLWithPath: homeDirectory)).primary(.codex).root.path
        guard !executablePath.isEmpty else { return false }
        let actual = canonicalPath(executablePath)
        let candidates = [
            "\(homeDirectory)/.local/bin/codex",
            "\(root)/packages/standalone/current/bin/codex",
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
        ]
        if candidates.contains(where: { candidate in
            FileManager.default.isExecutableFile(atPath: candidate)
                && canonicalPath(candidate) == actual
        }) {
            return true
        }

        // Self-updates can leave processes on a previous versioned executable.
        // Both known package families use releases/<one component>/bin/codex;
        // never trust a broad ~/.codex/**/codex prefix or the process name alone.
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: actual, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              FileManager.default.isExecutableFile(atPath: actual) else { return false }
        let actualComponents = URL(fileURLWithPath: actual).pathComponents
        for family in ["standalone", "app-server-daemon"] {
            let releasesRoot = canonicalPath(
                "\(root)/packages/\(family)/releases"
            )
            let rootComponents = URL(fileURLWithPath: releasesRoot).pathComponents
            guard actualComponents.count == rootComponents.count + 3,
                  Array(actualComponents.prefix(rootComponents.count)) == rootComponents,
                  actualComponents[rootComponents.count + 1] == "bin",
                  actualComponents[rootComponents.count + 2] == "codex" else { continue }
            let release = actualComponents[rootComponents.count]
            guard !release.isEmpty, release != ".", release != ".." else { continue }
            return true
        }
        return false
    }

    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
    }
}
