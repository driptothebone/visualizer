import Foundation

/// Schema definition and forward-only migration catalog for the usage ledger.
///
/// Migrations are ordered, each runs inside one explicit transaction, and the
/// version cursor is SQLite's own `user_version` (mirrored in
/// `ledger_metadata.schema_version` for readability). Applying migration N is
/// idempotent because a lease already at N never re-runs it, and a failure
/// rolls the whole step back — there is no half-migrated state.
enum UsageLedgerSchema {
    /// Schema version this build writes and understands.
    static let version = 8

    static let accountingZoneKey = "accounting_zone"
    static let schemaVersionKey = "schema_version"

    struct Migration {
        let version: Int
        let statements: [String]
        let metadata: [(key: String, value: String)]
        /// v8 (#5): this step rebuilds `usage_fact` (`factTableRebuildStatements`).
        /// The statements depend on the file's own schema (every trigger and
        /// view that names the table), so they are computed at run time, and
        /// the store runs the step with `foreign_keys` off outside the
        /// transaction. Plain steps leave this false.
        var rebuildsFactTable = false

        /// What this step mirrors into `ledger_metadata`: its OWN version plus
        /// the step's other contract entries. The version entry is DERIVED from
        /// `version` rather than written out, so a step can never mirror a
        /// version other than the one it actually migrated the file to.
        var mirroredMetadata: [(key: String, value: String)] {
            [(UsageLedgerSchema.schemaVersionKey, String(version))] + metadata
        }
    }

    /// Forward-only. Append new versions; never edit a shipped step.
    static let migrations: [Migration] = [
        Migration(
            version: 1,
            statements: version1Statements,
            metadata: []
        ),
        Migration(
            version: 2,
            statements: version2Statements,
            metadata: []
        ),
        Migration(
            version: 3,
            statements: version3Statements,
            metadata: []
        ),
        Migration(
            version: 4,
            statements: version4Statements,
            metadata: []
        ),
        Migration(version: 5, statements: [
            "ALTER TABLE usage_fact ADD COLUMN project_id TEXT;",
            "CREATE INDEX usage_fact_project ON usage_fact(project_id COLLATE NOCASE);",
        ], metadata: []),
        Migration(version: 6, statements: [], metadata: []),
        Migration(version: 7, statements: UsageLedgerStore.weeklyStatements + ["DELETE FROM weekly_state"], metadata: []),
        Migration(version: 8, statements: [], metadata: [], rebuildsFactTable: true)
    ]

    // MARK: - v8: the usage_fact rebuild (#5)

    /// One row of `sqlite_master`.
    struct SchemaObject: Equatable {
        let type: String
        let name: String
        let tableName: String
        let sql: String?
    }

    /// `sqlite_master` in creation order. `rowid` order is the order the
    /// objects were created in, so recreated triggers keep their firing order.
    static let schemaObjectsQuery = "SELECT type, name, tbl_name, sql FROM main.sqlite_master ORDER BY rowid"
    /// The connection's TEMP schema, which must not name `usage_fact` while
    /// the table is rebuilt (the store creates its TEMP triggers only after
    /// migrating).
    static let temporaryObjectsQuery = "SELECT type, name, tbl_name, sql FROM temp.sqlite_master ORDER BY rowid"

    static let factTableName = "usage_fact"
    static let rebuiltFactTableName = "usage_fact_v8"

    /// Every `usage_fact` column in table order: the v1 columns, then v5's
    /// `project_id`. The copy names them all, so a column added or removed
    /// without updating the rebuild fails the step instead of shifting data.
    static let factColumns = [
        "fact_id", "installation_id", "measurement_source", "source_event_id", "source_revision",
        "content_digest", "period_grain", "day_key", "week_key", "harness", "profile_id",
        "parent_session_id", "child_session_id", "provider", "model", "billing_class", "quality",
        "total_tokens", "input_tokens", "cache_read_tokens", "cache_write_tokens", "output_tokens",
        "reasoning_tokens", "api_call_count", "tool_call_count", "active_milliseconds",
        "source_at_ms", "observed_at_ms", "pricing_snapshot_id", "project_id",
    ]

    /// The `harness` values v8 accepts. Forward-only: a later tool value
    /// needs its own rebuild step.
    static let version8Harnesses = ["hermes", "opencode", "codexCLI", "claudeCode", "antigravity", "unknown"]

