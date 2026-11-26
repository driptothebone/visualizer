import Foundation

/// Shared timing thresholds that define scanner, parser, and export behavior.
///
/// Keep UI animation/layout durations and formatting math local to their views.
/// Values here are domain policy: changing them changes when sessions, agents,
/// rate limits, or exported state are considered active, recent, or stale.
public enum DomainTiming {
    public enum Polling {
        public static let fastScanInterval: TimeInterval = 1
        public static let fullScanInterval: TimeInterval = 3
    }

    public enum Claude {
        public static let turnGapThreshold: TimeInterval = 30
        public static let activeToolWindow: TimeInterval = 300
        public static let activeNoToolWindow: TimeInterval = 90
        public static let finalResponseGrace: TimeInterval = 10
        /// How long an OPEN foreground tool_use (a blocking `Bash`/`Read`/MCP
        /// call still awaiting its `tool_result`) keeps the turn active.
        ///
        /// A blocking foreground tool emits NO JSONL while it runs, so the 300s
        /// `activeToolWindow` ceiling flips a long silent foreground command
        /// (a big `swift build`, a slow test suite, a slow MCP call) to
        /// Available ~5 min in even though the model is still working (F-054).
        /// This generous window (15 min) covers realistic long foreground
        /// commands. It is BOUNDED, not infinite, on purpose: an orphaned, hung,
        /// or abandoned foreground tool_use that never resolves must NOT pin a
        /// session "working" for hours (the F-053 vector_09 allergy — there an
        /// unbounded keep-active rule was the entire bug). Past this ceiling the
        /// turn falls back to the normal quiet-timeout and goes Available. Only
        /// FOREGROUND tools get it; background launches (`run_in_background`
        /// Bash / `Monitor`) are excluded via `hasOpenForegroundToolUse`.
        public static let openForegroundToolWindow: TimeInterval = 15 * 60
        public static let headlessChildNoToolQuietWindow: TimeInterval = 3
        /// How recent the live session sidecar's `updatedAt` must be (in absolute
        /// terms) for a `busy`/`shell` status to be trusted as "working".
        ///
        /// The CLI writes the sidecar on idle↔busy transitions and lands it a few
        /// ms AFTER the turn's final JSONL entry, so a finished session keeps a
        /// `shell`/`busy` sidecar whose `updatedAt` is marginally NEWER than the
        /// (now frozen) JSONL. The "newer than JSONL" guard alone therefore pinned
        /// such a session "working" indefinitely (vector_09: idle since 22:42 but
        /// shown working for 9.5h because its permanent jobbot background `shell`
        /// status sat 8ms ahead of the frozen JSONL). A genuinely-working session
        /// has EITHER a freshly-written JSONL (then the parser, not this override,
        /// keeps it active) OR a recently-updated sidecar; once BOTH are stale past
        /// this window the session is idle. Generous (= activeToolWindow) so it
        /// never clips a real turn-start gap between the busy flip and the first
        /// JSONL write, while still catching a sidecar frozen for hours.
        public static let sidecarTrustWindow: TimeInterval = activeToolWindow
        /// Claude account quota is read from the provider's fixed OAuth usage
        /// endpoint. It changes slowly, so keep it off the three-second scan path.
        public static let quotaPollInterval: TimeInterval = 5 * 60
        public static let quotaProcessTimeout: TimeInterval = 20
        /// A transient provider/auth failure may bridge one poll, but stale Fable
        /// telemetry must become unavailable rather than remain authoritative.
        public static let quotaCacheTTL: TimeInterval = 10 * 60
    }

