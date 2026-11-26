import Foundation

/// Week-to-date Hermes usage, derived from CUMULATIVE per-db-session counters.
///
/// Hermes stores lifetime totals per SQLite session row (tokens, tool calls,
/// cost), and a session routinely lives for days — spanning week boundaries —
/// while a profile's "current" root can silently roll over to a brand-new
/// session with smaller counters. Neither summing rows nor diffing the
/// profile-level row is safe. This ledger keys a persisted BASELINE by
/// (profileName, db session id) and folds only positive deltas into per-profile
/// week buckets, so:
///   - a session first seen mid-week counts its full counters only when it
///     STARTED this week (otherwise the unknowable pre-observation share is
///     conservatively skipped);
///   - a counter that goes down (db restore, root rollover reusing an id)
///     rebaselines with a zero delta instead of subtracting;
///   - week rollover resets the buckets but KEEPS the baselines — resetting
///     them would recount every session's lifetime total into the new week.
///
/// Active time is SAMPLED (Hermes has no turn records): each fold adds the
/// elapsed gap — capped at `DomainTiming.Hermes.weeklyActiveSampleCap` — to
/// profiles with active work. Delegations are a per-week LEVEL (children whose
/// `startedAt` falls in the week), monotonic via `max` so a child aging out of
/// the db's top-100 window cannot shrink the count mid-week.
public struct HermesWeeklyLedger: Codable, Equatable, Sendable {

    /// The monotonic cumulative counters read from one db session row.
    public struct Counters: Codable, Equatable, Sendable {
        public var inputTokens: Int
        public var outputTokens: Int
        public var cacheReadTokens: Int
        public var cacheWriteTokens: Int
        public var toolCalls: Int
        public var apiCalls: Int
        /// Detail-pass only: nil means "not read this scan", never "zero".
        public var compactions: Int?
        /// Detail-pass only: empty means "not read this scan". Also non-
        /// monotonic (compaction can shrink it), so deltas are per-key clamped.
        public var toolCounts: [String: Int]

        public init(
            inputTokens: Int = 0,
            outputTokens: Int = 0,
            cacheReadTokens: Int = 0,
            cacheWriteTokens: Int = 0,
            toolCalls: Int = 0,
            apiCalls: Int = 0,
            compactions: Int? = nil,
            toolCounts: [String: Int] = [:]
        ) {
            self.inputTokens = inputTokens
            self.outputTokens = outputTokens
            self.cacheReadTokens = cacheReadTokens
            self.cacheWriteTokens = cacheWriteTokens
            self.toolCalls = toolCalls
            self.apiCalls = apiCalls
            self.compactions = compactions
            self.toolCounts = toolCounts
        }
    }

    public struct Baseline: Codable, Equatable, Sendable {
        public var counters: Counters
        public var lastSeenAt: Date

        public init(counters: Counters, lastSeenAt: Date) {
            self.counters = counters
            self.lastSeenAt = lastSeenAt
        }
    }

    /// One profile's week-to-date bucket.
    public struct ProfileWeek: Codable, Equatable, Sendable {
        public var displayName: String
        public var tokens: Int
        public var inputTokens: Int
        public var cacheReadTokens: Int
        public var cacheWriteTokens: Int
        public var estimatedCostUSD: Double
        public var toolCalls: Int
        public var apiCalls: Int
        public var compactions: Int
        public var activeSeconds: TimeInterval
        public var delegations: Int
        public var toolCounts: [String: Int]
        /// Week-to-date token deltas attributed per model — each db session row
        /// (root or delegated child) carries its own model, so the split falls
        /// out of per-record folding.
        public var modelTokens: [String: Int]
        public var firstActivityAt: Date?
        /// Real human turns this week (s127) — a LEVEL read straight from the
        /// profile's database by `(session, timestamp)`, never a delta: Hermes
        /// has no turn counter, and folding "0 turns" beside 909M tokens was
        /// what the weekly row showed. nil = never read (older ledgers decode).
        public var turns: Int?
        /// Conversation identities counted this week; optional for old stores.
        public var sessionIDs: Set<String>?

