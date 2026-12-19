import XCTest
@testable import TailRemote

final class MediaPathStateTests: XCTestCase {
    func testAttemptCoversDirectTimeoutCancellationCredentialFailureAndFallback() {
        var attempt = MediaPathAttempt()
        XCTAssertEqual(attempt.state, .tailscaleSignaling)
        attempt.beginDirect(); XCTAssertEqual(attempt.state, .directProbing)
        attempt.timeout(); XCTAssertEqual(attempt.state, .directTimeout)
        attempt.fallbackToTailscale(); XCTAssertEqual(attempt.state, .tailscaleFallback)
        attempt.beginDirect(); attempt.cancelled(); XCTAssertEqual(attempt.state, .directCancelled)
        attempt.beginDirect(); attempt.credentialsInvalid(); XCTAssertEqual(attempt.state, .directCredentialsInvalid)
    }

    func testSessionStateDoesNotInferPublicDirectFromSignalingAddress() {
        XCTAssertEqual(MediaPathState.sessionState(direct: false, networkPath: nil), .tailscaleSignaling)
        XCTAssertEqual(MediaPathState.sessionState(direct: false, networkPath: "direct"), .directConnected)
        XCTAssertEqual(MediaPathState.sessionState(direct: false, networkPath: "relay:derp12"), .tailscaleFallback)
        XCTAssertEqual(MediaPathState.sessionState(direct: true, networkPath: nil), .directConnected)
    }
}