    public enum Codex {
        public static let modelQuietTimeout: TimeInterval = 60
        public static let toolQuietTimeout: TimeInterval = 300
        public static let processLookupCacheTTL: TimeInterval = 10
        public static let openRolloutsCacheTTL: TimeInterval = 10
        public static let processCommandTimeout: TimeInterval = 2
        public static let processOutputMaxBytes: Int = 256 * 1024
        public static let processPIDLimit: Int = 64
        public static let recentRolloutWindow: TimeInterval = 2 * 60 * 60
        public static let recentRolloutClusterWindow: TimeInterval = 10 * 60
        /// How far back the ACCOUNT-QUOTA harvest looks for a rollout carrying a
        /// `token_count.rate_limits` snapshot. Deliberately much wider than
        /// `recentRolloutWindow`, which bounds session-row VISIBILITY: a two-hour
        /// -old finished rollout must not appear as a dashboard row, but the
        /// weekly window it reported is still valid for days and is the only
        /// quota evidence a sparsely-used machine has after a relaunch. Bounded
        /// rather than unlimited so the harvest never walks deep history, and
        /// safe because `RateLimits.merged` lets any fresher observation win and
        /// `effectivePercentage(now:)` zeroes a window past its `resetsAt`.
        public static let quotaHarvestWindow: TimeInterval = 24 * 60 * 60
        /// Most-recent rollouts inspected per quota harvest. A handful covers the
        /// case where the newest rollout reports only a weekly window while a
        /// slightly older one still carries the five-hour window.
        public static let quotaHarvestFileLimit: Int = 8
        /// Live account-quota polling through Hermes' own Codex OAuth route.
        /// Quota moves slowly; five minutes matches Hermes' own hot-path probe
        /// throttle and avoids hammering the provider from the 3-second scanner.
        public static let hermesQuotaPollInterval: TimeInterval = 5 * 60
        public static let hermesQuotaProcessTimeout: TimeInterval = 7
        public static let hermesQuotaPerAttemptTimeout: TimeInterval = 2
        /// Last-good provider quota may bridge one failed poll, but must not remain
        /// authoritative indefinitely after the credential or network path fails.
        public static let hermesQuotaCacheTTL: TimeInterval = 10 * 60
        /// Recorded CLI quota is fallback evidence, not a live weekly reading.
        public static let rolloutQuotaMaximumAge: TimeInterval = 10 * 60

        // MARK: Plan 5 — subscription capacity connector (Codex app-server)

        /// How long one observed capacity snapshot stays fresh. Capacity moves
        /// slowly, so the connector holds a cached observation instead of reading
        /// on every scanner tick; after the TTL the window set renders as stale
        /// (never as a percentage).
        public static let appServerConnectorCacheTTL: TimeInterval = 15 * 60
        /// Backoff base after a failed connector cycle, doubling per attempt and
        /// clamped, so a broken CLI/network path is not retried every tick.
        public static let appServerConnectorFailureBackoff: TimeInterval = 60
        public static let appServerConnectorFailureBackoffMaximum: TimeInterval = 15 * 60
        /// Initialize is a local handshake; a CLI that cannot answer it quickly is
        /// not going to answer the reads either.
        public static let appServerInitializeTimeout: TimeInterval = 10
        /// Per-request deadline for the documented account/rate-limit reads.
        public static let appServerRequestTimeout: TimeInterval = 10
        /// Whole-session bound: one connector cycle may never outlive this.
        public static let appServerSessionTimeout: TimeInterval = 30
        /// Grace between SIGTERM and SIGKILL when the session is torn down.
        public static let appServerCancellationGrace: TimeInterval = 2
        /// Optional read of `account/rateLimits/updated` notifications after the
        /// reads complete. Short and bounded: the connector never waits on a
        /// stream that has nothing to say.
        public static let appServerNotificationDrain: TimeInterval = 1
        /// Cache for the verified binary digest. Hashing the installed CLI is a
        /// one-time-per-launch cost, not a per-cycle one.
        public static let appServerBinaryHashCacheTTL: TimeInterval = 6 * 60 * 60
    }

