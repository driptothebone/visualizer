import Foundation
import ClaudeVisualizerCore

/// Plan 8 pass 2 — the app-side usage-report service.
///
/// This is the ONLY place the live usage-report archive root is resolved. Core
/// never expands a home directory: it receives an injected root, so every Core
/// test runs against a temp directory and nothing in the suite can reach real
/// state. The app layers above this service (the native view, a future Plan 11
/// scheduler) call only the typed Core API — they never open an archive
/// directory themselves.
///
/// Two artifacts are owned here:
///  - the report archive, `~/Library/Application Support/visualizer/usage-reports/{day|week|month}/`
///    (Core's own `UsageReportArchive.directoryName`), and
///  - the versioned, privacy-reduced dashboard payload,
///    `~/Library/Application Support/visualizer/usage-summary.json`.
///
/// The payload is deliberately a DIFFERENT file from the peer-shared
/// `state.json`: the machine-to-machine export is never enlarged with usage
/// data, and the dashboard's `/api/usage` route is not `/api/state`.
// nonisolated + Sendable: immutable after init, and the dashboard payload is
// published from the coordinator's detached (off-main) ledger read.
nonisolated final class UsageReportExportService: Sendable {
    /// The dashboard payload's file name. The dashboard server reads the same
    /// file under its own `USAGE_STATE_PATH`, with its own byte bound.
    static let dashboardPayloadFileName = "usage-summary.json"

    /// Hard ceiling for the payload, mirrored by the dashboard server's
    /// `MAX_USAGE_STATE_BYTES`. A payload that would exceed it is refused rather
    /// than written, so neither end can be handed an unbounded file.
    static let maximumDashboardPayloadBytes = 2 * 1024 * 1024

    /// `~/Library/Application Support/visualizer/usage-reports`.
    static var liveArchiveRoot: URL {
        liveVisualizerDirectory
            .appendingPathComponent(UsageReportArchive.directoryName, isDirectory: true)
    }

    /// `~/Library/Application Support/visualizer/usage-summary.json`.
    static var liveDashboardPayloadURL: URL {
        liveVisualizerDirectory.appendingPathComponent(dashboardPayloadFileName)
    }

    /// The one live directory this lane touches, expanded through the real home
    /// directory rather than through a shell.
    private static var liveVisualizerDirectory: URL {
        VisualizerPaths.liveDirectory
    }

    /// False whenever a caller injected its own root. That injection is what
    /// keeps the service testable without touching live state, so the flag is
    /// surfaced instead of hidden.
    let isLiveRoot: Bool

    private let archive: UsageReportArchive
    private let dashboardPayloadURL: URL

    /// - Parameters:
    ///   - archiveRoot: override for tests. `nil` resolves the live root.
    ///   - dashboardPayloadURL: override for tests. When an `archiveRoot` is
    ///     injected and this is `nil`, the payload lands beside that root rather
    ///     than beside the live one — an injected root never leaks a live write.
    init(archiveRoot: URL? = nil, dashboardPayloadURL: URL? = nil) {
        if let archiveRoot {
            self.archive = UsageReportArchive(root: archiveRoot)
            self.dashboardPayloadURL = dashboardPayloadURL
                ?? archiveRoot.deletingLastPathComponent()
                    .appendingPathComponent(Self.dashboardPayloadFileName)
            self.isLiveRoot = false
        } else {
            self.archive = UsageReportArchive(root: Self.liveArchiveRoot)
            self.dashboardPayloadURL = dashboardPayloadURL ?? Self.liveDashboardPayloadURL
            self.isLiveRoot = true
        }
    }

    /// The archive root this service writes to, exposed so the UI can name the
    /// location it is describing without reconstructing a path of its own.
    var archiveRoot: URL { archive.root }

    // MARK: - Reports

    /// Builds the deterministic JSON/Markdown/HTML artifact for one read model.
    /// Pure: nothing is written.
    func build(_ model: UsageReportReadModel) throws -> UsageReport {
        try UsageReportArchive.build(model)
    }

    /// Seals a built report as its period's canonical current artifact.
    /// Re-sealing identical content is Core's no-op, so this is safe to re-run.
    @discardableResult
    func seal(_ report: UsageReport) throws -> UsageReportSealOutcome {
        try archive.seal(report)
    }

    /// Every canonical current report, in a stable order (grain, then key).
    func currentReports(
        grains: [UsageReportGrain] = UsageReportGrain.allCases
    ) throws -> [UsageReportArchiveEntry] {
        try archive.list(grains: grains)
    }

    /// The canonical current report for one period, with its revision receipts.
    func archived(_ period: UsageReportPeriod) throws -> UsageReportArchived? {
        try archive.fetch(period)
    }

    /// A superseded revision's own immutable bytes.
    func revisionArtifacts(
        _ period: UsageReportPeriod,
        digest: String
    ) throws -> (json: Data, markdown: String, html: String)? {
        try archive.revisionArtifacts(period, digest: digest)
    }

    // MARK: - Dashboard payload

    /// Builds and atomically writes the versioned, privacy-reduced dashboard
    /// payload. Returns the payload digest so a caller can log what it published
    /// without holding the bytes.
    @discardableResult
    func publishDashboardPayload(
        periods: [UsageReportReadModel],
        generatedAt: Date = Date()
    ) throws -> String {
        let (document, json, digest) = try UsageSummaryPayloadBuilder.build(
            periods: periods,
            generatedAt: generatedAt
        )
        guard json.count <= Self.maximumDashboardPayloadBytes else {
            throw UsageReportError.unboundedReport(
                "dashboard payload exceeded \(Self.maximumDashboardPayloadBytes) bytes for "
                    + "\(document.periods.count) period(s)"
            )
        }
        try publish(json)
        return digest
    }

    /// The same write without a rebuild, for a caller that already holds bytes
    /// that passed the bound.
    func publish(_ json: Data) throws {
        guard json.count <= Self.maximumDashboardPayloadBytes else {
            throw UsageReportError.unboundedReport(
                "dashboard payload exceeded \(Self.maximumDashboardPayloadBytes) bytes"
            )
        }
        // The payload lives directly in the private visualizer directory, which
        // is created private (0700) before the atomic same-directory write.
        try SecureAtomicFileWriter.ensurePrivateDirectory(
            at: dashboardPayloadURL.deletingLastPathComponent()
        )
        try SecureAtomicFileWriter.write(json, to: dashboardPayloadURL)
    }

    /// The payload URL, for a surface that wants to state where the dashboard
    /// reads from.
    var dashboardSourceURL: URL { dashboardPayloadURL }
}
