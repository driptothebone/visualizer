import Foundation

/// How a human-readable line names the machine the tool runs on (#138): "this
/// Mac" on a Mac, "this machine" on Linux. Only wording passes through it;
/// stored ids, JSON fields and words typed on the command line never do.
public enum LocalMachineWording {
    public static func adapt(_ text: String) -> String {
        #if os(Linux)
        return text.replacingOccurrences(of: "this Mac", with: "this machine")
            .replacingOccurrences(of: "This Mac", with: "This machine")
        #else
        return text
        #endif
    }
}

// MARK: - Naming the other machines (#138)

/// What a person sees for the machines this Mac reads. Since #94/#125 they
/// can be any number of Macs and Linux collectors, so nothing a person reads
/// says "Other Mac" any more: the Settings page and the CLI group are "Other
/// machines", each machine shows under its own name with its platform, and an
/// unnamed one is the neutral "Other machine".
///
/// The wire and stored values do NOT change (migration-free): a Mac's
/// listener still sends `wireLabel` as its machine name, the usage exchange
/// still requires it, ledger rows keep the labels they were imported with,
/// and setting ids and defaults keys keep their `other-mac` spellings. Those
/// old values are translated here, at display time only.
public enum PeerMachineNaming {
    /// The fixed machine name a Mac's listener sends (1.5.16) and the usage
    /// exchange requires. Never shown: a viewer reads it as "no name".
    public static let wireLabel = "Other Mac"
    /// The Settings page, the CLI group and the access-key scope.
    public static let sectionTitle = "Other machines"
    /// A machine this Mac has no name for yet.
    public static let fallbackLabel = "Other machine"
    /// Names that only ever mean "no name": never a machine's own name.
    public static let placeholderLabels: Set<String> = [wireLabel, "This Mac", fallbackLabel, sectionTitle]

    /// The platform a person sees next to a machine's name. A Linux collector
    /// stamps `platform: "linux"`; a Mac never stamps one (its document is
    /// unchanged since before P6), so a snapshot without `platform` comes from
    /// a Mac. Before the first snapshot nothing is known and nil is returned.
    public static func platformLabel(platform: String?, hasSnapshot: Bool) -> String? {
        switch platform {
        case "linux": return "Linux"
        case "macos": return "macOS"
        default: return hasSnapshot && platform == nil ? "macOS" : nil
        }
    }

    /// A machine's row title in the Settings list: its name, then its
    /// platform when known ("Studio · macOS", "build-box · Linux").
    public static func listTitle(name: String, platform: String?, hasSnapshot: Bool) -> String {
        platformLabel(platform: platform, hasSnapshot: hasSnapshot).map { name + " · " + $0 } ?? name
    }

    /// The one naming rule for ANY machine this Mac reads, the first
    /// included: the name given to it on this Mac, else (Linux collector
    /// only) the hostname it reports, else nil, so the caller shows
    /// `fallbackLabel`. A Mac peer's reported name is the fixed `wireLabel`
    /// and is never shown.
    public static func label(viewerName: String?, platform: String?, reportedName: String?) -> String? {
        PeerConnectionList.machineLabel(viewerName: viewerName, platform: platform, reportedName: reportedName)
    }

    /// A label stored or received before #138 shown as today's wording: the
    /// old fixed "Other Mac" is the neutral fallback; any real name is kept.
    public static func displayLabel(_ stored: String?) -> String {
        guard let stored, !stored.isEmpty, stored != wireLabel else { return fallbackLabel }
        return stored
    }

    /// The shared-usage line for ONE machine (the CLI's `Shared usage:` and
    /// its Settings row). `machine` is that machine's own name as this Mac
    /// shows it (`PeerStateClient.displayLabel`), else the label its usage
    /// was imported under. A first machine's import label is the wire's
    /// fixed "Other Mac" (its document names no machine), so the line must
    /// never print the label raw: it goes through `displayLabel` (#138).
    /// `entries` is the already formatted fact count of a fresh import, nil
    /// when the import found nothing new.
    public static func usageSharedText(machine: String?, entries: String?, time: String) -> String {
        let name = displayLabel(machine)
        if let entries { return "\(name)'s usage added to reports · \(entries) entries · \(time)" }
        return "\(name)'s usage is up to date in reports · checked \(time)"
    }

    /// #222: why a save of a machine's addresses was refused, in Settings
    /// and from the CLI. `name` is the machine already listed, as this Mac
    /// shows it (`PeerStateClient.displayLabel`).
    public static func alreadyListedText(name: String?) -> String {
        "\(displayLabel(name)) is already in the list"
    }

    /// #222: the row's note while a save asks the new address which machine
    /// it is (`PeerAddressSave.check`).
    public static let addressCheckText = "Checking that this machine is not already in the list…"
}