    /// Plan 6 — the experimental GLM Coding Plan capacity probe. These bounds
    /// are deliberately stricter than the Codex sibling's, because this lane
    /// talks to a route Z.ai does not publish: a longer attempt floor, one
    /// request per attempt, no retry, and a short freshness window so a
    /// remembered percentage can never keep presenting as live capacity.
    public enum GLM {
        /// Whole-cycle bound for the isolated child. One local file read plus
        /// one HTTPS GET; a child that cannot answer inside this is not going to.
        public static let quotaProcessTimeout: TimeInterval = 20
        /// Network deadline inside the child. Bounded well below the process
        /// timeout so a hung connection still yields a typed envelope.
        public static let networkTimeout: TimeInterval = 8
        /// Byte ceiling on the child's stdout envelope. The envelope is a few
        /// hundred bytes; anything larger is a malfunction, not data.
        public static let processOutputMaxBytes: Int = 64 * 1024
        /// Hard minimum between network attempts. Higher than the Codex
        /// sibling's, because this endpoint is undocumented.
        public static let minimumAttemptInterval: TimeInterval = 15 * 60
        /// Failure backoff: 15 → 30 → 60 minutes, capped at 60.
        public static let failureBackoffBase: TimeInterval = 15 * 60
        public static let failureBackoffMaximum: TimeInterval = 60 * 60
        /// A successful observation is fresh for at most 20 minutes. This
        /// deliberately differs from the 15-minute attempt floor: the attempt
        /// gate is about not hammering an undocumented route, the freshness
        /// window is about how long a percentage may present as live.
        public static let observationFreshness: TimeInterval = 20 * 60
        /// Stale ends at six hours (or the observed reset boundary, whichever
        /// comes first). After that the window is unavailable, never a 0%.
        public static let staleCeiling: TimeInterval = 6 * 60 * 60
        /// The stored auth artifact must be below this size to be read at all.
        public static let authArtifactMaximumBytes: Int = 256 * 1024
        /// Provider response ceiling inside the child.
        public static let responseMaximumBytes: Int = 1024 * 1024
    }

    /// Plan 14 — the opt-in Kimi subscription-capacity probe. The bounds match
    /// the GLM sibling's deliberately: one local file read plus one HTTPS GET to
    /// a fixed first-party endpoint, one request per attempt, no retry, and a
    /// short freshness window so a remembered percentage can never keep
    /// presenting as live capacity.
    public enum Kimi {
        /// Whole-cycle bound for the isolated child. One local file read plus
        /// one HTTPS GET; a child that cannot answer inside this is not going to.
        public static let quotaProcessTimeout: TimeInterval = 20
        /// Network deadline inside the child. Bounded well below the process
        /// timeout so a hung connection still yields a typed envelope.
        public static let networkTimeout: TimeInterval = 8
        /// Byte ceiling on the child's stdout envelope. The envelope is a few
        /// hundred bytes; anything larger is a malfunction, not data.
        public static let processOutputMaxBytes: Int = 64 * 1024
        /// Hard minimum between network attempts, matching the GLM sibling:
        /// one read-only request per attempt and no more.
        public static let minimumAttemptInterval: TimeInterval = 15 * 60
        /// Failure backoff: 15 → 30 → 60 minutes, capped at 60.
        public static let failureBackoffBase: TimeInterval = 15 * 60
        public static let failureBackoffMaximum: TimeInterval = 60 * 60
        /// A successful observation is fresh for at most 20 minutes. This
        /// deliberately differs from the 15-minute attempt floor: the attempt
        /// gate is about restraint toward the provider, the freshness window is
        /// about how long a percentage may present as live.
        public static let observationFreshness: TimeInterval = 20 * 60
        /// Stale ends at six hours (or the observed reset boundary, whichever
        /// comes first). After that the window is unavailable, never a 0%.
        public static let staleCeiling: TimeInterval = 6 * 60 * 60
        /// The stored auth artifact must be below this size to be read at all.
        public static let authArtifactMaximumBytes: Int = 256 * 1024
        /// Provider response ceiling inside the child.
        public static let responseMaximumBytes: Int = 1024 * 1024
    }

