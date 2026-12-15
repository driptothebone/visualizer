import XCTest
import ClaudeVisualizerCore
@testable import ClaudeVisualizer

final class MacProviderDirectoryTests: XCTestCase {
    @MainActor
    func testOnlyRecordedBackendsReachTheDirectory() {
        var session = goldenNativeSession(PeerSession(id: "private", displayName: "private"))
        session.runtimeModel = "openai/private"
        session.runtimeRoute = "private"
        session.runtimeProvider = "openrouter"
        session.runtimeProviderIsConfiguredOnly = true
        XCTAssertEqual(AppControlHost.directoryObservation(session)?.backend, .unknown)
        session.runtimeProviderIsConfiguredOnly = false
        XCTAssertEqual(AppControlHost.directoryObservation(session)?.backend, .openrouter)
        session.runtimeProvider = "private"
        XCTAssertEqual(AppControlHost.directoryObservation(session)?.backend, .unknown)
        session.isAlive = false
        XCTAssertNil(AppControlHost.directoryObservation(session))
    }

    @MainActor
    func testUnknownNousSignInStaysUnknown() {
        XCTAssertEqual(AppControlHost.nousState(nil), .unknown)
        XCTAssertEqual(AppControlHost.nousState(.unknown), .unknown)
        XCTAssertEqual(AppControlHost.nousState(.signedOut), .signedOut)
        XCTAssertEqual(AppControlHost.nousState(.signedIn), .signedIn)
        XCTAssertEqual(AppControlHost.nousState(.expired), .expired)
    }
}
