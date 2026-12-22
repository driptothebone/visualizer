import Foundation

/// The Git branch a session's own record names for its folder at one moment.
/// `name` is nil when that checkout was on no branch (a detached HEAD).
public struct SessionBranch: Equatable, Sendable {
    public let name: String?
    public let atMs: Int64

    public init(name: String?, atMs: Int64) {
        self.name = name
        self.atMs = atMs
    }

    /// A Claude Code line: `gitBranch` (`HEAD` when detached) and its time.
    static func claude(_ line: [String: Any]) -> SessionBranch? {
        guard let branch = line["gitBranch"] as? String, !branch.isEmpty,
              let atMs = CLILedgerText.timestampMs(line["timestamp"]) else { return nil }
        return SessionBranch(name: branch == "HEAD" ? nil : branch, atMs: atMs)
    }

    /// A Codex `session_meta` line: `payload.git`, which has a commit but no
    /// branch when detached.
    static func codex(_ line: [String: Any]) -> SessionBranch? {
        guard let payload = line["payload"] as? [String: Any], let git = payload["git"] as? [String: Any],
              let atMs = CLILedgerText.timestampMs(payload["timestamp"] ?? line["timestamp"]) else { return nil }
        if let branch = git["branch"] as? String, !branch.isEmpty { return SessionBranch(name: branch, atMs: atMs) }
        return git["commit_hash"] is String ? SessionBranch(name: nil, atMs: atMs) : nil
    }
}

/// #185: which branch the home folder's own checkout was on, and when, from
/// Git's log of its HEAD (`logs/HEAD`). It tells a session in a linked
/// worktree of the home repository from one in a plain folder under home once
/// both folders are gone: a plain folder is part of home's own checkout, so
/// its sessions name home's branch, and Git does not check one branch out in
/// two worktrees at once. Read only; only times and branch names are kept,
/// in memory. Whatever the log does not account for is `unknown`, and proves
/// nothing.
struct HomeBranchLog {
    enum Place: Equatable {
        case on(String)
        case detached
        /// A rebase in progress, a move Git did not log, or entries Git has
        /// since dropped from the log.
        case unknown
    }
    /// Home was at `place` from `startMs` until the next span.
    struct Span: Equatable {
        let startMs: Int64
        var place: Place
    }
    let spans: [Span]

    /// A session can name a branch just after home left it, so home counts
    /// as being on a branch this long after leaving it. (Claude Code follows
    /// a switch within about two seconds.)
    static let marginMs: Int64 = 60 * 1000
    static let maximumBytes = 16 * 1024 * 1024

    /// Whether `branch` proves the session's folder was not part of home's
    /// own checkout. False when home was, or had just been, on that branch,
    /// and when the log does not say where home was.
    func provesAnotherWorktree(_ branch: SessionBranch, isBranch: (String) -> Bool) -> Bool {
        guard let first = spans.first, first.startMs <= branch.atMs else { return false }
        let from = branch.atMs - Self.marginMs
        var recent: [Place] = []
        for (index, span) in spans.enumerated() where span.startMs <= branch.atMs {
            let end = index + 1 < spans.count ? spans[index + 1].startMs : Int64.max
            if end >= from { recent.append(span.place) }
        }
        if recent.contains(.unknown) { return false }
        if let name = branch.name { return !recent.contains(.on(name)) }
        // Detached: home must have been on real branches all that time.
        return first.startMs <= from && recent.allSatisfy { if case .on(let name) = $0 { return isBranch(name) } else { return false } }
    }

