import XCTest
@testable import VoiceOperator

final class DeviceBatteryTests: XCTestCase {
    private let phone = DeviceBattery.Phone(percent: 67, charging: false, at: Date())

    func testTheReportSaysThePhoneTheAirPodsAndTheCase() {
        XCTAssertEqual(DeviceBattery.report(phone: phone, airPods: .init(left: 40, right: 37, case: 17)),
                       "Phone is 67%. AirPods are 37%. Case is 17%.", "within ten points: both, at the lower")
        XCTAssertEqual(DeviceBattery.report(phone: phone, airPods: .init(left: 80, right: 37, case: nil)),
                       "Phone is 67%. Left AirPod is 80%, right AirPod is 37%.")
        XCTAssertEqual(DeviceBattery.report(phone: .init(percent: 12, charging: true, at: Date()), airPods: .init(left: nil, right: 50, case: nil)),
                       "Phone is 12%. AirPod is 50%.", "charging or not is not said")
        XCTAssertEqual(DeviceBattery.report(phone: nil, airPods: nil),
                       "I don't know the phone's battery. I can't see the AirPods.")
    }

    func testTheAirPodsComeFromSystemProfiler() throws {
        let json = """
        {"SPBluetoothDataType":[{"device_not_connected":[{"Magic Mouse":{"device_batteryLevelMain":"80%"}},
          {"chriswa’s AirPods":{"device_batteryLevelCase":"100%","device_batteryLevelLeft":"59%","device_batteryLevelRight":"54%"}}]}]}
        """
        XCTAssertEqual(DeviceBattery.airPods(fromProfiler: Data(json.utf8)), .init(left: 59, right: 54, case: 100))
        XCTAssertNil(DeviceBattery.airPods(fromProfiler: Data(#"{"SPBluetoothDataType":[{}]}"#.utf8)))
    }

    func testAirPodsOnThePhoneAreSaidToBeThere() {
        // December 8: listed, no levels — they were in the user's ears, on the phone.
        let json = #"{"SPBluetoothDataType":[{"device_not_connected":[{"chriswa’s AirPods":{"device_address":"14:7A"}}]}]}"#
        let found = DeviceBattery.airPods(fromProfiler: Data(json.utf8))
        XCTAssertEqual(found?.elsewhere, true)
        XCTAssertEqual(DeviceBattery.report(phone: phone, airPods: found),
                       "Phone is 67%. Your AirPods are on the phone, and the phone doesn't let apps read their battery.")
    }

    func testAskedOutrightNeedsNoModel() {
        for said in ["power", "Power.", "battery", "Batteries?", "okay, battery level"] {
            XCTAssertTrue(DeviceBattery.isAsked(said), said)
        }
        for said in ["is my phone charged?", "power down the server", "what's the battery on Earwig"] {
            XCTAssertFalse(DeviceBattery.isAsked(said), said)
        }
    }
}
