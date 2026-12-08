import XCTest
@testable import VoiceOperator

final class PlaceholderTests: XCTestCase {
    func testStatusTint() {
        XCTAssertEqual(OperatorStatus.listening.tint, .systemOrange, "macOS's recording orange")
        XCTAssertEqual(OperatorStatus.speaking.tint, .systemGreen)
        XCTAssertNil(OperatorStatus.idle.tint)
    }
}
