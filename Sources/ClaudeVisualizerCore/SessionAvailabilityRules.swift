/// Pure formatting for availability counts. Both numbers are based only on
/// authoritatively OBSERVED states: a row whose status is unknown or dead is
/// counted as neither ready nor working, and never becomes ready by
/// subtraction from a total.
public enum SessionAvailabilityRules {
    /// The dashboard header line: "3 ready · 2 working". Only live, observed
    /// sessions are counted, so a retained-dead or unreported row cannot inflate
    /// either number.
    public static func globalSummary(ready: Int, working: Int) -> String {
        summary(ready: ready, working: working, emptyText: VisualizerLocalization.text("No live sessions"))
    }

    /// A provider section's collapsed summary, same vocabulary as the header.
    /// A provider with a footprint on this machine but nothing live reads
    /// "No activity" rather than an opaque "0/0".
    public static func providerSummary(ready: Int, working: Int) -> String {
        summary(ready: ready, working: working, emptyText: VisualizerLocalization.text("No activity"))
    }

    private static func summary(ready: Int, working: Int, emptyText: String) -> String {
        let safeReady = max(0, ready)
        let safeWorking = max(0, working)
        switch (safeReady, safeWorking) {
        case (0, 0): return emptyText
        case (_, 0): return VisualizerLocalization.format("%@ ready", VisualizerLocalization.argument(safeReady))
        case (0, _): return VisualizerLocalization.format("%@ working", VisualizerLocalization.argument(safeWorking))
        default: return VisualizerLocalization.format("%@ ready · %@ working", VisualizerLocalization.argument(safeReady), VisualizerLocalization.argument(safeWorking))
        }
    }
}