    /// `logs/HEAD` of the checkout whose own Git directory is `directory`.
    static func read(directory: URL) -> HomeBranchLog? {
        guard let handle = FileHandle(forReadingAtPath: directory.appendingPathComponent("logs/HEAD").path) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maximumBytes + 1), data.count <= maximumBytes else { return nil }
        let head = (try? String(contentsOf: directory.appendingPathComponent("HEAD"), encoding: .utf8)) ?? ""
        return HomeBranchLog(log: String(decoding: data, as: UTF8.self), head: head)
    }

    /// One line per move of HEAD: `<old> <new> <who> <seconds> <zone>\t<what>`.
    /// `head` is what HEAD says now.
    init(log: String, head: String) {
        var spans: [Span] = []
        // The span whose place only a later entry tells.
        var open: Int?
        var previous: (ms: Int64, commit: Substring)?
        func add(_ startMs: Int64, _ place: Place) {
            // Clocks can step back; spans stay in the order Git wrote them.
            spans.append(Span(startMs: max(startMs, spans.last?.startMs ?? startMs), place: place))
        }
        /// Home turns out to have been at `place` at the end of the last span.
        func confirm(_ place: Place) {
            let last = spans.count - 1
            guard last >= 0 else { return }
            if open == last { spans[last].place = place }
            // `checkout --detach main` logs the branch it did not go on.
            else if place == .detached, spans[last].place != .unknown { spans[last].place = .detached }
            else if place != spans[last].place { spans[last].place = .unknown }
            open = nil
        }
        for line in log.split(separator: "\n") {
            let halves = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            let fields = halves[0].split(separator: " ")
            guard fields.count >= 4, let seconds = Int64(fields[fields.count - 2]) else { continue }
            let ms = seconds * 1000
            if let previous, previous.commit != fields[0] {
                // Each entry starts where the one before it ended. If not,
                // Git dropped entries between them, or did not log a move.
                add(previous.ms, .unknown)
                add(ms, .unknown)
                open = spans.count - 1
            } else if spans.isEmpty {
                add(ms, .unknown)
                open = 0
            }
            previous = (ms, fields[1])
            let message = halves.count == 2 ? String(halves[1]) : ""
            guard let move = Self.move(message) else { continue }
            switch move {
            case .rebaseStart:
                add(ms, .unknown)
            case .rebaseEnd(let branch):
                // It returns to the branch it started from.
                if let index = open { spans[index].place = .on(branch) }
                open = nil
                add(ms, .on(branch))
            case .moved(let from, let to):
                // Git logs a branch rename in two entries.
                if message.hasPrefix("Branch: renamed "), open == nil, spans.last?.place == to { continue }
                confirm(from)
                add(ms, to)
            }
        }
        let reference = head.trimmingCharacters(in: .whitespacesAndNewlines), prefix = "ref: refs/heads/"
        confirm(reference.hasPrefix(prefix) ? .on(String(reference.dropFirst(prefix.count))) : Self.isCommit(reference) ? .detached : .unknown)
        self.spans = spans
    }

    private enum Move {
        case moved(from: Place, to: Place)
        case rebaseStart
        case rebaseEnd(String)
    }

    /// Nil when the entry does not move HEAD to another branch (a commit, a
    /// reset, a merge).
    private static func move(_ message: String) -> Move? {
        func ends(_ prefix: String) -> (from: String, to: String)? {
            // Branch names hold no spaces.
            let words = message.dropFirst(prefix.count).split(separator: " ")
            return words.count == 3 && words[1] == "to" ? (String(words[0]), String(words[2])) : nil
        }
        let checkout = "checkout: moving from ", rename = "Branch: renamed ", heads = "refs/heads/", returning = "returning to refs/heads/"
        if message.hasPrefix(checkout) {
            guard let ends = ends(checkout) else { return .moved(from: .unknown, to: .unknown) }
            // Git names the commit when HEAD was on no branch.
            return .moved(from: isCommit(ends.from) ? .detached : .on(ends.from), to: isCommit(ends.to) ? .detached : .on(ends.to))
        }
        if message.hasPrefix(rename) {
            guard let ends = ends(rename), ends.from.hasPrefix(heads), ends.to.hasPrefix(heads) else { return .moved(from: .unknown, to: .unknown) }
            return .moved(from: .on(String(ends.from.dropFirst(heads.count))), to: .on(String(ends.to.dropFirst(heads.count))))
        }
        // A rebase, also one `git pull` runs, leaves the branch at its start
        // and says at its end which one it returns to.
        if message.hasPrefix("rebase") || message.hasPrefix("pull"), let colon = message.range(of: ": ") {
            let what = message[colon.upperBound...]
            if what.hasPrefix(returning) { return .rebaseEnd(String(what.dropFirst(returning.count))) }
            if what.hasPrefix("checkout ") { return .rebaseStart }
        }
        return nil
    }

    private static func isCommit(_ text: String) -> Bool {
        (text.utf8.count == 40 || text.utf8.count == 64) && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
