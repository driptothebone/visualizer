import Foundation

public enum HermesProcessList {
    public static func parsePIDs(_ output: String, maximumCount: Int) -> [Int]? {
        guard maximumCount > 0 else { return nil }
        let tokens = output.split(whereSeparator: { $0.isWhitespace })
        guard tokens.count <= maximumCount else { return nil }

        var result: [Int] = []
        result.reserveCapacity(tokens.count)
        for token in tokens {
            guard let pid = Int(token), pid > 0, pid <= Int(Int32.max) else { return nil }
            result.append(pid)
        }
        return result
    }
}

public enum HermesKernelArguments {
    private static let maximumArgumentCount = 4_096
    private static let maximumStringBytes = 64 * 1024
    private static let maximumBufferBytes = 2 * 1024 * 1024 + MemoryLayout<CInt>.size

    public struct Decoded: Equatable, Sendable {
        public let executablePath: String
        public let arguments: [String]

        public init(executablePath: String, arguments: [String]) {
            self.executablePath = executablePath
            self.arguments = arguments
        }
    }

    /// Parses the documented macOS `KERN_PROCARGS2` layout without re-tokenizing
    /// text. Alignment uses the target process width so a universal app can read
    /// Rosetta processes without consuming padding or environment as argv.
    public static func parseKernProcArgs2(
        _ data: Data,
        pointerByteWidth: Int
    ) -> Decoded? {
        guard pointerByteWidth == 4 || pointerByteWidth == 8,
              data.count >= MemoryLayout<CInt>.size,
              data.count <= maximumBufferBytes else { return nil }
        var argumentCount: CInt = 0
        _ = withUnsafeMutableBytes(of: &argumentCount) { buffer in
            data.copyBytes(to: buffer, from: 0..<MemoryLayout<CInt>.size)
        }
        guard argumentCount > 0, argumentCount <= maximumArgumentCount else { return nil }

        let bytes = [UInt8](data)
        var index = MemoryLayout<CInt>.size
        guard let executableTerminator = bytes[index...].firstIndex(of: 0),
              executableTerminator - index <= maximumStringBytes,
              let executablePath = String(bytes: bytes[index..<executableTerminator], encoding: .utf8),
              !executablePath.isEmpty else { return nil }
        let pathByteCount = executableTerminator - index
        index = executableTerminator + 1

        let savedPathBytes = 16 + pathByteCount + 1
        let padding = (pointerByteWidth - savedPathBytes % pointerByteWidth) % pointerByteWidth
        guard index + padding <= bytes.count,
              bytes[index..<(index + padding)].allSatisfy({ $0 == 0 }) else { return nil }
        index += padding

        var arguments: [String] = []
        arguments.reserveCapacity(Int(argumentCount))
        for _ in 0..<argumentCount {
            guard index <= bytes.count,
                  let terminator = bytes[index...].firstIndex(of: 0),
                  terminator - index <= maximumStringBytes,
                  let argument = String(bytes: bytes[index..<terminator], encoding: .utf8) else {
                return nil
            }
            arguments.append(argument)
            index = terminator + 1
        }
        return Decoded(executablePath: executablePath, arguments: arguments)
    }
}

public enum HermesSessionRules {
    /// Recognize only supported launch grammars. The scanner still verifies
    /// kernel argv, executable identity and process incarnation independently.
    public static func mayBeGatewayModuleInvocation(_ arguments: [String]) -> Bool {
        gatewayCLIArguments(arguments) != nil
    }

    private static func gatewayCLIArguments(_ arguments: [String]) -> [String]? {
        if arguments.starts(with: ["-m", "hermes_cli.main"]) {
            return Array(arguments.dropFirst(2))
        }
        // Hermes v0.22's isolated bootstrap replaces `-m` with this exact
        // program. Do not search arbitrary `-c` text for a module/profile: the
        // stderr wrapper also contains its child's complete gateway command.
        guard arguments.count >= 3, arguments[0] == "-I", arguments[1] == "-c" else { return nil }
        let prefix = "import os, sys, runpy; os.environ.pop('PYTHONHOME', None); os.environ.pop('PYTHONPATH', None); os.environ.pop('VIRTUAL_ENV', None); sys.path.insert(0, '"
        let suffix = "'); sys._hermes_pin_default_home = True; import hermes_bootstrap; os.environ.get('HERMES_HOME') or os.environ.__setitem__('HERMES_HOME', str(__import__('hermes_constants').get_default_hermes_root())); runpy.run_module('hermes_cli.main', run_name='__main__', alter_sys=True)"
        let program = arguments[2]
        guard program.hasPrefix(prefix), program.hasSuffix(suffix),
              program.count > prefix.count + suffix.count else { return nil }
        let sourcePath = String(program.dropFirst(prefix.count).dropLast(suffix.count))
        // The only variable part is a plain absolute Python string literal.
        // Reject escapes/injected code and ambiguous path components; never
        // execute the program or read the target's environment/credentials.
        guard sourcePath.hasPrefix("/"), sourcePath.hasSuffix("/source"),
              sourcePath.utf8.count <= 4_096,
              !sourcePath.contains("'"), !sourcePath.contains("\\"),
              sourcePath.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              sourcePath.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        return Array(arguments.dropFirst(3))
    }

    /// Last-resort roster used only when `~/.hermes` cannot be enumerated.
    ///
    /// The live roster is DISCOVERED from disk (see `rosterProfileNames`), not
    /// hardcoded. A fixed list is wrong in both directions on a real machine: it
    /// invents a "Default" row on a Mac with no `~/.hermes/state.db`, and it
    /// silently hides profiles discovered on the current machine.
    public static let fallbackProfileNames = [
        "default"
    ]

    /// Recency bound for the legacy scan admission policy. This does not
    /// establish a live conversation; live rows require separate evidence.
    public static let rosterRecentActivityWindow: TimeInterval = 24 * 60 * 60

    /// One profile directory found on disk, with the write time of its durable
    /// state database (nil when the database is absent or unreadable).
    public struct DiscoveredProfile: Equatable, Sendable {
        public let name: String
        public let stateDatabaseModifiedAt: Date?

        public init(name: String, stateDatabaseModifiedAt: Date?) {
            self.name = name
            self.stateDatabaseModifiedAt = stateDatabaseModifiedAt
        }
    }

    /// Profiles admitted to the legacy source scan, not display rows.
    ///
    /// A running gateway always qualifies — a live agent is live no matter how
    /// long its transcript has been quiet. Otherwise the profile must have
    /// written its database recently. A future-dated database (clock skew) is
    /// tolerated symmetrically rather than treated as infinitely old.
    public static func rosterProfileNames(
        discovered: [DiscoveredProfile],
        runningProfiles: Set<String>,
        now: Date,
        recentActivityWindow: TimeInterval = rosterRecentActivityWindow
    ) -> [String] {
        discovered
            .filter { profile in
                if runningProfiles.contains(profile.name) { return true }
                guard let modifiedAt = profile.stateDatabaseModifiedAt else { return false }
                let age = now.timeIntervalSince(modifiedAt)
                return age >= -recentActivityWindow && age <= recentActivityWindow
            }
            .map(\.name)
            .sorted()
    }

    /// Hermes persists a durable activity heartbeat at least every 30 seconds
    /// while a turn is running. Three minutes tolerates temporary SQLite
    /// contention without letting a crashed process advertise work forever.
    public static let defaultActiveWindow: TimeInterval = 180
    /// Unrouted CLI/worker conversations need recent activity, not merely a NULL end.
    public static let liveSessionActivityWindow: TimeInterval = 60 * 60
    public static let endedSessionGraceWindow: TimeInterval = 2 * 60
    /// Kanban worker sessions have no human to come back to: once their turn
    /// stops, the job is done. Stock Hermes closes them ~30 s after the last
    /// activity on a clean exit, but a websocket-orphan reap stamps `ended_at`
    /// only ~5.5 min later, which left a finished worker "Available" (1.5.9).
    public static let kanbanIdleGraceWindow: TimeInterval = 90

