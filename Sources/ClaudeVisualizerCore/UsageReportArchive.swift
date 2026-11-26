#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

// MARK: - Archive records

/// The canonical pointer for one period: exactly one of these exists per period.
public struct UsageReportArchiveEntry: Sendable, Equatable, Codable {
    public let grain: String
    public let key: String
    public let sealKey: String
    public let digest: String
    public let completeness: String
    public let generatorVersion: Int
    public let schemaVersion: Int
    public let sealedAt: String
    public let revisionCount: Int
    public let coverage: [String: String]

    public var period: UsageReportPeriod? {
        guard let grain = UsageReportGrain(rawValue: grain) else { return nil }
        return try? UsageReportPeriod(grain: grain, key: key)
    }
}

/// An immutable per-revision receipt. Once written, its bytes are never
/// rewritten; a superseded revision stays retrievable through `fetch`.
public struct UsageReportRevisionReceipt: Sendable, Equatable, Codable {
    public static let initialLabel = "initial seal"
    public static let revisionLabel = "late data revision (coverage changed)"

    public let revisionIndex: Int
    public let digest: String
    public let sealKey: String
    public let completeness: String
    public let label: String
    public let sealedAt: String
    public let priorDigest: String?
    public let coverage: [String: String]
    public let directory: String
}

/// A fetched archive entry: the canonical current report plus every revision
/// receipt that led to it.
public struct UsageReportArchived: Sendable, Equatable {
    public let entry: UsageReportArchiveEntry
    public let document: UsageReportDocument
    public let markdown: String
    public let html: String
    public let revisions: [UsageReportRevisionReceipt]

    public var period: UsageReportPeriod? { entry.period }
}

public enum UsageReportSealOutcome: Sendable, Equatable {
    case created(digest: String)
    case unchanged(digest: String)
    case revised(priorDigest: String, digest: String)
    /// A partial or empty report may never replace a complete sealed one.
    case rejectedIncomplete(currentDigest: String)

    public var digest: String {
        switch self {
        case let .created(digest): return digest
        case let .unchanged(digest): return digest
        case let .revised(_, digest): return digest
        case let .rejectedIncomplete(current): return current
        }
    }

    public var didWrite: Bool {
        switch self {
        case .created, .revised: return true
        case .unchanged, .rejectedIncomplete: return false
        }
    }
}

// MARK: - Archive

/// The typed private archive for completed-period usage reports.
///
/// The root is ALWAYS injected: Core never resolves a live home directory, so a
/// test (or a preview) can only ever write under the root it was handed. The
/// app layer is the one place that knows the real
/// `~/Library/Application Support/visualizer/usage-reports` root.
public struct UsageReportArchive: Sendable {
    public static let directoryName = "usage-reports"
    public static let currentJSONName = "current.json"
    public static let currentMarkdownName = "current.md"
    public static let currentHTMLName = "current.html"
    public static let sealFileName = "current-seal.json"
    public static let revisionsDirectoryName = "revisions"
    public static let revisionsIndexName = "revisions.json"
    public static let receiptFileName = "receipt.json"

    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    // MARK: Typed API (Plans 11-12 call only these)

    /// `build` — pure rendering, no IO.
    public static func build(_ model: UsageReportReadModel) throws -> UsageReport {
        try UsageReportBuilder.build(model)
    }

