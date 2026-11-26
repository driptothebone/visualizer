import XCTest
import VisualizerTestSupport

extension XCTestCase {
    /// A fresh `UserDefaults` suite for this test, kept in its own temporary
    /// folder (never `~/Library/Preferences`) and deleted in a teardown block
    /// when the test ends, pass or fail (#93). Call it once per fixture; each
    /// call returns a new, empty suite.
    func isolatedDefaults(_ label: String) -> UserDefaults {
        let scratch = IsolatedDefaults(label)
        addTeardownBlock { scratch.remove() }
        return scratch.defaults
    }
}

final class IsolatedDefaultsXCTestTests: XCTestCase {
    private var created: [String] = []

    func testEachCallIsAFreshSuiteInTheTemporaryFolder() {
        let first = isolatedDefaults("xctest-self-check")
        first.set(true, forKey: "isolatedDefaultsCheck")
        let second = isolatedDefaults("xctest-self-check")
        XCTAssertNil(second.object(forKey: "isolatedDefaultsCheck"), "two calls never share values")
        XCTAssertTrue(first.bool(forKey: "isolatedDefaultsCheck"))
        created = leftovers()
        XCTAssertEqual(created.count, 2, "both suites live in their own temporary folders")
    }

    override func tearDown() {
        // Teardown blocks run before tearDown(), so the folders are gone here.
        if !created.isEmpty {
            XCTAssertTrue(leftovers().isEmpty, "the teardown block deletes every suite folder")
        }
        super.tearDown()
    }

    private func leftovers() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []
        return names.filter { $0.hasPrefix(IsolatedDefaults.folderPrefix + "xctest-self-check-") }
    }
}
