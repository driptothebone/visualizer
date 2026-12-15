import Foundation

/// One shared live budget for children and running background robots. Completed
/// child history is accounted for separately by the provider scanners.
public enum BlobWorldLiveBudget {
    public static let limit = 100

    public static func selection(
        childLive: [Bool], taskLive: [Bool], childIsWorking: (Int) -> Bool = { _ in false }
    ) -> (children: [Int], tasks: [Int]) {
        var children = childLive.indices.filter { childLive[$0] }
        if children.count > limit {
            // A peer needs to see a working child to distinguish real work
            // from a background-only badge. Keep source order among survivors.
            let working = children.filter(childIsWorking).prefix(limit)
            let idle = children.filter { !childIsWorking($0) }.prefix(limit - working.count)
            children = (working + idle).sorted()
        }
        let tasks = Array(taskLive.indices.filter { taskLive[$0] }.prefix(limit - children.count))
        return (children, tasks)
    }
}

public struct BlobWorldAchievement: Codable, Equatable {
    public let date: Date
    public let sessionID: String
    public let sessionName: String
    public let provider: String
    public let count: Int

    public init(date: Date, sessionID: String, sessionName: String, provider: String, count: Int) {
        self.date = date
        self.sessionID = sessionID
        self.sessionName = sessionName
        self.provider = provider
        self.count = count
    }
}

/// Persistent first-reach journal. The file is never part of usage-history
/// cleanup. A previous achievement makes a restart or prolonged plateau inert.
public enum BlobWorldAchievements {
    public static let fileName = "achievements.json"

    public static func read(at directory: URL) throws -> [BlobWorldAchievement] {
        let url = directory.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([BlobWorldAchievement].self, from: Data(contentsOf: url))
    }

    @discardableResult
    public static func recordIfReached(
        at directory: URL, sessionID: String, sessionName: String,
        provider: String, count: Int, date: Date = Date()
    ) throws -> Bool {
        guard count >= BlobWorldLiveBudget.limit else { return false }
        var entries = try read(at: directory)
        guard !entries.contains(where: { $0.sessionID == sessionID && $0.provider == provider }) else { return false }
        entries.append(BlobWorldAchievement(date: date, sessionID: sessionID,
                                             sessionName: sessionName, provider: provider,
                                             count: BlobWorldLiveBudget.limit))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try encoder.encode(entries).write(to: directory.appendingPathComponent(fileName), options: .atomic)
        return true
    }
}
