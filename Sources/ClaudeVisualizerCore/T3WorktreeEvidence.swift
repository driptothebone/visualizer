import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// #195: positive evidence that a T3 Code worktree folder belongs to a
/// repository. T3 Code's records are today's values: a project can be
/// pointed at another checkout, and a thread at another folder, without
/// rewriting the rest. A folder's path proves nothing either: T3 Code names
/// a worktree folder after the path of the repository's Git folder and the
/// branch, so another repository cloned at that path, on that branch, gets
/// the very same folder (and Git there registers it). Only T3 Code's own
/// checkpoints inside the repository show which repository a thread ran in.
///
/// T3 Code (v0.1.17) names a worktree folder it creates
/// `<worktrees folder>/<base name of the project folder>/<leaf>`, the leaf
/// being the branch (`/` as `-`, cut to 23 UTF-8 bytes), `-`, and the first
/// 16 hex digits of SHA-256(`<real Git common dir>` NUL `<branch>`), with
/// `-2`, `-3` and so on appended when that folder already exists
/// (`GitVcsDriverCore.createWorktree`). A run's checkpoint is a ref in the
/// Git common dir of the folder its thread's scope names when the run is
/// captured: `refs/t3/orchestration-v2/checkpoints/<K>/ordinal/<n>`, K being
/// base64url (no padding) of the ASCII text of the first 32 hex digits of
/// SHA-256(scope id) (`CheckpointService.scopeRef`, `CHECKPOINT_REFS_PREFIX`),
/// n the run's ordinal. Refs stay when the worktree is removed and move with
/// the repository; T3 Code deletes them when it cleans up a deleted thread
/// or rolls runs back. A thread has one root scope, rewritten (run and
/// folder together) for each run, so its refs are in the repository of
/// every folder it ran in, each run's in that run's. At its start a run
/// also writes the ordinal before its own, as its baseline, into its
/// folder's repository: the first run writes 0, and a run in a new
/// repository writes the previous run's ordinal there too. So only the
/// repository the thread started in holds 0.
///
/// A ref's name cannot tell a run's own checkpoint from the next run's
/// baseline: a thread that ran in A, then B, then A again finds ref 2
/// missing in A at the start of run 3 and writes it there (review 5). What
/// tells them apart is when the ref's commit was written. T3 Code stamps a
/// run's `requestedAt` when it creates the run, stamps a checkpoint's
/// `capturedAt` just before it commits the capture (so the commit is at or
/// after it), and writes a run's baseline only after the run exists (while
/// it is starting, before its `startedAt`). A thread's folder cannot change
/// while a run of it is unfinished (queued included) or a capture is
/// unsettled (`getWorkspaceMoveBlocker`). A copied ref keeps its older
/// commit.
enum T3WorktreeEvidence {
    /// Whether `folder` (T3 Code's recorded worktree folder) belongs to
    /// `repository`, the repository `checkout` resolves to on disk now (whose
    /// Git common dir must sit in a folder of that name). All of:
    /// 1. the folder's name has the shape of T3 Code's fingerprint (a plain
    ///    name can be any repository's; the shape alone proves nothing);
    /// 2. at least one of `threads` (every thread naming the folder; nil:
    ///    not known) has a run;
    /// 3. every one of them with a run ran in this repository, and only
    ///    there: its one root scope names exactly the folder, the run that
    ///    scope was last written for has its ready checkpoint, and the
    ///    repository holds that scope's ref of every one of the thread's
    ///    runs and of 0, the first run's baseline (the baseline a run writes
    ///    into a new repository has the previous run's ordinal). One missing
    ///    ref (a run in another repository, or a ref T3 Code deleted) is not
    ///    proven;
    /// 4. each of those refs was written when its own run was captured
    ///    (`capturedWhenItRan`).
    /// Threads with no run are left out. Read from files only: no Git
    /// process, nothing written. A file that cannot be read (or a reftable
    /// repository) is missing evidence.
    static func establishes(folder raw: String, checkout: String, repository: String,
                            threads: [T3WorktreeProjects.Thread]?) -> Bool {
        let folder = T3WorktreeProjects.key(raw)
        guard hasFingerprintShape(URL(fileURLWithPath: folder).lastPathComponent),
              let threads, threads.count <= maximumThreads,
              let common = commonDirectory(of: checkout),
              URL(fileURLWithPath: common).deletingLastPathComponent().lastPathComponent.lowercased() == repository.lowercased()
        else { return false }
        let ran = threads.filter { !$0.runs.isEmpty }
        guard !ran.isEmpty else { return false }
        let packed = packedCheckpointRefs(commonDirectory: common)
        let reader = GitCommitTime.Reader(commonDirectory: common)
        var checked = 0
        for thread in ran {
            checked += thread.runs.count + 1
            guard checked <= maximumRefs, ranIn(thread, commonDirectory: common, packed: packed, reader: reader) else { return false }
        }
        return true
    }

