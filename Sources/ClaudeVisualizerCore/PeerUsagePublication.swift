import Foundation

/// #150: this machine's peer usage file, published only when its exact inputs
/// changed. The ledger FILE changes on writes that change no fact, so a file
/// stamp cannot say whether the document differs. The #177 C2 content revision
/// of the snapshot that is read, the settings bytes the document consults and
/// the name sharing choice can: while they are equal and the output file is
/// the very file that was verified or written, the document is neither read
/// nor encoded. A changed output file (any replacement, however valid) is
/// verified against a fresh document and repaired. A missing revision (old
/// ledger, uncovered write, stripped snapshot) always publishes, as before.
/// Access only from the owner's serial lane.
public final class PeerUsagePublication: @unchecked Sendable {
    /// Documents read from the ledger and encoded to wire bytes.
    public private(set) var encodeCount = 0
    /// Publications answered by the exact key alone.
    public private(set) var skipCount = 0
    public private(set) var writeCount = 0

    private struct Key: Equatable {
        let revision: String
        let settings: Data
        let shareNames: Bool
        let machineName: String?
    }
    /// The output file as it was when its bytes were last verified equal to
    /// the document of `settled`. Never a content claim by itself.
    private struct FileIdentity: Equatable {
        let device: UInt64, inode: UInt64, size: Int64
        let modifiedSeconds: Int64, modifiedNanoseconds: Int64
        let changedSeconds: Int64, changedNanoseconds: Int64
        init(_ info: stat) {
            device = UInt64(truncatingIfNeeded: info.st_dev); inode = UInt64(info.st_ino); size = Int64(info.st_size)
            modifiedSeconds = Int64(info.st_mtimespec.tv_sec); modifiedNanoseconds = Int64(info.st_mtimespec.tv_nsec)
            changedSeconds = Int64(info.st_ctimespec.tv_sec); changedNanoseconds = Int64(info.st_ctimespec.tv_nsec)
        }
    }
    private var settled: Key?
    private var settledFile: FileIdentity?
    private let verifiedBytes: PeerUsageVerifiedBytes
    private let refusedNames: [String]
    private let settings: () throws -> Data
    private let write: (Data, URL) throws -> Void
    /// #205: each finished day's part is built once and reused while its
    /// exact revision holds; byte-identical to the full encode.
    public let frozenDays: PeerUsageFrozenDays

    public init(verifiedBytes: PeerUsageVerifiedBytes = .shared,
                settings: @escaping () throws -> Data = { try UsageReportLedgerSource.publicationSettings() },
                frozenDays: PeerUsageFrozenDays = PeerUsageFrozenDays(),
                refusedNames: [String] = PeerUsageNameGate.refusedNames(),
                write: @escaping (Data, URL) throws -> Void = {
                    try SecureAtomicFileWriter.write($0, to: $1, createPrivateParent: true)
                }) {
        self.verifiedBytes = verifiedBytes; self.settings = settings; self.frozenDays = frozenDays; self.write = write
        self.refusedNames = refusedNames
    }

