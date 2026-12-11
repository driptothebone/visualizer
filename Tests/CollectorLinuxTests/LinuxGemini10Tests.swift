@testable import ClaudeVisualizerCore
import Foundation
@testable import VisualizerCollectorKit
import XCTest

/// Issue #10: the Linux collector keeps every Google price row. The portable
/// price, id and route checks are in `Gemini10PriceListTests`, which the macOS
/// PR workflow runs.
final class LinuxGemini10Tests: XCTestCase {
    func testCollectorStrictPricingKeepsEveryGoogleRow() {
        let mac = PricingProvenance.current.rows.filter { $0.provider == "google" }
        let linux = CollectorUsageLedger.strictPricing.rows.filter { $0.provider == "google" }
        XCTAssertEqual(mac.count, 9)
        XCTAssertEqual(linux.map(\.entryID), mac.map(\.entryID), "Google has no catch-all row to strip")
        XCTAssertFalse(mac.contains { $0.entryID == PricingProvenance.fallbackEntryID(provider: "google") })
    }
}