        public init(
            displayName: String,
            tokens: Int = 0,
            inputTokens: Int = 0,
            cacheReadTokens: Int = 0,
            cacheWriteTokens: Int = 0,
            estimatedCostUSD: Double = 0,
            toolCalls: Int = 0,
            apiCalls: Int = 0,
            compactions: Int = 0,
            activeSeconds: TimeInterval = 0,
            delegations: Int = 0,
            toolCounts: [String: Int] = [:],
            modelTokens: [String: Int] = [:],
            firstActivityAt: Date? = nil,
            turns: Int? = nil
        ) {
            self.displayName = displayName
            self.tokens = tokens
            self.inputTokens = inputTokens
            self.cacheReadTokens = cacheReadTokens
            self.cacheWriteTokens = cacheWriteTokens
            self.estimatedCostUSD = estimatedCostUSD
            self.toolCalls = toolCalls
            self.apiCalls = apiCalls
            self.compactions = compactions
            self.activeSeconds = activeSeconds
            self.delegations = delegations
            self.toolCounts = toolCounts
            self.modelTokens = modelTokens
            self.firstActivityAt = firstActivityAt
            self.turns = turns
            self.sessionIDs = []
        }
    }

    /// One profile's real-turn count for one calendar week, read from its
    /// database (`HermesSessionRules.weekTurnCandidatesQuery`).
    public struct TurnLevel: Equatable, Sendable {
        public let profileName: String
        public let profileDisplayName: String
        public let weekStart: Date
        public let count: Int

        public init(profileName: String, profileDisplayName: String, weekStart: Date, count: Int) {
            self.profileName = profileName
            self.profileDisplayName = profileDisplayName
            self.weekStart = weekStart
            self.count = count
        }
    }

    /// One db session row as observed this scan (root or delegated child — each
    /// folds its own deltas, which is what makes the per-model split honest).
    public struct RecordObservation: Sendable {
        public let profileName: String
        public let profileDisplayName: String
        public let sessionID: String
        public let model: String?
        public let startedAt: Date
        public let isDelegation: Bool
        public let counters: Counters

        public init(
            profileName: String,
            profileDisplayName: String,
            sessionID: String,
            model: String?,
            startedAt: Date,
            isDelegation: Bool,
            counters: Counters
        ) {
            self.profileName = profileName
            self.profileDisplayName = profileDisplayName
            self.sessionID = sessionID
            self.model = model
            self.startedAt = startedAt
            self.isDelegation = isDelegation
            self.counters = counters
        }
    }

    public var conversationCount: Int { profiles.values.reduce(0) { $0 + ($1.sessionIDs?.count ?? 0) } }

    public var weekStart: Date
    public var baselines: [String: Baseline]
    public var profiles: [String: ProfileWeek]
    public var lastActiveSampleAt: Date?
    /// Which rule decided what a delegation is when `delegations` was counted.
    /// nil = a ledger saved before s128, when every session with a parent
    /// counted (Telegram follow-ups included, F-123).
    public var delegationRule: Int?

    /// s128 (F-123): only `SessionRecord.countsAsDelegation` sessions count.
    public static let currentDelegationRule = 2

    public init(
        weekStart: Date,
        baselines: [String: Baseline] = [:],
        profiles: [String: ProfileWeek] = [:],
        lastActiveSampleAt: Date? = nil,
        delegationRule: Int? = HermesWeeklyLedger.currentDelegationRule
    ) {
        self.weekStart = weekStart
        self.baselines = baselines
        self.profiles = profiles
        self.lastActiveSampleAt = lastActiveSampleAt
        self.delegationRule = delegationRule
    }

    public static func baselineKey(profileName: String, sessionID: String) -> String {
        "\(profileName)\u{1F}\(sessionID)"
    }

