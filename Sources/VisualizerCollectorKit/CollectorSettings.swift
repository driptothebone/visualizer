import ClaudeVisualizerCore
import Foundation

/// The collector's own sharing settings, kept in the data folder as
/// `collector-settings.json` (0600, written atomically) so a restart keeps
/// what the owner chose. They are the Mac's Other Mac settings, under the
/// same ids, so the existing commands change them over the control socket:
///
///     visualizer network other-mac tailscale on      # network.other-mac.share-tailscale
///     visualizer network other-mac lan on            # network.other-mac.share-lan
///     visualizer network other-mac tailscale-require-key on|off
///     visualizer network other-mac lan-require-key on|off
///
/// Exposure: a fresh folder has Tailscale and LAN both OFF, so nothing but
/// loopback is bound. Each network is enabled on its own; enabling one never
/// enables the other.
///
/// Key policy (plan decision 4): once a network is enabled it needs a
/// peer-scoped key from day one. The `…-require-key` switches start ON and
/// apply only to an enabled network; with zero keys an enabled, key-required
/// network stays closed (`no_key`). Turning one off is an explicit owner
/// choice for that network alone.
///
/// Names: two separate switches, both off on a fresh folder. Session names
/// (`network.other-mac.share-session-names`) label the live rows; profile
/// and project names (`peer.share-names`) label the usage the Mac counts.
/// Neither opens a network or changes a key requirement.
public struct CollectorSettings: Equatable, Sendable {
    public var shareLAN = false
    public var shareTailscale = false
    public var requireKeyOnLAN = true
    public var requireKeyOnTailscale = true
    /// "Require a key from this machine too" (loopback).
    public var requireKeyOnThisMachine = false
    /// Privacy-filtered session labels on the wire; off sends generic ones.
    public var shareSessionNames = false
    /// Validated profile and project names in the usage this collector
    /// publishes (`peer-usage.bin`); off sends only pseudonyms, as a fresh
    /// Mac does. The Mac's own `peer.share-names`, under the same id. It is
    /// a usage setting: it opens no network and changes no key requirement.
    public var shareUsageNames = false

    public init() {}

    /// The setting ids the collector holds, in `settings list` order. Every
    /// other id answers `unavailable_on_linux_collector`.
    public static let ids = [
        "network.other-mac.share-lan",
        "network.other-mac.share-tailscale",
        "network.other-mac.lan-require-key",
        "network.other-mac.tailscale-require-key",
        "network.require-key-on-this-mac",
        "network.other-mac.share-session-names",
        "peer.share-names",
    ]

    /// The catalogue's spec, with the collector's own default (the two
    /// require-key switches start on here; the Mac's start off).
    public static func spec(_ id: String) -> SettingSpec? {
        guard ids.contains(id), let spec = SettingsCatalog.spec(id) else { return nil }
        return SettingSpec(spec.id, page: spec.page, spec.title, spec.description, spec.kind,
                           default: .bool(CollectorSettings().flag(id) ?? false))
    }

    public func flag(_ id: String) -> Bool? {
        switch id {
        case "network.other-mac.share-lan": shareLAN
        case "network.other-mac.share-tailscale": shareTailscale
        case "network.other-mac.lan-require-key": requireKeyOnLAN
        case "network.other-mac.tailscale-require-key": requireKeyOnTailscale
        case "network.require-key-on-this-mac": requireKeyOnThisMachine
        case "network.other-mac.share-session-names": shareSessionNames
        case "peer.share-names": shareUsageNames
        default: nil
        }
    }

    /// Sets one held flag; false for an id the collector does not hold.
    @discardableResult
    public mutating func set(_ id: String, _ on: Bool) -> Bool {
        switch id {
        case "network.other-mac.share-lan": shareLAN = on
        case "network.other-mac.share-tailscale": shareTailscale = on
        case "network.other-mac.lan-require-key": requireKeyOnLAN = on
        case "network.other-mac.tailscale-require-key": requireKeyOnTailscale = on
        case "network.require-key-on-this-mac": requireKeyOnThisMachine = on
        case "network.other-mac.share-session-names": shareSessionNames = on
        case "peer.share-names": shareUsageNames = on
        default: return false
        }
        return true
    }

    /// What the Other Mac listener binds and requires.
    public var peerNetwork: PeerNetworkSettings {
        PeerNetworkSettings(lan: shareLAN, tailscale: shareTailscale,
                            requireKeyOnLAN: requireKeyOnLAN, requireKeyOnTailscale: requireKeyOnTailscale)
    }

    // MARK: - File

    private enum Key: String, CodingKey {
        case shareLAN, shareTailscale, requireKeyOnLAN, requireKeyOnTailscale, requireKeyOnThisMachine, shareSessionNames, shareUsageNames
    }

    /// The file's bytes: one JSON object, sorted keys, every field written.
    public func encoded() -> Data {
        let object: [String: Bool] = [
            Key.shareLAN.rawValue: shareLAN, Key.shareTailscale.rawValue: shareTailscale,
            Key.requireKeyOnLAN.rawValue: requireKeyOnLAN, Key.requireKeyOnTailscale.rawValue: requireKeyOnTailscale,
            Key.requireKeyOnThisMachine.rawValue: requireKeyOnThisMachine,
            Key.shareSessionNames.rawValue: shareSessionNames,
            Key.shareUsageNames.rawValue: shareUsageNames,
        ]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    /// Reads the file. A missing file is a fresh install. A file that cannot
    /// be read or is not the expected shape gives the closed defaults (no
    /// network shared, keys required) and says why, never a guess.
    public static func load(from url: URL) -> (settings: CollectorSettings, problem: String?) {
        guard FileManager.default.fileExists(atPath: url.path) else { return (CollectorSettings(), nil) }
        guard let data = try? Data(contentsOf: url), data.count <= 64 * 1024,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (CollectorSettings(), "the settings file could not be read; every network stays off until set again")
        }
        var settings = CollectorSettings()
        // A missing field keeps its (closed) default; a field of the wrong
        // type makes the whole file unreadable rather than half-applied.
        func read(_ key: Key, _ apply: (Bool) -> Void) -> Bool {
            guard let value = object[key.rawValue] else { return true }
            guard let flag = value as? Bool, isJSONBoolean(value) else { return false }
            apply(flag)
            return true
        }
        let readable = read(.shareLAN) { settings.shareLAN = $0 }
            && read(.shareTailscale) { settings.shareTailscale = $0 }
            && read(.requireKeyOnLAN) { settings.requireKeyOnLAN = $0 }
            && read(.requireKeyOnTailscale) { settings.requireKeyOnTailscale = $0 }
            && read(.requireKeyOnThisMachine) { settings.requireKeyOnThisMachine = $0 }
            && read(.shareSessionNames) { settings.shareSessionNames = $0 }
            && read(.shareUsageNames) { settings.shareUsageNames = $0 }
        guard readable else {
            return (CollectorSettings(), "the settings file could not be read; every network stays off until set again")
        }
        return (settings, nil)
    }

    /// Writes the file atomically, owner-only, in the private data folder.
    public func save(to url: URL) throws {
        try SecureAtomicFileWriter.write(encoded(), to: url)
    }

    /// `true` and `1` both bridge to Bool; only a JSON boolean counts.
    private static func isJSONBoolean(_ value: Any) -> Bool {
        ObjectIdentifier(type(of: value as AnyObject)) == ObjectIdentifier(type(of: NSNumber(value: true)))
    }
}
