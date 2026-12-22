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
/// checkout's repository counts for a folder only when the folder itself
/// shows it.
///
/// T3 Code names a worktree folder it creates
/// `<worktrees folder>/<base name of the project folder>/<leaf>`, the leaf
/// being the branch (`/` as `-`, cut to 23 UTF-8 bytes), `-`, and the first
/// 16 hex digits of SHA-256(`<real Git common dir>` NUL `<branch>`)
/// (`GitVcsDriverCore.createWorktree`, the common dir from
/// `git rev-parse --git-common-dir`, made absolute and real).
enum T3WorktreeEvidence {
    /// Whether `folder` (T3 Code's recorded worktree folder) belongs to
    /// `repository`, the repository `checkout` resolves to on disk now. Any one of:
    /// 1. the folder's parent is named like the repository;
    /// 2. Git in that repository registers exactly that folder as a worktree;
    /// 3. the folder's name carries the fingerprint of that repository's
    ///    common dir and a branch a thread naming the folder records.
    /// A name that merely equals the checkout's own folder name is not enough.
    static func establishes(folder raw: String, checkout: String, repository: String, branches: [String]) -> Bool {
        let folder = T3WorktreeProjects.key(raw)
        let url = URL(fileURLWithPath: folder)
        if url.deletingLastPathComponent().lastPathComponent.lowercased() == repository.lowercased() { return true }
        guard let common = commonDirectory(of: checkout),
              URL(fileURLWithPath: common).deletingLastPathComponent().lastPathComponent.lowercased() == repository.lowercased()
        else { return false }
        if registered(folder: folder, commonDirectory: common) { return true }
        let leaf = url.lastPathComponent
        return branches.contains { fingerprintLeaf(commonDirectory: common, branch: $0) == leaf }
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