    /// `seal` — write the report as this period's canonical current artifact.
    @discardableResult
    public func seal(_ report: UsageReport) throws -> UsageReportSealOutcome {
        let directory = try ensureDirectory(for: report.period)
        let existing = try currentEntry(for: report.period)

        // A rebuilt-identical report is a no-op: no file is touched, so an
        // already-sealed artifact keeps its exact bytes and mtime.
        if let existing {
            if existing.digest == report.digest && existing.completeness == report.completeness.rawValue {
                return .unchanged(digest: report.digest)
            }
            if existing.sealKey == report.sealKey {
                return .unchanged(digest: report.digest)
            }
        }

        let sealedAt = UsageReportBuilder.dateFormatter.string(from: report.readModel.generatedAt)

        // Failed/partial data never replaces a complete report.
        if report.completeness != .complete, let existing, existing.completeness == UsageReportCompleteness.complete.rawValue {
            return .rejectedIncomplete(currentDigest: existing.digest)
        }

        var receipts = try revisionReceipts(for: report.period)
        let priorDigest = existing?.digest
        let revisionDirectory = revisionsDirectory(directory)
            .appendingPathComponent(String(report.digest.prefix(16)), isDirectory: true)

        // Duplicate revisions are structurally impossible: the directory is
        // keyed by digest, so re-sealing the same content cannot append one.
        let alreadyStored = receipts.contains { $0.digest == report.digest }

        try SecureAtomicFileWriter.ensurePrivateDirectory(at: revisionDirectory)
        if !alreadyStored {
            try SecureAtomicFileWriter.write(report.json, to: revisionDirectory.appendingPathComponent(Self.currentJSONName))
            try SecureAtomicFileWriter.write(
                Data(report.markdown.utf8),
                to: revisionDirectory.appendingPathComponent(Self.currentMarkdownName)
            )
            try SecureAtomicFileWriter.write(
                Data(report.html.utf8),
                to: revisionDirectory.appendingPathComponent(Self.currentHTMLName)
            )
            let receipt = UsageReportRevisionReceipt(
                revisionIndex: receipts.count + 1,
                digest: report.digest,
                sealKey: report.sealKey,
                completeness: report.completeness.rawValue,
                label: receipts.isEmpty
                    ? UsageReportRevisionReceipt.initialLabel
                    : UsageReportRevisionReceipt.revisionLabel,
                sealedAt: sealedAt,
                priorDigest: priorDigest,
                coverage: report.readModel.revisionVector,
                directory: revisionDirectory.lastPathComponent
            )
            try writeReceipt(receipt, into: revisionDirectory)
            receipts.append(receipt)
            try writeRevisionIndex(receipts, in: directory)
        }

        // Canonical current artifact.
        try SecureAtomicFileWriter.write(report.json, to: directory.appendingPathComponent(Self.currentJSONName))
        try SecureAtomicFileWriter.write(
            Data(report.markdown.utf8),
            to: directory.appendingPathComponent(Self.currentMarkdownName)
        )
        try SecureAtomicFileWriter.write(
            Data(report.html.utf8),
            to: directory.appendingPathComponent(Self.currentHTMLName)
        )
        let entry = UsageReportArchiveEntry(
            grain: report.period.grain.rawValue,
            key: report.period.key,
            sealKey: report.sealKey,
            digest: report.digest,
            completeness: report.completeness.rawValue,
            generatorVersion: UsageReportGenerator.version,
            schemaVersion: UsageReportGenerator.schemaVersion,
            sealedAt: sealedAt,
            revisionCount: receipts.count,
            coverage: report.readModel.revisionVector
        )
        try writeSeal(entry, in: directory)

        guard let priorDigest else { return .created(digest: report.digest) }
        return .revised(priorDigest: priorDigest, digest: report.digest)
    }

