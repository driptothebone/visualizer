#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// A restorable, dated snapshot of only the files removed by Clear usage history.
public enum UsageHistoryArchive {
    public static let fileNames: Set<String> = [
        "weekly-stats.json", "codex-weekly-stats.json", "hermes-weekly-stats.json",
        "opencode-weekly-stats.json", "usage-history.json", "usage-summary.json"
    ]
    public static let directoryNames: Set<String> = [
        "weekly-reports", "codex-weekly-reports", "hermes-weekly-reports", "opencode-weekly-reports"
    ]

    public static func backup(at root: URL, now: Date = Date()) throws -> URL {
        try validate(at: root)
        let fm = FileManager.default
        let backups = root.appendingPathComponent("backups", isDirectory: true)
        try SecureAtomicFileWriter.ensurePrivateDirectory(at: backups)
        let staging = backups.appendingPathComponent(".pending-\(UUID().uuidString)", isDirectory: true)
        try SecureAtomicFileWriter.ensurePrivateDirectory(at: staging)
        do {
            for name in fileNames {
                let source = root.appendingPathComponent(name)
                if try regular(source) { try verifiedCopy(source, staging.appendingPathComponent(name)) }
            }
            for name in directoryNames {
                let source = root.appendingPathComponent(name, isDirectory: true)
                guard try directory(source) else { continue }
                let target = staging.appendingPathComponent(name, isDirectory: true)
                try SecureAtomicFileWriter.ensurePrivateDirectory(at: target)
                for item in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
                    guard ["json", "md"].contains(item.pathExtension.lowercased()), try regular(item) else { continue }
                    try verifiedCopy(item, target.appendingPathComponent(item.lastPathComponent))
                }
            }
            let ledger = root.appendingPathComponent("usage-ledger.db")
            if try regular(ledger) {
                let snapshot = staging.appendingPathComponent("usage-ledger.db")
                try SQLiteSnapshot.copy(from: ledger, to: snapshot)
                try UsageLedgerContentRevision.stripSnapshot(at: snapshot)
            }
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd-HHmmss"
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            let destination = backups.appendingPathComponent("usage-\(formatter.string(from: now))-\(UUID().uuidString.prefix(8))")
            try fm.moveItem(at: staging, to: destination)
            return destination
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    public static func lastBackup(at root: URL) throws -> URL? {
        let backups = root.appendingPathComponent("backups", isDirectory: true)
        guard try directory(backups) else { return nil }
        // Names have second precision plus a random suffix. Sorting only by
        // name can select an older undo point after rapid imports/restores.
        let folders = try FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey])
            .filter { $0.lastPathComponent.hasPrefix("usage-") }
            .filter { try directory($0) }
        let dated: [(url: URL, createdAt: Date)] = try folders.map { url in
            let created = try url.resourceValues(forKeys: [.creationDateKey]).creationDate ?? Date.distantPast
            return (url, created)
        }
        return dated.sorted {
            if $0.createdAt == $1.createdAt { return $0.url.lastPathComponent > $1.url.lastPathComponent }
            return $0.createdAt > $1.createdAt
        }.first?.url
    }

    public static func backupCount(at root: URL) throws -> Int {
        let backups = root.appendingPathComponent("backups", isDirectory: true)
        guard try directory(backups) else { return 0 }
        return try FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { $0.lastPathComponent.hasPrefix("usage-") }
            .filter { try directory($0) }.count
    }

    /// Restores the latest completed backup. The caller refreshes any decoded
    /// in-memory accumulators afterward, just as it does after clearing.
    public static func restoreLast(at root: URL) throws -> Bool {
        guard let backup = try lastBackup(at: root) else { return false }
        // Restoring must never destroy data either: snapshot what is live now
        // (e.g. usage recorded since the clear) before overwriting it. The
        // chosen backup was resolved above, so this new one is not restored.
        try validate(at: root)
        try validate(at: backup)
        _ = try self.backup(at: root)
        let fm = FileManager.default
        let savedLedger = backup.appendingPathComponent("usage-ledger.db")
        let current = root.appendingPathComponent("usage-ledger.db")
        try UsageLedgerCompanion.invalidate(at: current)
        if try regular(savedLedger) {
            // Older writers can archive our publication tables unchanged. Strip
            // admission identity in a private staging copy BEFORE exposing any
            // restored content (never mutate the selected undo point). Readers
            // then fail closed until a writer mints a new incarnation.
            let staging = root.appendingPathComponent(".restore-\(UUID().uuidString)", isDirectory: true)
            try SecureAtomicFileWriter.ensurePrivateDirectory(at: staging)
            defer { try? fm.removeItem(at: staging) }
            let snapshot = staging.appendingPathComponent("usage-ledger.db")
            try SQLiteSnapshot.copy(from: savedLedger, to: snapshot)
            try UsageLedgerContentRevision.stripSnapshot(at: snapshot)
            // SQLite backup safely replaces the content of a live WAL database.
            try SQLiteSnapshot.copy(from: snapshot, to: current)
        } else if try regular(current) {
            // Pre-ledger archives can still replace the exported payloads.
            // Even without a saved DB, the next cycle must rebuild them.
            try UsageLedgerContentRevision.stripSnapshot(at: current)
        }
        for name in fileNames {
            let source = backup.appendingPathComponent(name)
            let destination = root.appendingPathComponent(name)
            if try regular(source) {
                try verifiedCopy(source, destination)
            } else {
                try SecureDirectory(root).remove(name)
            }
        }
        for name in directoryNames {
            let source = backup.appendingPathComponent(name)
            let destination = root.appendingPathComponent(name)
            if try directory(destination) {
                let parent = try SecureDirectory(destination)
                for item in try fm.contentsOfDirectory(at: parent.url, includingPropertiesForKeys: nil) {
                    guard ["json", "md"].contains(item.pathExtension.lowercased()) else { continue }
                    try parent.remove(item.lastPathComponent)
                }
            }
            if try directory(source) {
                try SecureAtomicFileWriter.ensurePrivateDirectory(at: destination)
                let parent = try SecureDirectory(source)
                for item in try fm.contentsOfDirectory(at: parent.url, includingPropertiesForKeys: nil) {
                    guard ["json", "md"].contains(item.pathExtension.lowercased()) else { continue }
                    let bytes = try parent.read(item.lastPathComponent)
                    try SecureDirectory(destination).write(bytes, name: item.lastPathComponent)
                }
            }
        }
        return true
    }

    /// Shared preflight for backup, restore, and clear. Missing files are fine;
    /// links, devices, hard links and unsafe parent directories are errors.
    public static func validate(at root: URL) throws {
        let parent = try SecureDirectory(root)
        for name in fileNames.union(["usage-ledger.db", "usage-ledger.db-wal", "usage-ledger.db-shm", "usage-ledger.db-journal"]) {
            _ = try parent.regular(name)
        }
        for name in directoryNames {
            let folder = root.appendingPathComponent(name)
            guard try directory(folder) else { continue }
            let pinned = try SecureDirectory(folder)
            for item in try FileManager.default.contentsOfDirectory(at: pinned.url, includingPropertiesForKeys: nil) {
                guard ["json", "md"].contains(item.pathExtension.lowercased()) else { continue }
                _ = try pinned.regular(item.lastPathComponent)
            }
        }
    }
    private static func regular(_ url: URL) throws -> Bool {
        try SecureDirectory(url.deletingLastPathComponent()).regular(url.lastPathComponent)
    }
    private static func directory(_ url: URL) throws -> Bool {
        let parent = try SecureDirectory(url.deletingLastPathComponent())
        var info = stat()
        if fstatat(parent.descriptor, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return false }
            throw POSIXError(.EIO)
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw POSIXError(.EPERM) }
        _ = try SecureDirectory(url)
        return true
    }
    private static func verifiedCopy(_ source: URL, _ destination: URL) throws {
        let bytes = try SecureDirectory(source.deletingLastPathComponent()).read(source.lastPathComponent)
        try SecureDirectory(destination.deletingLastPathComponent()).write(bytes, name: destination.lastPathComponent)
    }
}
