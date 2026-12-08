import XCTest
import VoiceOperatorObjC

final class CatchExceptionTests: XCTestCase {
    func testAnExceptionBecomesAnError() {
        var error: NSError?
        let ok = VOCatchException({
            NSException(name: .invalidArgumentException, reason: "required condition is false: format matches", userInfo: nil).raise()
        }, &error)
        XCTAssertFalse(ok)
        XCTAssertEqual(error?.domain, "VOObjCException")
        XCTAssertTrue(error?.localizedDescription.contains("required condition is false") == true)
    }

    func testABlockThatDoesNotRaiseRunsOnce() {
        var runs = 0
        var error: NSError?
        XCTAssertTrue(VOCatchException({ runs += 1 }, &error))
        XCTAssertEqual(runs, 1)
        XCTAssertNil(error)
    }
}