    /// v1's `usage_fact` plus v5's `project_id`, with `'antigravity'` added to
    /// the harness CHECK. Nothing else changes: same columns in the same
    /// order, same types, constraints, keys and references.
    static let version8FactTable = """
        CREATE TABLE \(rebuiltFactTableName) (
            fact_id INTEGER PRIMARY KEY,
            installation_id TEXT NOT NULL REFERENCES installation(installation_id),
            measurement_source TEXT NOT NULL,
            source_event_id TEXT NOT NULL,
            source_revision INTEGER NOT NULL CHECK (source_revision >= 0),
            content_digest TEXT NOT NULL,
            period_grain TEXT NOT NULL CHECK (period_grain IN ('day','week')),
            day_key TEXT,
            week_key TEXT,
            harness TEXT NOT NULL CHECK (harness IN (\(version8Harnesses.map { "'\($0)'" }.joined(separator: ",")))),
            profile_id TEXT,
            parent_session_id TEXT,
            child_session_id TEXT,
            provider TEXT NOT NULL,
            model TEXT NOT NULL,
            billing_class TEXT NOT NULL
                CHECK (billing_class IN ('meteredAPI','subscriptionIncluded','localSelfHosted','unknown')),
            quality TEXT NOT NULL
                CHECK (quality IN ('exactSourceRecorded','reconstructed','estimated','lowerBound','unavailable')),
            total_tokens INTEGER CHECK (total_tokens IS NULL OR total_tokens >= 0),
            input_tokens INTEGER CHECK (input_tokens IS NULL OR input_tokens >= 0),
            cache_read_tokens INTEGER CHECK (cache_read_tokens IS NULL OR cache_read_tokens >= 0),
            cache_write_tokens INTEGER CHECK (cache_write_tokens IS NULL OR cache_write_tokens >= 0),
            output_tokens INTEGER CHECK (output_tokens IS NULL OR output_tokens >= 0),
            reasoning_tokens INTEGER CHECK (reasoning_tokens IS NULL OR reasoning_tokens >= 0),
            api_call_count INTEGER CHECK (api_call_count IS NULL OR api_call_count >= 0),
            tool_call_count INTEGER CHECK (tool_call_count IS NULL OR tool_call_count >= 0),
            active_milliseconds INTEGER CHECK (active_milliseconds IS NULL OR active_milliseconds >= 0),
            source_at_ms INTEGER NOT NULL CHECK (source_at_ms >= 0),
            observed_at_ms INTEGER NOT NULL CHECK (observed_at_ms >= 0),
            pricing_snapshot_id TEXT REFERENCES pricing_snapshot_header(snapshot_id),
            project_id TEXT,
            UNIQUE (installation_id, measurement_source, source_event_id, period_grain),
            CHECK (
                (period_grain = 'day' AND day_key IS NOT NULL AND week_key IS NULL)
                OR (period_grain = 'week' AND week_key IS NOT NULL AND day_key IS NULL)
            )
        );
        """

    /// True when an object's SQL names `usage_fact` (any case). Over-matching
    /// is harmless: such an object is dropped and recreated from its own text.
    static func namesFactTable(_ sql: String?) -> Bool {
        sql?.lowercased().contains(factTableName) == true
    }

