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
/// repository, and that a thread ran in its folder. T3 Code's records are
/// today's values: a project can be pointed at another checkout, and a
/// stopped thread at another folder, without rewriting the rest. So the
/// checkout's repository counts for a folder only when that repository
/// itself shows the folder. Folder names never do: T3 Code names a
/// worktree's parent after the project folder, which any repository can share.
///
/// T3 Code (v0.1.17) names a worktree folder it creates
/// `<worktrees folder>/<base name of the project folder>/<leaf>`, the leaf
/// being the branch (`/` as `-`, cut to 23 UTF-8 bytes), `-`, and the first
/// 16 hex digits of SHA-256(`<real Git common dir>` NUL `<branch>`)
/// (`GitVcsDriverCore.createWorktree`, the common dir from
/// `git rev-parse --git-common-dir`, made absolute and real). Its checkpoints
/// are refs in the Git common dir the session ran in:
/// `refs/t3/orchestration-v2/checkpoints/<K>/ordinal/<n>`, K being base64url
/// (no padding) of the ASCII text of the first 32 hex digits of
/// SHA-256(scope id) (`CheckpointService.scopeRef`, `CHECKPOINT_REFS_PREFIX`).
/// They stay when the worktree is removed and move with the repository.
enum T3WorktreeEvidence {
    /// Whether `folder` (T3 Code's recorded worktree folder) belongs to
    /// `repository`, the repository `checkout` resolves to on disk now (whose
    /// Git common dir must sit in a folder of that name). Any one of:
    /// 1. Git in that repository registers exactly that folder as a worktree;
    /// 2. the folder's name carries the fingerprint of that repository's
    ///    common dir and a branch a thread naming the folder records;
    /// 3. that repository holds a T3 Code checkpoint of a scope that ran in
    ///    exactly that folder (`scopes`).
    /// Read from files only: no Git process, nothing written. A file that
    /// cannot be read (or a reftable repository) is missing evidence.
    static func establishes(folder raw: String, checkout: String, repository: String, branches: [String],
                            scopes: [String] = []) -> Bool {
        let folder = T3WorktreeProjects.key(raw)
        guard let common = commonDirectory(of: checkout),
              URL(fileURLWithPath: common).deletingLastPathComponent().lastPathComponent.lowercased() == repository.lowercased()
        else { return false }
        if registered(folder: folder, commonDirectory: common) { return true }
        let leaf = URL(fileURLWithPath: folder).lastPathComponent
        if branches.contains(where: { fingerprintLeaf(commonDirectory: common, branch: $0) == leaf }) { return true }
        return checkpointed(commonDirectory: common, scopes: scopes)
    }

    static let checkpointPrefix = "refs/t3/orchestration-v2/checkpoints/"

    /// T3 Code's checkpoint ref key of a scope (K above).
    static func checkpointKey(scope: String) -> String {
        let hex = SHA256.hash(data: Data(scope.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return Data(hex.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Whether the common dir holds `<prefix><K>/ordinal/<digits>` for any of
    /// `scopes`: a loose ref file, or a line of `packed-refs`.
    static func checkpointed(commonDirectory: String, scopes: [String]) -> Bool {
        guard !scopes.isEmpty else { return false }
        let keys = Set(scopes.prefix(256).map(checkpointKey(scope:)))
        let fm = FileManager.default
        for key in keys {
            let ordinals = URL(fileURLWithPath: commonDirectory)
                .appendingPathComponent(checkpointPrefix + key + "/ordinal", isDirectory: true)
            guard let names = try? fm.contentsOfDirectory(atPath: ordinals.path) else { continue }
            for name in names.prefix(4096) where isOrdinal(name) {
                var isDirectory: ObjCBool = false
                if fm.fileExists(atPath: ordinals.appendingPathComponent(name).path, isDirectory: &isDirectory),
                   !isDirectory.boolValue { return true }
            }
        }
        return !packedCheckpointKeys(commonDirectory: commonDirectory).isDisjoint(with: keys)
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
    nonisolated(unsafe) private static var packed: [String: (state: PackedState, keys: Set<String>)] = [:]
    static let maximumPackedRefsBytes: Int64 = 64 << 20

    static func packedCheckpointKeys(commonDirectory: String) -> Set<String> {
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
        if let known = packed[path], known.state == state { packedLock.unlock(); return known.keys }
        packedLock.unlock()
        guard let data = FileManager.default.contents(atPath: path), Int64(data.count) == state.size else { return [] }
        var keys: Set<String> = []
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            guard let space = line.firstIndex(of: " ") else { continue }
            let name = line[line.index(after: space)...]
            guard name.hasPrefix(checkpointPrefix) else { continue }
            let parts = name.dropFirst(checkpointPrefix.count).split(separator: "/", omittingEmptySubsequences: false)
            if parts.count == 3, parts[1] == "ordinal", isOrdinal(String(parts[2])), !parts[0].isEmpty {
                keys.insert(String(parts[0]))
            }
        }
        packedLock.lock()
        if packed.count >= 64 { packed.removeAll() }
        packed[path] = (state, keys)
        packedLock.unlock()
        return keys
    }

    /// The leaf T3 Code gives a worktree of this common dir and branch.
    static func fingerprintLeaf(commonDirectory: String, branch: String) -> String {
        var prefix = ""
        for scalar in branch.replacingOccurrences(of: "/", with: "-").unicodeScalars {
            if (prefix + String(scalar)).utf8.count > 23 { break }
            prefix.unicodeScalars.append(scalar)
        }
        let digest = SHA256.hash(data: Data((commonDirectory + "\u{0}" + branch).utf8))
        return prefix + "-" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Whether a folder name ends in T3 Code's 16-hex fingerprint (unique per
    /// repository and branch, so another project's folder cannot share it).
    static func hasFingerprint(_ leaf: String) -> Bool {
        let bytes = Array(leaf.utf8)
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

    /// Whether `<common dir>/worktrees/*/gitdir` names exactly `folder`.
    static func registered(folder: String, commonDirectory: String) -> Bool {
        let worktrees = URL(fileURLWithPath: commonDirectory).appendingPathComponent("worktrees", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: worktrees.path) else { return false }
        let parent = URL(fileURLWithPath: folder).deletingLastPathComponent().path
        let spellings = Set([folder] + (realPath(parent).map { [$0 + "/" + URL(fileURLWithPath: folder).lastPathComponent] } ?? []))
        for entry in entries.prefix(4096) {
            guard let content = try? String(contentsOf: worktrees.appendingPathComponent(entry).appendingPathComponent("gitdir"),
                                            encoding: .utf8) else { continue }
            var named = content.trimmingCharacters(in: .newlines)
            guard named.hasSuffix("/.git") else { continue }
            named.removeLast("/.git".count)
            if spellings.contains(named) { return true }
        }
        return false
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