    public enum Hermes {
        /// Busy agents change the weekly totals every call; the file is
        /// ~1.5 MB, so it checkpoints at most every 5 minutes (1.5.13). A crash
        /// loses nothing: baselines and totals are saved together and re-diffed.
        public static let weeklyActiveCheckpointInterval: TimeInterval = 5 * 60
        public static let weeklyBaselineCheckpointInterval: TimeInterval = 15 * 60
        /// A complete last-good config/database generation may bridge transient
        /// read failures. After this local-clock bound its operational status is
        /// unavailable until Hermes is observed successfully again.
        public static let retainedSourceStaleAfter: TimeInterval = 180
        /// Upper bound on entries accepted from a full `ps -x -o pid=` listing.
        ///
        /// This is a malformed-output guard, NOT a "how many processes do we
        /// expect" estimate, so it must sit above the kernel's own ceiling.
        /// macOS caps a user at `kern.maxprocperuid` (2666 by default) and the
        /// system at `kern.maxproc` (4000). A bound BELOW that is not
        /// conservative — it is a silent kill switch: `parsePIDs` fails closed,
        /// `runningGatewayProfiles()` returns nil, no Hermes row is ever
        /// authoritative, and every profile exports `status: "unknown"` (grey
        /// dot, "telemetry unavailable", open-eyed grey blobs). The previous
        /// value of 512 did exactly that on a Mac idling at ~545 processes.
        public static let processListPIDLimit: Int = 16_384
        /// Hermes has no per-turn records, so weekly active time is SAMPLED:
        /// each full scan adds the elapsed gap for profiles with active work.
        /// The gap is capped so a paused app (sleep, relaunch) cannot credit a
        /// long dead interval as active time. Full scans run every 3s; the cap
        /// tolerates a few missed ticks and nothing more.
        public static let weeklyActiveSampleCap: TimeInterval = 15
        /// Delta baselines are keyed by (profile, db session id) and the db
        /// keeps rows for weeks. Prune baselines not observed for this long so
        /// the ledger file cannot grow one entry per session forever.
        public static let weeklyBaselineRetention: TimeInterval = 14 * 24 * 3600
    }

