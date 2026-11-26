import Foundation
import ClaudeVisualizerCore

/// Only Visualizer-owned accounting files under an explicit app-data root.
/// Never enumerates Claude, Codex or Hermes transcript/source directories.
enum VisualizerStorage {
    static var liveDirectory: URL {
        VisualizerPaths.liveDirectory
    }

    static let accumulatorNames = UsageHistoryArchive.fileNames
    static let archiveNames = UsageHistoryArchive.directoryNames

    static func size(at directory: URL) throws -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return 0 }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let entries = fm.enumerator(at: directory, includingPropertiesForKeys: Array(keys),
                                          options: [.skipsHiddenFiles]) else { return 0 }
        var bytes: Int64 = 0
        for case let url as URL in entries {
            let values = try url.resourceValues(forKeys: keys)
            if values.isSymbolicLink == true {
                entries.skipDescendants()
            } else if values.isRegularFile == true {
                bytes += Int64(values.fileSize ?? 0)
            }
        }
        return bytes
    }

    /// Returns the dated backup it made first (the CLI names it), or nil when
    /// there was no app-data folder to clear.
    @discardableResult
    static func clearUsageHistory(at directory: URL) throws -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return nil }
        try UsageHistoryArchive.validate(at: directory)
        let backup = try UsageHistoryArchive.backup(at: directory)
        let ledger = directory.appendingPathComponent("usage-ledger.db")
        if try isRegularFile(ledger) {
            // Never unlink an open SQLite file: another app-owned reader may
            // still hold its WAL. Clear rows transactionally via SQLite instead.
            let store = try UsageLedgerStore(path: ledger.path)
            defer { store.close() }
            try store.clearUsageHistory()
        }
        for name in accumulatorNames {
            let url = directory.appendingPathComponent(name)
            try SecureDirectory(directory).remove(name)
        }
        for name in archiveNames {
            let folder = directory.appendingPathComponent(name, isDirectory: true)
            guard fm.fileExists(atPath: folder.path) else { continue }
            guard try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]).isDirectory == true,
                  try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { continue }
            for file in try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) {
                guard ["json", "md"].contains(file.pathExtension.lowercased()),
                      try isRegularFile(file) else { continue }
                try SecureDirectory(folder).remove(file.lastPathComponent)
            }
        }
        return backup
    }

    static func restoreLastBackup(at directory: URL) throws -> Bool {
        try UsageHistoryArchive.restoreLast(at: directory)
    }

    private static func isRegularFile(_ url: URL) throws -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        return values.isRegularFile == true && values.isSymbolicLink != true
    }
}