    /// Counters and week transitions persist immediately. Sampled active time
    /// checkpoints once a minute; timestamp-only refreshes once per 15 minutes.
    /// The latter keeps retention metadata alive without rewriting an idle
    /// ledger on every scan. Callers advance `savedAt` only after a successful save.
    public func needsPersistence(comparedTo saved: Self?, savedAt: Date?, now: Date) -> Bool {
        guard let saved, let savedAt else { return true }
        if weekStart != saved.weekStart || baselines.count != saved.baselines.count { return true }
        let elapsedSinceSave = now.timeIntervalSince(savedAt)
        if elapsedSinceSave < 0 { return true }
        // Counters and baselines live in ONE atomically written file, so a
        // crash between checkpoints loses both together and the next run
        // simply re-diffs from the older baseline: nothing is double-counted
        // or dropped. Saving on every counter tick rewrote ~1.5 MB every
        // ~18 s while agents worked (1.5.10); once a minute is enough.
        let countersChanged = baselines.contains { saved.baselines[$0.key]?.counters != $0.value.counters }
        if countersChanged {
            return elapsedSinceSave >= DomainTiming.Hermes.weeklyActiveCheckpointInterval
        }
        func withoutActiveTime(_ profiles: [String: ProfileWeek]) -> [String: ProfileWeek] {
            profiles.mapValues { week in
                var copy = week
                copy.activeSeconds = 0
                return copy
            }
        }
        // Profile totals move on every agent call too; they are rebuilt from
        // the same baselines, so they share the checkpoint (1.5.13: this line
        // alone rewrote the 1.5 MB file every minute while agents worked).
        if withoutActiveTime(profiles) != withoutActiveTime(saved.profiles) {
            return elapsedSinceSave >= DomainTiming.Hermes.weeklyActiveCheckpointInterval
        }
        let elapsed = now.timeIntervalSince(savedAt)
        if elapsed < 0 { return true }
        if profiles != saved.profiles,
           elapsed >= DomainTiming.Hermes.weeklyActiveCheckpointInterval { return true }
        return self != saved && elapsed >= DomainTiming.Hermes.weeklyBaselineCheckpointInterval
    }

    /// True when `weekStart` has fallen behind the calendar and the caller must
    /// archive `profiles` and then call `startWeek`.
    public func needsRollover(currentWeekStart: Date) -> Bool {
        weekStart < currentWeekStart
    }

    /// Begin a new week: buckets reset, BASELINES KEPT (see type comment).
    public mutating func startWeek(_ currentWeekStart: Date) {
        weekStart = currentWeekStart
        profiles = [:]
        lastActiveSampleAt = nil
    }

