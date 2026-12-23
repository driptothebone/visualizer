import ClaudeVisualizerCore
import Foundation

/// OpenCode on Linux: `opencode.db` (`~/.local/share/opencode`, or
/// `$XDG_DATA_HOME/opencode`), read-only through the Core
/// `OpenCodeSessionReader` and `OpenCodeSessionRules`, into rows of the P1
/// `CollectorState` contract.
///
/// It follows the Mac's `OpenCodeProviderScanService`, with `/bin/ps`
/// replaced by the `ProcessTable` (the kernel's executable path, never a
/// command line):
/// - a root is published only while an `opencode` process runs and the row
///   is inside OpenCode's live window; with no process, nothing is live;
/// - when the process table could not be read, the recency roster is kept and
///   every row's status is `unknown`, never a confident `dead`;
/// - `model` is OpenCode's stored identity (`provider/model`) and
///   `backendProvider` its stored `providerID`; a session whose model could
///   not be decoded has neither. The tool is `opencode`.
/// - The context reading is the latest finished call's prompt against the
///   limit OpenCode's own catalogue or config declares; without a declared
///   limit there is no context at all.
/// - Not read here: the week's message window (`tokens.weekly`,
///   `costs.weeklyUSD`); P5's ledger owns spend.
///
/// The database is read in place only when that creates nothing in
/// OpenCode's folder; a cleanly closed WAL database is read from a private
/// snapshot (`CollectorSQLite`).
public struct OpenCodeCollector: SessionCollector {
    public let provider = "opencode"
    public let databaseURL: URL
    /// OpenCode's model catalogue (`<cache>/opencode/models.json`).
    public let modelsCatalogURL: URL?
    /// OpenCode's user config (`<config>/opencode/opencode.jsonc`, then `.json`).
    public let configURLs: [URL]

    public init(databaseURL: URL, modelsCatalogURL: URL? = nil, configURLs: [URL] = []) {
        self.databaseURL = databaseURL
        self.modelsCatalogURL = modelsCatalogURL
        self.configURLs = configURLs
    }

    /// OpenCode's files as the Mac resolves them (`SourceRegistry`).
    public static func standard(environment: [String: String] = ProcessInfo.processInfo.environment,
                                home: URL = FileManager.default.homeDirectoryForCurrentUser) -> OpenCodeCollector {
        let registry = SourceRegistry(environment: environment, homeURL: home, health: { _ in .found },
                                      profileNames: { _ in [] }, fileExists: { _ in false }, t3ClaudeHomes: { _ in [] }, t3CodexHomes: { _ in [] })
        return OpenCodeCollector(
            databaseURL: registry.primary(.opencode).root.appendingPathComponent("opencode.db"),
            modelsCatalogURL: registry.cacheHome.appendingPathComponent("opencode/models.json"),
            configURLs: [registry.configHome.appendingPathComponent("opencode/opencode.jsonc"),
                         registry.configHome.appendingPathComponent("opencode/opencode.json")]
        )
    }

    /// Why a pass could not be read. Carries no path or database text.
    public enum ReadError: Error, Equatable {
        /// The database exists but could not be read safely right now.
        case databaseUnreadable
    }

