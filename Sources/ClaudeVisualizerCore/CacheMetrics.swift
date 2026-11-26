import Foundation

public enum CacheMetrics {
    /// Fraction of all provider input that was served from a read cache.
    /// Claude reports uncached, cache-write, and cache-read tokens separately;
    /// Codex reports cached input as a subset of total input.
    public static func readShare(
        uncachedInput: Int,
        cacheCreation: Int,
        cacheRead: Int
    ) -> Double? {
        let total = max(uncachedInput, 0) + max(cacheCreation, 0) + max(cacheRead, 0)
        guard total > 0 else { return nil }
        return Double(max(cacheRead, 0)) / Double(total)
    }

    public static func cachedInputShare(totalInput: Int, cachedInput: Int) -> Double? {
        guard totalInput > 0 else { return nil }
        return Double(max(min(cachedInput, totalInput), 0)) / Double(totalInput)
    }
}
