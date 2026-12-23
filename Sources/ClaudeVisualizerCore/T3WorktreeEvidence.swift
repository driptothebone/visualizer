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
    ///    proven.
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
        var checked = 0
        for thread in ran {
            checked += thread.runs.count + 1
            guard checked <= maximumRefs, ranIn(thread, commonDirectory: common, packed: packed) else { return false }
        }
        return true
    }

    /// More threads in one folder, or more refs to look for, is not proven.
    static let maximumThreads = 256
    static let maximumRefs = 16_384

    private static func ranIn(_ thread: T3WorktreeProjects.Thread, commonDirectory: String, packed: Set<String>) -> Bool {
        guard let root = thread.root, let own = root.ordinal, !thread.runs.isEmpty, !thread.overCap,
              thread.runs.allSatisfy({ $0 >= 0 }), thread.runs.contains(own) else { return false }
        let key = checkpointKey(scope: root.scope)
        let fm = FileManager.default
        for ordinal in Set(thread.runs + [0]) {
            let ref = key + "/ordinal/" + String(ordinal)
            if packed.contains(ref) { continue }
            var isDirectory: ObjCBool = false
            let file = URL(fileURLWithPath: commonDirectory).appendingPathComponent(checkpointPrefix + ref).path
            guard fm.fileExists(atPath: file, isDirectory: &isDirectory), !isDirectory.boolValue else { return false }
        }
        return true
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
    nonisolated(unsafe) private static var packed: [String: (state: PackedState, refs: Set<String>)] = [:]
    static let maximumPackedRefsBytes: Int64 = 64 << 20

    /// The checkpoint refs `packed-refs` lists, as `<K>/ordinal/<n>`.
    static func packedCheckpointRefs(commonDirectory: String) -> Set<String> {
        let path = URL(fileURLWithPath: commonDirectory).appendingPathComponent("packed-refs").path
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, Int64(info.st_size) <= maximumPackedRefsBytes else {
            return []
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
        guard let data = FileManager.default.contents(atPath: path), Int64(data.count) == state.size else { return [] }
        var refs: Set<String> = []
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            guard let space = line.firstIndex(of: " ") else { continue }
            let name = line[line.index(after: space)...]
            guard name.hasPrefix(checkpointPrefix) else { continue }
            let parts = name.dropFirst(checkpointPrefix.count).split(separator: "/", omittingEmptySubsequences: false)
            if parts.count == 3, parts[1] == "ordinal", isOrdinal(String(parts[2])), !parts[0].isEmpty {
                refs.insert(parts.joined(separator: "/"))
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
