import ClaudeVisualizerCore
import Foundation

/// #139: why one of the collector's Other machines networks is closed, in words a
/// person can act on. A network that needs a key and has none can be opened
/// two ways, and the collector names both: create a key, or turn off that
/// network's key requirement (the owner's choice; reads stay read-only).
public enum CollectorClosedWords {
    /// `create a key first, or turn off "Require approved device/key on LAN"
    /// (visualizer network other-machines lan-require-key off)`; as a sentence
    /// (capital first letter, full stop) for a warning.
    public static func noKey(network: String, sentence: Bool = false) -> String {
        let setting = network == "lan" ? "lan-require-key" : "tailscale-require-key"
        let title = SettingsCatalog.spec("network.other-mac." + setting)?.title
            ?? (network == "lan" ? "Require approved device/key on LAN" : "Require approved device/key on Tailscale")
        let words = "create a key first, or turn off \"\(title)\" (visualizer network other-machines \(setting) off)"
        return sentence ? "C" + String(words.dropFirst()) + "." : words
    }

    /// One closed network's reason, as `doctor` prints it.
    public static func reason(_ code: String?, network: String) -> String {
        let code = code ?? ListenerClosedReason.listenerOff.rawValue
        return code == ListenerClosedReason.noKey.rawValue ? noKey(network: network) : VisualizerCLIRender.closedReason(code)
    }
}
