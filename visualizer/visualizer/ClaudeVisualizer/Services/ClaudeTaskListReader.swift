import Foundation
import ClaudeVisualizerCore

/// Reads a Claude session's on-disk task list (`~/.claude/tasks/<sessionId>/N.json`,
/// each a JSON object with a `status` field). Cached by directory modification
/// date so we only re-read on change. Returns an empty summary when the session
/// has no task list.
@MainActor
enum ClaudeTaskListReader {
    private static var cache: [String: (mod: TimeInterval, summary: TaskListRules.Summary)] = [:]

    static func tasksDir(for sessionId: String) -> String {
        // #194: the task list sits in the Claude folder the session runs in.
        PathResolver.claudeHome(forSession: sessionId) + "/tasks/\(sessionId)"
    }

    static func summary(sessionId: String) -> TaskListRules.Summary {
        let dir = tasksDir(for: sessionId)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
            return TaskListRules.Summary(total: 0, completed: 0)
        }
        let mod = ((try? fm.attributesOfItem(atPath: dir))?[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? 0
        if let cached = cache[sessionId], cached.mod == mod { return cached.summary }

        let files = (try? fm.contentsOfDirectory(atPath: dir)) ?? []
        var statuses: [String] = []
        for name in files where name.hasSuffix(".json") && Int(name.dropLast(5)) != nil {
            let path = (dir as NSString).appendingPathComponent(name)
            guard let data = fm.contents(atPath: path),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let status = json["status"] as? String else { continue }
            statuses.append(status)
        }
        let summary = TaskListRules.summarize(statuses: statuses)
        cache[sessionId] = (mod, summary)
        return summary
    }

    /// Called from the scanner's dead-session eviction (F-095): without this
    /// the cache grows one entry per session ever displayed for the life of
    /// the process (weeks).
    static func evict(sessionId: String) {
        cache.removeValue(forKey: sessionId)
    }
}
