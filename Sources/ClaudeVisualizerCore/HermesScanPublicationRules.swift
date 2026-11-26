/// Publication policy shared by provider scanners and regression tests.
/// Failed reads reuse a complete already-derived snapshot; callers must not
/// recompute time-sensitive status from stale raw records.
public enum HermesScanPublicationRules {
    public static func completeSnapshot<Value>(fresh: Value?, lastGood: Value?) -> Value? {
        fresh ?? lastGood
    }

    public static func permitsPublication(isCancelled: Bool) -> Bool {
        !isCancelled
    }
}