    /// Fold one scan's observations into the week buckets.
    ///
    /// `activeProfiles` are the profiles with active work (root turn or live
    /// delegation) at `now`; they receive the sampled active-time gap.
    public mutating func fold(
        observations: [RecordObservation],
        activeProfiles: Set<String>,
        turnLevels: [TurnLevel] = [],
        now: Date
    ) {
        // Active-time sampling first, so a scan with zero observations (all
        // profiles retained/unreadable) still cannot double-charge the gap.
        if let last = lastActiveSampleAt {
            let gap = now.timeIntervalSince(last)
            if gap > 0 {
                let credited = min(gap, DomainTiming.Hermes.weeklyActiveSampleCap)
                for profile in activeProfiles {
                    var week = profiles[profile] ?? ProfileWeek(displayName: profile)
                    week.activeSeconds += credited
                    week.firstActivityAt = week.firstActivityAt ?? now
                    profiles[profile] = week
                }
            }
        }
        lastActiveSampleAt = now

        var delegationsThisWeek: [String: Int] = [:]
        var seenKeys = Set<String>()

        for observation in observations {
            let key = Self.baselineKey(
                profileName: observation.profileName,
                sessionID: observation.sessionID
            )
            // The same record must fold at most once per scan, even if the
            // snapshot layer ever hands us duplicates.
            guard seenKeys.insert(key).inserted else { continue }
            if observation.startedAt >= weekStart {
                var week = profiles[observation.profileName] ?? ProfileWeek(displayName: observation.profileDisplayName)
                var ids = week.sessionIDs ?? []
                ids.insert(observation.sessionID)
                week.sessionIDs = ids
                profiles[observation.profileName] = week
            }

            if observation.isDelegation, observation.startedAt >= weekStart {
                delegationsThisWeek[observation.profileName, default: 0] += 1
            }

            let delta: Counters
            if let baseline = baselines[key] {
                guard let positive = Self.positiveDelta(
                    current: observation.counters,
                    baseline: baseline.counters
                ) else {
                    // A monotonic counter went DOWN — db restore or id reuse.
                    // Rebaseline with a zero delta rather than subtracting.
                    baselines[key] = Baseline(counters: observation.counters, lastSeenAt: now)
                    continue
                }
                delta = positive
            } else if observation.startedAt >= weekStart {
                // Born this week: everything it has done belongs to this week.
                delta = observation.counters
            } else {
                // Pre-existing session first observed (first run, new machine):
                // the pre-observation split is unknowable; start counting now.
                baselines[key] = Baseline(counters: observation.counters, lastSeenAt: now)
                continue
            }

            var updatedBaseline = observation.counters
            // Detail-pass fields are absent for non-surfaced rows; keep the
            // last real reading so their eventual return diffs correctly.
            if updatedBaseline.compactions == nil {
                updatedBaseline.compactions = baselines[key]?.counters.compactions
            }
            if updatedBaseline.toolCounts.isEmpty {
                updatedBaseline.toolCounts = baselines[key]?.counters.toolCounts ?? [:]
            }
            baselines[key] = Baseline(counters: updatedBaseline, lastSeenAt: now)

            let deltaTokens = delta.inputTokens + delta.outputTokens
                + delta.cacheReadTokens + delta.cacheWriteTokens
            let hasAnyDelta = deltaTokens > 0 || delta.toolCalls > 0 || delta.apiCalls > 0
                || (delta.compactions ?? 0) > 0 || !delta.toolCounts.isEmpty
            guard hasAnyDelta else { continue }

            var week = profiles[observation.profileName]
                ?? ProfileWeek(displayName: observation.profileDisplayName)
            week.displayName = observation.profileDisplayName
            var ids = week.sessionIDs ?? []
            ids.insert(observation.sessionID)
            week.sessionIDs = ids
            week.tokens += deltaTokens
            week.inputTokens += delta.inputTokens
            week.cacheReadTokens += delta.cacheReadTokens
            week.cacheWriteTokens += delta.cacheWriteTokens
            week.estimatedCostUSD += Self.estimatedCostUSD(model: observation.model, delta: delta)
            week.toolCalls += delta.toolCalls
            week.apiCalls += delta.apiCalls
            week.compactions += delta.compactions ?? 0
            for (tool, count) in delta.toolCounts {
                week.toolCounts[tool, default: 0] += count
            }
            if deltaTokens > 0, let model = observation.model?.nilIfBlankTrimmed {
                week.modelTokens[model, default: 0] += deltaTokens
            }
            week.firstActivityAt = week.firstActivityAt
                ?? (observation.startedAt >= weekStart ? observation.startedAt : now)
            profiles[observation.profileName] = week
        }

        // A week counted under an older delegation rule is recounted ONCE
        // from this scan's level (F-123: its count included Telegram
        // follow-ups, and `max` below would otherwise keep that high number
        // until the week rolls over). Only with observations in hand, so an
        // empty scan cannot zero the count.
        if delegationRule != Self.currentDelegationRule, !observations.isEmpty {
            for profile in profiles.keys { profiles[profile]?.delegations = 0 }
            delegationRule = Self.currentDelegationRule
        }

        // Delegations are a LEVEL recomputed from `startedAt` each scan;
        // `max` keeps it monotonic if a child ages out of the db read window.
        for (profile, count) in delegationsThisWeek {
            var week = profiles[profile] ?? ProfileWeek(displayName: profile)
            week.delegations = max(week.delegations, count)
            profiles[profile] = week
        }

        // Turns are a LEVEL for THIS week only: a reading taken against another
        // week (a scan straddling the rollover) is dropped, and `max` keeps the
        // count monotonic if a later read is capped or partial.
        for level in turnLevels where level.weekStart == weekStart {
            guard level.count > 0 || profiles[level.profileName] != nil else { continue }
            var week = profiles[level.profileName] ?? ProfileWeek(displayName: level.profileDisplayName)
            week.turns = max(week.turns ?? 0, level.count)
            profiles[level.profileName] = week
        }

        baselines = baselines.filter {
            now.timeIntervalSince($0.value.lastSeenAt) <= DomainTiming.Hermes.weeklyBaselineRetention
        }
    }

