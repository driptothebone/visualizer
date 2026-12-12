import Foundation

/// Shared Mac/collector projection. Access only from the owner's serial lane.
/// Changing ledgers publish at most once/minute; a quiet trailing edge and
/// explicit settings/user actions publish promptly. Failed work never settles.
public final class UsageHistoryPublication: @unchecked Sendable {
    public static let interval: TimeInterval = 60
    public static let grace: TimeInterval = 30
    public static let quietInterval: TimeInterval = 5
    public static let sources = HermesLedgerMeasurementSource.all + OpenCodeLedgerMeasurementSource.all
        + CLILedgerMeasurementSource.all + MachineHistoryMeasurementSource.all
        + UsageLedgerLegacyLane.allCases.map(\.measurementSource)
        + AntigravityRoots.measurementSources
    public let ledgerURL: URL
    public let fileURL: URL
    public private(set) var lastFailure: String?
    public private(set) var buildCount = 0
    public private(set) var writeCount = 0
    public private(set) var readCount = 0
    /// #150: publications that reused the last built document because the
    /// exact content key was unchanged (no build, no JSON encode).
    public private(set) var reuseCount = 0
    private let sources: [String]
    private let localMachineID: String?
    private let write: (Data, URL) throws -> Void
    private let settings: () throws -> Data
    /// #138: the first machine's current name (`FirstMachineName.current`
    /// in the app); nil where there is none (the collector, the control host).
    private let firstMachineName: () -> String?
    private var settledKey: SettledKey?
    private var observedKey: String?
    private var changedAt = Date.distantPast
    private var quietAfter = UsageHistoryPublication.quietInterval
    private var publishedAt: Date?
    private var forceRequested = false
    private var observedRequest: String?
    private var nextAttempt = Date.distantPast
    private var failures = 0
    /// #150: the last built document and the exact inputs it was built from.
    /// Only ever compared for equality; nil means "must rebuild".
    private struct Built {
        let key: ContentKey
        let data: Data
        let stamp: String
        let generatedAt: String
    }
    private struct ContentKey: Equatable {
        /// #177 C2 exact content revision of the snapshot that was read.
        let revision: String
        /// Actual settings bytes the document consults.
        let settings: Data
        /// Hours after `generatedAt` are shown as not read yet.
        let accountingHour: Date
        /// The first machine's name the document labels its rows with (#138).
        let firstMachine: Data?
    }
    private var built: Built?

    public init(ledgerURL: URL, fileURL: URL, sources: [String] = UsageHistoryPublication.sources,
                localMachineID: String? = nil,
                settings: @escaping () throws -> Data = { try UsageReportLedgerSource.publicationSettings() },
                firstMachineName: @escaping () -> String? = { nil },
                write: @escaping (Data, URL) throws -> Void = {
                    try SecureAtomicFileWriter.write($0, to: $1, createPrivateParent: true)
                }) {
        self.ledgerURL = ledgerURL; self.fileURL = fileURL
        self.sources = sources; self.localMachineID = localMachineID; self.write = write; self.settings = settings
        self.firstMachineName = firstMachineName
    }

    public static let refreshRequested = Notification.Name("VisualizerUsageHistoryRefreshRequested")
    public static func requestImmediate(fileURL: URL) throws {
        try SecureAtomicFileWriter.write(Data(UUID().uuidString.utf8), to: fileURL.appendingPathExtension("request"), createPrivateParent: true)
        NotificationCenter.default.post(name: refreshRequested, object: fileURL)
    }
    public func invalidate() { forceRequested = true }
    /// #138: the first machine's name the last WRITTEN document was built
    /// with; nil until one was written.
    private var writtenFirstMachine: Data??
    /// #138: forces the next refresh when the first machine's current name
    /// differs from the one the last written document shows (a rename), and
    /// does nothing when it already shows it. Call on the owner's lane.
    public func invalidateIfFirstMachineNameChanged() {
        let current = PeerMachineNaming.knownFirstMachineName(firstMachineName()).map { Data($0.utf8) }
        if writtenFirstMachine != .some(current) { forceRequested = true }
    }
    public static func statusURL(_ historyURL: URL) -> URL { historyURL.appendingPathExtension("status") }
    private func status(failing: Bool, now: Date) throws {
        let data = try JSONSerialization.data(withJSONObject: ["failing": failing, "updatedAt": ReadOnlyQueryService.timestamp(now)])
        try SecureAtomicFileWriter.write(data, to: Self.statusURL(fileURL), createPrivateParent: true)
    }

