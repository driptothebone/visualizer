import Foundation

/// Pure helpers for counting live background shells/monitors from the Claude
/// transcript (session 82). A `Bash` tool_use with `run_in_background:true` (or
/// a `Monitor` tool_use) starts a background task whose id is revealed in the
/// tool_result ("…running in background with ID: <id>"); the same id appears in
/// the later `<task-notification>` that reports completion. Net open = shells +
/// monitors currently running. These drive labels only — never the dot color.
public enum BackgroundTaskRules {

    /// Extracts the background-task id from a tool_result start message.
    ///
    /// The two launchers announce themselves with DIFFERENT sentences, and both
    /// must be recognized:
    ///   Bash(run_in_background) → "Command running in background with ID: bd6kt9ltp"
    ///   Monitor                 → "Monitor started (task bmejakbjl, timeout 90000ms)"
    ///
    /// Matching only the Bash phrasing meant a `Monitor` tool_use was pushed into
    /// `pendingBackgroundToolUses` and then dropped on its tool_result, because no
    /// id could be read — so no monitor ever entered `openBackgroundTasks` and
    /// `monitorCount` was permanently 0 since the feature shipped in session 82.
    /// The completion half was always fine (`<task-notification>` carries a
    /// `<task-id>` for both kinds), which is why this presented as a silent
    /// undercount rather than a leak (F-077).
    public static func backgroundId(fromStartText text: String) -> String? {
        for marker in ["background with ID:", "Monitor started (task "] {
            guard let r = text.range(of: marker) else { continue }
            let after = text[r.upperBound...].drop { $0 == " " }
            let id = after.prefix { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
            if !id.isEmpty { return String(id) }
        }
        return nil
    }

    /// The background task a stop-tool call targets, or nil for any other tool.
    ///
    /// A task stopped with `TaskStop` gets NO `<task-notification>` — its only
    /// trace is the tool call and its "Successfully stopped task: <id>" result.
    /// Every one of the nine TaskStop calls on the owner's disk (s127) was
    /// followed by zero notifications, so without this a stopped shell stayed in
    /// `openBackgroundTasks` for the life of the session: j0000 showed two
    /// "uv run" robots for hours while Claude Code's own shell panel listed one.
    /// `KillShell` is the tool's older name (`shell_id`).
    public static func stopTargetId(toolName: String, input: [String: Any]?) -> String? {
        let keys: [String]
        switch toolName {
        case "TaskStop": keys = ["task_id", "shell_id"]
        case "KillShell", "KillBash": keys = ["shell_id", "task_id"]
        default: return nil
        }
        for key in keys {
            if let id = (input?[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !id.isEmpty {
                return id
            }
        }
        return nil
    }

    /// Text of a transcript entry that may carry a `<task-notification>` block.
    ///
    /// These blocks are NOT confined to `user` messages. A background shell's
    /// completion can arrive as a user message, but a `Monitor`'s completion only
    /// ever lands as `queue-operation` (top-level `content`) or `attachment`
    /// (`attachment.prompt`). Scanning user messages alone therefore never closed a
    /// monitor (F-077). Pass the already-extracted user text for `user` entries;
    /// this reads the other two shapes.
    public static func notificationText(
        _ json: [String: Any],
        userMessageText: String?
    ) -> String {
        if let userMessageText, !userMessageText.isEmpty { return userMessageText }
        if let content = json["content"] as? String { return content }
        if let attachment = json["attachment"] as? [String: Any],
           let prompt = attachment["prompt"] as? String {
            return prompt
        }
        return ""
    }

    /// Task ids reported terminal by a `<task-notification>` message. Returns
    /// [] for non-notification or still-running text.
    ///
    /// Terminality comes from the explicit `<status>` tag when present:
    /// anything other than a known still-running status is terminal. Matching
    /// only "completed"/"failed" left a `<status>killed</status>` shell in
    /// `openBackgroundTasks` forever — the exact permanent-leak failure mode
    /// the F-077 note warns about — pinning a truthfully-free branch cyan
    /// until /clear (s111; killed notifications are real, observed on disk).
    public static func completedTaskIds(fromNotificationText text: String) -> [String] {
        guard text.contains("task-notification") else { return [] }
        if let open = text.range(of: "<status>"),
           let close = text.range(of: "</status>", range: open.upperBound..<text.endIndex) {
            let status = text[open.upperBound..<close.lowerBound]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let stillRunning: Set<String> = ["running", "pending", "queued", "started"]
            guard !stillRunning.contains(status) else { return [] }
        } else {
            guard text.contains("completed") || text.contains("failed") || text.contains("killed") else { return [] }
        }
        var ids: [String] = []
        var rest = Substring(text)
        while let open = rest.range(of: "<task-id>"),
              let close = rest.range(of: "</task-id>", range: open.upperBound..<rest.endIndex) {
            ids.append(String(rest[open.upperBound..<close.lowerBound]))
            rest = rest[close.upperBound...]
        }
        return ids
    }
}
