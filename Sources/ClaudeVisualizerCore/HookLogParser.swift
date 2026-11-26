import Foundation

public struct HookLogAccumulator {
    public var counts: [String: Int]
    public var entries: [String: [HookBlockEntry]]
    public var allEntries: [HookBlockEntry]

    fileprivate var pendingLocation: HookLogParser.EntryLocation?

    public init(
        counts: [String: Int] = [:],
        entries: [String: [HookBlockEntry]] = [:],
        allEntries: [HookBlockEntry] = []
    ) {
        self.counts = counts
        self.entries = entries
        self.allEntries = allEntries
        self.pendingLocation = nil
    }
}

/// Parses Claude hook_log.txt lines while preserving multiline blocked commands.
public enum HookLogParser {
    fileprivate struct EntryLocation {
        let cwd: String
        let entryIndex: Int
        let allIndex: Int
    }

    private static let maxDescriptionLength = 4_000

    public static func reduce(
        lines: [String],
        previous: HookLogAccumulator,
        parseDate: (String) -> Date?
    ) -> HookLogAccumulator {
        var accumulator = previous

        for line in lines {
            if parseEventLine(line, into: &accumulator, parseDate: parseDate) {
                continue
            }
            appendContinuation(line, into: &accumulator)
        }

        return accumulator
    }

    private static func parseEventLine(
        _ line: String,
        into accumulator: inout HookLogAccumulator,
        parseDate: (String) -> Date?
    ) -> Bool {
        let parts = line.components(separatedBy: " | ")
        guard parts.count >= 3 else { return false }

        let timestampText = parts[0].trimmingCharacters(in: .whitespaces)
        guard let timestamp = parseDate(timestampText) else { return false }

        let cwd = parts[1].trimmingCharacters(in: .whitespaces)
        let description = parts[2...].joined(separator: " | ").trimmingCharacters(in: .whitespaces)
        guard description.contains("BLOCKED") else {
            accumulator.pendingLocation = nil
            return true
        }

        let entry = HookBlockEntry(
            timestamp: timestamp,
            cwd: cwd,
            description: capped(description)
        )
        accumulator.counts[cwd, default: 0] += 1
        accumulator.entries[cwd, default: []].append(entry)
        accumulator.allEntries.append(entry)
        accumulator.pendingLocation = EntryLocation(
            cwd: cwd,
            entryIndex: (accumulator.entries[cwd]?.count ?? 1) - 1,
            allIndex: accumulator.allEntries.count - 1
        )
        return true
    }

    private static func appendContinuation(_ line: String, into accumulator: inout HookLogAccumulator) {
        let continuation = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !continuation.isEmpty,
              let location = accumulator.pendingLocation,
              accumulator.allEntries.indices.contains(location.allIndex),
              var cwdEntries = accumulator.entries[location.cwd],
              cwdEntries.indices.contains(location.entryIndex) else {
            return
        }

        let current = accumulator.allEntries[location.allIndex]
        let updated = HookBlockEntry(
            timestamp: current.timestamp,
            cwd: current.cwd,
            description: capped("\(current.description)\n\(continuation)")
        )
        accumulator.allEntries[location.allIndex] = updated
        cwdEntries[location.entryIndex] = updated
        accumulator.entries[location.cwd] = cwdEntries
    }

    private static func capped(_ value: String) -> String {
        guard value.count > maxDescriptionLength else { return value }
        return String(value.prefix(maxDescriptionLength))
    }
}