    /// Positive per-counter delta, or nil when any monotonic counter regressed.
    static func positiveDelta(current: Counters, baseline: Counters) -> Counters? {
        let input = current.inputTokens - baseline.inputTokens
        let output = current.outputTokens - baseline.outputTokens
        let cacheRead = current.cacheReadTokens - baseline.cacheReadTokens
        let cacheWrite = current.cacheWriteTokens - baseline.cacheWriteTokens
        let toolCalls = current.toolCalls - baseline.toolCalls
        let apiCalls = current.apiCalls - baseline.apiCalls
        guard input >= 0, output >= 0, cacheRead >= 0, cacheWrite >= 0,
              toolCalls >= 0, apiCalls >= 0 else { return nil }

        // A first detailed compaction reading against a compaction-less
        // baseline attributes nothing: the lifetime count predates observation
        // (the born-this-week path never reaches here).
        var compactions: Int?
        if let currentCompactions = current.compactions,
           let baselineCompactions = baseline.compactions {
            compactions = max(0, currentCompactions - baselineCompactions)
        }

        // toolCounts shrink on compaction; clamp per key and only count keys
        // the baseline has actually seen lower.
        var toolCountDelta: [String: Int] = [:]
        if !current.toolCounts.isEmpty {
            for (tool, count) in current.toolCounts {
                let previous = baseline.toolCounts[tool] ?? 0
                if count > previous {
                    toolCountDelta[tool] = count - previous
                }
            }
        }

        return Counters(
            inputTokens: input,
            outputTokens: output,
            cacheReadTokens: cacheRead,
            cacheWriteTokens: cacheWrite,
            toolCalls: toolCalls,
            apiCalls: apiCalls,
            compactions: compactions,
            toolCounts: toolCountDelta
        )
    }

    /// API-equivalent estimate for a token delta, mirroring the Codex lane's
    /// semantics (subscription billing is separate; the label is "est. cost").
    /// Hermes' `input_tokens` EXCLUDES cache reads (verified against live
    /// profile databases), so the OpenAI path passes input+cached as the
    /// pricing model's inclusive `inputTokens`.
    public static func estimatedCostUSD(model: String?, delta: Counters) -> Double {
        guard let model = model?.nilIfBlankTrimmed?.lowercased() else { return 0 }
        let bareModel = model.split(separator: "/").last.map(String.init) ?? model
        if bareModel.hasPrefix("claude") {
            return ModelPricing.forModel(bareModel).cost(
                inputTokens: delta.inputTokens,
                cacheCreationTokens: delta.cacheWriteTokens,
                cacheReadTokens: delta.cacheReadTokens,
                outputTokens: delta.outputTokens
            )
        }
        // The long-context multiplier keys off PER-REQUEST input size; a folded
        // delta is an aggregate of many requests, so applying it would price a
        // busy scan's 300K+ delta as one giant long-context call. Strip the
        // threshold and estimate at standard rates.
        guard let pricing = ModelPricingRegistry.knownCodexPricing(forModel: bareModel) else { return 0 }
        let standardRates = CodexModelPricing(
            inputPerMTok: pricing.inputPerMTok,
            cachedInputPerMTok: pricing.cachedInputPerMTok,
            outputPerMTok: pricing.outputPerMTok
        )
        return standardRates.cost(
            inputTokens: delta.inputTokens + delta.cacheReadTokens,
            cachedInputTokens: delta.cacheReadTokens,
            outputTokens: delta.outputTokens
        )
    }
}

private extension String {
    var nilIfBlankTrimmed: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
