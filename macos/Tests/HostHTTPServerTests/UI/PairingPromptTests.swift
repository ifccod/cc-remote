import XCTest
@testable import TailRemote

@MainActor
final class PairingPromptTests: XCTestCase {
    func testShortFingerprintGroupsFirstSixteenHexDigits() {
        XCTAssertEqual(PairingPrompt.shortFingerprint("ab:cd:ef:01:23:45:67:89:aa:bb"), "ABCD EF01 2345 6789")
        XCTAssertEqual(PairingPrompt.shortFingerprint("abc12"), "ABC1 2")
        XCTAssertEqual(PairingPrompt.shortFingerprint(""), "")
    }
}
