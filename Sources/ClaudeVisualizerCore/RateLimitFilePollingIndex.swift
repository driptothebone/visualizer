import Foundation

/// Pure index for polling an indefinitely growing directory of per-session
/// rate-limit snapshots. Full metadata refreshes are infrequent; normal polls
/// stat only files already known to be recent plus newly created filenames.
public struct RateLimitFilePollingIndex {
    public static let defaultFullRefreshInterval: TimeInterval = 15 * 60

    private let fullRefreshInterval: TimeInterval
    private var knownFileNames: Set<String> = []
    private var directoryModificationDate: Date?
    private var lastFullRefreshAt: Date?
    public private(set) var recentModificationDates: [String: Date] = [:]

    public init(fullRefreshInterval: TimeInterval = Self.defaultFullRefreshInterval) {
        self.fullRefreshInterval = fullRefreshInterval
    }

    public func requiresDirectoryListing(directoryModificationDate: Date?, now: Date) -> Bool {
        guard let lastFullRefreshAt else { return true }
        if now.timeIntervalSince(lastFullRefreshAt) >= fullRefreshInterval { return true }
        return directoryModificationDate != self.directoryModificationDate
    }

    /// Returns filenames whose modification dates should be read this poll.
    /// Pass the current candidate names when `requiresDirectoryListing` is
    /// true; otherwise the cached recent set is sufficient.
    public mutating func filesToStat(
        directoryModificationDate: Date?,
        candidateFileNames: Set<String>?,
        now: Date
    ) -> Set<String> {
        let needsListing = requiresDirectoryListing(
            directoryModificationDate: directoryModificationDate,
            now: now
        )
        guard needsListing, let candidateFileNames else {
            return Set(recentModificationDates.keys)
        }

        let isFullRefresh = lastFullRefreshAt == nil
            || now.timeIntervalSince(lastFullRefreshAt!) >= fullRefreshInterval
        let existingRecent = Set(recentModificationDates.keys).intersection(candidateFileNames)
        let newFiles = candidateFileNames.subtracting(knownFileNames)

        knownFileNames = candidateFileNames
        recentModificationDates = recentModificationDates.filter {
            candidateFileNames.contains($0.key)
        }
        self.directoryModificationDate = directoryModificationDate

        if isFullRefresh {
            lastFullRefreshAt = now
            return candidateFileNames
        }
        return existingRecent.union(newFiles)
    }

    /// Records all attempted stats. Missing or stale files leave the hot set;
    /// recently modified files remain eligible for the next lightweight poll.
    public mutating func recordStats(
        attemptedFileNames: Set<String>,
        modificationDates: [String: Date],
        cutoff: Date
    ) {
        for fileName in attemptedFileNames {
            if let date = modificationDates[fileName], date >= cutoff {
                recentModificationDates[fileName] = date
            } else {
                recentModificationDates.removeValue(forKey: fileName)
            }
        }
    }
}