    public enum OpenCode {
        /// OpenCode owns `opencode.db` (WAL mode) and keeps it open while it
        /// runs, so a read waits at most this long for the owner's lock before
        /// the lane degrades to "no rows" for that tick.
        public static let databaseBusyTimeoutMilliseconds: Int32 = 2_000
        /// Upper bound on entries accepted from one `ps -x -o pid=,comm=`
        /// listing.
        ///
        /// Exactly the `DomainTiming.Hermes.processListPIDLimit` reasoning, and
        /// deliberately the same number: a bound BELOW the kernel's own ceiling
        /// is not conservative, it is a silent kill switch. `parsePIDs` fails
        /// closed, the process observation reads as non-authoritative, and every
        /// row exports `unknown` on a perfectly healthy Mac. macOS caps a user at
        /// `kern.maxprocperuid` (2666 here) and the system at `kern.maxproc`
        /// (4000); this sits far above both.
        public static let processListEntryLimit: Int = 16_384
        /// Recorded-activity recency that makes a row LIVE while an `opencode`
        /// process is observed running.
        ///
        /// OpenCode persists `part`/`message` rows as a turn streams, so a
        /// session in play advances `session.time_updated` continuously. Five
        /// minutes tolerates a slow provider or a long tool call without turning
        /// a closed conversation into a live one — the shape of dishonesty this
        /// replaced (every unarchived row hardcoded `isAlive: true`).
        public static let liveActivityWindow: TimeInterval = 300
        /// A published root's latest activity must fall inside this window.
        ///
        /// Mirrors `HermesSessionRules.rosterRecentActivityWindow` (24h), which
        /// publishes "the conversations in play", not the profile's whole
        /// history. OpenCode's `session` table is durable history: every
        /// conversation the owner has ever had lives in it forever.
        public static let rosterRecencyWindow: TimeInterval = 24 * 60 * 60
        /// The newest 320 rows cover a 200-child active fan-out plus other
        /// roots/history. This is still bounded: the table lacks a time index,
        /// and unchanged database fingerprints skip repeated reads.
        public static let sessionRowLimit: Int = 320
        /// Root sessions published per scan.
        ///
        /// OpenCode's session table is durable history and every published row
        /// rides the peer payload, whose decoder rejects a snapshot above
        /// `DomainTiming.Peer.maxDecodedSessions` (64) for the WHOLE payload: all
        /// four providers plus retained dead rows. Twelve in-play roots is half
        /// the peer pane's own display cap (`DomainTiming.Peer.displayCap`) and
        /// leaves the other three providers' plausible maxima comfortably inside
        /// the shared bound. Rows are newest-activity-first, so the sessions in
        /// play are the ones that survive.
        public static let publishedRootLimit: Int = 12
        /// Retained older child conversations per parent. Recently touched
        /// children get the separate 200-live safety ceiling; both together
        /// fit `DomainTiming.Peer.maxDecodedChildrenPerSession` (224).
        public static let childDisplayCap: Int = 12
        /// Most `message` rows inspected per published session while building
        /// the weekly split. The query is an index seek on
        /// `(session_id, time_created, id)` bounded by the week window, so this
        /// only bounds a pathological window (a clock jump, an import). An
        /// overflow is reported as an UNAVAILABLE split, never as a truncated
        /// exact number. The LEDGER lane reuses this same number as its
        /// per-session window cap (Plan 4) so one database cannot be read under
        /// two different message bounds.
        public static let weeklyMessageRowLimit: Int = 2_000
        /// Upper bound on `session` rows one ledger PAGE discovers (Plan 4).
        ///
        /// Ledger discovery is deliberately independent of
        /// `publishedRootLimit`: the ledger is not a roster, so it must not skip
        /// a durable session merely because the display cap would. The page is a
        /// STABLE KEYSET page (`id > ?`), so this bounds one statement without
        /// changing what a whole sweep eventually covers.
        public static let ledgerSessionPageLimit: Int = 64
        /// Upper bound on ledger pages one sweep walks.
        ///
        /// Together with `ledgerSessionPageLimit` this bounds a single sweep at
        /// a thousand sessions; the byte and time caps below are what actually
        /// stop a large source, and anything they skip is reported as unvisited
        /// coverage rather than as a zero.
        public static let ledgerMaximumPagesPerSweep: Int = 16
        /// Largest `message.data` payload one row may carry into the ledger
        /// lane. Real assistant payloads are a few kilobytes; a row past this
        /// bound is rejected as oversized rather than decoded.
        public static let ledgerMaximumMessagePayloadBytes: Int = 1_048_576
        /// Upper bound on decoded message bytes for one ledger PAGE.
        public static let ledgerDecodedByteLimit: Int = 8 * 1024 * 1024
        /// Wall-clock cap on one ledger page read.
        public static let ledgerSweepDurationMilliseconds: Int = 4_000
        /// Longest closed accounting-day window one ledger read may cover.
        public static let ledgerWindowDayLimit: Int = 31
        /// The trailing closed accounting-day window the app reads per sweep.
        public static let ledgerWindowDays: Int = 7
        /// How far AHEAD of the observing clock a message stamp may sit before
        /// it is refused. A clock jump cannot be attributed to a day that has
        /// not happened yet; a day of slack absorbs ordinary skew.
        public static let ledgerMaximumFutureSkewMilliseconds: Int64 = 24 * 60 * 60 * 1000
    }

