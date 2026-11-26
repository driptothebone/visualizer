import Foundation

/// #94: the Blob World rows of every machine this Mac reads, each kept under
/// ITS OWN publication time and expired on its own clock. One machine that
/// stopped publishing (down, refused, unplugged) ages out of the feed by
/// itself; a machine that is publishing is never aged out with it.
public struct PeerBlobFeedGroup: @unchecked Sendable {
    /// `primary` for the first machine, else the added machine's connection id.
    public let key: String
    /// The rows in the Blob World scene's JSON shape.
    public let rows: [[String: Any]]
    /// When this machine last published them.
    public let at: Date

    public init(key: String, rows: [[String: Any]], at: Date) {
        self.key = key
        self.rows = rows
        self.at = at
    }

    /// The first machine's group key.
    public static let primaryKey = "primary"

    /// Rows still fresh at `now`, in the order the groups were given, and the
    /// keys of the groups they came from (a change in that list is a change in
    /// what the feed shows even though nothing was published). A group with
    /// no rows, or one published more than `staleAfter` ago, contributes
    /// nothing; the others are unaffected.
    public static func fresh(_ groups: [PeerBlobFeedGroup], now: Date,
                             staleAfter: TimeInterval) -> (rows: [[String: Any]], keys: [String]) {
        var rows: [[String: Any]] = []
        var keys: [String] = []
        for group in groups where !group.rows.isEmpty && now.timeIntervalSince(group.at) <= staleAfter {
            rows.append(contentsOf: group.rows)
            keys.append(group.key)
        }
        return (rows, keys)
    }
}
