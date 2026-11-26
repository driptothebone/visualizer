import Foundation

/// Only tool identifiers and nonnegative counts cross the peer boundary. Never
/// accept a command, argument list, path, free-form activity or transcript here.
public enum PeerToolSummary {
    public static func allows(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 100,
              name.utf8.first.map({ (65...90).contains($0) || (97...122).contains($0) }) == true else { return false }
        return name.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 46, 58, 95].contains($0)
        }
    }

    public static func counts(_ values: [String: Int]) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: values.filter { allows($0.key) && $0.value >= 0 }
            .sorted { $0.key < $1.key }.prefix(64).map { ($0.key, $0.value) })
    }

    public static func active(_ values: [String]) -> [String] {
        Array(values.filter(allows).prefix(64))
    }
}