    public enum Subagent {
        public static let regularCompletionFileAge: TimeInterval = 300
        /// s130: the staleness net while the agent has a foreground tool call
        /// open — the same BOUNDED 15 min the main turn gets (F-054). Must stay
        /// above `regularCompletionFileAge` and bounded: an unbounded keep-alive
        /// would pin a hung agent working forever (the F-053 disease).
        public static let openForegroundToolFileAge: TimeInterval = Claude.openForegroundToolWindow
    }

    public enum RecentEvents {
        /// How long a CLOSED branch's last finish ("available") event lingers in
        /// Recent Events after its session row is gone. Sessions that still
        /// exist — active OR idle — keep their finish event indefinitely; the
        /// store only ages out events whose session no longer exists. So an open
        /// branch's "finished at HH:MM" never vanishes while the branch is up,
        /// and a closed branch clears out quickly instead of piling up for days.
        public static let closedSessionEventMaxAge: TimeInterval = 60 * 60
        public static let hookListWindow: TimeInterval = 2 * 60 * 60
        public static let hookIndicatorWindow: TimeInterval = 300
        /// How long a session keeps its `accomplishedAt` stamp in the export
        /// after a goal/task-list completion — the window Blob World (or any
        /// consumer) can react to with a golden "accomplished" pulse.
        public static let accomplishedSignalWindow: TimeInterval = 12
    }

    public enum SessionResolution {
        public static let transcriptCandidateWindow: TimeInterval = 2 * 60 * 60
    }

    public enum ScannerMetrics {
        public static let velocitySampleInterval: TimeInterval = 50
    }

    public enum ExternalState {
        public static let publicationCoalescingInterval: TimeInterval = 1
        /// #127: an export whose content did not change is written again only
        /// this often, so `generatedAt` keeps advancing for every freshness
        /// reader (Blob World's 30 s stale flag, the peer's and the web
        /// dashboard's 180 s windows) without rewriting `state.json` and
        /// re-notifying every consumer once a second at idle.
        public static let unchangedRepublishInterval: TimeInterval = 10
    }