    @discardableResult
    public func refresh(now: Date = Date(), isCancelled: () -> Bool = { false }) -> Bool {
        guard !isCancelled() else { return false }
        do {
            let request = try? Self.ledgerStamp(fileURL.appendingPathExtension("request"))
            if request != observedRequest { observedRequest = request; if request != nil { forceRequested = true } }
            let stamp = try Self.ledgerStamp(ledgerURL)
            let key = stamp + AccountingCalendar.dayKey(for: now)
            if observedKey != key {
                if observedKey != nil {
                    // A 5-second publisher tick between 10/30-second writer
                    // rounds is not a quiet ledger. Debounce against the
                    // observed writer period, not merely one unchanged poll.
                    let gap = now.timeIntervalSince(changedAt)
                    quietAfter = max(Self.quietInterval, min(Self.interval, 2 * max(0, gap)))
                }
                observedKey = key; changedAt = now
            }
            let exists = FileManager.default.fileExists(atPath: fileURL.path)
            // #150: the document also depends on the settings bytes and the
            // accounting hour, and neither moves the ledger file. A quiet
            // machine settles only for the same ledger file, day, hour AND
            // settings; any other change reaches the content key below.
            let inputs = Self.semanticInputs(settings: settings, firstMachineName: firstMachineName, now: now)
            if exists, !forceRequested, let settledKey,
               settledKey == SettledKey(ledger: key, hour: inputs.hour, settings: inputs.settings, firstMachine: inputs.firstMachineBytes) { return false }
            guard forceRequested || now >= nextAttempt else { return false }
            let quiet = now.timeIntervalSince(changedAt) >= quietAfter
            if !forceRequested, exists, let publishedAt,
               now >= publishedAt, now.timeIntervalSince(publishedAt) < Self.interval, !quiet { return false }
            let store = try UsageLedgerStore.openReadOnly(path: ledgerURL.path)
            defer { store.close() }
            try store.withStatement("BEGIN DEFERRED") { try store.stepToCompletion($0) }
            defer { try? store.withStatement("ROLLBACK") { try store.stepToCompletion($0) } }
            readCount += 1
            // #150: the ledger FILE changes on writes that change no content
            // (bookkeeping, checkpoints). The exact C2 revision of this same
            // snapshot, the settings bytes and the accounting hour decide
            // whether the document can differ from the last one built. A
            // missing revision (old ledger, uncovered write, stripped
            // snapshot) or an explicit request always rebuilds.
            let contentKey = currentContentKey(store: store, inputs: inputs)
            let data: Data
            if !forceRequested, exists, let contentKey, let built, built.key == contentKey,
               let reused = Self.restamped(built, stamp: stamp, now: now) {
                data = reused
                reuseCount += 1
                self.built = Built(key: contentKey, data: data, stamp: stamp, generatedAt: ReadOnlyQueryService.timestamp(now))
            } else {
                built = nil
                buildCount += 1
                // The stored labels and connection markers (ledger data: a
                // marker write moves the content revision of the key above),
                // with the first machine's rows named by the same `inputs`
                // the keys were made from (PR #219 round 2: the machine the
                // first connection delivered, never a label).
                let imported = try UsageLedgerMachineImport.importedMachines(store: store)
                let names = PeerMachineNaming.importedNames(imported, firstMachineName: inputs.firstMachineName)
                var document = try UsageHistoryDocument.build(store: store, measurementSources: sources,
                    localMachineID: localMachineID, machineNames: names, machineSources: imported.sources, now: now).document
                document["ledgerStamp"] = stamp
                data = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
                if let contentKey, let generatedAt = document["generatedAt"] as? String {
                    built = Built(key: contentKey, data: data, stamp: stamp, generatedAt: generatedAt)
                }
            }
            guard data.count <= UsageHistoryDocument.maximumBytes else { throw UsageHistoryError.overBound(data.count) }
            guard !isCancelled() else { return false }
            try write(data, fileURL)
            writtenFirstMachine = .some(inputs.firstMachineBytes)
            try status(failing: false, now: now)
            writeCount += 1; SettledWork.shared.add(.historyPublications)
            // Only the generation actually read may settle. Races remain owed.
            if try Self.ledgerStamp(ledgerURL) == stamp {
                settledKey = SettledKey(ledger: key, hour: inputs.hour, settings: inputs.settings, firstMachine: inputs.firstMachineBytes)
            }
            failures = 0; lastFailure = nil; forceRequested = false
            publishedAt = now; nextAttempt = .distantPast
            return true
        } catch {
            if lastFailure == nil { NSLog("Usage history publication failed; retrying with bounded backoff") }
            lastFailure = "history_publication_failed"
            settledKey = nil; forceRequested = false; built = nil
            failures = min(failures + 1, 7)
            nextAttempt = now.addingTimeInterval(min(Self.interval, 5 * pow(2, Double(failures - 1))))
            try? status(failing: true, now: now)
            return false
        }
    }

