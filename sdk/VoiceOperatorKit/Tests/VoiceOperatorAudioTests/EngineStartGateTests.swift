import XCTest
@testable import VoiceOperatorAudio

final class EngineStartGateTests: XCTestCase {
    func testACallHoldsEveryStart() {
        XCTAssertEqual(EngineStartGate.wait(callInProgress: true, pageMicrophoneOpen: false), .call)
        XCTAssertEqual(EngineStartGate.wait(callInProgress: true, pageMicrophoneOpen: true), .call)
        XCTAssertEqual(EngineStartGate.wait(callInProgress: false, pageMicrophoneOpen: true), .pageMicrophone)
        XCTAssertNil(EngineStartGate.wait(callInProgress: false, pageMicrophoneOpen: false))
    }

    func testAnInputWithNoChannelsIsNotTapped() {
        XCTAssertTrue(EngineStartGate.tappable(sampleRate: 24_000, channels: 1))
        XCTAssertFalse(EngineStartGate.tappable(sampleRate: 24_000, channels: 0))
        XCTAssertFalse(EngineStartGate.tappable(sampleRate: 0, channels: 1))
    }

    func testTheEngineComesBackWhenTheLastCallEnds() {
        XCTAssertTrue(EngineStartGate.restartAfterCalls(anyInProgress: false, wanted: true, running: false))
        // Another call still going (call waiting, a swap): not yet.
        XCTAssertFalse(EngineStartGate.restartAfterCalls(anyInProgress: true, wanted: true, running: false))
        // Hands-free was off before the call, or the engine is already up.
        XCTAssertFalse(EngineStartGate.restartAfterCalls(anyInProgress: false, wanted: false, running: false))
        XCTAssertFalse(EngineStartGate.restartAfterCalls(anyInProgress: false, wanted: true, running: true))
    }
}
