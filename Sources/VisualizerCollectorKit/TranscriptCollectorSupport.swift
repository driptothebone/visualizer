import ClaudeVisualizerCore
import Foundation

// Shared by the Claude Code and Codex collectors (P3). Everything here is
// read-only: it lists directories and stats or reads files, never writes.

/// A tool's files could not be read this pass. Deliberately carries no
/// path or message: the collector reports the tool name only.
public struct ToolFilesUnreadable: Error, Equatable, Sendable {
    public init() {}
}

enum TranscriptFiles {
    /// The names in a directory; nil when the directory verifiably does not
    /// exist (the tool is not installed, or has not written there yet).
    /// Any other failure (permission, not a directory) throws: those rows
    /// are unknown, not absent.
    static func optionalListing(_ path: String) throws -> [String]? {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: path)
        } catch {
            if OptionalDirectoryAuthority.isVerifiedMissing(error) || isMissing(path) { return nil }
            throw ToolFilesUnreadable()
        }
    }

    /// `contentsOfDirectory` reports a missing folder with different error
    /// codes across Foundation versions; an `lstat` ENOENT settles it.
    private static func isMissing(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) != 0 && errno == ENOENT
    }

    /// The size of a transcript that exists and can be opened for reading;
    /// nil when it verifiably does not exist (`ENOENT`). Any other failure
    /// (permission, not a regular file) throws: a transcript the tool wrote
    /// but the collector cannot read is unknown, never an empty one, and a
    /// parser state cached from an earlier good read is not current either.
    static func readableSize(_ path: String) throws -> Int? {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw ToolFilesUnreadable()
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw ToolFilesUnreadable() }
        return Int(info.st_size)
    }

    /// The Core parsers swallow read errors and leave their offset where it
    /// was. After a pass the offset must have reached the size read before
    /// it; short of that, part of the file was not read.
    static func requireConsumed(_ offset: Int, of size: Int) throws {
        if offset < size { throw ToolFilesUnreadable() }
    }

    static func attributes(_ path: String) -> [FileAttributeKey: Any]? {
        try? FileManager.default.attributesOfItem(atPath: path)
    }

    static func modificationDate(_ path: String) -> Date? {
        attributes(path)?[.modificationDate] as? Date
    }

    static func isDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// The first `limit` bytes of a file, or nil.
    static func head(_ path: String, limit: Int) -> Data? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        return handle.readData(ofLength: limit)
    }
}

/// Re-reads, line by line, exactly the bytes a Core parser consumed (up to
/// its own `byteOffset`, with the same chunking and line splitting), for the
/// facts the Core states do not keep: a pass feeds `body` each complete line
/// once. Read-only.
final class ConsumedLineScan {
    private(set) var offset = 0
    private var fragment = ""
    private var pending = Data()

    func rewind() {
        offset = 0
        fragment = ""
        pending = Data()
    }

    func advance(path: String, to target: Int, _ body: (String) -> Void) throws {
        guard target > offset else { return }
        guard let handle = FileHandle(forReadingAtPath: path) else { throw ToolFilesUnreadable() }
        defer { try? handle.close() }
        handle.seek(toFileOffset: UInt64(offset))
        while offset < target {
            let data = handle.readData(ofLength: min(JSONLChunkReader.defaultChunkBytes, target - offset))
            guard !data.isEmpty,
                  let chunk = IncrementalJSONLBuffer.split(newData: data, trailingFragment: fragment,
                                                           trailingBytes: pending) else { throw ToolFilesUnreadable() }
            offset += data.count
            fragment = chunk.trailingFragment
            pending = chunk.trailingBytes
            for line in chunk.lines { body(line) }
        }
    }
}

/// Which file a cached parser state belongs to: a replaced file (new inode)
/// starts a new state even when it is larger than the old read offset.
struct FileIdentity: Equatable {
    let device: UInt64
    let inode: UInt64

    init?(_ attributes: [FileAttributeKey: Any]?) {
        guard let attributes,
              let device = Self.number(attributes[.systemNumber]),
              let inode = Self.number(attributes[.systemFileNumber]) else { return nil }
        self.device = device
        self.inode = inode
    }

    private static func number(_ value: Any?) -> UInt64? {
        if let value = value as? UInt64 { return value }
        if let value = value as? Int, value >= 0 { return UInt64(value) }
        if let value = value as? UInt32 { return UInt64(value) }
        if let value = value as? NSNumber { return value.uint64Value }
        return nil
    }
}

/// Incremental parser states, one per transcript path, so a pass reads only
/// the bytes a tool appended since the last pass (the Mac scanner's rule).
/// Not thread-safe on its own: each collector holds its lock for a pass.
final class IncrementalStateCache<State: AnyObject> {
    private var entries: [String: (identity: FileIdentity?, state: State)] = [:]
    private var touched: Set<String> = []