    /// More threads in one folder, or more refs to look for, is not proven.
    static let maximumThreads = 256
    static let maximumRefs = 16_384

    private static func ranIn(_ thread: T3WorktreeProjects.Thread, commonDirectory: String, packed: [String: String],
                              reader: GitCommitTime.Reader) -> Bool {
        let ordinals = thread.runs.map(\.ordinal)
        guard let root = thread.root, let own = root.ordinal, !ordinals.isEmpty, !thread.overCap,
              ordinals.allSatisfy({ $0 >= 0 }), zip(ordinals, ordinals.dropFirst()).allSatisfy({ $0 < $1 }),
              ordinals.contains(own) else { return false }
        let key = checkpointKey(scope: root.scope)
        var times: [Int: Int64] = [:]
        for ordinal in [0] + ordinals {
            guard let oid = refObject(key + "/ordinal/" + String(ordinal), commonDirectory: commonDirectory, packed: packed),
                  let time = reader.committerTime(oid) else { return false }
            times[ordinal] = time
        }
        return capturedWhenItRan(runs: thread.runs, captured: root.captured, commitTimes: times)
    }

    /// Whether each ref was written when its own run was captured, and ref 0
    /// at the thread's start. For every run n (in ordinal order; T3 Code can
    /// skip an ordinal when a queued run moves past newer ones): its scope
    /// holds n's own ready checkpoint (n's run id, app ordinal n), captured
    /// at C; the ref's commit time t is at or after C; and, R being the next
    /// run's `requestedAt` (whatever that run's status), either there is no
    /// next run, or t is before R (the next run's baseline is written after
    /// R), or the next run was requested before this capture (it was queued,
    /// so the folder could not change in between) and t is at most one
    /// second after C. Ref 0's commit time is between the first run's
    /// `requestedAt` and its own capture. Commit times are whole seconds, so
    /// C and R are compared to them in whole seconds; R and C with each
    /// other in milliseconds. Anything missing or unreadable is not proven.
    ///
    /// Accepted as theoretical: a queued run, the folder removed, the
    /// project pointed at another checkout and the folder recreated from it
    /// (`restoreMissingWorktree`), all within the second after a capture in
    /// that same folder, would pass the one-second allowance.
    static func capturedWhenItRan(runs: [T3WorktreeProjects.Run], captured: [Int: T3WorktreeProjects.Captured],
                                  commitTimes: [Int: Int64]) -> Bool {
        guard let first = runs.first, let firstRequested = first.requestedAt,
              let firstCaptured = captured[first.ordinal]?.capturedAt, let zero = commitTimes[0],
              floorSeconds(firstRequested) <= zero, zero <= floorSeconds(firstCaptured) else { return false }
        for (index, run) in runs.enumerated() {
            guard !run.id.isEmpty, let own = captured[run.ordinal], own.run == run.id, let capturedAt = own.capturedAt,
                  let time = commitTimes[run.ordinal] else { return false }
            let c = floorSeconds(capturedAt)
            guard c <= time else { return false }
            guard index + 1 < runs.count else { continue }
            guard let requested = runs[index + 1].requestedAt else { return false }
            let r = floorSeconds(requested)
            guard time < r || (requested <= capturedAt && time <= c + 1) else { return false }
        }
        return true
    }

    private static func floorSeconds(_ milliseconds: Int64) -> Int64 {
        milliseconds >= 0 ? milliseconds / 1000 : (milliseconds - 999) / 1000
    }

    /// The object a checkpoint ref (`<K>/ordinal/<n>`) names: the loose ref
    /// file first (as Git reads it), else `packed-refs`. A symbolic or
    /// malformed ref is nil.
    private static func refObject(_ ref: String, commonDirectory: String, packed: [String: String]) -> String? {
        let file = commonDirectory + "/" + checkpointPrefix + ref
        if let data = GitCommitTime.readFile(file, maximumBytes: 256) {
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return GitCommitTime.objectID(text) == nil ? nil : text
        }
        var info = stat()
        if lstat(file, &info) == 0 { return nil }   // there, but not a readable regular file
        return packed[ref]
    }

    static let checkpointPrefix = "refs/t3/orchestration-v2/checkpoints/"

