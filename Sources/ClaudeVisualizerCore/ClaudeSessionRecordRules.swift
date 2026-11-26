import Foundation

/// What one read of a Claude Code session record (`sessions/<pid>.json`)
/// found (#137).
public enum ClaudeSessionRecordRead<Record> {
    /// A complete JSON object that names a usable record.
    case record(Record)
    /// Empty, or not a complete JSON document: a write in progress.
    case unfinished
    /// A complete JSON document that is not a usable record.
    case invalid
    /// No bytes at all: the file is gone or cannot be opened.
    case missing
}

/// Claude Code keeps one record per running process in
/// `sessions/<pid>.json` and rewrites it in place on every status change:
/// it reads the record, merges the change and calls `fs/promises.writeFile`,
/// which truncates the file and then writes the new JSON (2.1.323,
/// `updatePidFile`). A read that lands between the two finds the file empty
/// or cut off. Claude Code's own reader re-reads such a record of a live
/// process (`rejectTornLiveRecord`) instead of treating the session as gone.
///
/// The scanner used to drop the session for that scan: its blob left Blob
/// World and came back on the next scan, and the scanner finalized a session
/// that was still running (#137). These rules keep the last good record of
/// a live process across an unfinished read.
public enum ClaudeSessionRecordRules {
    /// Classifies the bytes of one record file. `record` turns the parsed
    /// object into a record, or returns nil when a field is missing or wrong.
    public static func read<Record>(_ data: Data?,
                                    record: ([String: Any]) -> Record?) -> ClaudeSessionRecordRead<Record> {
        guard let data else { return .missing }
        guard let object = try? JSONSerialization.jsonObject(with: data) else { return .unfinished }
        guard let json = object as? [String: Any], let parsed = record(json) else { return .invalid }
        return .record(parsed)
    }

    /// The record a scan uses for one file, given what this read found and
    /// the record last read from the same file.
    ///
    /// Only an unfinished read falls back, and only while the last good
    /// record's process is alive: the write in progress says nothing about
    /// the session. A missing file (Claude Code deletes its record when the
    /// process exits) or a complete but unusable document is not held over,
    /// and a file whose first read was unfinished waits for the next scan.
    public static func usableRecord<Record>(_ read: ClaudeSessionRecordRead<Record>,
                                            lastGood: Record?,
                                            isAlive: (Record) -> Bool) -> Record? {
        switch read {
        case .record(let record):
            return record
        case .unfinished:
            guard let lastGood, isAlive(lastGood) else { return nil }
            return lastGood
        case .invalid, .missing:
            return nil
        }
    }

    /// Whether `read` is a complete record (a scan stores only those as its
    /// last good record, so a held-over one is read again next scan).
    public static func isComplete<Record>(_ read: ClaudeSessionRecordRead<Record>) -> Bool {
        if case .record = read { return true }
        return false
    }
}
