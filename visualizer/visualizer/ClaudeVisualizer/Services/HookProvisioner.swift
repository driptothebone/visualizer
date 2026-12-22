import Foundation
import ClaudeVisualizerCore

/// Provisions the rate-limit capture hook on app launch.
///
/// The status-line hook supplies Claude's session and general weekly windows.
/// The Fable 5 weekly window is fetched separately by the bounded read-only
/// OAuth usage probe; this hook remains the local fallback for the other rows.
/// Claude Code pipes its statusLine JSON (which carries a
/// `rate_limits` object) to a command we configure, and that command writes the
/// JSON to `~/Library/Application Support/visualizer/rate-limits-<session>.json`, which the app
/// reads. The rate-limit percentages are NOT present in the conversation logs,
/// so this hook is the only source.
///
/// `install.sh` wires this up for source builds, but the downloadable app is
/// installed by dragging the `.app` into /Applications — `install.sh` never
/// runs there. Without provisioning, a downloaded copy shows unavailable bars
/// even while sessions track fine. This runs the same setup at first launch so
/// the app works out of the box with no terminal step.
///
/// It is idempotent and non-destructive:
/// - the capture script is (re)written every launch so it stays current,
/// - the `statusLine` entry is added to `settings.json` ONLY when absent —
///   a user's existing custom statusLine is never overwritten (statusLine
///   allows only one command),
/// - only the primary Claude folder's `settings.json` is touched, and never
///   one in a folder T3 Code manages (#194); an entry already there stays.
enum HookProvisioner {
    /// Result of a provisioning pass, for logging/diagnostics.
    enum Outcome: Equatable {
        case wired               // statusLine was absent; we added it
        case alreadyOurs         // statusLine already points at capture-rates.sh
        case customStatusLinePresent  // user has a different statusLine; left untouched
        case managedByAnotherApp // #194: the Claude folder is T3 Code's; never written
        case failed(String)
    }

    private static let hookCommand = "bash \"$HOME/\(VisualizerPaths.relativeDirectory)/capture-rates.sh\""
    private static let legacyHookCommand = "bash ~/.claude/visualizer/capture-rates.sh"

    /// The capture script, embedded so the app is self-contained.
    /// Keep in sync with `scripts/capture-rates.sh`.
    private static let captureScript = """
    #!/bin/bash
    # Captures Claude Code statusLine data (rate limits, context window) to per-session files.
    # Called automatically by Claude Code's statusLine feature via stdin.
    # Each session writes its own file so sessions don't overwrite each other's data.
    #
    # This is the ONLY source of the 5h / weekly rate-limit bars in the visualizer:
    # Claude Code pipes its statusLine JSON (which contains a `rate_limits` object) to
    # this script, which atomically stores it under ~/Library/Application Support/visualizer/.
    VIS_DIR="$HOME/Library/Application Support/visualizer"
    mkdir -p "$VIS_DIR"
    chmod 700 "$VIS_DIR"
    /usr/bin/python3 -c '
    import hashlib
    import json
    import os
    import re
    import sys
    import tempfile

    directory = sys.argv[1]
    raw = sys.stdin.buffer.read()
    try:
        payload = json.loads(raw)
    except (json.JSONDecodeError, UnicodeDecodeError):
        sys.exit(0)

    session_id = payload.get("session_id") if isinstance(payload, dict) else None
    if isinstance(session_id, str) and re.fullmatch(r"[A-Za-z0-9_-]{1,128}", session_id):
        safe_id = session_id
    elif session_id is None:
        safe_id = "unknown"
    else:
        encoded = json.dumps(session_id, ensure_ascii=False, sort_keys=True).encode("utf-8")
        safe_id = "encoded-" + hashlib.sha256(encoded).hexdigest()[:32]

    target = os.path.join(directory, f"rate-limits-{safe_id}.json")
    fd, temporary = tempfile.mkstemp(prefix=".rate-limits-", suffix=".tmp", dir=directory)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "wb") as output:
            fd = -1
            output.write(raw)
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, target)
        directory_fd = os.open(directory, os.O_RDONLY)
        try:
            os.fsync(directory_fd)
        finally:
            os.close(directory_fd)
    finally:
        if fd >= 0:
            os.close(fd)
        try:
            os.unlink(temporary)
        except FileNotFoundError:
            pass
    ' "$VIS_DIR"

    """

    private static var visualizerDir: String { VisualizerPaths.liveDirectory.path }
    private static var scriptPath: String { visualizerDir + "/capture-rates.sh" }
    private static var settingsPath: String { SourceRegistry.current.primary(.claude).root.appendingPathComponent("settings.json").path }

    /// Run the full provisioning pass. Safe to call on every launch.
    @discardableResult
    static func provision() -> Outcome {
        let fm = FileManager.default

        // 1. Ensure the capture script exists and is current + executable.
        do {
            try SecureAtomicFileWriter.ensurePrivateDirectory(at: URL(fileURLWithPath: visualizerDir))
            try SecureAtomicFileWriter.write(
                Data(captureScript.utf8),
                to: URL(fileURLWithPath: scriptPath)
            )
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptPath)
        } catch {
            return .failed("could not write capture script: \(error.localizedDescription)")
        }

        // 2. Wire the statusLine entry into settings.json, non-destructively.
        return mergeStatusLine()
    }

    /// Add the statusLine entry to settings.json only if none exists.
    /// Preserves all other keys; never overwrites a custom statusLine.
    private static func mergeStatusLine() -> Outcome {
        let fm = FileManager.default
        let claudeRoot = SourceRegistry.current.primary(.claude).root
        let claudeDir = claudeRoot.path
        guard HookProvisioningRules.mayWriteSettings(claudeFolder: claudeRoot,
                                                     home: fm.homeDirectoryForCurrentUser) else {
            return .managedByAnotherApp
        }

        var settings: [String: Any] = [:]
        if let data = fm.contents(atPath: settingsPath) {
            guard let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                // Don't clobber a file we can't parse — the user may have
                // hand-edited it. Leave it and report.
                return .failed("settings.json present but unparseable; left untouched")
            }
            settings = parsed
        }

        if settings.keys.contains("statusLine"), settings["statusLine"] as? [String: Any] == nil {
            return .customStatusLinePresent
        }
        switch HookProvisioningRules.decide(existingStatusLine: settings["statusLine"] as? [String: Any]) {
        case .alreadyOurs:
            let existing = (settings["statusLine"] as? [String: Any])?["command"] as? String
            guard existing == legacyHookCommand else { return .alreadyOurs }
            // This exact old command is ours; move it to the app-owned script.
            settings["statusLine"] = ["type": "command", "command": hookCommand]
        case .keepCustom:
            // A different statusLine is configured — statusLine allows only one
            // command, so we leave the user's in place rather than break it.
            return .customStatusLinePresent
        case .add:
            break
        }

        // No statusLine yet — add ours.
        settings["statusLine"] = ["type": "command", "command": hookCommand]
        do {
            try SecureAtomicFileWriter.ensurePrivateDirectory(at: URL(fileURLWithPath: claudeDir))
            let data = try JSONSerialization.data(
                withJSONObject: settings,
                options: [.prettyPrinted, .sortedKeys]
            )
            try SecureAtomicFileWriter.write(data, to: URL(fileURLWithPath: settingsPath))
            return .wired
        } catch {
            return .failed("could not write settings.json: \(error.localizedDescription)")
        }
    }
}