    /// T3 Code's checkpoint ref key of a scope (K above).
    static func checkpointKey(scope: String) -> String {
        let hex = SHA256.hash(data: Data(scope.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return Data(hex.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func isOrdinal(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 20 && name.utf8.allSatisfy { (48...57).contains($0) }
    }

    /// `packed-refs` is read once per change of the file (path, size,
    /// modification time, inode): never a stale answer, never re-read per folder.
    private struct PackedState: Equatable {
        let size: Int64
        let seconds: Int
        let nanoseconds: Int
        let inode: UInt64
    }
    private static let packedLock = NSLock()
    nonisolated(unsafe) private static var packed: [String: (state: PackedState, refs: [String: String])] = [:]
    static let maximumPackedRefsBytes: Int64 = 64 << 20

    /// The checkpoint refs `packed-refs` lists, as `<K>/ordinal/<n>`, with
    /// the object each names.
    static func packedCheckpointRefs(commonDirectory: String) -> [String: String] {
        let path = URL(fileURLWithPath: commonDirectory).appendingPathComponent("packed-refs").path
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, Int64(info.st_size) <= maximumPackedRefsBytes else {
            return [:]
        }
        #if canImport(Darwin)
        let state = PackedState(size: Int64(info.st_size), seconds: info.st_mtimespec.tv_sec,
                                nanoseconds: info.st_mtimespec.tv_nsec, inode: UInt64(info.st_ino))
        #else
        let state = PackedState(size: Int64(info.st_size), seconds: info.st_mtim.tv_sec,
                                nanoseconds: info.st_mtim.tv_nsec, inode: UInt64(info.st_ino))
        #endif
        packedLock.lock()
        if let known = packed[path], known.state == state { packedLock.unlock(); return known.refs }
        packedLock.unlock()
        guard let data = FileManager.default.contents(atPath: path), Int64(data.count) == state.size else { return [:] }
        var refs: [String: String] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            guard let space = line.firstIndex(of: " ") else { continue }
            let object = String(line[..<space])
            let name = line[line.index(after: space)...]
            guard name.hasPrefix(checkpointPrefix), GitCommitTime.objectID(object) != nil else { continue }
            let parts = name.dropFirst(checkpointPrefix.count).split(separator: "/", omittingEmptySubsequences: false)
            if parts.count == 3, parts[1] == "ordinal", isOrdinal(String(parts[2])), !parts[0].isEmpty {
                refs[parts.joined(separator: "/")] = object
            }
        }
        packedLock.lock()
        if packed.count >= 64 { packed.removeAll() }
        packed[path] = (state, refs)
        packedLock.unlock()
        return refs
    }

    /// Whether a folder name ends like T3 Code's fingerprint: `-` and 16
    /// lowercase hex digits, or that and `-<n>` (n from 2, no leading zero)
    /// when T3 Code found the folder taken.
    static func hasFingerprintShape(_ leaf: String) -> Bool {
        var bytes = Array(leaf.utf8)
        if let dash = bytes.lastIndex(of: UInt8(ascii: "-")), dash > 0 {
            let number = bytes[(dash + 1)...]
            if !number.isEmpty, number.count <= 9, number.allSatisfy({ (48...57).contains($0) }), number.first != UInt8(ascii: "0"),
               let value = Int(String(decoding: number, as: UTF8.self)), value >= 2,
               dash >= 17, bytes[dash - 17] == UInt8(ascii: "-"),
               bytes[(dash - 16)..<dash].allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) {
                bytes.removeSubrange(dash...)
            }
        }
        guard bytes.count > 17, bytes[bytes.count - 17] == UInt8(ascii: "-") else { return false }
        return bytes.suffix(16).allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// The real path of the Git common dir of the repository `checkout` is in,
    /// as `git rev-parse --git-common-dir` gives it there: the nearest `.git`
    /// up the tree, through a linked worktree's `gitdir` and `commondir`.
    static func commonDirectory(of checkout: String) -> String? {
        guard checkout.hasPrefix("/"), !checkout.hasPrefix("//"), checkout.utf8.count <= 1024 else { return nil }
        let fm = FileManager.default
        var directory = URL(fileURLWithPath: checkout, isDirectory: true).standardizedFileURL
        while true {
            let dotGit = directory.appendingPathComponent(".git")
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) {
                var common = dotGit
                if !isDirectory.boolValue {
                    guard let content = try? String(contentsOf: dotGit, encoding: .utf8),
                          let reference = PathFormatting.gitDirReference(fromDotGitFileContent: content, relativeToDirectory: directory)
                    else { return nil }
                    common = URL(fileURLWithPath: reference)
                    if let relative = try? String(contentsOf: common.appendingPathComponent("commondir"), encoding: .utf8) {
                        let trimmed = relative.trimmingCharacters(in: .whitespacesAndNewlines)
                        common = trimmed.hasPrefix("/") ? URL(fileURLWithPath: trimmed) : common.appendingPathComponent(trimmed)
                    }
                }
                guard let real = realPath(common.standardizedFileURL.path),
                      URL(fileURLWithPath: real).lastPathComponent == ".git" else { return nil }
                return real
            }
            if directory.path == "/" { return nil }
            directory.deleteLastPathComponent()
        }
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
