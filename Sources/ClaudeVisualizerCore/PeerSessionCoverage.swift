extension PeerState {
    /// Other machines shows coverage alongside the connection status. Only
    /// describe the current scan, using the same titles as the tool sections.
    public func sessionCoverageWarning(freshness: PeerRules.Freshness) -> String? {
        guard freshness == .live, !unreadProviders.isEmpty else { return nil }
        let tools = ProviderOrder.standard.tools.filter { unreadProviders.contains($0.rawValue) }
        let reading = tools.filter { readingProviders.contains($0.rawValue) }
        let failed = tools.filter { !readingProviders.contains($0.rawValue) }
        var messages: [String] = []
        if !reading.isEmpty {
            messages.append(VisualizerLocalization.format("Reading %@ sessions…", reading.map(\.title).joined(separator: ", ")))
        }
        if !failed.isEmpty {
            messages.append(VisualizerLocalization.format("Session data unavailable for %@.", failed.map(\.title).joined(separator: ", ")))
        }
        return messages.isEmpty ? nil : messages.joined(separator: " ")
    }
}
