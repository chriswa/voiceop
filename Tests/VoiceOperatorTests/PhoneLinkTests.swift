import XCTest
@testable import VoiceOperator

final class PhoneLinkTests: XCTestCase {
    func testOnlyTailscalesRangeCounts() {
        XCTAssertTrue(PhoneLink.isTailscale([100, 64, 0, 1]))
        XCTAssertTrue(PhoneLink.isTailscale([100, 127, 255, 254]))
        XCTAssertFalse(PhoneLink.isTailscale([100, 63, 0, 1]))
        XCTAssertFalse(PhoneLink.isTailscale([100, 128, 0, 1]))
        XCTAssertFalse(PhoneLink.isTailscale([192, 168, 1, 10]))
        XCTAssertFalse(PhoneLink.isTailscale([100, 64, 0]))
    }

    func testTheTokenMustMatchExactly() {
        let token = String(repeating: "ab", count: 32)
        XCTAssertTrue(PhoneLink.matches(token, token: token))
        XCTAssertFalse(PhoneLink.matches(String(token.dropLast()) + "c", token: token))
        XCTAssertFalse(PhoneLink.matches(String(token.dropLast()), token: token))
        XCTAssertFalse(PhoneLink.matches("", token: ""))
    }

    func testThePairingLinkCarriesWhereAndTheToken() throws {
        let url = try XCTUnwrap(PhoneLink.pairingURL(host: "100.101.102.103", token: "t0ken", name: "Chris's Mac"))
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(url.scheme, "voiceoperator")
        XCTAssertEqual(url.host, "pair")
        XCTAssertEqual(items.first { $0.name == "host" }?.value, "100.101.102.103")
        XCTAssertEqual(items.first { $0.name == "port" }?.value, String(PhoneLink.port))
        XCTAssertEqual(items.first { $0.name == "token" }?.value, "t0ken")
        XCTAssertEqual(items.first { $0.name == "name" }?.value, "Chris's Mac")
    }
}

final class UserWhereaboutsTests: XCTestCase {
    func testSpeechGoesToThePhoneOnlyWhileTheUserIsThereAndItsSpeakerIsUp() {
        let w = UserWhereabouts()
        w.log = { _ in }
        XCTAssertEqual(w.speechTarget, .mac)
        w.here(.phone("iPhone"), why: "test")
        XCTAssertEqual(w.speechTarget, .mac, "no speaker connected yet")
        w.phoneSpeakerConnected("iPhone")
        XCTAssertEqual(w.speechTarget, .phone("iPhone"))
        w.here(.mac, why: "a Fn dictation")
        XCTAssertEqual(w.speechTarget, .mac)
        w.here(.phone("iPhone"), why: "test")
        w.phoneSpeakerConnected(nil)
        XCTAssertEqual(w.speechTarget, .mac, "the speaker went")
    }

    func testAConsumerNamesTheDevice() {
        XCTAssertEqual(UserWhereabouts.parse("mac", phoneSpeaker: nil), .mac)
        XCTAssertEqual(UserWhereabouts.parse("phone", phoneSpeaker: "iPhone"), .phone("iPhone"))
        XCTAssertNil(UserWhereabouts.parse("ipad", phoneSpeaker: nil))
    }
}

final class OperatorDictateTests: XCTestCase {
    func testDictateKeepsTheRest() {
        XCTAssertEqual(HandsFreePhrases.dictated("dictate see you at six"), "See you at six")
        XCTAssertEqual(HandsFreePhrases.dictated("Dictate, iPhone is charging."), "iPhone is charging.")
        XCTAssertEqual(HandsFreePhrases.dictated("Okay, dictate see you at six"), "See you at six")
        XCTAssertEqual(HandsFreePhrases.dictated("dictate"), "")
        XCTAssertNil(HandsFreePhrases.dictated("what's dictated here?"))
        XCTAssertNil(HandsFreePhrases.dictated("who's here?"))
    }

    func testTheGuideListsTheLockAndDictate() {
        let said = HandsFreePhrases.spokenGuide.compactMap { $0["say"] }
        XCTAssertTrue(said.contains { $0.hasPrefix("Operator, lock") })
        XCTAssertTrue(said.contains("Operator, call …"))
        XCTAssertTrue(said.contains("Operator, dictate …"))
        XCTAssertTrue(HandsFreePhrases.spokenGuide.allSatisfy { ["control", "operator"].contains($0["group"] ?? "") })
    }
}