    /// The state for `path`, new when the file is new or was replaced.
    func state(for path: String, make: () -> State) -> State {
        let identity = FileIdentity(TranscriptFiles.attributes(path))
        touched.insert(path)
        if let entry = entries[path], entry.identity == identity, identity != nil {
            return entry.state
        }
        let state = make()
        entries[path] = (identity, state)
        return state
    }

    /// Keeps only the states used since the previous call.
    func endPass() {
        entries = entries.filter { touched.contains($0.key) }
        touched.removeAll()
    }

    func removeAll() {
        entries.removeAll()
        touched.removeAll()
    }
}

/// Field rules shared by both collectors. Each mirrors the Mac's export
/// (`ExternalStateExporter`) except where the Mac fills a value it did not
/// read; there the collector leaves the field absent.
enum TranscriptRowRules {
    /// Apply the same live budget as the Mac and keep completed history in place.
    static func boundedChildren(_ rows: [CollectorSession]) -> [CollectorSession] {
        let selection = BlobWorldLiveBudget.selection(
            childLive: rows.map { $0.status != "dead" }, taskLive: [],
            childIsWorking: { rows[$0].status == "working" }
        )
        let kept = Set(selection.children)
        return rows.enumerated().compactMap { index, row in
            row.status == "dead" || kept.contains(index) ? row : nil
        }
    }

    /// A model name as read, or nil. The Mac's own placeholders (`unknown`,
    /// empty) are not a model.
    static func readModel(_ model: String?) -> String? {
        guard let model = model?.trimmingCharacters(in: .whitespacesAndNewlines),
              !model.isEmpty, model.lowercased() != "unknown" else { return nil }
        return model
    }

    /// A Claude model that one of the registry's Claude rows actually names.
    /// `claudeEntry(forModel:)` also returns its fallback row for a model it
    /// does not know, which would price an unknown model as if it were known.
    /// (Claude matchers are substring matches, as in the registry.)
    static func claudeModelIsPriced(_ model: String?) -> Bool {
        guard let model = readModel(model)?.lowercased() else { return false }
        return ModelPricingRegistry.claudeEntries.contains { entry in
            entry.modelMatchers.contains { $0 != "default" && model.contains($0) }
        }
    }

    static func codexModelIsPriced(_ model: String?) -> Bool {
        guard let model = readModel(model) else { return false }
        return ModelPricingRegistry.knownCodexPricing(forModel: model) != nil
    }

    /// Three decimals, as the Mac rounds `contextFraction`.
    static func roundedFraction(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return (value * 1_000).rounded() / 1_000
    }

    /// Four decimals, as the Mac rounds costs.
    static func roundedCost(_ value: Double) -> Double? {
        guard value.isFinite else { return nil }
        return (value * 10_000).rounded() / 10_000
    }

    static func positive(_ value: Int?) -> Int? {
        guard let value, value > 0 else { return nil }
        return value
    }

    /// A child agent's row (`ExternalStateExporter.exportChild`), with the
    /// values the Mac fills in but never read left out: no model when the
    /// transcript named none, no tokens or cost for an agent whose usage is
    /// not in any file the collector read, and no cost when any of its usage
    /// was in a model without a price (`costIsCovered` false).
    static func childRow(_ child: SubagentInfo, provider: String, usageWasRead: Bool,
                         costIsCovered: Bool = true,
                         modelIsPriced: (String?) -> Bool) -> CollectorSession {
        let status = ExternalStateRules.childStatus(isActive: child.isActive, didComplete: child.didComplete,
                                                    subagentType: child.subagentType)
        let isCodex = provider == "codex"
        let contextUsed = isCodex ? child.contextWindowUsed
            : (child.contextFraction == nil ? nil : child.contextWindowUsed)
        let contextLimit = isCodex ? positive(child.contextWindowLimit)
            : (child.contextFraction == nil ? nil : child.contextWindowLimit)
        let model = readModel(child.model)
        return CollectorSession(
            id: child.id,
            provider: provider,
            displayName: child.displayName.isEmpty ? nil : child.displayName,
            role: child.subagentType.isEmpty ? "child" : child.subagentType,
            status: status,
            operationalState: status == "dead" ? "dead" : (status == "working" ? "working" : "free"),
            model: model,
            contextUsed: contextUsed,
            contextLimit: contextLimit,
            contextFraction: roundedFraction(child.contextFraction),
            contextCapacitySource: isCodex ? child.contextCapacitySource : nil,
            tokens: usageWasRead ? CollectorTokens(total: child.tokenCount) : nil,
            costs: usageWasRead && costIsCovered && modelIsPriced(model)
                ? CollectorCosts(totalUSD: roundedCost(child.estimatedCostUSD)) : nil,
            timestamps: CollectorTimestamps(
                startedAt: child.startDate,
                lastActiveAt: child.lastActiveDate,
                currentTaskStartedAt: status == "working" ? child.startDate : nil,
                endedAt: child.didComplete ? child.lastActiveDate : nil
            )
        )
    }
}