    /// `list` — every canonical current report, deterministically ordered.
    public func list(grains: [UsageReportGrain] = UsageReportGrain.allCases) throws -> [UsageReportArchiveEntry] {
        var entries: [UsageReportArchiveEntry] = []
        for grain in grains {
            let grainDirectory = root.appendingPathComponent(grain.directoryComponent, isDirectory: true)
            guard let periodDirectories = try? FileManager.default.contentsOfDirectory(
                at: grainDirectory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for periodDirectory in periodDirectories {
                guard let entry = try? readSeal(at: periodDirectory.appendingPathComponent(Self.sealFileName)) else {
                    continue
                }
                entries.append(entry)
            }
        }
        return entries.sorted { lhs, rhs in
            if lhs.grain != rhs.grain { return lhs.grain < rhs.grain }
            return lhs.key < rhs.key
        }
    }

    /// `fetch(period)` — the canonical current report plus all revision
    /// receipts. Callers never open an archive directory directly.
    public func fetch(_ period: UsageReportPeriod) throws -> UsageReportArchived? {
        let directory = periodDirectory(period)
        guard let entry = try currentEntry(for: period) else { return nil }
        let jsonURL = directory.appendingPathComponent(Self.currentJSONName)
        guard let data = try? Data(contentsOf: jsonURL) else {
            throw UsageReportError.archiveUnreadable(period: period.key, reason: "current.json is missing")
        }
        let decoder = JSONDecoder()
        let document: UsageReportDocument
        do {
            document = try decoder.decode(UsageReportDocument.self, from: data)
        } catch {
            throw UsageReportError.archiveUnreadable(period: period.key, reason: "current.json is not a report")
        }
        let markdown = (try? String(contentsOf: directory.appendingPathComponent(Self.currentMarkdownName), encoding: .utf8)) ?? ""
        let html = (try? String(contentsOf: directory.appendingPathComponent(Self.currentHTMLName), encoding: .utf8)) ?? ""
        return UsageReportArchived(
            entry: entry,
            document: document,
            markdown: markdown,
            html: html,
            revisions: try revisionReceipts(for: period)
        )
    }

    /// A revision's own sealed artifacts, retrievable after it is superseded.
    public func revisionArtifacts(
        _ period: UsageReportPeriod,
        digest: String
    ) throws -> (json: Data, markdown: String, html: String)? {
        let directory = revisionsDirectory(periodDirectory(period))
            .appendingPathComponent(String(digest.prefix(16)), isDirectory: true)
        guard let json = try? Data(contentsOf: directory.appendingPathComponent(Self.currentJSONName)) else {
            return nil
        }
        return (
            json,
            (try? String(contentsOf: directory.appendingPathComponent(Self.currentMarkdownName), encoding: .utf8)) ?? "",
            (try? String(contentsOf: directory.appendingPathComponent(Self.currentHTMLName), encoding: .utf8)) ?? ""
        )
    }

    // MARK: Internals

    func periodDirectory(_ period: UsageReportPeriod) -> URL {
        root
            .appendingPathComponent(period.grain.directoryComponent, isDirectory: true)
            .appendingPathComponent(period.key, isDirectory: true)
    }

    func revisionsDirectory(_ periodDirectory: URL) -> URL {
        periodDirectory.appendingPathComponent(Self.revisionsDirectoryName, isDirectory: true)
    }

    @discardableResult
    func ensureDirectory(for period: UsageReportPeriod) throws -> URL {
        // Every level is created private through the shared atomic writer, so a
        // report can never be born world-readable, not even briefly.
        try SecureAtomicFileWriter.ensurePrivateDirectory(at: root)
        let grainDirectory = root.appendingPathComponent(period.grain.directoryComponent, isDirectory: true)
        try SecureAtomicFileWriter.ensurePrivateDirectory(at: grainDirectory)
        let directory = grainDirectory.appendingPathComponent(period.key, isDirectory: true)
        try SecureAtomicFileWriter.ensurePrivateDirectory(at: directory)
        try SecureAtomicFileWriter.ensurePrivateDirectory(at: revisionsDirectory(directory))
        return directory
    }

    func currentEntry(for period: UsageReportPeriod) throws -> UsageReportArchiveEntry? {
        let url = periodDirectory(period).appendingPathComponent(Self.sealFileName)
        return try readSeal(at: url)
    }

    func readSeal(at url: URL) throws -> UsageReportArchiveEntry? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let entry = try? JSONDecoder().decode(UsageReportArchiveEntry.self, from: data) else {
            throw UsageReportError.archiveUnreadable(period: url.deletingLastPathComponent().lastPathComponent,
                                                     reason: "seal file is not decodable")
        }
        return entry
    }

    func writeSeal(_ entry: UsageReportArchiveEntry, in directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try SecureAtomicFileWriter.write(try encoder.encode(entry), to: directory.appendingPathComponent(Self.sealFileName))
    }

    func revisionReceipts(for period: UsageReportPeriod) throws -> [UsageReportRevisionReceipt] {
        let url = periodDirectory(period).appendingPathComponent(Self.revisionsIndexName)
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([UsageReportRevisionReceipt].self, from: data)) ?? []
    }

    func writeRevisionIndex(_ receipts: [UsageReportRevisionReceipt], in directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try SecureAtomicFileWriter.write(try encoder.encode(receipts), to: directory.appendingPathComponent(Self.revisionsIndexName))
    }

    func writeReceipt(_ receipt: UsageReportRevisionReceipt, into directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try SecureAtomicFileWriter.write(try encoder.encode(receipt), to: directory.appendingPathComponent(Self.receiptFileName))
    }
}
