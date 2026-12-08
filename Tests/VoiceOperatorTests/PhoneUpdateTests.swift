import XCTest
@testable import VoiceOperator

final class PhoneUpdateTests: XCTestCase {
    func testAStagedBuildIsOfferedOnlyToAnotherVersion() {
        let staged = PhoneUpdate.parse(["version": "20261207220000", "device": "ABC", "bundle": "com.x.voiceoperator"])
        XCTAssertNotNil(staged)
        XCTAssertEqual(PhoneUpdate.offer(staged, running: "20261207210000"), staged)
        XCTAssertNil(PhoneUpdate.offer(staged, running: "20261207220000"), "already running it")
        XCTAssertEqual(PhoneUpdate.offer(staged, running: nil), staged, "an app too old to say")
        XCTAssertNil(PhoneUpdate.offer(nil, running: "1"))
    }

    func testAManifestNeedsEverything() {
        XCTAssertNil(PhoneUpdate.parse(["version": "1", "device": "ABC"]))
        XCTAssertNil(PhoneUpdate.parse(["version": "", "device": "ABC", "bundle": "b"]))
    }
}
