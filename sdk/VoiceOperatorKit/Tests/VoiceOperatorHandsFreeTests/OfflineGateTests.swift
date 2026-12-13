import Foundation
import XCTest
@testable import VoiceOperatorHandsFree

final class OfflineGateTests: XCTestCase {
    /// 100 ms of a constant level: `v` 0 is silence, 3000 speech (about -21 dBFS), 30 a quiet room.
    private func chunk(_ v: Int16) -> Data {
        var d = Data(capacity: 3200)
        for i in 0..<1600 { var s = (i % 2 == 0 ? v : -v).littleEndian; withUnsafeBytes(of: &s) { d.append(contentsOf: $0) } }
        return d
    }

    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    /// Runs `seconds` of chunks of `v`, from `from`, with the Mac last heard at `contact`; the verdicts.
    private func run(_ gate: inout OfflineGate, _ v: Int16, from: Double, seconds: Double, contact: Double?) -> [OfflineGate.Verdict] {
        stride(from: from, to: from + seconds, by: 0.1).map {
            gate.admit(chunk(v), now: t0.addingTimeInterval($0), lastContact: contact.map { t0.addingTimeInterval($0) })
        }
    }

    func testLevels() {
        XCTAssertEqual(OfflineGate.levelDb(chunk(0)), -120)
        XCTAssertEqual(OfflineGate.levelDb(chunk(3277)), -20, accuracy: 0.1)
    }

    func testEverythingIsKeptWhileTheMacAnswers() {
        var g = OfflineGate()
        let verdicts = run(&g, 30, from: 0, seconds: 2, contact: 0) + run(&g, 3000, from: 2, seconds: 2, contact: 3)
        XCTAssertTrue(verdicts.allSatisfy { $0 == .keep })
    }

    func testAPhraseTheLinkDroppedUnderIsKeptToItsEndHowLongEver() {
        var g = OfflineGate()
        _ = run(&g, 30, from: 0, seconds: 2, contact: 0)
        // Talking from 2 s; the Mac last heard at 2 s; still talking at 40 s, with short breaths.
        var v = run(&g, 3000, from: 2, seconds: 20, contact: 2)
        v += run(&g, 30, from: 22, seconds: 1.5, contact: 2)
        v += run(&g, 3000, from: 23.5, seconds: 20, contact: 2)
        XCTAssertTrue(v.allSatisfy { $0 == .keep })
        // It ends (3 s quiet), and the next phrase, the Mac gone 45 s, is not taken: for the alarm.
        _ = run(&g, 30, from: 43.5, seconds: 3.5, contact: 2)
        let next = run(&g, 3000, from: 47, seconds: 6, contact: 2)
        XCTAssertTrue(next.allSatisfy { $0 == .drop(unkept: true) })
    }

    func testAPhraseStartedWithinTenSecondsIsKept() {
        var g = OfflineGate()
        _ = run(&g, 30, from: 0, seconds: 8, contact: 0)
        // Starts 8 s after the Mac was last heard, and runs on to 30 s.
        XCTAssertTrue(run(&g, 3000, from: 8, seconds: 22, contact: 0).allSatisfy { $0 == .keep })
    }

    func testQuietWhileGoneIsDroppedWithoutAnAlarm() {
        var g = OfflineGate()
        _ = run(&g, 30, from: 0, seconds: 2, contact: 0)
        XCTAssertTrue(run(&g, 30, from: 11, seconds: 10, contact: 0).allSatisfy { $0 == .drop(unkept: false) })
    }

    func testBackInReachEverythingIsKeptAgain() {
        var g = OfflineGate()
        _ = run(&g, 30, from: 0, seconds: 2, contact: 0)
        XCTAssertEqual(run(&g, 3000, from: 20, seconds: 1, contact: 0).first, .drop(unkept: true))
        XCTAssertTrue(run(&g, 3000, from: 21, seconds: 2, contact: 21).allSatisfy { $0 == .keep })
    }

    func testTheAlarmAtOnceThenEveryFiveSeconds() {
        var p = AlarmPacer()
        let sounded = stride(from: 0.0, to: 12, by: 0.1).filter { p.sound(now: t0.addingTimeInterval($0)) }
        XCTAssertEqual(sounded.count, 3, "at 0, 5 and 10 s")
    }
}