    /// Cross-machine peer polling (s100, F-075).
    public enum Peer {
        /// How often to fetch the peer's `/api/state` while the dashboard is open.
        /// Cross-machine rows do not need local-scanner immediacy; 15s keeps their
        /// state useful without continuously pulling the same snapshot.
        public static let pollInterval: TimeInterval = 15
        /// Poll interval while the dashboard window is CLOSED. The session rows are
        /// not on screen then, but the shared-account quota still feeds the popover
        /// bars, the widget, and the rate-limit notifications, so polling cannot
        /// simply stop. Quota moves slowly, so one fetch per minute is enough when
        /// the full dashboard is not being watched.
        public static let idlePollInterval: TimeInterval = 60
        /// How old the peer's `generatedAt` may get before its rows stop being
        /// treated as live. The peer stamps it on every export, so a healthy peer
        /// stays well inside this; exceeding it means the peer.s visualizer is not
        /// running even though its web service still answers 200 from a file on
        /// disk.
        ///
        /// MUST stay comfortably above `idlePollInterval`, not just `pollInterval`.
        /// Three minutes leaves room for a dropped fetch at the one-minute idle
        /// cadence while still aging out a frozen peer promptly.
        public static let snapshotStaleAfter: TimeInterval = 180
        /// Peer quota windows need their own authority bound. A machine snapshot
        /// can keep advancing while carrying a frozen provider observation.
        public static let quotaObservationStaleAfter: TimeInterval = 10 * 60
        /// Small NTP drift is tolerated; far-future timestamps fail closed so
        /// they cannot outrank a genuine local observation indefinitely.
        public static let maximumClockSkew: TimeInterval = 60
        /// Per-request idle timeout. Generous enough for a DERP-relayed tailnet
        /// hop (~25ms observed, but a sleeping peer can hang).
        public static let requestTimeout: TimeInterval = 4
        /// HARD ceiling on a whole request. `timeoutInterval` alone is only the
        /// max gap BETWEEN bytes; without this a trickling peer could hold the
        /// single in-flight slot open indefinitely and silently stop all polling.
        public static let requestResourceTimeout: TimeInterval = 8
        /// Shared usage (s128, F-121): how often each Mac fetches the other's
        /// usage document. Usage is day-grained, and an unchanged document is a
        /// 304, so this costs next to nothing while nothing is running.
        public static let usageSyncInterval: TimeInterval = 15 * 60
        /// The first fetch after launch waits for the local CLI ledger lane's
        /// first round, so it never stacks on the launch bootstrap.
        public static let usageSyncFirstDelay: TimeInterval = 90
        /// The usage document is megabytes, not kilobytes: its own timeouts.
        public static let usageRequestTimeout: TimeInterval = 20
        public static let usageResourceTimeout: TimeInterval = 120
        /// Largest peer payload we will buffer and decode. The real export is
        /// ~13-18 KB; this is a wide margin that still refuses a hostile or
        /// runaway body rather than growing memory without bound.
        public static let maxPayloadBytes = 4 * 1024 * 1024
        /// Decode bounds are separate from the wire-byte ceiling because a compact
        /// JSON array can expand into a much larger Swift object graph.
        public static let maxDecodedSessions = 64
        /// Local PUBLICATION budget for one `state.json` roster.
        ///
        /// Repo-wide policy: the bound above is a whole-snapshot REJECT, so a
        /// local build whose roster can reach it blanks the other Mac entirely
        /// (`PeerState.decode` throws and every row plus the shared quota
        /// vanishes). `ExternalStateRules.clampedRoster` trims the exported
        /// roster to this budget — live rows first, then the most recent dead
        /// ones — which makes that failure unreachable by construction instead of
        /// merely unlikely.
        ///
        /// 56 leaves eight rows of headroom under 64 for rows added by a peer
        /// running a different build and for the retained-dead tombstones the
        /// exporter appends after the clamp.
        public static let publishedSessionBudget = 56
        /// Nested children do not consume the 56 root-session wire budget.
        /// 200 live agents + 24 retained dead fit the 256-entry JSON preflight;
        /// this remains a safety ceiling against pathological snapshots.
        public static let maxDecodedChildrenPerSession = 224
        public static let maxDecodedActiveToolsPerSession = 64
        /// Running background shells/monitors kept per peer row (Blob World robots).
        /// Bound at 200 for peer memory/JSON preflight, never at eight per session.
        public static let maxDecodedBackgroundTasksPerSession = 200
        public static let maxDecodedProviderEntries = 16
        public static let maxDecodedStringBytes = 4 * 1024
        /// Generic preflight limits must remain above the legal typed schema's
        /// cardinality envelope while still bounding unknown JSON before decode.
        public static let maxDecodedContainerEntries = 256
        public static let maxDecodedTotalNodes = 65_536
        public static let maxDecodedNestingDepth = 32
        /// Most peer rows to render. Mirrors the workflow display cap: a peer
        /// sending an absurd number of sessions must not stall the UI.
        public static let displayCap = 24
    }

    public enum RateWindow {
        public static let fiveHourStalenessThreshold: TimeInterval = 4 * 60 * 60 + 50 * 60
        public static let sevenDayStalenessThreshold: TimeInterval = 6 * 24 * 60 * 60 + 20 * 60 * 60

        /// How far two snapshots' `resetsAt` may differ and still be treated as the
        /// SAME logical quota window during merge. Codex re-anchors `resets_at` per
        /// request instead of pinning it to the window, so two readings seconds
        /// apart can disagree by a second or two (F-076). Must stay far below one
        /// real window (5h) so a genuine rollover still wins on `resetsAt`.
        public static let sameWindowResetTolerance: TimeInterval = 60
    }
}
