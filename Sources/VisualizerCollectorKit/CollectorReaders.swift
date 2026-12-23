import ClaudeVisualizerCore
import Foundation

/// The session readers a running collector registers (docs/LINUX-COLLECTOR-PLAN.md,
/// P7): P3's Claude Code and Codex readers and P4's Hermes and OpenCode
/// readers, each rooted where the Mac's `SourceRegistry` finds the tool
/// (`CLAUDE_CONFIG_DIR`, `CODEX_HOME`, `HERMES_HOME`, `XDG_DATA_HOME`, else
/// the conventional folders in the home directory).
///
/// The registry is resolved once, at start, with no file checks: a tool that
/// is not installed simply has no files, so its reader reports no sessions.
/// The Claude reader also reads T3 Code's own Claude folders (#194), which it
/// looks for again every few seconds.
public enum CollectorReaders {
    /// The providers `standard` registers, in order.
    public static let providers = ["claude", "codex", "hermes", "opencode", "antigravity"]

    /// The home folder the tools themselves use: `$HOME` when it is an
    /// absolute path (Claude Code, Codex, Hermes and OpenCode all resolve
    /// their folders from it), else this user's entry in the user database.
    /// On Linux, Foundation's `homeDirectoryForCurrentUser` and
    /// `NSHomeDirectory()` read only the user database, so a collector run
    /// with another `HOME` would read a different home than the tools write.
    public static func homeURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let home = environment["HOME"], home.hasPrefix("/") {
            return URL(fileURLWithPath: home, isDirectory: true).standardizedFileURL
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// - Parameter machineID: the machine part of Hermes' presentation ids
    ///   (`HermesConversationRules.presentationID`). The daemon passes the
    ///   ledger's machine digest, never a raw machine id.
    public static func standard(environment: [String: String] = ProcessInfo.processInfo.environment,
                                homeURL: URL? = nil,
                                machineID: String, timeZone: TimeZone = .current,
                                provenanceDirectory: URL? = nil) -> [SessionCollector] {
        let homeURL = homeURL ?? Self.homeURL(environment: environment)
        // T3 Code's own Claude folders are looked for by the Claude reader
        // itself, again every few seconds (#194), not once here.
        let sources = SourceRegistry(environment: environment, homeURL: homeURL, health: { _ in .found },
                                     profileNames: { _ in [] }, fileExists: { _ in false },
                                     t3ClaudeHomes: { _ in [] }, t3CodexHomes: { _ in [] })
        let titles = T3ThreadTitles(home: homeURL, provenanceDirectory: provenanceDirectory)
        return [
            T3NamedCollector(base: ClaudeCodeCollector(sources: sources, timeZone: timeZone, captureDirectory: provenanceDirectory) {
                titles.conversations(provider: "claude", sessions: $0)
            }, titles: titles),
            T3NamedCollector(base: CodexCollector(sources: sources, timeZone: timeZone) {
                titles.conversations(provider: "codex", sessions: $0)
            }, titles: titles),
            HermesCollector(root: HermesCollector.defaultRoot(environment: environment, home: homeURL),
                            machineID: machineID),
            T3NamedCollector(base: OpenCodeCollector.standard(environment: environment, home: homeURL), titles: titles),
            // Issue #11: T3 Code's Antigravity threads (their own titles).
            AntigravityCollector.standard(home: homeURL),
        ]
    }
}
