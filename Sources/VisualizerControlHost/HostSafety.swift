import ClaudeVisualizerCore
import Foundation

/// What the test host refuses, so it can never touch the installed app.
enum HostSafety {
    /// Ports the installed apps listen on: Blob World, the web dashboard, the
    /// Other Mac listener, the retired agent API (8079, still served by
    /// copies older than #192), and Voice Hub (8788), which shares this Mac.
    /// The host never binds them and never dials them.
    static let livePorts: Set<Int> = [
        BlobWorldRuntimePolicy.port,
        Int(DashboardLocalHTTP.port),
        PeerRules.appStatePort,
        8079,
        8788,
    ]

    /// Nil when the folder is safe to use; otherwise one sentence.
    ///
    /// The folder must lie inside this user's temporary folder (the one
    /// macOS assigns, or `$TMPDIR`), compared by physical path, and never
    /// under the home folder: the host writes a key list and a control socket
    /// there, so the app's own folder, other tools' hidden folders in the
    /// home folder and every other real folder are out of reach.
    static func refusal(dataDirectory: URL,
                        environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        let candidate = dataDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        guard candidate != "/" else { return "--data-dir cannot be the root folder" }
        var roots = [VisualizerCLILocal.userTemporaryDirectory()]
        if let temporary = environment["TMPDIR"], !temporary.isEmpty {
            roots.append(URL(fileURLWithPath: temporary, isDirectory: true))
        }
        guard VisualizerCLILocal.isInsideTemporaryFolder(dataDirectory, roots: roots,
                                                         home: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) else {
            return "--data-dir must be a folder inside this user's temporary folder (for example one made with mktemp -d), never under the home folder"
        }
        for live in [VisualizerPaths.appDirectory(), VisualizerPaths.legacyDirectory()] {
            let root = live.resolvingSymlinksInPath().standardizedFileURL.path
            if candidate == root || candidate.hasPrefix(root + "/") || root.hasPrefix(candidate + "/") {
                return "--data-dir overlaps visualizer's own data folder; use a temporary folder"
            }
        }
        return nil
    }

    /// The single port an Other Mac address pins, or a refusal. A bare
    /// address would dial the live Other Mac port, so the host needs an
    /// explicit test port.
    static func pinnedTestPort(forPeerAddress address: String) -> Result<Int, ControlFailure> {
        let candidates = PeerRules.portCandidates(forPeerAddress: address)
        guard candidates.count == 1, let port = candidates.first else {
            return .failure(.usage("test_port_required",
                                   "The test host dials only an explicit test port, such as 100.101.102.103:28078."))
        }
        guard !livePorts.contains(port) else {
            return .failure(.refused("live_port_refused",
                                     "Port \(port) belongs to an installed app; the test host never dials it."))
        }
        return .success(port)
    }
}
