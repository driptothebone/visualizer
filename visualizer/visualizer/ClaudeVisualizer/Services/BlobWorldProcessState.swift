import Foundation

/// A launch-private handoff between this Visualizer process's scanner and its
/// embedded Blob World listener.
///
/// `~/Library/Application Support/visualizer/state.json` remains the public local export consumed by
/// dashboards and peers. It cannot be Blob World's source because two Visualizer
/// app versions may legitimately run side by side while testing, and each process
/// would otherwise replace the other's snapshot. PID separates live processes;
/// the launch nonce also prevents stale state from a recycled PID being reused.
enum BlobWorldProcessState {
    static let stateURL: URL = {
        reapOrphanedStateFiles()
        let fileName = "visualizer-blob-world-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString).json"
        return FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
    }()

    /// Nothing deletes a launch's state file on quit, so each run left one
    /// orphan behind until the OS's ~3-day temp purge. Best-effort sweep of
    /// prior launches' files whose embedded PID is no longer alive; the live
    /// side-by-side-testing case keeps its file because its PID is running.
    private static func reapOrphanedStateFiles() {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
        guard let entries = try? fm.contentsOfDirectory(atPath: tempDir.path) else { return }
        for entry in entries where entry.hasPrefix("visualizer-blob-world-") && entry.hasSuffix(".json") {
            let parts = entry.dropFirst("visualizer-blob-world-".count).split(separator: "-", maxSplits: 1)
            guard let pidPart = parts.first, let pid = Int32(pidPart) else { continue }
            // kill(pid, 0) probes liveness without signaling; ESRCH = gone.
            if kill(pid, 0) != 0 && errno == ESRCH {
                try? fm.removeItem(at: tempDir.appendingPathComponent(entry))
            }
        }
    }
}
