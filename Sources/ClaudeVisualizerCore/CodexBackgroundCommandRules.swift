import Foundation

/// Codex background commands as Blob World robots.
///
/// Observed with codex-cli 0.167 (unified exec): a command still running after
/// its first yield returns tool output carrying a numeric `session_id` and no
/// `exit_code`; when it ends (finished, failed, or stopped with `/stop`) Codex
/// writes `event_msg/item_completed` with a `CommandExecution` item whose
/// `process_id` is that same number. `session_id` is Codex's own handle, not a
/// kernel pid, so liveness is bounded by the owning Codex process instead
/// (Codex stops every background terminal when it exits). Only the program
/// label is kept, never the command line.
public enum CodexBackgroundCommandRules {
    /// Most open commands tracked per rollout; a malformed log cannot flood.
    public static let maxOpenPerRollout = 32

    public struct OpenCommand: Equatable, Sendable {
        public let handle: String
        public let label: String
        public let startedAt: Date?

        public init(handle: String, label: String, startedAt: Date?) {
            self.handle = handle
            self.label = label
            self.startedAt = startedAt
        }
    }

    /// Program label from the tool call input that started a command.
    /// Handles the JS `exec` wrapper (`tools.exec_command({cmd:"…"})`) and the
    /// plain `exec_command` function arguments (`{"cmd":"…"}`).
    public static func label(fromCallInput input: String) -> String? {
        if let data = input.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let cmd = object["cmd"] as? String {
            return BackgroundProcessRules.programLabel(fromCommand: cmd)
        }
        guard input.contains("exec_command"),
              let range = input.range(of: #"cmd\s*:\s*"((?:[^"\\]|\\.)*)""#, options: .regularExpression)
        else { return nil }
        let literal = String(input[range]).drop { $0 != "\"" }
        guard let data = String(literal).data(using: .utf8),
              let cmd = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? String
        else { return nil }
        return BackgroundProcessRules.programLabel(fromCommand: cmd)
    }

    /// The Codex handle of a command that is still running, from one tool
    /// output. Nil when the output reports an exit code or has no handle.
    public static func runningHandle(fromToolOutput output: Any?) -> String? {
        var texts: [String] = []
        if let text = output as? String { texts.append(text) }
        if let parts = output as? [[String: Any]] { texts += parts.compactMap { $0["text"] as? String } }
        for text in texts {
            if let range = text.range(of: #"Process running with session ID (\d+)"#, options: .regularExpression) {
                return String(text[range].split(separator: " ").last ?? "")
            }
            guard text.contains("\"session_id\""),
                  let data = text.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["exit_code"] == nil,
                  let handle = (object["session_id"] as? NSNumber)?.int64Value, handle > 0
            else { continue }
            return String(handle)
        }
        return nil
    }

    /// The handle a `CommandExecution` completion closes.
    public static func completedHandle(fromItem item: [String: Any]) -> String? {
        guard item["type"] as? String == "CommandExecution" else { return nil }
        if let text = item["process_id"] as? String, !text.isEmpty { return text }
        return (item["process_id"] as? NSNumber).map { String($0.int64Value) }
    }

    /// Robots for a rollout. None unless the owning Codex process is alive.
    public static func tasks(open: [OpenCommand], ownerAlive: Bool) -> [BackgroundTaskInfo] {
        guard ownerAlive else { return [] }
        return open.map {
            BackgroundTaskInfo(id: "codex-\($0.handle)", kind: "shell", label: $0.label,
                               description: nil, startedAt: $0.startedAt, processState: .running)
        }
    }
}
