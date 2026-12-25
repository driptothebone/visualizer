import Foundation

// MARK: - The first machine's usage rows (#138, PR #219 rounds 1 and 2)

// Kept out of PeerMachineNaming.swift on purpose: that file is compiled into
// the peer-auth fixture module (scripts/test_peer_auth_recovery.py), which has
// no usage ledger types.

extension PeerMachineNaming {
    /// The first machine's name as reports and the history chart may show
    /// it. `name` is that machine's current name on this Mac
    /// (`PeerStateClient.knownName`: the name given to it in Settings, else
    /// the hostname a Linux collector reports). It follows the DISPLAY-name
    /// policy of Settings (`PeerMachineName.sanitized`, as `setLocalName`
    /// stores it, so "Studio / Lab" is a name), never the stored-label policy
    /// (`UsageLedgerMachineImport.cleanLabel`, which refuses "/" for folder
    /// and import labels). nil when there is none, or when it is a label that
    /// only ever means "no name" or "this Mac" (shown for another machine,
    /// "This Mac" would also make the Analytics chart take that machine for
    /// this Mac).
    public static func knownFirstMachineName(_ name: String?) -> String? {
        guard let name = PeerMachineName.sanitized(name), !placeholderLabels.contains(name) else { return nil }
        return name
    }

    /// An imported machine's name as reports, their notes and the history
    /// chart show it: a stored import label (`cleanLabel`), or a name that
    /// passes the Settings display-name policy exactly (the first machine's
    /// name, `knownFirstMachineName`). Anything else is no name.
    public static func importedDisplayName(_ raw: String) -> String? {
        if let label = UsageLedgerMachineImport.cleanLabel(raw) { return label }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let name = PeerMachineName.sanitized(trimmed), name == trimmed else { return nil }
        return name
    }

    /// Display names for the machines whose usage was imported, keyed by
    /// ledger machine id exactly as stored
    /// (`UsageLedgerMachineImport.importedMachines`).
    ///
    /// The first machine's usage is imported under the wire's fixed
    /// `wireLabel` (its document names no machine), and the ledger keeps the
    /// rows imported months ago under that label. So its name is decided
    /// here, at display time, from its CURRENT name, and nothing stored
    /// changes: the keys (the rows) are returned as given, a rename changes
    /// only the text, and a name equal to another machine's label never
    /// merges the two rows.
    ///
    /// WHICH machine is the first one is never read from a label: an
    /// unnamed added Mac is stored under the same wire label. It is the
    /// machine the first connection delivered last, as recorded by its import
    /// (`ImportedMachines.firstMachine`, PR #219 round 2). Rows imported
    /// before that marker existed, an added machine, a machine the first
    /// connection delivered before it was re-paired: all keep their stored
    /// label. With no known name, or no marked machine, the labels are
    /// returned unchanged.
    public static func importedNames(_ machines: UsageLedgerMachineImport.ImportedMachines,
                                     firstMachineName: String?) -> [String: String] {
        guard let name = knownFirstMachineName(firstMachineName), let key = machines.firstMachine,
              machines.labels[key] != nil else { return machines.labels }
        var names = machines.labels
        names[key] = name
        return names
    }
}

/// The machine names of one report already read (#138, PR #219 round 1).
/// Everything here is presentation: the report's machine keys and the
/// ledger's stored labels and source markers are fixed by the read, and the
/// first machine's current name is applied on top, so a rename re-labels a
/// report on screen (`renamed`) with no ledger read, and the rows keep their
/// stored keys.
public struct UsageReportMachineNames: Equatable, Sendable {
    /// The machine keys of the report's Machines section, as read.
    public let machineKeys: [String]
    /// The ledger's stored import labels and source markers, as read.
    public let stored: UsageLedgerMachineImport.ImportedMachines
    public let localMachineID: String
    public let localName: String?
    /// The first machine's name these labels were made with.
    public let firstMachineName: String?
    /// Imported machines' display names (the coverage notes).
    public let displayNames: [String: String]
    /// The Machines rows' titles, by machine key.
    public let labels: [String: String]

