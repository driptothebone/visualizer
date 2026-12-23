import Foundation
import ClaudeVisualizerCore
import Darwin

actor CodexProviderScanService {
    enum PIDLookup: Sendable {
        case observation(Int?)
        case unavailable
    }

    private let registryReader: @Sendable () -> SourceRegistry
    private var registry: SourceRegistry { registryReader() }
    init(registryReader: @escaping @Sendable () -> SourceRegistry = { .current }) {
        self.registryReader = registryReader
    }

    func findCodexPid(processTable: [ProcessTableEntry]? = KernelProcessTable.snapshot()) -> PIDLookup {
        guard let pids = allCodexPids(processTable: processTable) else { return .unavailable }
        return .observation(pids.first)
    }

    /// Reads the account quota from recent rollouts when **no Codex process is
    /// live**, so `codexFullScan`'s early return does not also discard quota.
    ///
    /// A `codex exec` / Hermes one-shot writes its `token_count.rate_limits`
    /// and exits within seconds. The session-row scan correctly returns early
    /// once no process remains — there is nothing to display — but the windows
    /// that turn reported are still the freshest account-level reading. Without
    /// this, a machine that only runs headless Codex never populates
    /// `rateLimits.codex` at all, and a machine that runs it interactively only
    /// does so if a 3-second scan happens to land inside the live window
    /// (F-078).
    ///
    /// `alreadyHarvested` maps rollout path → the modification date last read,
    /// so a finished rollout is parsed once on change rather than every scan.
    func harvestQuotaFromRecentRollouts(
        codexSessionsDir: String,
        weekStart: Date,
        alreadyHarvested: [String: Date],
        readingsCountFrom: Date? = nil
    ) -> (rateLimits: RateLimits?, harvested: [String: Date]) {
        let paths = quotaHarvestCandidates(basedir: codexSessionsDir)
        var harvested: [String: Date] = [:]
        var merged: RateLimits?

        for (path, modDate) in paths {
            harvested[path] = modDate
            // Unchanged since the last harvest: its quota is already folded
            // into the scanner's sticky `codexRateLimits`.
            if alreadyHarvested[path] == modDate { continue }

            autoreleasepool {
                let state = CodexParserState()
                CodexParser.parseIncremental(from: path, into: state, weekStart: weekStart)
                merged = ScannerDecisionRules.mergeRateLimits(
                    merged,
                    state.latestRateLimits?.observed(since: readingsCountFrom)
                )
            }
        }

        return (merged, harvested)
    }

    /// #194: `roots` are the primary Codex `sessions` folder and T3 Code's
    /// own (`CodexSessionRoots`); `listed` the ones read this pass. Without
    /// T3 Code's folders that is the primary folder alone, as before.
    func rolloutSelection(
        roots: CodexSessionRoots,
        listed: [String],
        previousSessionIds: Set<String>,
        processTable: [ProcessTableEntry]? = KernelProcessTable.snapshot()
    ) -> (openPaths: Set<String>, ownerPids: [String: Int], visiblePaths: [String])? {
        guard let ownerPids = codexOpenRolloutOwners(processTable: processTable, roots: roots, listed: listed) else { return nil }
        let openPaths = Set(ownerPids.keys)
        guard let recentPaths = findRecentCodexJsonls(roots: roots, listed: listed) else {
            return nil
        }
        let selection = CodexRolloutVisibility.selectVisibleRollouts(
            recentPaths: recentPaths,
            openPaths: openPaths,
            previousSessionIds: previousSessionIds
        )
        return (openPaths, ownerPids, selection.visiblePaths)
    }

    func currentLiveCodexSessionIds(roots: CodexSessionRoots, listed: [String], weekStart: Date,
                                    processTable: [ProcessTableEntry]? = KernelProcessTable.snapshot()) -> Set<String>? {
        guard let owners = codexOpenRolloutOwners(processTable: processTable, roots: roots, listed: listed) else { return nil }
        let openRolloutPaths = Set(owners.keys)
        guard let recentPaths = findRecentCodexJsonls(roots: roots, listed: listed) else {
            return nil
        }
        let selection = CodexRolloutVisibility.selectVisibleRollouts(
            recentPaths: recentPaths,
            openPaths: openRolloutPaths,
            previousSessionIds: []
        )
        let parsedRollouts = selection.visiblePaths.map { path in
            let state = CodexParserState()
            CodexParser.parseIncremental(from: path, into: state, weekStart: weekStart)
            let stats = CodexParser.snapshot(from: state, jsonlPath: path, weekStart: weekStart)
            return CodexParsedRolloutState(
                path: path,
                sessionId: CodexRolloutVisibility.sessionId(fromRolloutPath: path),
                isOpen: openRolloutPaths.contains(path),
                currentTaskIsActive: stats.currentTaskIsActive
            )
        }

        return CodexRolloutVisibility.selectDisplayableParsedRollouts(
            candidates: parsedRollouts,
            previousSessionIds: []
        ).displaySessionIds
    }

    /// The last `withinDays` days of rollouts in every Codex `sessions`
    /// folder (#194: T3 Code's own too, for history and weekly totals), the
    /// primary folder's first and a rollout copied into two folders once. A
    /// dated folder of the primary one that cannot be read makes this nil, as
    /// before; one of a T3 Code folder leaves that folder out.
    func listCodexJsonlPaths(withinDays: Int) -> [String]? {
        let roots = CodexSessionRoots(registry: registry)
        guard let primary = listCodexJsonlPaths(basedir: roots.primary, withinDays: withinDays) else { return nil }
        guard !roots.additional.isEmpty else { return primary }
        let extra = roots.additional.flatMap { listCodexJsonlPaths(basedir: $0, withinDays: withinDays) ?? [] }
        return CodexSessionRoots.distinctByFileName(primary + extra, path: { $0 })
    }

    private func listCodexJsonlPaths(basedir: String, withinDays: Int) -> [String]? {
        let fm = FileManager.default
        let calendar = Calendar.current
        let now = Date()
        var paths: [String] = []

        for dayOffset in 0..<withinDays {
            guard let targetDate = calendar.date(byAdding: .day, value: -dayOffset, to: now) else { continue }
            let year = calendar.component(.year, from: targetDate)
            let month = String(format: "%02d", calendar.component(.month, from: targetDate))
            let day = String(format: "%02d", calendar.component(.day, from: targetDate))
            let dirPath = "\(basedir)/\(year)/\(month)/\(day)"
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: dirPath, isDirectory: &isDirectory) else { continue }
            guard isDirectory.boolValue,
                  let files = try? fm.contentsOfDirectory(atPath: dirPath) else {
                return nil
            }

            for file in files where file.hasSuffix(".jsonl") {
                paths.append("\(dirPath)/\(file)")
            }
        }

        return paths
    }

    func findCodexJsonlPath(for sessionId: String, withinDays: Int = 14) -> String? {
        guard let paths = listCodexJsonlPaths(withinDays: withinDays) else { return nil }
        for path in paths {
            if CodexRolloutVisibility.sessionId(fromRolloutPath: path) == sessionId {
                return path
            }
        }
        return nil
    }

    /// Enumerates today's + yesterday's rollout files with their mod dates.
    /// Pure selection happens in Core (`CodexRolloutVisibility`, F-097 item 7).
    /// `strictDirectoryRead: true` mirrors the session path's IO contract —
    /// a date directory that EXISTS but cannot be read invalidates the whole
    /// enumeration (returns nil) rather than silently dropping a day.
    private func enumerateRecentRolloutFiles(
        basedir: String,
        strictDirectoryRead: Bool
    ) -> [CodexRolloutVisibility.DatedFile]? {
        let fm = FileManager.default
        let calendar = Calendar.current
        let now = Date()
        var files: [CodexRolloutVisibility.DatedFile] = []

        for dayOffset in 0...1 {
            guard let targetDate = calendar.date(byAdding: .day, value: -dayOffset, to: now) else { continue }
            let year = calendar.component(.year, from: targetDate)
            let month = String(format: "%02d", calendar.component(.month, from: targetDate))
            let day = String(format: "%02d", calendar.component(.day, from: targetDate))

            let dirPath = "\(basedir)/\(year)/\(month)/\(day)"
            if strictDirectoryRead {
                var isDirectory: ObjCBool = false
                guard fm.fileExists(atPath: dirPath, isDirectory: &isDirectory) else { continue }
                guard isDirectory.boolValue, let names = try? fm.contentsOfDirectory(atPath: dirPath) else {
                    return nil
                }
                files.append(contentsOf: datedJsonlFiles(in: dirPath, names: names))
            } else {
                guard let names = try? fm.contentsOfDirectory(atPath: dirPath) else { continue }
                files.append(contentsOf: datedJsonlFiles(in: dirPath, names: names))
            }
        }
        return files
    }

    private func datedJsonlFiles(in dirPath: String, names: [String]) -> [CodexRolloutVisibility.DatedFile] {
        let fm = FileManager.default
        return names.compactMap { file in
            guard file.hasSuffix(".jsonl") else { return nil }
            let fullPath = "\(dirPath)/\(file)"
            guard let attrs = try? fm.attributesOfItem(atPath: fullPath),
                  let modDate = attrs[.modificationDate] as? Date else { return nil }
            return CodexRolloutVisibility.DatedFile(path: fullPath, modDate: modDate)
        }
    }

    /// Newest rollouts eligible for the account-quota harvest, most recent
    /// first. Uses `quotaHarvestWindow` rather than the session-visibility
    /// `recentRolloutWindow`, and applies no ±10-minute clustering: quota is an
    /// account fact, so an isolated one-shot turn hours after the previous one
    /// is exactly the reading that matters.
    private func quotaHarvestCandidates(basedir: String) -> [(path: String, modDate: Date)] {
        let files = enumerateRecentRolloutFiles(basedir: basedir, strictDirectoryRead: false) ?? []
        return CodexRolloutVisibility.quotaHarvestSelection(
            files: files,
            now: Date(),
            window: DomainTiming.Codex.quotaHarvestWindow,
            limit: DomainTiming.Codex.quotaHarvestFileLimit
        ).map { ($0.path, $0.modDate) }
    }

    private func findRecentCodexJsonls(roots: CodexSessionRoots, listed: [String]) -> [String]? {
        var files: [CodexRolloutVisibility.DatedFile] = []
        for basedir in listed {
            if let found = enumerateRecentRolloutFiles(basedir: basedir, strictDirectoryRead: true) {
                files += found
            } else if basedir == roots.primary {
                // The primary folder unreadable: the pass is unread, as before.
                return nil
            }
            // A T3 Code folder that cannot be read is left out on its own.
        }
        if listed.count > 1 {
            files = CodexSessionRoots.distinctByFileName(files, path: \.path)
        }
        return CodexRolloutVisibility.recentSessionSelection(
            files: files,
            now: Date(),
            window: DomainTiming.Codex.recentRolloutWindow,
            clusterWindow: DomainTiming.Codex.recentRolloutClusterWindow
        )
    }

    private func codexOpenRolloutOwners(processTable: [ProcessTableEntry]?, roots: CodexSessionRoots,
                                        listed: [String]) -> [String: Int]? {
        guard let pidList = allCodexPids(processTable: processTable) else { return nil }
        guard !pidList.isEmpty else { return [:] }

        let identitiesBefore = codexProcessIdentities(for: pidList)

        // libproc is lsof's own data source. Reading the live descriptors each
        // round also notices an existing process opening/closing a rollout;
        // a PID-only cache cannot do that without delaying new sessions.
        // Kernel vnode paths use real paths (resolved temp folders, symlinked homes).
        // Publish the configured spelling so it still joins directory results.
        // #194: every listed folder is matched; each pid's descriptors are
        // read once. The primary folder unresolvable is unread, as before.
        guard let matcher = roots.openFileMatcher(listed: listed, realPath: { folder in
            guard let resolved = realpath(folder, nil) else { return nil }
            defer { free(resolved) }
            return String(cString: resolved)
        }) else { return nil }
        // #206, as the Linux collector reads them: a process that ended (or
        // became another program) while it was read holds nothing and is
        // left out; one that is still the same Codex process but whose
        // descriptors cannot be listed makes the pass unread.
        var owners: [String: Int] = [:]
        for pid in pidList {
            guard let before = identitiesBefore[pid] else { continue }
            guard let paths = Self.openVnodePaths(pid: pid) else {
                if codexProcessIdentity(for: pid) != before { continue }
                return nil
            }
            guard codexProcessIdentity(for: pid) == before else { continue }
            for path in paths {
                guard let configured = matcher.configuredPath(forOpenPath: path) else { continue }
                owners[configured] = pid
            }
        }
        return owners
    }

    /// Bounded in-process descriptor enumeration. Failure is unavailable, not
    /// an empty owner set; identity is checked on both sides by the caller.
    nonisolated static func openVnodePaths(pid: Int) -> [String]? {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let needed = proc_pidinfo(Int32(pid), PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0, needed <= 8192 * stride else { return nil }
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 32)
        let bytes = fds.count * stride
        let read = fds.withUnsafeMutableBytes {
            proc_pidinfo(Int32(pid), PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard read > 0, read < bytes else { return nil }
        var paths: [String] = []
        for fd in fds.prefix(Int(read) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let size = MemoryLayout<vnode_fdinfowithpath>.size
            let read = withUnsafeMutableBytes(of: &info) {
                proc_pidfdinfo(Int32(pid), fd.proc_fd, PROC_PIDFDVNODEPATHINFO, $0.baseAddress, Int32($0.count))
            }
            if read != size {
                // #206: a descriptor closed during enumeration holds nothing
                // now (the Linux collector skips an unreadable link too).
                // Failing the whole pass here left a busy Codex process, such
                // as one T3 Code runs, blinding every scan.
                continue
            }
            let path = withUnsafeBytes(of: info.pvip.vip_path) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            paths.append(path)
        }
        return paths
    }

    /// Every trusted live Codex process. #134: the candidates come from one
    /// in-process read of the kernel's process table (`pgrep -x codex`'s own
    /// source) instead of a `/usr/bin/pgrep` child on every three-second scan.
    /// An unreadable table or more candidates than the bound is unavailable
    /// (nil), as a failed or over-long pgrep listing was.
    private func allCodexPids(processTable: [ProcessTableEntry]?) -> [Int]? {
        // #206: only this user's processes can hold this user's rollouts;
        // another account's Codex processes never count toward the bound.
        let uid = UInt32(getuid())
        guard let table = processTable,
              let candidates = ProcessTableRules.bounded(
                  ProcessTableRules.pids(named: "codex", in: table.filter { $0.effectiveUID == uid }),
                  maximumCount: DomainTiming.Codex.processPIDLimit
              ) else { return nil }
        var trusted: [Int] = []
        for candidate in candidates {
            guard let isTrusted = trustedCodexPID(candidate) else { return nil }
            if isTrusted { trusted.append(candidate) }
        }
        return trusted
    }

    private func trustedCodexPID(_ pid: Int) -> Bool? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * 1024)
        let length = proc_pidpath(Int32(pid), &buffer, UInt32(buffer.count))
        // #206: a process whose program cannot be read (it ended, is a
        // zombie, or is another user's) is no Codex session of this user's,
        // as on Linux, where such a process has no executable path. It used
        // to make every pass unread while it existed.
        guard length > 0 else { return false }
        let executablePath = String(cString: buffer)
        return CodexProcessIdentityRules.isTrustedExecutablePath(
            executablePath,
            homeDirectory: registry.homeURL.path,
            codexHome: registry.primary(.codex).root.path
        )
    }

    private struct CodexProcessIncarnation: Equatable {
        let executablePath: String
        let startedSeconds: UInt64
        let startedMicroseconds: UInt64
    }

    /// Each process that is still a trusted Codex process; one that ended in
    /// between is left out.
    private func codexProcessIdentities(for pids: [Int]) -> [Int: CodexProcessIncarnation] {
        var result: [Int: CodexProcessIncarnation] = [:]
        for pid in pids {
            if let identity = codexProcessIdentity(for: pid) { result[pid] = identity }
        }
        return result
    }

    private func codexProcessIdentity(for pid: Int) -> CodexProcessIncarnation? {
        guard pid > 0, pid <= Int(Int32.max) else { return nil }

        func bsdInfo() -> proc_bsdinfo? {
            var info = proc_bsdinfo()
            let readSize = withUnsafeMutableBytes(of: &info) { buffer in
                proc_pidinfo(Int32(pid), PROC_PIDTBSDINFO, 0, buffer.baseAddress, Int32(buffer.count))
            }
            return readSize == Int32(MemoryLayout<proc_bsdinfo>.size) ? info : nil
        }

        guard let before = bsdInfo() else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * 1024)
        let length = proc_pidpath(Int32(pid), &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let executablePath = String(cString: buffer)
        guard CodexProcessIdentityRules.isTrustedExecutablePath(
            executablePath,
            homeDirectory: registry.homeURL.path,
            codexHome: registry.primary(.codex).root.path
        ), let after = bsdInfo(),
              before.pbi_start_tvsec == after.pbi_start_tvsec,
              before.pbi_start_tvusec == after.pbi_start_tvusec else { return nil }

        return CodexProcessIncarnation(
            executablePath: executablePath,
            startedSeconds: UInt64(after.pbi_start_tvsec),
            startedMicroseconds: UInt64(after.pbi_start_tvusec)
        )
    }

}