    /// The output as a regular file (never through a symlink), with the
    /// identity taken from the same descriptor the bytes were read from.
    private static func read(_ url: URL) -> (data: Data, identity: FileIdentity)? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 64 << 20,
              let data = try? file.readToEnd() else { return nil }
        var after = stat()
        guard fstat(fd, &after) == 0, FileIdentity(after) == FileIdentity(info) else { return nil }
        return (data, FileIdentity(info))
    }
    private static func identity(of url: URL) -> FileIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return FileIdentity(info)
    }

    /// Nil when the file holds the current document (written now, already
    /// equal, or unchanged by the exact key); otherwise a stable reason.
    public func publish(ledgerPath: String, fileURL: URL, machineName: String?,
                        shareNames: Bool = UserDefaults.standard.bool(forKey: PeerUsageExchange.shareNamesDefaultsKey),
                        now: Date = Date()) -> String? {
        guard FileManager.default.fileExists(atPath: ledgerPath),
              let store = try? UsageLedgerStore.openReadOnly(path: ledgerPath) else { settled = nil; settledFile = nil; return "ledger_unavailable" }
        defer { store.close() }
        do {
            // One snapshot for the key and the facts it identifies.
            try store.withStatement("BEGIN DEFERRED") { try store.stepToCompletion($0) }
            defer { try? store.withStatement("ROLLBACK") { try store.stepToCompletion($0) } }
            var key: Key?
            if let revision = (try? store.publicationContentRevision()) ?? nil, let settings = try? settings() {
                key = Key(revision: revision, settings: settings, shareNames: shareNames, machineName: machineName)
            }
            // The key says what the document should be; only the file that
            // was verified or written can stand in for it. Any other file at
            // the path (corrupt, or valid but obsolete) is verified below.
            // A due re-check (#205) runs even while nothing changed.
            if let key, key == settled, let settledFile, Self.identity(of: fileURL) == settledFile,
               !frozenDays.recheckDue(now: now) {
                skipCount += 1
                return nil
            }
            settled = nil; settledFile = nil
            encodeCount += 1
            // Use the same snapshot of repository evidence for the incremental
            // encode and its full check. A stale full check must never put a
            // rejected name back into the published file.
            let gate = shareNames ? try PeerUsageNameGate.confirmed(in: store, refused: refusedNames) : nil
            let cycle = try frozenDays.publishedWire(store: store, machineName: machineName, shareNames: shareNames,
                                                     defaults: .standard, now: now, nameGate: gate)
            // #205: the full check (first splice after a full build, every
            // re-check) runs here, before the equal-file return below.
            let (published, registered) = try frozenDays.registerFullCheck(cycle, in: verifiedBytes) {
                try PeerUsageExchange.publishedWire(
                    PeerUsageExchange.document(store: store, machineName: machineName, shareNames: shareNames,
                                               defaults: .standard, nameGate: gate))
            }
            let body = published.bytes
            if let existing = Self.read(fileURL), existing.data == body { settled = key; settledFile = existing.identity; return nil }
            // #177 C5: registered before the write, so the Other Mac listener
            // (same process) serves these bytes without projecting them
            // again. Refused bytes are projected there as before.
            if !registered { verifiedBytes.register(published) }
            try write(body, fileURL)
            writeCount += 1
            // Settle only on what is now on disk, read from one descriptor: a
            // file replaced again after the write is checked next time.
            guard let written = Self.read(fileURL), written.data == body else { return "peer_usage_write_failed" }
            settled = key; settledFile = written.identity
            return nil
        } catch {
            settled = nil; settledFile = nil
            return "peer_usage_write_failed"
        }
    }
}

/// Own gate on the history publisher's serial lane: a history write failure
/// must never prevent sharing this machine's independent ledger facts.
/// #150: a bounded cadence only. Whether anything must be encoded is decided
/// by `PeerUsagePublication`'s exact key, which includes the settings and the
/// name sharing choice; a ledger file stamp cannot see those.
public final class PeerUsageRefresh: @unchecked Sendable {
    private var nextAttempt = Date.distantPast
    private var failures = 0
    private let publication: PeerUsagePublication
    private let machineName: () -> String?
    private let shareNames: () -> Bool
    public init(publication: PeerUsagePublication = PeerUsagePublication(),
                machineName: @escaping () -> String? = { nil },
                shareNames: @escaping () -> Bool = { UserDefaults.standard.bool(forKey: PeerUsageExchange.shareNamesDefaultsKey) }) {
        self.publication = publication; self.machineName = machineName; self.shareNames = shareNames
    }
    public var frozenDays: PeerUsageFrozenDays { publication.frozenDays }

    /// #205 `visualizer history recheck`: one re-check now, outside the
    /// cadence. Nil when no re-check ran (the publication could not reach
    /// the ledger); otherwise its result, with the publication's failure
    /// when the file could not be published.
    public func recheckNow(ledgerPath: String, fileURL: URL, now: Date = Date()) -> PeerUsageFrozenDays.RecheckResult? {
        let before = publication.frozenDays.recheckSerial
        publication.frozenDays.requestRecheck()
        nextAttempt = .distantPast
        let failure = refresh(ledgerPath: ledgerPath, fileURL: fileURL, now: now)
        guard publication.frozenDays.recheckSerial != before, var result = publication.frozenDays.lastRecheck else { return nil }
        result.publicationFailure = failure
        return result
    }

    /// The publication's failure reason, nil when it succeeded or did not
    /// run (not due yet).
    @discardableResult
    public func refresh(ledgerPath: String, fileURL: URL, now: Date = Date()) -> String? {
        guard now >= nextAttempt else { return nil }
        let failure = publication.publish(ledgerPath: ledgerPath, fileURL: fileURL, machineName: machineName(), shareNames: shareNames(), now: now)
        if failure == nil {
            failures = 0
            nextAttempt = now.addingTimeInterval(UsageHistoryPublication.interval)
        } else {
            failures = min(failures + 1, 7)
            nextAttempt = now.addingTimeInterval(min(UsageHistoryPublication.interval, 5 * pow(2, Double(failures - 1))))
        }
        return failure
    }
}
