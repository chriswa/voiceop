import XCTest
@testable import VoiceOperator

final class PhoneEventLogTests: XCTestCase {
    func testEachEventALineWithTheDevice() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("phone-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        PhoneEventLog.append(device: "iPhone", ["t": "2026-12-10T16:00:00.000Z", "kind": "launch", "detail": ["paired": true]], to: url)
        PhoneEventLog.append(device: "iPhone", ["t": "2026-12-10T16:00:01.000Z", "kind": "screen-locked", "detail": [:]], to: url)
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        let first = try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as! [String: Any]
        XCTAssertEqual(first["device"] as? String, "iPhone")
        XCTAssertEqual(first["kind"] as? String, "launch")
        XCTAssertNotNil(first["received"])
    }
}
