import Foundation

/// Pure summary of a Claude session's on-disk task list
/// (`~/.claude/tasks/<sessionId>/N.json`, each with a `status` field). Drives the
/// golden "tasks completed" Recent Event when a non-empty list goes all-done.
public enum TaskListRules {
    public struct Summary: Equatable {
        public let total: Int
        public let completed: Int
        public init(total: Int, completed: Int) {
            self.total = total
            self.completed = completed
        }
        public var allCompleted: Bool { total > 0 && completed == total }
    }

    /// Build a summary from the raw `status` strings of the task files.
    public static func summarize(statuses: [String]) -> Summary {
        let completed = statuses.filter { $0.lowercased() == "completed" }.count
        return Summary(total: statuses.count, completed: completed)
    }

    /// Golden event fires once when a non-empty list transitions to all-completed.
    /// `previouslyAllDone == nil` (first scan) never fires.
    public static func taskListJustCompleted(previouslyAllDone: Bool?, nowAllDone: Bool) -> Bool {
        previouslyAllDone == false && nowAllDone
    }
}