    /// `imported`: the stored labels and source markers as read
    /// (`UsageLedgerMachineImport.importedMachines`).
    public init(machineKeys: [String], imported: UsageLedgerMachineImport.ImportedMachines, localMachineID: String,
                localName: String?, firstMachineName: String?) {
        self.machineKeys = machineKeys
        stored = imported
        self.localMachineID = localMachineID
        self.localName = localName
        self.firstMachineName = PeerMachineNaming.knownFirstMachineName(firstMachineName)
        displayNames = PeerMachineNaming.importedNames(imported, firstMachineName: self.firstMachineName)
        labels = UsageReportDashboard.machineLabels(keys: machineKeys, localMachineID: localMachineID,
                                                    localName: localName, importedNames: displayNames)
    }

    /// The keys of `model`'s Machines section.
    public static func machineKeys(of model: UsageReportReadModel) -> [String] {
        (model.sections.first { $0.dimension == .machine }?.rows ?? []).compactMap(\.key)
    }

    /// The same report's names for the first machine's name `name`.
    public func renamed(_ name: String?) -> UsageReportMachineNames {
        UsageReportMachineNames(machineKeys: machineKeys, imported: stored, localMachineID: localMachineID,
                                localName: localName, firstMachineName: name)
    }

    /// Whether these labels were made with `name` (by UTF-8 bytes).
    public func isNamed(for name: String?) -> Bool {
        firstMachineName.map { Data($0.utf8) } == PeerMachineNaming.knownFirstMachineName(name).map { Data($0.utf8) }
    }

    /// #241: the periods of the published summary (the browser page's Usage
    /// reports) with their Machines rows named. A read labels a machine row
    /// with its ledger key, an internal id; the summary went out with those
    /// ids as its machine names. Here every period takes the names the usage
    /// history beside it on the page already shows: "This Mac", an imported
    /// machine's name, and "Other machine" (numbered when several) for a
    /// machine with none. One set of names covers all periods, so a machine
    /// has the same name in each. Presentation only: keys, rows and totals
    /// are returned as read, and the names are applied after any cached read.
    public static func namingSummaryPeriods(
        _ periods: [UsageReportReadModel],
        imported: UsageLedgerMachineImport.ImportedMachines,
        localMachineID: String,
        firstMachineName: String?
    ) -> [UsageReportReadModel] {
        let keys = Array(Set(periods.flatMap(machineKeys(of:)))).sorted()
        let names = UsageReportMachineNames(machineKeys: keys, imported: imported, localMachineID: localMachineID,
                                            localName: nil, firstMachineName: firstMachineName)
        return periods.map { period in
            var period = period
            period.sections = period.sections.map { section in
                guard section.dimension == .machine else { return section }
                return UsageReportSection(dimension: .machine, rows: section.rows.map { row in
                    guard let key = row.key, let name = names.labels[key] else { return row }
                    return UsageReportRow(dimension: row.dimension, key: row.key, label: name, totals: row.totals,
                                          measurementSources: row.measurementSources)
                }, truncated: section.truncated, omitted: section.omitted)
            }
            return period
        }
    }
}

/// The first machine's current name, for every surface that labels stored
/// usage rows after a cached read (#138, PR #219 round 1): the usage reports,
/// their coverage notes, and the usage-history document that the desktop
/// Analytics chart and the web dashboard both read. The app sets it from the
/// first machine's `PeerStateClient.knownName` whenever that may change (a
/// rename in Settings, a snapshot, a reset). Readers on any queue read
/// `current`; `didChange` tells an open report to re-label without a read and
/// the history publisher to rebuild.
public final class FirstMachineName: @unchecked Sendable {
    public static let shared = FirstMachineName()
    /// Posted after `current` changed, on the thread that changed it.
    public static let didChange = Notification.Name("visualizer.first-machine-name.changed")

    private let lock = NSLock()
    private var value: String?

    public init() {}

    /// The name surfaces may show for the first machine, already passed
    /// through `PeerMachineNaming.knownFirstMachineName`; nil when unknown.
    public var current: String? {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    /// Records the first machine's current name. Returns whether it changed
    /// (compared by UTF-8 bytes: Swift `==` treats canonically equivalent
    /// spellings as equal, a document would not) and posts `didChange` only
    /// then.
    @discardableResult
    public func update(_ name: String?, center: NotificationCenter = .default) -> Bool {
        let known = PeerMachineNaming.knownFirstMachineName(name)
        lock.lock()
        let changed = value.map { Data($0.utf8) } != known.map { Data($0.utf8) }
        if changed { value = known }
        lock.unlock()
        if changed { center.post(name: Self.didChange, object: self) }
        return changed
    }
}