    /// What a document depends on besides the ledger content, read once per
    /// refresh so the settled check and the content key see the same values.
    /// Nil members (unreadable settings) compare equal to themselves and
    /// never produce a content key, so such a round always rebuilds.
    /// #138 (PR #219 round 1): the first machine's current name labels its
    /// rows in the document, so it is an input like the settings: in the
    /// settled key AND the content key, compared by its UTF-8 bytes.
    private struct SemanticInputs {
        let hour: Date?; let settings: Data?; let firstMachineName: String?
        var firstMachineBytes: Data? { firstMachineName.map { Data($0.utf8) } }
    }
    private struct SettledKey: Equatable { let ledger: String; let hour: Date?; let settings: Data?; let firstMachine: Data? }
    private static func semanticInputs(settings: () throws -> Data, firstMachineName: () -> String?, now: Date) -> SemanticInputs {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = AccountingCalendar.timeZone
        return SemanticInputs(hour: calendar.dateInterval(of: .hour, for: now)?.start, settings: try? settings(),
                              firstMachineName: PeerMachineNaming.knownFirstMachineName(firstMachineName()))
    }
    private func currentContentKey(store: UsageLedgerStore, inputs: SemanticInputs) -> ContentKey? {
        guard let revision = (try? store.publicationContentRevision()) ?? nil,
              let settings = inputs.settings, let hour = inputs.hour else { return nil }
        return ContentKey(revision: revision, settings: settings, accountingHour: hour, firstMachine: inputs.firstMachineBytes)
    }

    /// The bytes a rebuild at `now` would encode for unchanged inputs: only
    /// the ledger stamp and the timestamps differ. Both are JSON members whose
    /// quoted name cannot occur inside a string value (a quote there is
    /// escaped), so the replacement is exact. Nil when the retained bytes do
    /// not have the expected shape; the caller then rebuilds.
    private static func restamped(_ built: Built, stamp: String, now: Date) -> Data? {
        func member(_ name: String, _ value: String) -> Data? {
            guard !value.contains("\"") && !value.contains("\\") else { return nil }
            return Data("\"\(name)\":\"\(value)\"".utf8)
        }
        let generatedAt = ReadOnlyQueryService.timestamp(now)
        guard let oldStamp = member("ledgerStamp", built.stamp), let newStamp = member("ledgerStamp", stamp),
              let oldTime = member("generatedAt", built.generatedAt), let newTime = member("generatedAt", generatedAt) else { return nil }
        func replacing(_ data: Data, _ old: Data, _ new: Data) -> (Data, Int) {
            var result = Data(); result.reserveCapacity(data.count + 64)
            var cursor = data.startIndex, count = 0
            while let range = data.range(of: old, in: cursor..<data.endIndex) {
                result.append(data[cursor..<range.lowerBound]); result.append(new)
                cursor = range.upperBound; count += 1
            }
            result.append(data[cursor..<data.endIndex])
            return (result, count)
        }
        let (stamped, stamps) = replacing(built.data, oldStamp, newStamp)
        guard stamps == 1 else { return nil }
        let (timed, times) = replacing(stamped, oldTime, newTime)
        guard times >= 1 else { return nil }
        return timed
    }

    /// Only file identities/revisions leave the process, never paths or facts.
    public static func ledgerStamp(_ url: URL) throws -> String {
        func stamp(_ path: String) -> String? {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            let nanoseconds = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
            return "\(UInt64(info.st_ino)):\(Int64(info.st_size)):\(nanoseconds)"
        }
        guard let base = stamp(url.path) else { throw CocoaError(.fileReadNoSuchFile) }
        return base + "|" + (stamp(url.path + "-wal") ?? "none")
    }

    public static func annotated(_ data: Data, ledgerURL: URL, historyURL: URL, now: Date = Date()) throws -> Data {
        do { return try validated(data, ledgerURL: ledgerURL, historyURL: historyURL, now: now) }
        catch FreshnessError.stale {
            guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw FreshnessError.stale }
            root["freshness"] = "stale"
            return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        }
    }
    private static func readStatus(_ url: URL) -> Data? {
        guard let parent = try? SecureDirectory(url.deletingLastPathComponent()) else { return nil }
        let fd = openat(parent.descriptor, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1, info.st_size <= 4096,
              let data = try? file.read(upToCount: 4097), data.count <= 4096 else { return nil }
        return data
    }
    public enum FreshnessError: Error { case stale }
    public static func validated(_ data: Data, ledgerURL: URL, historyURL: URL, now: Date = Date()) throws -> Data {
        // An explicit publisher failure is read first, so it marks retained
        // history stale even with no ledger beside it. No status file (standalone
        // document) stays compatible, and a successful publish clears the flag.
        if let status = readStatus(statusURL(historyURL)),
           let state = try? JSONSerialization.jsonObject(with: status) as? [String: Any], state["failing"] as? Bool == true {
            throw FreshnessError.stale
        }
        guard FileManager.default.fileExists(atPath: ledgerURL.path) else { return data }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw FreshnessError.stale }
        guard let stamp = root["ledgerStamp"] as? String else { throw FreshnessError.stale }
        if stamp != (try ledgerStamp(ledgerURL)) {
            guard let generated = root["generatedAt"] as? String,
                  let date = ISO8601DateFormatter().date(from: generated),
                  now >= date, now.timeIntervalSince(date) <= interval + grace else { throw FreshnessError.stale }
        }
        return data
    }
}