    /// Read routing independently of context usage: a quiet gateway is still live.
    public static let routedSessionIDsQuery = """
    SELECT DISTINCT json_extract(entry_json, '$.session_id') AS sessionID
      FROM gateway_routing
     WHERE json_valid(entry_json)
       AND json_type(entry_json, '$.session_id') = 'text';
    """

    /// 1.5.2: the shared fleet gateway keeps the live routing index in the
    /// ROOT `~/.hermes/state.db`, one row per `agent:<agent>:<platform>:...`
    /// key. A profile's own table is a stale legacy copy there (one profile's still
    /// routed Telegram to an empty chat from the day before), so the current
    /// chat read as unrouted and an old one as routed.
    public static let sharedRoutedSessionsQuery = """
    SELECT session_key AS sessionKey, json_extract(entry_json, '$.session_id') AS sessionID
      FROM gateway_routing
     WHERE json_valid(entry_json)
       AND json_type(entry_json, '$.session_id') = 'text'
       AND session_key LIKE 'agent:%';
    """

    /// The gateway names the default profile's agent `main`.
    public static func routingAgentName(forProfile profileName: String) -> String {
        profileName == "default" ? "main" : profileName
    }

    /// Session IDs routed per agent name, from `sharedRoutedSessionsQuery`.
    public static func sharedRoutedSessionIDs(fromSQLiteJSON data: Data) -> [String: Set<String>]? {
        struct Row: Decodable { let sessionKey: String; let sessionID: String }
        guard let rows = try? JSONDecoder().decode([Row].self, from: data) else { return nil }
        var result: [String: Set<String>] = [:]
        for row in rows where !row.sessionID.isEmpty {
            let parts = row.sessionKey.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0] == "agent", !parts[1].isEmpty else { continue }
            result[String(parts[1]), default: []].insert(row.sessionID)
        }
        return result
    }

    /// The shared index is authoritative whenever it was read: the profile's
    /// legacy table keeps routes the gateway already replaced. Only a missing
    /// or unreadable shared index falls back to the per-profile table.
    public static func effectiveRoutedSessionIDs(
        profileName: String,
        shared: [String: Set<String>]?,
        legacy: () -> Set<String>?
    ) -> Set<String> {
        if let shared { return shared[routingAgentName(forProfile: profileName)] ?? [] }
        return legacy() ?? []
    }

    public static func routedSessionIDs(fromSQLiteJSON data: Data) -> Set<String>? {
        struct Row: Decodable { let sessionID: String }
        return (try? JSONDecoder().decode([Row].self, from: data)).map {
            Set($0.map(\.sessionID).filter { !$0.isEmpty })
        }
    }

    public static func profileDisplayName(_ name: String) -> String {
        name.prefix(1).uppercased() + name.dropFirst()
    }

    public enum ProfileStatus: Equatable, Sendable {
        case working
        case idle
        case offline
        case unknown
    }

    /// A profile's `gateway.lock`, as Hermes writes it. Since the shared fleet
    /// launcher (2026-11-01) ONE gateway process serves many profiles, launched
    /// without `--profile`, so the command line no longer names the profile;
    /// every served profile's lock names that process instead.
    public struct GatewayLock: Equatable, Sendable {
        public let pid: Int
        /// The lock's start fingerprint divided by 100 (Mac epoch seconds;
        /// Linux boot ticks divided by 100).
        public let startedAt: Double
        public let hermesHome: String
        let isMaintenance: Bool
    }

    public static func parseGatewayLock(_ data: Data) -> GatewayLock? {
        guard data.count <= 64 * 1024,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["kind"] as? String == "hermes-gateway",
              let pid = (object["pid"] as? NSNumber)?.intValue, pid > 0, pid <= Int(Int32.max),
              let start = (object["start_time"] as? NSNumber)?.doubleValue, start > 0,
              let home = object["hermes_home"] as? String, home.hasPrefix("/") else { return nil }
        return GatewayLock(pid: pid, startedAt: start / 100, hermesHome: home,
                           isMaintenance: object["purpose"] != nil)
    }

    /// The lock proves a running gateway for this profile only when it names
    /// this profile's own home and its PID is still the SAME process (start
    /// time within a second), not a later process that reused the PID.
    public static func gatewayLockIsLive(
        _ lock: GatewayLock,
        profileHome: String,
        processStartedAt: Double?,
        processExecutablePath: String?
    ) -> Bool {
        guard let processStartedAt, let processExecutablePath,
              isExpectedGatewayExecutable(processExecutablePath) else { return false }
        func canonical(_ path: String) -> String {
            URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        }
        return canonical(lock.hermesHome) == canonical(profileHome)
            && abs(processStartedAt - lock.startedAt) <= 1
    }

    public struct GatewayProcessObservation: Equatable, Sendable {
        public let pid: Int
        public let executablePath: String
        public let arguments: [String]

        public init(pid: Int, executablePath: String, arguments: [String]) {
            self.pid = pid
            self.executablePath = executablePath
            self.arguments = arguments
        }
    }

    public struct SessionRecord: Equatable, Sendable {
        public let id: String
        public let profileName: String
        public let title: String?
        public let source: String?
        public let startedAt: Date
        public let endedAt: Date?
        public let lastActivityAt: Date?
        public let activityDescription: String?
        public let parentSessionID: String?
        public let model: String?
        public let effort: String?
        public let billingProvider: String?
        public let billingBaseURL: String?
        public let billingMode: String?
        public let fallbackActive: Bool?
        public let maxOutputTokens: Int?
        public let apiCallCount: Int?
        public let toolCallCount: Int?
        /// Message-derived, filled by the reader's second pass. `var` so the
        /// merge mutates a copy instead of rebuilding the record: this type has
        /// defaulted init parameters, so a field-by-field reconstruction
        /// silently drops any field added to it later.
        public var compactionCount: Int?
        public let inputTokens: Int?
        public let outputTokens: Int?
        public let cacheReadTokens: Int?
        public let cacheWriteTokens: Int?
        public let estimatedCostUSD: Double?
        public let reasoningTokens: Int?
        /// The gateway's `last_prompt_tokens` reading, or — for a session that
        /// never routes through a gateway — the exact prompt size recovered by
        /// `PromptCounterSample` from a single-call counter step. `var` so the
        /// scanner fills a copy rather than rebuilding the record.
        public var contextWindowUsed: Int?
        public var messageCount: Int = 0
        public var endReason: String?
        public var hasConversationContext: Bool {
            messageCount > 0 || [inputTokens, outputTokens, cacheReadTokens, cacheWriteTokens, contextWindowUsed]
                .contains { ($0 ?? 0) > 0 }
        }
        public var toolCounts: [String: Int]
        public var turnStartedAt: Date?
        /// false means the stock/older database has no lease table. An observed
        /// empty set is authoritative between turns, regardless of stale labels.
        public var turnLeaseObserved: Bool = false
        public var turnLeaseAcquiredAt: Date?
        public var turnLeaseExpiresAt: Date?
        /// A started admission in the profile's current runtime epoch/generation.
        /// Only usable for liveness while this profile's gateway is running.
        public var gatewayTurnAdmitted = false
        /// Stock Hermes stops the lease-key walk at parent-bound fork markers.
        public var isTurnLeaseBoundary: Bool = false
        /// `model_config` names the session it was delegated or branched from
        /// (`_delegate_from` — kanban workers; `_branched_from` — `/branch`).
        public var carriesDelegationMarker: Bool = false
        /// `model_config.gateway_runtime` — the route the gateway last ran and
        /// Hermes' own `fallback_active` verdict for it (s129).
        public var gatewayRuntime: HermesFallbackRules.GatewayRuntime?
        /// The newest main-loop `session_model_usage` route, filled by the
        /// reader's detail pass for the surfaced sessions only (s129).
        public var latestUsageRoute: HermesFallbackRules.ServedRoute?

        /// The route that served this session's latest call. `sessions`'
        /// own billing columns keep the FIRST accounted route, so they are the
        /// last resort, not the answer.
        public var servedRoute: HermesFallbackRules.ServedRoute? {
            HermesFallbackRules.servedRoute(
                latestUsage: latestUsageRoute,
                gatewayRuntime: gatewayRuntime,
                rowModel: model,
                rowProvider: billingProvider,
                rowBaseURL: billingBaseURL,
                rowBillingMode: billingMode
            )
        }

        /// Whether this session is delegated work (s128, F-123): a `subagent`,
        /// or a session Hermes marked as delegated or branched from another.
        /// A parent alone does NOT make one — Hermes also chains a session
        /// reset or a context-compression continuation (`_reset_from`, a
        /// Telegram follow-up) onto its predecessor, and that is the same
        /// conversation carrying on, not an agent.
        public var countsAsDelegation: Bool {
            parentSessionID != nil && (HermesSessionRules.isSubagentSource(source) || carriesDelegationMarker)
        }

        public init(
            id: String,
            profileName: String,
            title: String?,
            source: String?,
            startedAt: Date,
            endedAt: Date?,
            lastActivityAt: Date?,
            activityDescription: String?,
            parentSessionID: String?,
            model: String?,
            effort: String?,
            billingProvider: String?,
            billingBaseURL: String?,
            billingMode: String?,
            fallbackActive: Bool?,
            maxOutputTokens: Int? = nil,
            apiCallCount: Int?,
            toolCallCount: Int?,
            compactionCount: Int?,
            inputTokens: Int?,
            outputTokens: Int?,
            cacheReadTokens: Int?,
            cacheWriteTokens: Int?,
            estimatedCostUSD: Double?,
            reasoningTokens: Int? = nil,
            contextWindowUsed: Int? = nil,
            toolCounts: [String: Int] = [:],
            turnStartedAt: Date? = nil
        ) {
            self.id = id
            self.profileName = profileName
            self.title = title
            self.source = source
            self.startedAt = startedAt
            self.endedAt = endedAt
            self.lastActivityAt = lastActivityAt
            self.activityDescription = activityDescription
            self.parentSessionID = parentSessionID
            self.model = model
            self.effort = effort
            self.billingProvider = billingProvider
            self.billingBaseURL = billingBaseURL
            self.billingMode = billingMode
            self.fallbackActive = fallbackActive
            self.maxOutputTokens = maxOutputTokens
            self.apiCallCount = apiCallCount
            self.toolCallCount = toolCallCount
            self.compactionCount = compactionCount
            self.inputTokens = inputTokens
            self.outputTokens = outputTokens
            self.cacheReadTokens = cacheReadTokens
            self.cacheWriteTokens = cacheWriteTokens
            self.estimatedCostUSD = estimatedCostUSD
            self.reasoningTokens = reasoningTokens
            self.contextWindowUsed = contextWindowUsed
            self.toolCounts = toolCounts
            self.turnStartedAt = turnStartedAt
        }
    }

    public struct ProfileRow: Equatable, Sendable {
        public let profileName: String
        public let sessionID: String?
        /// Proved lineage anchor, distinct from the currently executing segment.
        /// Nil is a roster placeholder or explicitly unresolved ancestry.
        public var logicalRootID: String? = nil
        /// Assigned once from the complete live roster, before any view filters.
        public var displayOrdinal: Int? = nil
        public var displayName: String {
            let label = HermesSessionRules.profileDisplayName(profileName)
            return displayOrdinal.map { "\(label) \($0)" } ?? label
        }
        public let title: String
        public var status: ProfileStatus
        public let model: String?
        public let effort: String?
        public let billingProvider: String?
        public let billingBaseURL: String?
        public let billingMode: String?
        public let fallbackActive: Bool?
        public let maxOutputTokens: Int?
        public let apiCallCount: Int
        public let toolCallCount: Int
        public let compactionCount: Int
        public let cumulativeInputTokens: Int
        public let cumulativeOutputTokens: Int
        public let cumulativeCacheReadTokens: Int
        public let cumulativeCacheWriteTokens: Int
        public let contextWindowUsed: Int?
        public let estimatedCostUSD: Double
        public let startedAt: Date?
        public let endedAt: Date?
        public let lastActivityAt: Date?
    }

    /// Stock Hermes stamps the PARENT session every 30 s with
    /// `delegate_task: subagent …` while its subagents run, including
    /// background ones after the parent's own turn has ended. That label is
    /// the children's work, not the parent's: the parent is Available and the
    /// working children are counted through their own child sessions.
    public static func isDelegationHeartbeat(_ description: String) -> Bool {
        description.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("delegate_task: subagent")
    }

    /// The durable lease owns turn liveness on stock Hermes versions that
    /// provide it. Activity is only a compatibility fallback, never evidence
    /// against a live lease or for a released one. Child leases stay child-local.
    public static func isWorking(record: SessionRecord, now: Date,
                                 activeWindow: TimeInterval = defaultActiveWindow) -> Bool {
        guard record.endedAt == nil else { return false }
        if record.turnLeaseObserved {
            guard let acquired = record.turnLeaseAcquiredAt, let expires = record.turnLeaseExpiresAt else { return false }
            // Compare in Hermes' own epoch-1970 seconds: a Date built from a
            // 1970 value and one built natively can differ by one ulp, which
            // made a lease expiring exactly "now" read as live (flaky test).
            let at = now.timeIntervalSince1970
            let start = acquired.timeIntervalSince1970, end = expires.timeIntervalSince1970
            return start <= at + 5 && end > at && end > start
        }
        return isWorking(endedAt: record.endedAt, lastActivityAt: record.lastActivityAt,
                         activityDescription: record.activityDescription, now: now, activeWindow: activeWindow)
    }

    public static func isWorking(
        endedAt: Date?,
        lastActivityAt: Date?,
        activityDescription: String?,
        now: Date,
        activeWindow: TimeInterval = defaultActiveWindow
    ) -> Bool {
        guard endedAt == nil else { return false }
        guard let description = activityDescription?.trimmingCharacters(in: .whitespacesAndNewlines),
              !description.isEmpty, !isDelegationHeartbeat(description),
              let activityDate = lastActivityAt else { return false }
        let age = now.timeIntervalSince(activityDate)
        return age >= -5 && age <= activeWindow
    }

    /// Route-aware model window matching Hermes' local model metadata. The
    /// ChatGPT Codex transport currently caps GPT-5.4/5.5/5.6 at 272K even
    /// though the direct OpenAI/OpenRouter routes expose 1.05M.
    public static func contextWindowLimit(model: String?, provider: String?) -> Int? {
        guard let rawModel = model?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !rawModel.isEmpty else { return nil }
        let bareModel = rawModel.split(separator: "/").last.map(String.init) ?? rawModel
        let route = provider?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if route == "openai-codex", bareModel == "gpt-5.3-codex-spark" {
            return 128_000
        }
        let isLargeGPT = bareModel == "gpt-5.4"
            || bareModel.hasPrefix("gpt-5.4-")
            || bareModel.hasPrefix("gpt-5.4.")
            || bareModel == "gpt-5.5"
            || bareModel.hasPrefix("gpt-5.5-")
            || bareModel.hasPrefix("gpt-5.5.")
            || bareModel == "gpt-5.6"
            || bareModel.hasPrefix("gpt-5.6-")
            || bareModel.hasPrefix("gpt-5.6.")
        guard isLargeGPT else { return nil }
        return route == "openai-codex" ? 272_000 : 1_050_000
    }

    /// The context limit for a delegated child session. The child runs its
    /// OWN model (bonsai under a deepseek parent), so the parent's limit is
    /// only right when the models match. Order: the config's declaration for
    /// that exact provider+model, then a model name declared with ONE length
    /// across providers, then the profile's own `model.context_length` when
    /// the child runs the profile's model, then the window Hermes itself
    /// resolved for that model on that route (#235), then the route-aware GPT
    /// rule. Nil means unknown: callers show no percentage.
    public static func childContextWindowLimit(
        model: String?,
        provider: String?,
        baseURL: String? = nil,
        declared: [String: [String: Int]],
        profileModel: String?,
        profileContextLimit: Int?,
        resolved: HermesContextLengthCache = .empty
    ) -> Int? {
        guard let model = model?.trimmingCharacters(in: .whitespaces), !model.isEmpty else { return nil }
        if let provider, let exact = declared[provider]?[model] { return exact }
        let byName = Set(declared.values.compactMap { $0[model] })
        if byName.count == 1, let only = byName.first { return only }
        if model == profileModel, let profileContextLimit { return profileContextLimit }
        return resolved.length(model: model, baseURL: baseURL, provider: provider) ?? contextWindowLimit(model: model, provider: provider)
    }

    /// The context limit for a profile row's selected session (#143: the Mac
    /// scanner's rule, shared with the Linux collector). Normally the
    /// profile's `model.context_length`, else the route-aware rule. On a
    /// fallback that length describes the PRIMARY model (Hermes itself clears
    /// it when it switches), so the window is resolved for the model that is
    /// actually answering, as for a child.
    public static func sessionContextWindowLimit(
        model: String?,
        provider: String?,
        baseURL: String? = nil,
        onFallback: Bool,
        declared: [String: [String: Int]],
        profileModel: String?,
        profileContextLimit: Int?,
        resolved: HermesContextLengthCache = .empty
    ) -> Int? {
        onFallback
            ? childContextWindowLimit(
                model: model,
                provider: provider,
                baseURL: baseURL,
                declared: declared,
                profileModel: profileModel,
                profileContextLimit: profileContextLimit,
                resolved: resolved
            )
            : profileContextLimit
                ?? resolved.length(model: model, baseURL: baseURL, provider: provider)
                ?? contextWindowLimit(model: model, provider: provider)
    }

    /// Exact per-call prompt size for sessions with no gateway reading.
    ///
    /// Only the gateway writes `last_prompt_tokens`; a headless `cli` profile
    /// (a headless local worker) never does, so its row had no context bar.
    /// But the CLI path adds each API call to the `sessions` row as a delta
    /// with `api_call_count + 1` (`hermes_state.update_token_counts`), so when
    /// two scans see the call count step by EXACTLY one, the growth in
    /// `input + cache_read + cache_write` IS that call's prompt — the same
    /// number `last_prompt_tokens` would have held. A multi-call step (Hermes
    /// coalesces deltas when its writer backlogs) cannot be split, so the last
    /// exact reading is kept; counters that go backwards reset the sample.
    public struct PromptCounterSample: Sendable, Equatable, Codable {
        public let apiCallCount: Int
        public let promptTokens: Int
        public let lastCallPromptTokens: Int?

        public init(apiCallCount: Int, promptTokens: Int, lastCallPromptTokens: Int?) {
            self.apiCallCount = apiCallCount
            self.promptTokens = promptTokens
            self.lastCallPromptTokens = lastCallPromptTokens
        }

        /// The next sample for `record`, or nil when its counters are unreadable.
        public static func advancing(
            _ previous: PromptCounterSample?,
            with record: SessionRecord
        ) -> PromptCounterSample? {
            guard let calls = record.apiCallCount, calls >= 0,
                  let input = record.inputTokens, input >= 0,
                  let cacheRead = record.cacheReadTokens, cacheRead >= 0 else { return nil }
            let cacheWrite = max(record.cacheWriteTokens ?? 0, 0)
            let (partial, overflowA) = input.addingReportingOverflow(cacheRead)
            let (prompt, overflowB) = partial.addingReportingOverflow(cacheWrite)
            guard !overflowA, !overflowB else { return nil }

            guard let previous else {
                // A session first seen after exactly one call: the total IS it.
                let single = calls == 1 && prompt > 0 ? prompt : nil
                return PromptCounterSample(apiCallCount: calls, promptTokens: prompt, lastCallPromptTokens: single)
            }
            if calls < previous.apiCallCount || prompt < previous.promptTokens {
                return PromptCounterSample(apiCallCount: calls, promptTokens: prompt, lastCallPromptTokens: nil)
            }
            if previous.apiCallCount < Int.max,
               calls == previous.apiCallCount + 1, prompt > previous.promptTokens {
                return PromptCounterSample(
                    apiCallCount: calls,
                    promptTokens: prompt,
                    lastCallPromptTokens: prompt - previous.promptTokens
                )
            }
            return PromptCounterSample(
                apiCallCount: calls,
                promptTokens: prompt,
                lastCallPromptTokens: previous.lastCallPromptTokens
            )
        }

        /// One profile read's records with each counter reading filled in,
        /// and the samples to keep for the next read (#143: the Mac
        /// scanner's fill, shared with the Linux collector). A gateway
        /// reading always wins. Only the sessions in `records` keep a
        /// sample, so the map cannot grow past one read's row set.
        public static func filling(
            _ records: [SessionRecord],
            previous: [String: PromptCounterSample]
        ) -> (records: [SessionRecord], samples: [String: PromptCounterSample]) {
            var next: [String: PromptCounterSample] = [:]
            let filled = records.map { record -> SessionRecord in
                guard let sample = advancing(previous[record.id], with: record) else { return record }
                next[record.id] = sample
                guard record.contextWindowUsed == nil, let used = sample.lastCallPromptTokens else { return record }
                var copy = record
                copy.contextWindowUsed = used
                return copy
            }
            return (filled, next)
        }
    }

    /// Hermes' persisted output total already includes reasoning tokens. Keep
    /// reasoning as a separate diagnostic metric, not an extra token category.
    public static func canonicalTokenTotal(
        input: Int,
        outputIncludingReasoning: Int,
        cacheRead: Int,
        cacheWrite: Int
    ) -> Int? {
        let counters = [input, outputIncludingReasoning, cacheRead, cacheWrite]
        let maximumPersistedTokenTotal = 1_000_000_000_000
        guard counters.allSatisfy({ (0...maximumPersistedTokenTotal).contains($0) }) else {
            return nil
        }
        var total = 0
        for counter in counters {
            let (next, overflow) = total.addingReportingOverflow(counter)
            guard !overflow, next <= maximumPersistedTokenTotal else { return nil }
            total = next
        }
        return total
    }

    /// The root timer belongs only to its own turn. Child starts never supply
    /// or backdate it; delegated rows expose their own starts independently.
    public static func activeWorkStart(
        mainWorking: Bool,
        mainTurnStartedAt: Date?,
        activeChildStarts: [Date]
    ) -> Date? {
        // Children own their own timers; a waiting root is available.
        mainWorking ? mainTurnStartedAt : nil
    }

    /// Reproduces Hermes' runtime compression trigger calculation, including
    /// route/model autoraises, longest-key model overrides, the 75% small-window
    /// floor, output-token reservation, the 64K minimum, and degenerate guard.
    public static func effectiveCompressionThreshold(
        model: String? = nil,
        provider: String? = nil,
        allowCodexGPTRouteAutoraise: Bool = true,
        contextWindowLimit: Int?,
        maxOutputTokens: Int? = nil,
        configuredRatio: Double?,
        modelThresholds: [String: Double] = [:],
        absoluteCap: Int?
    ) -> Int? {
        guard let contextWindowLimit,
              HermesConfigPublicationRules.isValidContextWindowLimit(contextWindowLimit),
              maxOutputTokens.map(HermesConfigPublicationRules.isValidMaxOutputTokens) ?? true,
              configuredRatio.map(HermesConfigPublicationRules.isValidCompressionThreshold) ?? true,
              absoluteCap.map(HermesConfigPublicationRules.isValidCompressionTokenCap) ?? true,
              modelThresholds.values.allSatisfy(HermesConfigPublicationRules.isValidCompressionThreshold)
        else { return nil }

        let modelName = model?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let bareModel = modelName.split(separator: "/").last.map(String.init) ?? modelName
        let route = provider?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let isCodexLargeGPT = route == "openai-codex" && (
            bareModel == "gpt-5.4"
                || bareModel.hasPrefix("gpt-5.4-")
                || bareModel.hasPrefix("gpt-5.4.")
                || bareModel == "gpt-5.5"
                || bareModel.hasPrefix("gpt-5.5-")
                || bareModel.hasPrefix("gpt-5.5.")
                || bareModel == "gpt-5.6"
                || bareModel.hasPrefix("gpt-5.6-")
                || bareModel.hasPrefix("gpt-5.6.")
        )
        let isCodexSpark = route == "openai-codex" && bareModel == "gpt-5.3-codex-spark"
        let isTrinity = bareModel == "trinity-large-thinking"

        var ratio = configuredRatio ?? 0.5
        if isTrinity {
            ratio = 0.75
        } else if allowCodexGPTRouteAutoraise, isCodexLargeGPT {
            ratio = max(ratio, 0.85)
        } else if isCodexSpark {
            ratio = max(ratio, 0.70)
        }

        let matchingOverride = modelThresholds
            .filter { !modelName.isEmpty && modelName.contains($0.key.lowercased()) }
            .max { lhs, rhs in lhs.key.count < rhs.key.count }?
            .value
        if let matchingOverride { ratio = matchingOverride }
        if contextWindowLimit < 512_000 {
            ratio = max(ratio, 0.75)
        }

        let reservation = maxOutputTokens.flatMap { $0 > 0 ? $0 : nil } ?? 0
        var effectiveWindow = contextWindowLimit - reservation
        if effectiveWindow <= 0 { effectiveWindow = contextWindowLimit }

        let percentValue = Int(Double(effectiveWindow) * ratio)
        let floored = max(percentValue, 64_000)
        var threshold: Int
        if floored >= effectiveWindow {
            threshold = max(1, min(Int(Double(effectiveWindow) * 0.85), effectiveWindow - 1))
        } else {
            threshold = floored
        }

        if let absoluteCap, absoluteCap > 0 {
            threshold = min(threshold, min(absoluteCap, contextWindowLimit))
        }
        return threshold
    }

    public static func displayedToolCallCount(
        authoritative: Int?,
        breakdown: [String: Int]
    ) -> Int {
        authoritative ?? breakdown.values.reduce(0, +)
    }

    public static func authoritativeTimelineDate(for row: ProfileRow) -> Date? {
        row.lastActivityAt ?? row.endedAt ?? row.startedAt
    }

    public static func shouldDisplayTimeline(hasAuthoritativeTimeline: Bool) -> Bool {
        hasAuthoritativeTimeline
    }

    public static func isSyntheticUserMessage(content: String?, displayKind: String?) -> Bool {
        if let displayKind,
           !displayKind.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        guard let text = content?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return true
        }
        if syntheticUserMessagePrefixes.contains(where: { text.hasPrefix($0) }) { return true }
        return isBatchedBackgroundNotice(text)
    }

    /// Runtime scaffolding Hermes writes into the `user` role. Every entry was
    /// observed in real profile databases; the s127 additions are messages that
    /// arrive INSIDE a running turn (a steer, an out-of-band direct message, a
    /// model-switch note) — they never start a turn of their own. Real human
    /// messages that also open with a bracket ("[Replying to: …", "[The user
    /// sent an image …", "[IMPORTANT: The user has invoked …") are NOT here.
    public static let syntheticUserMessagePrefixes = [
        "[CONTEXT COMPACTION",
        "[CONTEXT SUMMARY]:",
        "[Your active task list was preserved across context compression]",
        "[ASYNC DELEGATION",
        "[IMPORTANT: Background process ",
        "[System:",
        "[System note: Your previous turn was interrupted mid-run",
        "[System note:",
        "[OUT-OF-BAND USER MESSAGE",
        "[STILL IN PROGRESS",
        "[Note: model was just switched",
        "Continue from the compressed conversation context above.",
        "You've reached the maximum number of tool-calling iterations allowed."
    ]

    /// The plural form of the background-completion notice —
    /// "[IMPORTANT: 3 background processes completed …", "[IMPORTANT: 2
    /// background subagent …" — which the singular prefix above never matched.
    private static func isBatchedBackgroundNotice(_ text: String) -> Bool {
        let marker = "[IMPORTANT: "
        guard text.hasPrefix(marker) else { return false }
        let rest = text.dropFirst(marker.count)
        let digits = rest.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else { return false }
        return rest.dropFirst(digits.count).hasPrefix(" background ")
    }

    // MARK: - Weekly turns (s127)

    /// Every candidate turn in a profile's week: the `user` rows of its own
    /// (non-delegated) sessions inside `[weekStart, weekEnd)`.
    ///
    /// Hermes REWRITES history — compaction re-inserts a session's messages as
    /// fresh rows (inactive/compacted copies beside active ones) that keep the
    /// ORIGINAL timestamp, so one human message can sit in the table two dozen
    /// times, and the copies do not even agree on `display_kind`. Counting rows
    /// over-counts ~3x; counting only `active` rows loses every turn compaction
    /// folded away. The identity of a turn is therefore `(session, timestamp)`,
    /// and `weekTurnCount` classifies ALL copies with the one Swift classifier
    /// (`isSyntheticUserMessage`) rather than a SQL re-implementation of it.
    /// A delegated child's user message is its task prompt, not a turn.
    public static func weekTurnCandidatesQuery(weekStart: Date, weekEnd: Date, limit: Int = 20_000) -> String {
        let from = String(format: "%.6f", weekStart.timeIntervalSince1970)
        let to = String(format: "%.6f", weekEnd.timeIntervalSince1970)
        return """
        SELECT DISTINCT um.session_id AS sessionID,
               um.timestamp AS timestamp,
               substr(um.content, 1, \(turnCandidateContentPrefixBytes)) AS content,
               um.display_kind AS displayKind
          FROM sessions s
          JOIN messages um ON um.session_id = s.id
         WHERE COALESCE(s.source, '') != 'subagent'
           AND s.started_at < \(to)
           AND um.role = 'user'
           AND um.timestamp >= \(from)
           AND um.timestamp < \(to)
         LIMIT \(max(1, limit));
        """
    }

    private struct WeekTurnCandidate: Decodable {
        let sessionID: String
        let timestamp: Double
        let content: String?
        let displayKind: String?
    }

    /// Real turns among `weekTurnCandidatesQuery`'s rows (sqlite3 `-json`
    /// output; the CLI prints nothing at all for zero rows). A turn counts only
    /// when NONE of its copies is synthetic. nil = undecodable output.
    public static func weekTurnCount(fromSQLiteJSON data: Data) -> Int? {
        let trimmed = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }
        guard let rows = try? JSONDecoder().decode([WeekTurnCandidate].self, from: Data(trimmed.utf8)) else {
            return nil
        }
        struct Key: Hashable { let session: String; let timestamp: Double }
        var synthetic: [Key: Bool] = [:]
        for row in rows where !row.sessionID.isEmpty {
            let key = Key(session: row.sessionID, timestamp: row.timestamp)
            let isSynthetic = isSyntheticUserMessage(content: row.content, displayKind: row.displayKind)
            synthetic[key] = (synthetic[key] ?? false) || isSynthetic
        }
        return synthetic.values.filter { !$0 }.count
    }

    private struct SQLiteSessionRow: Decodable {
        let id: String
        let profileName: String?
        let title: String?
        let source: String?
        let startedAt: Double
        let endedAt: Double?
        let lastActivityAt: Double?
        let model: String?
        let modelConfig: String?
        let billingProvider: String?
        let billingBaseURL: String?
        let billingMode: String?
        let apiCallCount: Int?
        let toolCallCount: Int?
        let compactionCount: Int?
        let inputTokens: Int?
        let outputTokens: Int?
        let cacheReadTokens: Int?
        let cacheWriteTokens: Int?
        let estimatedCostUSD: Double?
        let activityDescription: String?
        let parentSessionID: String?
        let reasoningTokens: Int?
        let contextWindowUsed: Int?
        let toolCountsJSON: String?
        let turnCandidatesJSON: String?
        let messageCount: Int?
        let endReason: String?
    }

    private struct SQLiteTurnCandidate: Decodable {
        let timestamp: Double
        let content: String?
        let displayKind: String?
    }

    private struct PersistedModelConfig: Decodable {
        struct ReasoningConfig: Decodable { let effort: String? }
        let reasoningConfig: ReasoningConfig?
        let provider: String?
        let baseURL: String?
        let billingMode: String?
        let fallbackActive: Bool?
        let maxOutputTokens: Int?
        let delegateFrom: String?
        let branchedFrom: String?
        let resetFrom: String?
        /// Never throws (see `GatewayRuntime.init(from:)`).
        let gatewayRuntime: HermesFallbackRules.GatewayRuntime?

        enum CodingKeys: String, CodingKey {
            case reasoningConfig = "reasoning_config"
            case provider
            case baseURL = "base_url"
            case billingMode = "billing_mode"
            case fallbackActive = "fallback_active"
            case maxOutputTokens = "max_tokens"
            case delegateFrom = "_delegate_from"
            case branchedFrom = "_branched_from"
            case resetFrom = "_reset_from"
            case gatewayRuntime = "gateway_runtime"
        }
    }

    /// Decode sqlite3's JSON output atomically. Any malformed row or nested
    /// payload fails the whole scan so callers can retain their last-good state.
    /// The message-derived half of a session row, read separately from the
    /// cheap metadata pass and only for the sessions actually surfaced.
    public struct SessionDetail: Equatable, Sendable {
        public let compactionCount: Int?
        public let toolCounts: [String: Int]
        public let turnStartedAt: Date?
        /// The newest main-loop `session_model_usage` route (s129). nil when
        /// the query ran without it (an older Hermes schema) or had no row.
        public var latestUsageRoute: HermesFallbackRules.ServedRoute?

        public init(
            compactionCount: Int?,
            toolCounts: [String: Int],
            turnStartedAt: Date?,
            latestUsageRoute: HermesFallbackRules.ServedRoute? = nil
        ) {
            self.compactionCount = compactionCount
            self.toolCounts = toolCounts
            self.turnStartedAt = turnStartedAt
            self.latestUsageRoute = latestUsageRoute
        }
    }

    /// Decodes the detail pass, keyed by session id.
    ///
    /// Unlike the metadata pass this degrades per row: detail only refines a row
    /// that already renders, so one unreadable entry must not discard the rest.
    public static func decodeSQLiteSessionDetails(_ data: Data) -> [String: SessionDetail]? {
        guard let rows = try? JSONDecoder().decode([SQLiteSessionDetailRow].self, from: data) else {
            return nil
        }
        var details: [String: SessionDetail] = [:]
        details.reserveCapacity(rows.count)
        for row in rows where !row.id.isEmpty {
            guard let toolCounts = decodeToolCounts(row.toolCountsJSON),
                  let candidates = decodeTurnCandidates(row.turnCandidatesJSON) else { continue }
            details[row.id] = SessionDetail(
                compactionCount: row.compactionCount,
                toolCounts: toolCounts,
                turnStartedAt: latestRealTurnStart(candidates),
                // An enrichment inside an enrichment: unreadable costs itself.
                latestUsageRoute: row.servedRouteJSON
                    .flatMap { $0.isEmpty ? nil : $0.data(using: .utf8) }
                    .flatMap { try? JSONDecoder().decode(HermesFallbackRules.ServedRoute.self, from: $0) }
            )
        }
        return details
    }

    private struct SQLiteSessionDetailRow: Decodable {
        let id: String
        let compactionCount: Int?
        let toolCountsJSON: String?
        let turnCandidatesJSON: String?
        let servedRouteJSON: String?
    }

    private static func decodeToolCounts(_ raw: String?) -> [String: Int]? {
        guard let raw, !raw.isEmpty else { return [:] }
        guard let nested = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: Int].self, from: nested) else {
            return nil
        }
        return decoded
    }

    private static func decodeTurnCandidates(_ raw: String?) -> [SQLiteTurnCandidate]? {
        guard let raw, !raw.isEmpty else { return [] }
        guard let nested = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([SQLiteTurnCandidate].self, from: nested) else {
            return nil
        }
        return decoded
    }

    private static func latestRealTurnStart(_ candidates: [SQLiteTurnCandidate]) -> Date? {
        candidates
            .filter { !isSyntheticUserMessage(content: $0.content, displayKind: $0.displayKind) }
            .map(\.timestamp)
            .filter { $0 > 0 }
            .max()
            .map(Date.init(timeIntervalSince1970:))
    }

    public static func decodeSQLiteSessionRows(
        _ data: Data,
        fallbackProfileName: String
    ) -> [SessionRecord]? {
        guard let rows = try? JSONDecoder().decode([SQLiteSessionRow].self, from: data) else {
            return nil
        }

        var records: [SessionRecord] = []
        records.reserveCapacity(rows.count)
        for row in rows {
            guard !row.id.isEmpty, row.startedAt > 0 else { return nil }
            guard canonicalTokenTotal(
                input: row.inputTokens ?? 0,
                outputIncludingReasoning: row.outputTokens ?? 0,
                cacheRead: row.cacheReadTokens ?? 0,
                cacheWrite: row.cacheWriteTokens ?? 0
            ) != nil else { return nil }

            let toolCounts: [String: Int]
            if let raw = row.toolCountsJSON, !raw.isEmpty {
                guard let nested = raw.data(using: .utf8),
                      let decoded = try? JSONDecoder().decode([String: Int].self, from: nested) else {
                    return nil
                }
                toolCounts = decoded
            } else {
                toolCounts = [:]
            }

            let candidates: [SQLiteTurnCandidate]
            if let raw = row.turnCandidatesJSON, !raw.isEmpty {
                guard let nested = raw.data(using: .utf8),
                      let decoded = try? JSONDecoder().decode([SQLiteTurnCandidate].self, from: nested) else {
                    return nil
                }
                candidates = decoded
            } else {
                candidates = []
            }
            let turnStartedAt = candidates
                .filter { !isSyntheticUserMessage(content: $0.content, displayKind: $0.displayKind) }
                .map(\.timestamp)
                .filter { $0 > 0 }
                .max()
                .map(Date.init(timeIntervalSince1970:))

            let modelConfig: PersistedModelConfig?
            if let raw = row.modelConfig, !raw.isEmpty {
                guard let nested = raw.data(using: .utf8),
                      let decoded = try? JSONDecoder().decode(PersistedModelConfig.self, from: nested) else {
                    return nil
                }
                modelConfig = decoded
            } else {
                modelConfig = nil
            }

            records.append(SessionRecord(
                id: row.id,
                profileName: row.profileName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? row.profileName! : fallbackProfileName,
                title: row.title,
                source: row.source,
                startedAt: Date(timeIntervalSince1970: row.startedAt),
                endedAt: row.endedAt.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil },
                lastActivityAt: row.lastActivityAt.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil },
                activityDescription: row.activityDescription,
                parentSessionID: row.parentSessionID,
                model: row.model,
                effort: modelConfig?.reasoningConfig?.effort,
                billingProvider: row.billingProvider ?? modelConfig?.provider,
                billingBaseURL: row.billingBaseURL ?? modelConfig?.baseURL,
                billingMode: row.billingMode ?? modelConfig?.billingMode,
                fallbackActive: modelConfig?.fallbackActive,
                maxOutputTokens: modelConfig?.maxOutputTokens,
                apiCallCount: row.apiCallCount,
                toolCallCount: row.toolCallCount,
                compactionCount: row.compactionCount,
                inputTokens: row.inputTokens,
                outputTokens: row.outputTokens,
                cacheReadTokens: row.cacheReadTokens,
                cacheWriteTokens: row.cacheWriteTokens,
                estimatedCostUSD: row.estimatedCostUSD,
                reasoningTokens: row.reasoningTokens,
                contextWindowUsed: row.contextWindowUsed.flatMap { $0 > 0 ? $0 : nil },
                toolCounts: toolCounts,
                turnStartedAt: turnStartedAt
            ))
            records[records.count - 1].messageCount = row.messageCount ?? 0
            records[records.count - 1].endReason = row.endReason
            records[records.count - 1].carriesDelegationMarker =
                modelConfig?.delegateFrom?.isEmpty == false || modelConfig?.branchedFrom?.isEmpty == false
            records[records.count - 1].isTurnLeaseBoundary = row.source == "tool" || row.parentSessionID.map { parent in
                [modelConfig?.delegateFrom, modelConfig?.branchedFrom, modelConfig?.resetFrom].contains(parent)
            } == true
            records[records.count - 1].gatewayRuntime = modelConfig?.gatewayRuntime
        }
        return records
    }

    /// Accept only a verified Python process running Hermes' module with the
    /// exact gateway command shape. Free-form command text is not authority.
    public static func runningGatewayProfiles(
        from processes: [GatewayProcessObservation],
        knownProfiles: Set<String>
    ) -> Set<String> {
        Set(processes.compactMap { gatewayProfile($0, knownProfiles: knownProfiles) })
    }

    private static func gatewayProfile(
        _ process: GatewayProcessObservation,
        knownProfiles: Set<String>
    ) -> String? {
        guard process.pid > 0, isExpectedGatewayExecutable(process.executablePath) else { return nil }
        guard let arguments = gatewayCLIArguments(process.arguments), arguments.count >= 2 else { return nil }

        var profile = "default"
        var index = 0
        while index < arguments.count, arguments[index] != "gateway" {
            let token = arguments[index]
            if token == "--profile" || token == "-p" {
                guard index + 1 < arguments.count else { return nil }
                profile = arguments[index + 1]
                index += 2
            } else if token.hasPrefix("--profile=") {
                profile = String(token.dropFirst("--profile=".count))
                index += 1
            } else {
                return nil
            }
        }
        guard knownProfiles.contains(profile),
              index + 1 < arguments.count,
              arguments[index] == "gateway",
              arguments[index + 1] == "run" else { return nil }
        let trailing = Array(arguments.dropFirst(index + 2))
        guard trailing.isEmpty
                || trailing == ["--replace"]
                || trailing == ["--external-supervisor"] else { return nil }
        return profile
    }

    public static func isExpectedGatewayExecutable(_ path: String) -> Bool {
        let name = (path.split(separator: "/").last.map(String.init) ?? "").lowercased()
        if name == "python" { return true }
        guard name.hasPrefix("python3") else { return false }
        return name.dropFirst("python3".count).allSatisfy { $0.isNumber || $0 == "." }
    }

    public static func displayName(title: String?, cwd: String?, source: String?) -> String {
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return title.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let cwd, !cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (cwd as NSString).lastPathComponent
        }
        if let source, !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return source.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return "Hermes session"
    }

    /// How many leading bytes of a user message the turn-candidate scan needs.
    ///
    /// `isSyntheticUserMessage` only asks whether the text is blank or begins
    /// with one of a handful of markers (the longest is 63 characters), so the
    /// reader ships a prefix instead of whole message bodies. Keep this
    /// comfortably above the longest marker: a shorter value would truncate a
    /// marker mid-string and silently reclassify a synthetic message as a real
    /// turn.
    public static let turnCandidateContentPrefixBytes = 256

    private static func normalizedSource(_ source: String?) -> String {
        source?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    }

    public static func isSubagentSource(_ source: String?) -> Bool {
        normalizedSource(source) == "subagent"
    }

    private static func isAutomatedSource(_ source: String?) -> Bool {
        normalizedSource(source) == "cron"
    }

    /// Sources that can carry the profile's own turn: human-facing sessions,
    /// not delegated agents and not automated cron jobs.
    private static func canRepresentProfileTurn(_ source: String?) -> Bool {
        !isSubagentSource(source) && !isAutomatedSource(source)
    }

    /// The one session that represents a profile: its most recently active
    /// real (non-subagent, non-automated) session. Hermes chains a continued
    /// conversation onto a new session whose `parentSessionID` points at the
    /// old one, so requiring a nil parent froze every profile onto its oldest
    /// root while the live continuation kept working underneath.
    ///
    /// Shared by `profileRows` and the reader's detail-selection so the row that
    /// gets rendered is always the row whose expensive detail was fetched.
    public static func selectedRootRecord(
        profileName: String,
        sessions: [SessionRecord]
    ) -> SessionRecord? {
        sessions
            .filter { record in
                record.profileName == profileName
                    && canRepresentProfileTurn(record.source)
            }
            .max { lhs, rhs in
                let l = latestActivityDate(for: lhs)
                let r = latestActivityDate(for: rhs)
                if l != r { return l < r }
                return lhs.id < rhs.id
            }
    }

    /// Only proved human continuations and their delegated descendants belong
    /// to a conversation. A reset is a boundary, not permission to use history.
    ///
    /// #150: this and the two lineage walks below are answered from
    /// `HermesLineageMemo`, so an unchanged records array is walked once, not
    /// once per row per scan.
    public static func conversationSegmentIDs(selectedSessionID: String, sessions: [SessionRecord]) -> Set<String> {
        HermesLineageMemo.shared.lineage(for: sessions).segmentIDs(selectedSessionID: selectedSessionID)
    }

    static func conversationSegmentIDsUncached(selectedSessionID: String, lineage: HermesRecordLineage) -> Set<String> {
        let byID = lineage.firstByID
        guard let selected = byID[selectedSessionID] else { return [] }
        if let group = lineage.groups(profileName: selected.profileName)
            .first(where: { $0.segmentIDs.contains(selectedSessionID) && $0.isResolved }) {
            return group.segmentIDs
        }
        var ids: Set<String> = [selectedSessionID]
        var cursor = selected
        while let parentID = cursor.parentSessionID, let parent = byID[parentID],
              parent.profileName == selected.profileName, !parent.countsAsDelegation,
              canRepresentProfileTurn(parent.source), parent.endReason != "session_reset",
              ids.insert(parentID).inserted { cursor = parent }
        return ids
    }

    public static func conversationRecords(selectedSessionID: String, sessions: [SessionRecord]) -> [SessionRecord] {
        HermesLineageMemo.shared.lineage(for: sessions).conversation(selectedSessionID: selectedSessionID)
    }

    /// Returns every delegated descendant attached to the selected human turn's
    /// continuation lineage. Hermes continuations point at the previous session,
    /// while children may keep pointing at any valid ancestor; matching only the
    /// newest continuation makes those still-running children disappear.
    public static func subagentDescendants(
        selectedSessionID: String,
        sessions: [SessionRecord]
    ) -> [SessionRecord] {
        HermesLineageMemo.shared.lineage(for: sessions).descendants(selectedSessionID: selectedSessionID)
    }

    static func subagentDescendantsUncached(selectedSessionID: String, lineage: HermesRecordLineage) -> [SessionRecord] {
        let byId = lineage.firstByID
        guard let selected = byId[selectedSessionID] else { return [] }
        SettledWork.shared.add(.lineageDescendantWalks)

        var validParentIds = lineage.segmentIDs(selectedSessionID: selectedSessionID)
        var cursor = selected
        while let parentId = cursor.parentSessionID,
              !validParentIds.contains(parentId),
              let parent = byId[parentId],
              parent.profileName == selected.profileName,
              canRepresentProfileTurn(parent.source), !parent.countsAsDelegation,
              parent.endReason != "session_reset" {
            validParentIds.insert(parentId)
            cursor = parent
        }

        var descendants: [SessionRecord] = []
        var appended = Set<String>()
        var advanced = true
        // The same start order every pass, so it is sorted once.
        let ordered = lineage.byStart
        while advanced {
            advanced = false
            for record in ordered {
                guard record.countsAsDelegation,
                      record.profileName == selected.profileName,
                      let parentId = record.parentSessionID,
                      validParentIds.contains(parentId),
                      appended.insert(record.id).inserted else { continue }
                descendants.append(record)
                validParentIds.insert(record.id)
                advanced = true
            }
        }
        return descendants
    }

    public static func profileRows(
        profileName: String,
        gatewayRunning: Bool,
        sessions: [SessionRecord],
        now: Date,
        trackedProfiles: Set<String>,
        routedSessionIDs: Set<String> = [],
        activeWindow: TimeInterval = defaultActiveWindow
    ) -> [ProfileRow] {
        guard trackedProfiles.contains(profileName) else { return [] }
        // A gateway admission spans the entire turn. The agent's transcript
        // lease can be absent during that admission (including before it is
        // acquired and after it is released). A started admission belongs to
        // its own conversation, never to a delegate or a dead gateway.
        func conversationIsWorking(_ record: SessionRecord) -> Bool {
            (gatewayRunning && record.endedAt == nil && record.gatewayTurnAdmitted)
                || isWorking(record: record, now: now, activeWindow: activeWindow)
        }
        let allGroups = HermesConversationRules.resolve(profileName: profileName, records: sessions)
        let byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Routing owns a chat even when an ancestry read is truncated or a reset
        // is observed before its predecessor's end marker. Never use a grace
        // period for a replaced chat. Independent worker roots are unaffected.
        let chats = sessions.filter { $0.profileName == profileName && canRepresentProfileTurn($0.source)
            && !["cli", "worker", ""].contains(normalizedSource($0.source)) }
        var suppressed = Set<String>()
        var winners = Set<String>()
        for route in routedSessionIDs.sorted() where chats.contains(where: { $0.id == route }) {
            var component: Set<String> = [route]
            var advanced = true
            while advanced {
                let before = component.count
                for chat in chats {
                    if let parent = chat.parentSessionID,
                       component.contains(chat.id) || component.contains(parent) {
                        component.insert(chat.id)
                        if chats.contains(where: { $0.id == parent }) { component.insert(parent) }
                    }
                }
                advanced = before != component.count
            }
            let candidates = chats.filter { component.contains($0.id) && $0.endReason != "session_reset" }
            let routed = candidates.filter { routedSessionIDs.contains($0.id) }
            if let winner = (routed.isEmpty ? candidates : routed).max(by: {
                $0.startedAt == $1.startedAt ? $0.id < $1.id : $0.startedAt < $1.startedAt
            }) {
                winners.insert(winner.id)
                suppressed.formUnion(component.subtracting([winner.id]))
            }
        }
        let effectiveGroups = allGroups.map { group -> HermesConversationRules.Group in
            guard let winner = winners.intersection(group.segmentIDs).sorted().first.flatMap({ byID[$0] }) else { return group }
            return .init(rootID: group.rootID, current: winner, segmentIDs: group.segmentIDs, descendantIDs: group.descendantIDs)
        }
        let groups = effectiveGroups.filter { group in
            guard group.current.endReason != "session_reset", !suppressed.contains(group.current.id),
                  group.current.hasConversationContext else { return false }
            // An ended current segment is history regardless of stale routing.
            if let endedAt = group.current.endedAt {
                let age = now.timeIntervalSince(endedAt)
                return age >= -5 && age <= endedSessionGraceWindow
            }
            let routed = gatewayRunning && !group.segmentIDs.isDisjoint(with: routedSessionIDs)
            let age = now.timeIntervalSince(group.current.lastActivityAt ?? group.current.startedAt)
            let recent = age >= -5 && age <= liveSessionActivityWindow
            let workingChild = sessions.contains { record in
                group.descendantIDs.contains(record.id) && isWorking(record: record, now: now, activeWindow: activeWindow)
            }
            if normalizedSource(group.current.source) == "kanban" {
                // A finished worker is history even while Hermes has not yet
                // stamped its end, and even if its websocket route lingers.
                return conversationIsWorking(group.current) || workingChild || (age >= -5 && age <= kanbanIdleGraceWindow)
            }
            return routed || recent || workingChild || (gatewayRunning && group.current.gatewayTurnAdmitted)
        }.sorted { lhs, rhs in
            let l = lhs.rootID.flatMap { byID[$0]?.startedAt } ?? lhs.current.startedAt
            let r = rhs.rootID.flatMap { byID[$0]?.startedAt } ?? rhs.current.startedAt
            return l == r ? (lhs.rootID ?? lhs.current.id) < (rhs.rootID ?? rhs.current.id) : l < r
        }
        // Profiles are discovery inputs, not sessions. No live group means no row.
        guard !groups.isEmpty else { return [] }

        return groups.enumerated().map { index, group in
            let selected = group.current
            let status: ProfileStatus
            if conversationIsWorking(selected) {
                status = .working
            } else if !group.segmentIDs.isDisjoint(with: routedSessionIDs) {
                // A gateway conversation is only available while its gateway runs.
                status = gatewayRunning ? .idle : .offline
            } else {
                // Unrouted CLI/worker conversations do not depend on the gateway;
                // the recency gate above already bounds them.
                status = .idle
            }

            var result = ProfileRow(
                profileName: profileName,
                sessionID: selected.id,
                title: displayName(title: selected.title, cwd: nil, source: selected.source),
                status: status,
                model: selected.model,
                effort: selected.effort,
                billingProvider: selected.billingProvider,
                billingBaseURL: selected.billingBaseURL,
                billingMode: selected.billingMode,
                fallbackActive: selected.fallbackActive,
                maxOutputTokens: selected.maxOutputTokens,
                apiCallCount: selected.apiCallCount ?? 0,
                toolCallCount: selected.toolCallCount ?? 0,
                compactionCount: selected.compactionCount ?? 0,
                cumulativeInputTokens: selected.inputTokens ?? 0,
                cumulativeOutputTokens: selected.outputTokens ?? 0,
                cumulativeCacheReadTokens: selected.cacheReadTokens ?? 0,
                cumulativeCacheWriteTokens: selected.cacheWriteTokens ?? 0,
                contextWindowUsed: selected.contextWindowUsed,
                estimatedCostUSD: selected.estimatedCostUSD ?? 0,
                startedAt: selected.startedAt,
                endedAt: selected.endedAt,
                lastActivityAt: selected.lastActivityAt
            )
            result.logicalRootID = group.rootID
            result.displayOrdinal = groups.count > 1 ? index + 1 : nil
            return result
        }
    }

    private static func latestActivityDate(for record: SessionRecord) -> Date {
        record.lastActivityAt ?? record.endedAt ?? record.startedAt
    }
}

extension HermesSessionRules.SessionRecord {
    /// Folds the detail pass into a metadata row. Mutating a copy rather than
    /// reconstructing keeps every other field intact by construction.
    public func mergingDetail(_ detail: HermesSessionRules.SessionDetail) -> Self {
        var merged = self
        merged.compactionCount = detail.compactionCount
        merged.toolCounts = detail.toolCounts
        merged.turnStartedAt = detail.turnStartedAt
        merged.latestUsageRoute = detail.latestUsageRoute
        return merged
    }
}
