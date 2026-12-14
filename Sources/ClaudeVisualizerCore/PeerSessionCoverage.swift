extension PeerState {
    /// Other machines shows coverage alongside the connection status. Only
    /// describe the current scan, using the same titles as the tool sections.
    public func sessionCoverageWarning(freshness: PeerRules.Freshness) -> String? {
        guard freshness == .live, !unreadProviders.isEmpty else { return nil }
        let tools = ProviderOrder.standard.tools.filter { unreadProviders.contains($0.rawValue) }
        guard !tools.isEmpty else { return nil }
        return VisualizerLocalization.format("Session data unavailable for %@.", tools.map(\.title).joined(separator: ", "))
    }
}
