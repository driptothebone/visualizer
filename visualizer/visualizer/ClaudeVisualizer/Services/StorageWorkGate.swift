import Foundation

/// One usage-history task at a time (agent-cli lane).
///
/// Settings › Storage (download, import, clear, restore) and the CLI's
/// `backups create`, `backups import`, `backups restore` and `history clear`
/// all take this gate before they touch the usage history, and give it back
/// when they finish. A second task while one runs is refused: the CLI answers
/// `storage_busy` (exit 4), and Settings stays in its busy state ("Working on
/// usage history…"). Without it an import could land rows after a clear that
/// ran beside it, or a backup could read report files a clear was deleting.
///
/// It lives on the main actor, like both callers; the slow halves of an
/// export or import run off the main thread while the gate stays taken.
@Observable
@MainActor
final class StorageWorkGate {
    static let shared = StorageWorkGate()

    /// What is running, in a few plain words ("importing a backup"), or nil.
    private(set) var activity: String?
    @ObservationIgnored private var holder: UUID?

    var isBusy: Bool { activity != nil }
    /// How many tasks have finished since launch. A CLI restore or clear
    /// takes and gives back the gate within one main-actor turn, so a view
    /// never sees `isBusy` change for it; this count changes for every task,
    /// which is what Settings › Storage watches to measure again.
    private(set) var finishedTasks = 0

    /// Takes the gate for `activity`. Returns the pass that gives it back,
    /// or nil when another task holds it.
    func begin(_ activity: String) -> UUID? {
        guard holder == nil else { return nil }
        let pass = UUID()
        holder = pass
        self.activity = activity
        return pass
    }

    /// Gives the gate back. A pass that no longer holds it changes nothing.
    func end(_ pass: UUID) {
        guard holder == pass else { return }
        holder = nil
        activity = nil
        finishedTasks &+= 1
    }

    /// The CLI's refusal, in plain words, naming what is running.
    var busyMessage: String {
        "visualizer is already \(activity ?? "working on usage history"). Try again when it finishes."
    }

    /// The same for Settings › Storage.
    var busyNote: String {
        "Visualizer is already \(activity ?? "working on usage history"). Try again when it finishes."
    }
}