    /// The v8 rebuild, computed from the file's own schema (design check 2 on
    /// #5). Runs inside ONE transaction with `foreign_keys` OFF:
    ///
    /// 1. create the new table and copy every row and column, `fact_id`
    ///    included, while no trigger exists on it (nothing fires);
    /// 2. drop every trigger and view whose SQL names `usage_fact`, found in
    ///    `sqlite_master`, not from a hand-written list (a v7 ledger has the
    ///    three `weekly_metadata_*` triggers on `ledger_metadata`);
    /// 3. drop the old table (its indexes and own triggers go with it; with
    ///    foreign keys off this does not cascade into `usage_money`), rename
    ///    the new one;
    /// 4. recreate the indexes, then the triggers and views, from the text
    ///    the file held, in their original order.
    ///
    /// The caller checks counts and references after mirroring the
    /// version (that write fires the `ledger_metadata` triggers, which must
    /// exist again by then).
    static func factTableRebuildStatements(schema: [SchemaObject]) throws -> [String] {
        guard schema.contains(where: { $0.type == "table" && $0.name == factTableName }) else {
            throw UsageLedgerError.invalidArgument("usage_fact is missing")
        }
        guard !schema.contains(where: { $0.name == rebuiltFactTableName }) else {
            throw UsageLedgerError.invalidArgument("usage_fact_v8 already exists")
        }
        let indexes = schema.filter { $0.type == "index" && $0.tableName == factTableName && $0.sql != nil }
        // Include indirect dependents too. A trigger ON a view goes away
        // with the view even if its own SQL never mentions the fact table.
        let dependents = schema.filter { $0.type == "trigger" || $0.type == "view" }
        let columns = factColumns.joined(separator: ", ")
        var statements = [
            version8FactTable,
            "INSERT INTO \(rebuiltFactTableName) (\(columns)) SELECT \(columns) FROM \(factTableName) ORDER BY fact_id;",
        ]
        for type in ["trigger", "view"] {
            statements += dependents.filter { $0.type == type }.map { "DROP \(type.uppercased()) \(quoted($0.name));" }
        }
        statements += [
            "DROP TABLE \(factTableName);",
            "ALTER TABLE \(rebuiltFactTableName) RENAME TO \(factTableName);",
        ]
        statements += indexes.compactMap(\.sql)
        for type in ["view", "trigger"] {
            statements += dependents.filter { $0.type == type }.compactMap(\.sql)
        }
        return statements
    }