    public func collect(processes: ProcessTable, now: Date) throws -> CollectorReading {
        // An absent database is OpenCode not being here: a known empty reading.
        guard FileManager.default.fileExists(atPath: databaseURL.path) else { return CollectorReading(sessions: []) }

        let table = processes.processes()
        // The collector itself is always in the table: an empty read means the
        // table could not be read.
        let authoritative = !table.isEmpty
        let running = OpenCodeSessionRules.isOpenCodeRunning(in: table.compactMap { process in
            process.executablePath.map { OpenCodeProcessObservation(pid: Int(process.pid), executablePath: $0) }
        })

        guard let read = CollectorSQLite.withReadablePath(databaseURL: databaseURL, { path -> ([OpenCodeSessionReader.Row], [String: Int], Bool)? in
            let outcome = OpenCodeSessionReader.readSessions(databasePath: path)
            guard outcome.wasReadable else { return nil }
            let rows = outcome.rows
            // Read for the widest (recency) roster, as the Mac does.
            let prompts = OpenCodeSessionReader.readLatestPromptTokens(
                databasePath: path, sessionIDs: OpenCodeSessionRules.rosterRoots(rows, now: now).map(\.id))
            return (rows, prompts, outcome.isSchemaDegraded)
        }) else { throw ReadError.databaseUnreadable }
        let (rows, prompts, schemaDegraded) = read.value
        // A database read through the reduced column set carries placeholder
        // zeros for every telemetry column (tokens, cost) and no model: those
        // are unknown, not measured zeros. Such a row keeps what the core
        // columns say (id, title, directory, times) and publishes no token or
        // cost figure at all.

        let catalog = contextCatalog()
        let roots = OpenCodeSessionRules.rosterRoots(rows, now: now, openCodeProcessRunning: running,
                                                     processObservationIsAuthoritative: authoritative)
        let sessions = roots.compactMap { root -> CollectorSession? in
            let totalTokens: Int?
            if schemaDegraded {
                totalTokens = nil
            } else {
                guard let measured = root.totalTokens else { return nil }
                totalTokens = measured
            }
            let liveness = OpenCodeSessionRules.liveness(row: root, now: now, openCodeProcessRunning: running,
                                                         processObservationIsAuthoritative: authoritative)
            let isAuthoritative = liveness != .unobserved
            let status = ExternalStateRules.rosterStatus(isAlive: liveness == .live, isAuthoritative: isAuthoritative,
                                                         isWorking: false)
            let children = OpenCodeSessionRules.children(of: root.id, rows: rows, now: now).map { child($0, now: now, schemaDegraded: schemaDegraded) }
            // The Mac's `contextUsage`: a prompt reading, a declared limit and
            // a model, or no context at all.
            let limit = OpenCodeContextRules.contextLimit(modelIdentity: root.model, catalog: catalog)
            let used = prompts[root.id].flatMap { $0 > 0 && limit != nil && root.model != nil ? $0 : nil }
            return CollectorSession(
                id: root.id,
                provider: "opencode",
                displayName: OpenCodeSessionRules.displayName(title: root.title, directory: root.directory),
                role: "session",
                status: status,
                // OpenCode children are never active (the database holds no
                // running flag), so a live root is free.
                operationalState: ExternalStateRules.operationalState(rosterStatus: status, activeChildAgentCount: 0),
                model: root.model,
                backendProvider: root.backendProvider,
                contextUsed: used,
                contextLimit: used == nil ? nil : limit,
                tokens: totalTokens.map { CollectorTokens(total: $0) },
                costs: schemaDegraded ? nil : Self.reportedCost(root.cost).map { CollectorCosts(totalUSD: $0) },
                timestamps: CollectorTimestamps(startedAt: root.createdAt, lastActiveAt: root.updatedAt,
                                                sourceObservedAt: now),
                children: children
            )
        }
        return CollectorReading(sessions: sessions)
    }

    /// A child session (`parent_id`): the database has no completion flag, so
    /// recency stands in for one, as on the Mac.
    private func child(_ row: OpenCodeSessionReader.Row, now: Date, schemaDegraded: Bool) -> CollectorSession {
        let didComplete = now.timeIntervalSince(row.updatedAt) > DomainTiming.OpenCode.liveActivityWindow
        let status = ExternalStateRules.childStatus(isActive: false, didComplete: didComplete,
                                                    subagentType: OpenCodeSessionRules.subagentType)
        return CollectorSession(
            id: row.id,
            provider: "opencode",
            displayName: OpenCodeSessionRules.displayName(title: row.title, directory: row.directory),
            role: OpenCodeSessionRules.subagentType,
            status: status,
            operationalState: status == "dead" ? "dead" : "free",
            model: row.model,
            backendProvider: row.backendProvider,
            tokens: schemaDegraded ? nil : row.totalTokens.map { CollectorTokens(total: $0) },
            costs: schemaDegraded ? nil : Self.reportedCost(row.cost).map { CollectorCosts(totalUSD: $0) },
            timestamps: CollectorTimestamps(startedAt: row.createdAt, lastActiveAt: row.updatedAt,
                                            endedAt: didComplete ? row.updatedAt : nil)
        )
    }

    /// OpenCode's own reported amount: only a positive, finite value, rounded
    /// as the Mac rounds it. A zero is not a price, so it is absent.
    static func reportedCost(_ value: Double) -> Double? {
        guard value.isFinite, value > 0 else { return nil }
        return (value * 10_000).rounded() / 10_000
    }

    private func contextCatalog() -> OpenCodeContextRules.Catalog {
        func read(_ url: URL?) -> Data? {
            guard let url,
                  let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = (attributes[.size] as? NSNumber)?.intValue,
                  size <= OpenCodeContextRules.maximumCatalogBytes else { return nil }
            return FileManager.default.contents(atPath: url.path)
        }
        return OpenCodeContextRules.catalog(modelsJSON: read(modelsCatalogURL),
                                            configJSON: configURLs.lazy.compactMap(read).first)
    }
}
