import XCTest
@testable import VoiceOperator

final class PhoneVolumeTests: XCTestCase {
    private func r(_ s: String) -> PhoneVolume.Request? { PhoneVolume.request(s) }

    func testAskingTheVolume() {
        XCTAssertEqual(r("Volume."), .query)
        XCTAssertEqual(r("What's the volume?"), .query)
        XCTAssertEqual(r("What is the phone's volume at"), .query)
    }

    func testUpAndDown() {
        XCTAssertEqual(r("Volume up."), .by(10))
        XCTAssertEqual(r("Turn the volume up."), .by(10))
        XCTAssertEqual(r("Turn the volume down, please."), .by(-10))
        XCTAssertEqual(r("Lower the volume"), .by(-10))
        XCTAssertEqual(r("Louder."), .by(10))
        XCTAssertEqual(r("Turn it down a bit."), .by(-10))
        XCTAssertEqual(r("Quieter"), .by(-10))
        XCTAssertEqual(r("Turn the volume up 20%."), .by(20))
        XCTAssertEqual(r("Turn it down twenty percent"), .by(-20))
    }

    func testToAPercentage() {
        XCTAssertEqual(r("Volume 40%."), .to(40))
        XCTAssertEqual(r("Set the volume to 40 percent."), .to(40))
        XCTAssertEqual(r("Set volume to forty-five percent"), .to(45))
        XCTAssertEqual(r("Turn the volume up to 80."), .to(80))
        XCTAssertEqual(r("Turn the volume down to 30%."), .to(30))
        XCTAssertEqual(r("Max volume."), .to(100))
        XCTAssertEqual(r("Volume a hundred percent"), .to(100))
        XCTAssertEqual(r("Half volume"), .to(50))
        XCTAssertEqual(r("Volume zero"), .to(0))
        XCTAssertEqual(r("Volume one percent"), .to(1))
    }

    func testNotAboutTheVolume() {
        XCTAssertNil(r("Who's here?"))
        XCTAssertNil(r("Turn it up a notch on the heater"))
        XCTAssertNil(r("power"))
        XCTAssertNil(r("How loud is the music in here"))
    }

    func testTargets() {
        XCTAssertNil(PhoneVolume.target(.query, from: 40))
        XCTAssertEqual(PhoneVolume.target(.by(10), from: 95), 100)
        XCTAssertEqual(PhoneVolume.target(.by(-10), from: 40), 30)
        XCTAssertEqual(PhoneVolume.target(.by(-10), from: 12), 5, "down keeps the answer audible")
        XCTAssertEqual(PhoneVolume.target(.by(-10), from: 3), 3, "already below the floor: left there")
        XCTAssertEqual(PhoneVolume.target(.to(0), from: 40), 0, "asked outright: allowed")
        XCTAssertEqual(PhoneVolume.target(.to(150), from: 40), 100)
    }
}