    static func quoted(_ name: String) -> String {
        "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// Replays every step's SCHEMA on an empty reference database (no data,
    /// no metadata, no version), the way the store applies them. The backup
    /// check and the schema tests build their reference with this, so a
    /// rebuild step is reproduced exactly as a real file gets it.
    ///
    /// `through` stops after that step: the backup check builds the previous
    /// release's (v7) reference with it. The steps are never edited once
    /// shipped, so replaying 1...7 gives exactly the schema v7 builds wrote.
    static func replaySchema(through lastVersion: Int = version, execute: (String) throws -> Void,
                             schemaObjects: () throws -> [SchemaObject]) throws {
        for migration in migrations where migration.version <= lastVersion {
            for statement in migration.statements { try execute(statement) }
            if migration.rebuildsFactTable {
                for statement in try factTableRebuildStatements(schema: schemaObjects()) { try execute(statement) }
            }
        }
    }

    /// v4 — REVIEWED migration for the s127 Claude Code / Codex CLI transcript
    /// lanes (`CLILedgerIngestion`).
    ///
    /// A transcript is an append-only JSONL file, not a cumulative counter, so
    /// its baseline is a POSITION: how far the file has been read, the size and
    /// modification stamp it had then, and the few bounded values a read that
    /// resumes mid-file needs (the model and project in force, the rollout's
    /// parent thread, the last counted message). None of that fits a counter
    /// column without overloading it, and a sidecar cursor file is forbidden
    /// (the position must commit in the SAME transaction as the facts it
    /// produced, or a crash could re-count or skip usage). All columns are
    /// NULLable, so every pre-v4 baseline keeps meaning exactly what it meant.
    private static let version4Statements: [String] = [
        "ALTER TABLE source_cursor ADD COLUMN byte_offset INTEGER "
            + "CHECK (byte_offset IS NULL OR byte_offset >= 0);",
        "ALTER TABLE source_cursor ADD COLUMN source_size_bytes INTEGER "
            + "CHECK (source_size_bytes IS NULL OR source_size_bytes >= 0);",
        "ALTER TABLE source_cursor ADD COLUMN source_modified_ms INTEGER "
            + "CHECK (source_modified_ms IS NULL OR source_modified_ms >= 0);",
        "ALTER TABLE source_cursor ADD COLUMN carry_identity TEXT "
            + "CHECK (carry_identity IS NULL OR length(carry_identity) <= 64);",
        "ALTER TABLE source_cursor ADD COLUMN carry_model TEXT "
            + "CHECK (carry_model IS NULL OR length(carry_model) <= 200);",
        "ALTER TABLE source_cursor ADD COLUMN carry_label TEXT "
            + "CHECK (carry_label IS NULL OR length(carry_label) <= 200);",
        "ALTER TABLE source_cursor ADD COLUMN carry_at_ms INTEGER "
            + "CHECK (carry_at_ms IS NULL OR carry_at_ms >= 0);",
    ]

    /// v2 — REVIEWED migration for the Plan 3 Hermes ingestion lane.
    ///
    /// Plan 2's `source_cursor` carries the bounded numeric baseline of a
    /// cumulative source, but it had no place to hold the two things a
    /// cumulative-cost source needs and could not be expressed without
    /// overloading an existing counter:
    ///
    /// 1. a **reasoning** baseline (the diagnostic counter is published per
    ///    delta and must never be re-derived from the cumulative value);
    /// 2. the **reported-cost** baselines in integer micro-USD.
    ///
    /// Overloading `active_milliseconds` or a token counter with dollars was the
    /// only alternative that avoided a migration, and the Plan 2 contract
    /// forbids exactly that. Cost therefore enters the cursor as non-negative
    /// signed 64-bit MICRO-USD — the same integer-only money discipline the fact
    /// table uses — never as a `Double`.
    ///
    /// Both columns are nullable: a source that reports no cost keeps NULL, so
    /// "empty" stays distinguishable from a measured zero all the way down into
    /// the baseline.
    private static let version2Statements: [String] = [
        "ALTER TABLE source_cursor ADD COLUMN reasoning_tokens INTEGER "
            + "CHECK (reasoning_tokens IS NULL OR reasoning_tokens >= 0);",
        "ALTER TABLE source_cursor ADD COLUMN estimated_cost_micro_usd INTEGER "
            + "CHECK (estimated_cost_micro_usd IS NULL OR estimated_cost_micro_usd >= 0);",
        "ALTER TABLE source_cursor ADD COLUMN actual_cost_micro_usd INTEGER "
            + "CHECK (actual_cost_micro_usd IS NULL OR actual_cost_micro_usd >= 0);",
    ]

    /// v3 — REVIEWED migration for the two Plan 3 fixes that cannot be expressed
    /// with overloaded existing columns.
    ///
    /// 1. `source_cursor.schema_epoch` is the bounded, deterministic fingerprint
    ///    of the SOURCE SCHEMA a baseline was taken under (`HermesLedgerSchemaEpoch`).
    ///    A source-schema change is a rebaseline with a typed coverage warning,
    ///    never an ordinary usage delta, so the cursor has to remember which
    ///    schema its own numbers came from. There is no other column it could be
    ///    folded into: the value is a fingerprint, not a counter, a money amount,
    ///    a token count or a timestamp.
    /// 2. `coverage_event` makes UNATTRIBUTED coverage durable. A delta that
    ///    crosses local midnight cannot be attributed to either day, and once the
    ///    baseline advances the amount is gone from the counters forever — so
    ///    without this table the required "visibly lower-bound" state would be
    ///    lost at runtime and could never be reconstructed by a later query
    ///    surface. It never carries a day-usage fact: `coverage_kind` is the
    ///    typed kind, and the only kind Plan 3 can produce is
    ///    `unattributed_crossed_day`.
    private static let version3Statements: [String] = [
        "ALTER TABLE source_cursor ADD COLUMN schema_epoch TEXT "
            + "CHECK (schema_epoch IS NULL OR length(schema_epoch) <= 64);",
        """
        CREATE TABLE coverage_event (
            coverage_id INTEGER PRIMARY KEY,
            installation_id TEXT NOT NULL REFERENCES installation(installation_id),
            measurement_source TEXT NOT NULL,
            adapter_id TEXT NOT NULL,
            cursor_id TEXT NOT NULL,
            coverage_kind TEXT NOT NULL CHECK (coverage_kind IN ('unattributed_crossed_day')),
            day_key TEXT NOT NULL,
            total_tokens INTEGER NOT NULL CHECK (total_tokens >= 0),
            observed_at_ms INTEGER NOT NULL CHECK (observed_at_ms >= 0),
            content_digest TEXT NOT NULL,
            UNIQUE (installation_id, measurement_source, adapter_id, cursor_id, coverage_kind, day_key)
        );
        """,
        "CREATE INDEX coverage_event_day ON coverage_event(day_key);",
        "CREATE INDEX coverage_event_installation ON coverage_event(installation_id, measurement_source);",
    ]

    private static let version1Statements: [String] = [
        """
        CREATE TABLE ledger_metadata (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        """,
        """
        CREATE TABLE installation (
            installation_id TEXT PRIMARY KEY,
            machine_id TEXT NOT NULL,
            created_at_ms INTEGER NOT NULL CHECK (created_at_ms >= 0)
        );
        """,
        // Immutable pricing provenance.
        //
        // A snapshot owns MANY (entry, matcher) rows, so `snapshot_id` cannot be
        // the sole primary key of the row table. The header carries the
        // snapshot-level identity that facts reference; the row table is keyed
        // by the plan's UNIQUE(registry_version, provider, entry_id,
        // matcher_ordinal, model_matcher), which is what makes re-recording the
        // same snapshot idempotent.
        """
        CREATE TABLE pricing_snapshot_header (
            snapshot_id TEXT PRIMARY KEY,
            registry_version TEXT NOT NULL,
            row_count INTEGER NOT NULL CHECK (row_count >= 0),
            recorded_at_ms INTEGER NOT NULL CHECK (recorded_at_ms >= 0)
        );
        """,
        """
        CREATE TRIGGER pricing_snapshot_header_reject_update BEFORE UPDATE ON pricing_snapshot_header
        BEGIN
            SELECT RAISE(ABORT, 'pricing_snapshot is immutable: UPDATE rejected');
        END;
        """,
        """
        CREATE TRIGGER pricing_snapshot_header_reject_delete BEFORE DELETE ON pricing_snapshot_header
        BEGIN
            SELECT RAISE(ABORT, 'pricing_snapshot is immutable: DELETE rejected');
        END;
        """,
        """
        CREATE TABLE pricing_snapshot (
            snapshot_id TEXT NOT NULL,
            registry_version TEXT NOT NULL,
            provider TEXT NOT NULL,
            entry_id TEXT NOT NULL,
            entry_ordinal INTEGER NOT NULL CHECK (entry_ordinal >= 0),
            matcher_ordinal INTEGER NOT NULL CHECK (matcher_ordinal >= 0),
            model_matcher TEXT NOT NULL,
            input_rate_micro_usd_per_mtok INTEGER NOT NULL CHECK (input_rate_micro_usd_per_mtok >= 0),
            output_rate_micro_usd_per_mtok INTEGER NOT NULL CHECK (output_rate_micro_usd_per_mtok >= 0),
            cache_read_rate_micro_usd_per_mtok INTEGER
                CHECK (cache_read_rate_micro_usd_per_mtok IS NULL OR cache_read_rate_micro_usd_per_mtok >= 0),
            cache_write_rate_micro_usd_per_mtok INTEGER
                CHECK (cache_write_rate_micro_usd_per_mtok IS NULL OR cache_write_rate_micro_usd_per_mtok >= 0),
            reasoning_rate_micro_usd_per_mtok INTEGER
                CHECK (reasoning_rate_micro_usd_per_mtok IS NULL OR reasoning_rate_micro_usd_per_mtok >= 0),
            long_context_threshold_tokens INTEGER
                CHECK (long_context_threshold_tokens IS NULL OR long_context_threshold_tokens >= 0),
            long_context_input_multiplier_micro INTEGER
                CHECK (long_context_input_multiplier_micro IS NULL OR long_context_input_multiplier_micro >= 0),
            long_context_output_multiplier_micro INTEGER
                CHECK (long_context_output_multiplier_micro IS NULL OR long_context_output_multiplier_micro >= 0),
            context_window_limit_tokens INTEGER
                CHECK (context_window_limit_tokens IS NULL OR context_window_limit_tokens >= 0),
            source_url TEXT NOT NULL,
            verified_date TEXT NOT NULL,
            effective_from_ms INTEGER CHECK (effective_from_ms IS NULL OR effective_from_ms >= 0),
            effective_until_ms INTEGER CHECK (effective_until_ms IS NULL OR effective_until_ms >= 0),
            -- One row per (snapshot, entry, matcher). `snapshot_id` cannot be the
            -- sole primary key: a snapshot owns MANY matcher rows.
            PRIMARY KEY (registry_version, provider, entry_id, matcher_ordinal, model_matcher),
            FOREIGN KEY (snapshot_id) REFERENCES pricing_snapshot_header(snapshot_id)
        );
        """,
        """
        CREATE TRIGGER pricing_snapshot_reject_update BEFORE UPDATE ON pricing_snapshot
        BEGIN
            SELECT RAISE(ABORT, 'pricing_snapshot is immutable: UPDATE rejected');
        END;
        """,
        """
        CREATE TRIGGER pricing_snapshot_reject_delete BEFORE DELETE ON pricing_snapshot
        BEGIN
            SELECT RAISE(ABORT, 'pricing_snapshot is immutable: DELETE rejected');
        END;
        """,
        // One measurement. Logical identity is (installation, source, event)
        // inside a grain; source_revision is caller-monotonic.
        """
        CREATE TABLE usage_fact (
            fact_id INTEGER PRIMARY KEY,
            installation_id TEXT NOT NULL REFERENCES installation(installation_id),
            measurement_source TEXT NOT NULL,
            source_event_id TEXT NOT NULL,
            source_revision INTEGER NOT NULL CHECK (source_revision >= 0),
            content_digest TEXT NOT NULL,
            period_grain TEXT NOT NULL CHECK (period_grain IN ('day','week')),
            day_key TEXT,
            week_key TEXT,
            harness TEXT NOT NULL CHECK (harness IN ('hermes','opencode','codexCLI','claudeCode','unknown')),
            profile_id TEXT,
            parent_session_id TEXT,
            child_session_id TEXT,
            provider TEXT NOT NULL,
            model TEXT NOT NULL,
            billing_class TEXT NOT NULL
                CHECK (billing_class IN ('meteredAPI','subscriptionIncluded','localSelfHosted','unknown')),
            quality TEXT NOT NULL
                CHECK (quality IN ('exactSourceRecorded','reconstructed','estimated','lowerBound','unavailable')),
            total_tokens INTEGER CHECK (total_tokens IS NULL OR total_tokens >= 0),
            input_tokens INTEGER CHECK (input_tokens IS NULL OR input_tokens >= 0),
            cache_read_tokens INTEGER CHECK (cache_read_tokens IS NULL OR cache_read_tokens >= 0),
            cache_write_tokens INTEGER CHECK (cache_write_tokens IS NULL OR cache_write_tokens >= 0),
            output_tokens INTEGER CHECK (output_tokens IS NULL OR output_tokens >= 0),
            reasoning_tokens INTEGER CHECK (reasoning_tokens IS NULL OR reasoning_tokens >= 0),
            api_call_count INTEGER CHECK (api_call_count IS NULL OR api_call_count >= 0),
            tool_call_count INTEGER CHECK (tool_call_count IS NULL OR tool_call_count >= 0),
            active_milliseconds INTEGER CHECK (active_milliseconds IS NULL OR active_milliseconds >= 0),
            source_at_ms INTEGER NOT NULL CHECK (source_at_ms >= 0),
            observed_at_ms INTEGER NOT NULL CHECK (observed_at_ms >= 0),
            pricing_snapshot_id TEXT REFERENCES pricing_snapshot_header(snapshot_id),
            UNIQUE (installation_id, measurement_source, source_event_id, period_grain),
            CHECK (
                (period_grain = 'day' AND day_key IS NOT NULL AND week_key IS NULL)
                OR (period_grain = 'week' AND week_key IS NOT NULL AND day_key IS NULL)
            )
        );
        """,
        // Typed, independently summable money. The fixed-fee kind is rejected
        // by CHECK *and* by trigger so no direct SQL can smuggle it in.
        """
        CREATE TABLE usage_money (
            fact_id INTEGER NOT NULL REFERENCES usage_fact(fact_id) ON DELETE CASCADE,
            kind TEXT NOT NULL
                CHECK (kind IN ('actualAPI','estimatedAPI','subscriptionAPIEquivalent','sourceReportedUnknown')),
            amount_micro_usd INTEGER NOT NULL CHECK (amount_micro_usd >= 0),
            PRIMARY KEY (fact_id, kind)
        );
        """,
        """
        CREATE TRIGGER usage_money_reject_fixed_fee BEFORE INSERT ON usage_money
        WHEN NEW.kind NOT IN ('actualAPI','estimatedAPI','subscriptionAPIEquivalent','sourceReportedUnknown')
        BEGIN
            SELECT RAISE(ABORT, 'fixed subscription fees are account-scoped, never fact-attached');
        END;
        """,
        """
        CREATE TRIGGER usage_money_reject_fixed_fee_update BEFORE UPDATE ON usage_money
        WHEN NEW.kind NOT IN ('actualAPI','estimatedAPI','subscriptionAPIEquivalent','sourceReportedUnknown')
        BEGIN
            SELECT RAISE(ABORT, 'fixed subscription fees are account-scoped, never fact-attached');
        END;
        """,
        // Account-scoped fixed fees. Deliberately has no fact/profile/session
        // column, so a fixed fee cannot be allocated to a profile.
        """
        CREATE TABLE subscription_fee (
            installation_id TEXT NOT NULL REFERENCES installation(installation_id),
            provider TEXT NOT NULL,
            billing_period_kind TEXT NOT NULL CHECK (billing_period_kind IN ('week','month','year')),
            billing_period_key TEXT NOT NULL,
            amount_micro_usd INTEGER NOT NULL CHECK (amount_micro_usd >= 0),
            provenance TEXT NOT NULL,
            recorded_at_ms INTEGER NOT NULL CHECK (recorded_at_ms >= 0),
            PRIMARY KEY (installation_id, provider, billing_period_kind, billing_period_key, provenance)
        );
        """,
        // Legacy-import receipts: one current row per source identity, with the
        // superseded history retained.
        """
        CREATE TABLE import_receipt (
            source_kind TEXT NOT NULL,
            source_identity TEXT NOT NULL,
            content_digest TEXT NOT NULL,
            import_sequence INTEGER NOT NULL CHECK (import_sequence >= 1),
            supersedes_digest TEXT,
            imported_at_ms INTEGER NOT NULL CHECK (imported_at_ms >= 0),
            result TEXT NOT NULL CHECK (result IN ('imported','superseded')),
            fact_count INTEGER NOT NULL CHECK (fact_count >= 0),
            source_week_id TEXT,
            week_key TEXT,
            superseded_at_ms INTEGER CHECK (superseded_at_ms IS NULL OR superseded_at_ms >= 0),
            PRIMARY KEY (source_kind, source_identity, content_digest)
        );
        """,
        """
        CREATE UNIQUE INDEX import_receipt_current ON import_receipt(source_kind, source_identity)
        WHERE superseded_at_ms IS NULL;
        """,
        // Cumulative-source baselines. Bounded numeric state only: no JSON, no
        // prose, no path, no credential.
        """
        CREATE TABLE source_cursor (
            adapter_id TEXT NOT NULL,
            cursor_id TEXT NOT NULL,
            source_revision INTEGER NOT NULL CHECK (source_revision >= 0),
            content_digest TEXT NOT NULL,
            observed_at_ms INTEGER NOT NULL CHECK (observed_at_ms >= 0),
            item_count INTEGER CHECK (item_count IS NULL OR item_count >= 0),
            total_tokens INTEGER CHECK (total_tokens IS NULL OR total_tokens >= 0),
            input_tokens INTEGER CHECK (input_tokens IS NULL OR input_tokens >= 0),
            output_tokens INTEGER CHECK (output_tokens IS NULL OR output_tokens >= 0),
            cache_read_tokens INTEGER CHECK (cache_read_tokens IS NULL OR cache_read_tokens >= 0),
            cache_write_tokens INTEGER CHECK (cache_write_tokens IS NULL OR cache_write_tokens >= 0),
            api_call_count INTEGER CHECK (api_call_count IS NULL OR api_call_count >= 0),
            tool_call_count INTEGER CHECK (tool_call_count IS NULL OR tool_call_count >= 0),
            active_milliseconds INTEGER CHECK (active_milliseconds IS NULL OR active_milliseconds >= 0),
            PRIMARY KEY (adapter_id, cursor_id)
        );
        """,
        "CREATE INDEX usage_fact_period_day ON usage_fact(period_grain, day_key);",
        "CREATE INDEX usage_fact_period_week ON usage_fact(period_grain, week_key);",
        "CREATE INDEX usage_fact_installation ON usage_fact(installation_id, measurement_source);",
        "CREATE INDEX usage_fact_harness_profile ON usage_fact(harness, profile_id);",
        "CREATE INDEX usage_fact_provider_model ON usage_fact(provider, model);",
        "CREATE INDEX usage_fact_billing_class ON usage_fact(billing_class);",
        "CREATE INDEX usage_fact_quality ON usage_fact(quality);",
        "CREATE INDEX usage_money_kind ON usage_money(kind);",
        "CREATE INDEX pricing_snapshot_provider ON pricing_snapshot(provider, registry_version);",
        "CREATE INDEX pricing_snapshot_snapshot ON pricing_snapshot(snapshot_id);",
    ]
}
