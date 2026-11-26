import Foundation

/// Pure liveness rules for Codex tasks and spawned agents.
///
/// The parser owns event state, while this type defines how long quiet Codex
/// model/tool activity may remain visible and which lifecycle events open or
/// close a task. These rules are intentionally independent of filesystem access.
public enum CodexActivityRules {
    /// Quiet-window limit for open model turns without active tools.
    public static let modelQuietTimeout: TimeInterval = DomainTiming.Codex.modelQuietTimeout
    /// Quiet-window limit for open turns with active shell/patch/agent tools.
    public static let toolQuietTimeout: TimeInterval = DomainTiming.Codex.toolQuietTimeout

    /// Returns true when a Codex event type explicitly opens a task lifecycle.
    public static func eventStartsTask(_ eventType: String) -> Bool {
        eventType == "task_started"
    }

    /// Returns true when a Codex event type explicitly closes a task lifecycle.
    public static func eventClosesTask(_ eventType: String) -> Bool {
        eventType == "task_complete" || eventType == "turn_aborted"
    }

    /// Selects the quiet timeout for the current open task state.
    public static func quietTimeout(hasActiveTools: Bool) -> TimeInterval {
        hasActiveTools ? toolQuietTimeout : modelQuietTimeout
    }

    /// Returns whether an open Codex task should still be displayed as active.
    ///
    /// When the live Codex process still has the rollout open, the process is
    /// the authoritative signal: long model-reasoning spans can be quiet in the
    /// JSONL for minutes. Without that signal, open model turns age out after
    /// `modelQuietTimeout`; open tool turns use `toolQuietTimeout` so
    /// long-running commands are not hidden prematurely.
    public static func taskIsActive(
        taskIsOpen: Bool,
        fileAge: TimeInterval,
        hasActiveTools: Bool,
        isProcessOpen: Bool = false
    ) -> Bool {
        guard taskIsOpen else { return false }
        if isProcessOpen { return true }
        return fileAge < quietTimeout(hasActiveTools: hasActiveTools)
    }

    /// Returns whether an unresolved spawned agent is active under its parent.
    ///
    /// Spawned agents cannot outlive the parent Codex task; terminal parent
    /// events or parent quiet-timeout expiry make unresolved agents inactive.
    public static func spawnedAgentIsActive(
        isCompleted: Bool,
        parentTaskIsActive: Bool
    ) -> Bool {
        !isCompleted && parentTaskIsActive
    }
}
