import Foundation
import ClaudeVisualizerCore

struct ClaudeHookLogSnapshot: Sendable {
    let counts: [String: Int]
    let entries: [String: [HookBlockEntry]]
    let recentEntries: [HookBlockEntry]
}

struct ClaudeRateLimitPollResult: Sendable {
    let changed: Bool
    let rateLimits: RateLimits?
}

enum ClaudeDirectoryScan: Sendable {
    case contents([String])
    case unavailable
}

actor ClaudeProviderScanService {
    private var hookLogState = IncrementalLineReaderState()
    private var hookLogAccumulator = HookLogAccumulator()
    private var rateLimitFileIndex = RateLimitFilePollingIndex()
    /// #194: which captures count for the primary account, and whether
    /// those changed since the last delivery.
    private var capturePoll = ClaudeCapturePoll()
    /// When each statusline file's reading last CHANGED (s127) — a rewrite of
    /// an unchanged cached reading must not look like a fresh observation.
    private var rateLimitObservationClock = ClaudeStatuslineRateLimits.ObservationClock()

    private static let hookDateFormatter: DateFormatter = {
        let f = DateFormatter()
        // Pin to POSIX locale so fixed-format parsing isn't affected by the
        // user's locale (Apple's documented `DateFormatter` gotcha — without
        // this, locales using non-Latin digits or non-Gregorian calendars
        // can fail to parse Claude's standard timestamps, which would silently
        // drop BLOCKED entries via `HookLogParser.appendContinuation`).
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    func directoryContents(atPath path: String) -> [String]? {
        try? FileManager.default.contentsOfDirectory(atPath: path)
    }

    func authoritativeDirectoryContents(atPath path: String) -> ClaudeDirectoryScan {
        do {
            return .contents(try FileManager.default.contentsOfDirectory(atPath: path))
        } catch {
            return .unavailable
        }
    }

    func authoritativeOptionalDirectoryContents(atPath path: String) -> ClaudeDirectoryScan {
        do {
            return .contents(try FileManager.default.contentsOfDirectory(atPath: path))
        } catch {
            if OptionalDirectoryAuthority.isVerifiedMissing(error) {
                return .contents([])
            }
            return .unavailable
        }
    }

    /// Every live process named exactly `claude` (what `pgrep -x claude`
    /// printed). This sits on the 1-second fast-scan hot path: #134 replaced
    /// the `/usr/bin/pgrep` child (a fork, an exec and a temp file every
    /// second) with one in-process read of the kernel's process table. A
    /// sysctl cannot wedge this actor the way a stuck pgrep once did (s111).
    /// An unreadable table reads as no processes, as a failed pgrep did.
    func liveClaudePids() -> [Int] {
        guard let table = KernelProcessTable.snapshot() else { return [] }
        return ProcessTableRules.pids(named: "claude", in: table)
    }

    func hookLogSnapshot() -> ClaudeHookLogSnapshot {
        parseHookLog()
        let oldestRecentHookBlock = Date().addingTimeInterval(-DomainTiming.RecentEvents.hookListWindow)
        let recentHookBlocks = Array(
            hookLogAccumulator.allEntries
                .filter { $0.timestamp > oldestRecentHookBlock }
                .suffix(3)
        )
        return ClaudeHookLogSnapshot(
            counts: hookLogAccumulator.counts,
            entries: hookLogAccumulator.entries,
            recentEntries: recentHookBlocks
        )
    }

    private var lastSnapshotPruneAt: Date = .distantPast

    func pruneOldRateLimitSnapshots(directory: String, now: Date = Date()) {
        guard now.timeIntervalSince(lastSnapshotPruneAt) >= 24 * 60 * 60 else { return }
        lastSnapshotPruneAt = now
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory) else { return }
        let snapshots: [RateLimitSnapshotPruning.Snapshot] = names.compactMap { name in
            guard name.hasPrefix("rate-limits-"), name.hasSuffix(".json") else { return nil }
            let path = "\(directory)/\(name)"
            guard let attributes = try? fm.attributesOfItem(atPath: path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let modified = attributes[.modificationDate] as? Date else { return nil }
            // The hook's present format is one snapshot per session. Optional
            // --snapshot- suffixes from future writers share the same session.
            let stem = String(name.dropFirst("rate-limits-".count).dropLast(".json".count))
            let sessionID = stem.components(separatedBy: "--snapshot-").first ?? stem
            return .init(name: name, sessionID: sessionID, modifiedAt: modified)
        }
        for name in RateLimitSnapshotPruning.namesToRemove(snapshots, now: now) {
            try? fm.removeItem(atPath: "\(directory)/\(name)")
        }
    }

    /// `readingsCountFrom` is this Mac's last account switch (issue #4):
    /// readings observed earlier belong to the previous account and are
    /// dropped BEFORE the merge, which would otherwise let them win on a later
    /// reset. `ownership` (#194) keeps out, also before the merge, a capture
    /// whose session ran in another Claude folder (T3 Code's own can be
    /// signed in to another account).
    func rateLimitsIfChanged(
        directory: String,
        recencyWindow: TimeInterval,
        readingsCountFrom: Date? = nil,
        ownership: ClaudeCaptureOwnership
    ) -> ClaudeRateLimitPollResult {
        pruneOldRateLimitSnapshots(directory: directory)
        let fm = FileManager.default
        let now = Date()
        let directoryModDate = (try? fm.attributesOfItem(atPath: directory))?[.modificationDate] as? Date
        let needsListing = rateLimitFileIndex.requiresDirectoryListing(
            directoryModificationDate: directoryModDate,
            now: now
        )
        let candidateNames: Set<String>? = needsListing
            ? Set((try? fm.contentsOfDirectory(atPath: directory))?.filter {
                $0.hasPrefix("rate-limits") && $0.hasSuffix(".json")
            } ?? [])
            : nil
        let filesToStat = rateLimitFileIndex.filesToStat(
            directoryModificationDate: directoryModDate,
            candidateFileNames: candidateNames,
            now: now
        )

        var modificationDates: [String: Date] = [:]
        for fileName in filesToStat {
            let path = "\(directory)/\(fileName)"
            if let date = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date {
                modificationDates[fileName] = date
            }
        }
        rateLimitFileIndex.recordStats(
            attemptedFileNames: filesToStat,
            modificationDates: modificationDates,
            cutoff: now.addingTimeInterval(-recencyWindow)
        )

        let recentFiles = Dictionary(uniqueKeysWithValues:
            rateLimitFileIndex.recentModificationDates.map {
                ("\(directory)/\($0.key)", $0.value)
            }
        )
        // A round where only captures that do not count changed is no change.
        guard let countedFiles = capturePoll.countedFilesIfChanged(
            recentFiles, readingsCountFrom: readingsCountFrom, ownership: ownership,
            contents: { fm.contents(atPath: $0) }
        ) else {
            return ClaudeRateLimitPollResult(changed: false, rateLimits: nil)
        }
        return ClaudeRateLimitPollResult(
            changed: true,
            rateLimits: RateLimits.load(files: countedFiles, clock: &rateLimitObservationClock, readingsCountFrom: readingsCountFrom)
        )
    }

    private func parseHookLog() {
        let logPath = SourceRegistry.current.primary(.claude).root.appendingPathComponent("hook_log.txt").path
        let fm = FileManager.default
        let fileSize = (try? fm.attributesOfItem(atPath: logPath))?[.size] as? Int ?? 0
        let plan = IncrementalLineReader.plan(fileSize: fileSize, previous: hookLogState)
        if plan.didReset {
            hookLogAccumulator = HookLogAccumulator()
        }
        hookLogState = plan.state

        guard plan.offset < fileSize,
              let fh = FileHandle(forReadingAtPath: logPath) else { return }
        defer { try? fh.close() }

        fh.seek(toFileOffset: UInt64(plan.offset))
        let newData = fh.readDataToEndOfFile()
        guard let result = IncrementalLineReader.reduce(
            newData: newData,
            readOffset: plan.offset,
            previous: hookLogState,
            didReset: plan.didReset
        ) else {
            return
        }

        hookLogState = result.state
        hookLogAccumulator = HookLogParser.reduce(
            lines: result.lines,
            previous: hookLogAccumulator,
            parseDate: { Self.hookDateFormatter.date(from: $0) }
        )
    }
}
