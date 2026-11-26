import Foundation
import ClaudeVisualizerCore

/// Per-trigger notification enable/disable settings.
/// Persisted to ~/Library/Application Support/visualizer/notification-settings.json
struct NotificationSettings: Codable {
    var contextMilestones: Bool = true  // every 100K context tokens from 200K+
    var cacheHigh: Bool = true          // 3M cache tokens
    var cacheCritical: Bool = true      // 6M cache tokens
    var cacheVelocity: Bool = true      // >200K/min cache creation
    var rateLimitFiveHour: Bool = true  // 5h rate limit >80%
    var rateLimitWeekly: Bool = true    // weekly rate limit >80%
    var rateLimitFable: Bool = true     // Fable 5 weekly model limit >80%
    var hookBlocks: Bool = true         // hook blocks
    var claudeTaskCompletion: Bool = true // Claude task completed
    var sessionDeath: Bool = true       // session ended
    var codexTaskCompletion: Bool = true // Codex task completed
    var hermesTaskCompletion: Bool = true // Hermes task completed
    var accomplished: Bool = true       // goal met / task list all done (golden event)

    // MARK: - Persistence

    private static var filePath: String {
        VisualizerPaths.file("notification-settings.json").path
    }

    static func load() -> NotificationSettings {
        let fm = FileManager.default
        guard let data = fm.contents(atPath: filePath),
              let settings = try? JSONDecoder().decode(NotificationSettings.self, from: data) else {
            return NotificationSettings()
        }
        // Migrate files created before private-state hardening even when the
        // user never changes a toggle (and therefore never calls `save()`).
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: filePath)
        return settings
    }

    init() {}

    private enum CodingKeys: String, CodingKey {
        case contextMilestones
        case cacheHigh
        case cacheCritical
        case cacheVelocity
        case rateLimitFiveHour
        case rateLimitWeekly
        case rateLimitFable
        case hookBlocks
        case claudeTaskCompletion
        case sessionDeath
        case codexTaskCompletion
        case hermesTaskCompletion
        case accomplished
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        contextMilestones = try container.decodeIfPresent(Bool.self, forKey: .contextMilestones) ?? true
        cacheHigh = try container.decodeIfPresent(Bool.self, forKey: .cacheHigh) ?? true
        cacheCritical = try container.decodeIfPresent(Bool.self, forKey: .cacheCritical) ?? true
        cacheVelocity = try container.decodeIfPresent(Bool.self, forKey: .cacheVelocity) ?? true
        rateLimitFiveHour = try container.decodeIfPresent(Bool.self, forKey: .rateLimitFiveHour) ?? true
        rateLimitWeekly = try container.decodeIfPresent(Bool.self, forKey: .rateLimitWeekly) ?? true
        rateLimitFable = try container.decodeIfPresent(Bool.self, forKey: .rateLimitFable) ?? true
        hookBlocks = try container.decodeIfPresent(Bool.self, forKey: .hookBlocks) ?? true
        claudeTaskCompletion = try container.decodeIfPresent(Bool.self, forKey: .claudeTaskCompletion) ?? true
        sessionDeath = try container.decodeIfPresent(Bool.self, forKey: .sessionDeath) ?? true
        codexTaskCompletion = try container.decodeIfPresent(Bool.self, forKey: .codexTaskCompletion) ?? true
        hermesTaskCompletion = try container.decodeIfPresent(Bool.self, forKey: .hermesTaskCompletion) ?? true
        accomplished = try container.decodeIfPresent(Bool.self, forKey: .accomplished) ?? true
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            try? SecureAtomicFileWriter.write(
                data,
                to: URL(fileURLWithPath: Self.filePath),
                createPrivateParent: true
            )
        }
    }
}
