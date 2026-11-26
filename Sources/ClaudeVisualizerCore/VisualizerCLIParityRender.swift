import Foundation

// #192 parity: the words for the machine, saved-key, Appearance Reset and model
// commands, and (#200) Open in browser. The result types are in
// VisualizerCLIResults.swift.

// MARK: - Words

extension VisualizerCLIRender {
    static func peerMachines(_ result: PeerMachinesResult) -> String {
        var lines: [String] = []
        if let id = result.machine, !result.machines.contains(where: { $0.id == id }) {
            lines.append("Removed \(id). It is no longer viewed; its addresses and saved key are forgotten.")
        } else if result.machine != nil {
            lines.append(result.changed ? "Saved." : "Nothing changed.")
        }
        let rows = result.machines.map { machine -> [String] in
            [machine.id, machine.name, machine.enabled ? "on" : "off", machine.lanAddress.isEmpty ? "—" : machine.lanAddress,
             machine.tailscaleAddress.isEmpty ? "—" : machine.tailscaleAddress,
             machine.keyStored ? "saved (\(machine.keyStatus))" : "none", machine.connection ?? "—"]
        }
        lines.append(table(["ID", "NAME", "VIEWING", "LAN IP", "TAILSCALE IP", "KEY", "CONNECTION"], rows))
        return lines.joined(separator: "\n")
    }

    static func peerKeyRetry(_ result: PeerKeyRetryResult) -> String {
        let who = result.machine.map { "the saved key for machine \($0)" } ?? "the saved key for the first machine"
        if !result.stored { return "No saved key for \(result.machine.map { "machine \($0)" } ?? "the first machine") to read." }
        if result.ready { return "Read \(who) from the Keychain. It is ready." }
        let why: String
        switch result.readStatus {
        case "approval_needed": why = "the Keychain still needs your approval: open Keychain Access, allow visualizer for that item, then retry"
        default: why = result.problem ?? "it could not be read"
        }
        return "Could not read \(who): \(why)."
    }

    static func displayReset(_ result: DisplayResetResult) -> String {
        result.changed ? "Appearance put back to its defaults (limit bars, section order and visibility, provider limit switches)."
                       : "Appearance was already at its defaults."
    }

    static func dashboardOpen(_ result: DashboardOpenResult) -> String {
        result.opened ? "Opened the web dashboard (\(result.url)) in your default browser."
                      : "The web dashboard (\(result.url)) was not opened."
    }

    static func modelNames(_ rows: [SelfHostedModelRow]) -> String {
        guard !rows.isEmpty else { return "No models from your own servers yet." }
        return table(["SERVER", "MODEL", "NAME", "PRICES (IN/OUT/CACHE READ/CACHE WRITE)", "TOKENS"], rows.map { row in
            let prices: String
            switch row.priceSource {
            case "catalogue": prices = "published price"
            case "user": prices = row.prices.map { $0.isEmpty ? "—" : $0 }.joined(separator: " / ")
            default: prices = "no price"
            }
            return [row.host, row.model, row.name ?? "—", prices, row.tokens.map { "\($0)" } ?? "—"]
        })
    }

    static func modelNameChange(_ result: ModelNameChangeResult) -> String {
        if let row = result.model {
            let name = row.name ?? result.modelID
            let prices = row.priceSource == "catalogue" ? "its published price" : row.priceSource == "user" ? "your prices" : "no price (tokens still count)"
            return "\(result.host) · \(result.modelID) is named \"\(name)\" with \(prices)" + (result.changed ? "." : " (already set).")
        }
        return result.changed ? "Removed the name and prices for \(result.modelID) on \(result.host)." : "\(result.modelID) on \(result.host) had no name or prices."
    }
}
