import XCTest
@testable import Eponym

@MainActor
final class ProTests: XCTestCase {
    func testPeopleFromBeforePlansKeepEverything() {
        for old in ["1.0", "2.0.1", "2.1.0", "7", "202611010213"] { XCTAssertTrue(ProPlan.app.hadItBefore(old), old) }
        for new in ["2.2.0", "2.10.0", "202612181600", "202701010000"] { XCTAssertFalse(ProPlan.app.hadItBefore(new), new) }
    }

    func testTenWordsAreFree() {
        XCTAssertTrue(ProLimit.canSave(count: 9, isPro: false))
        XCTAssertFalse(ProLimit.canSave(count: 10, isPro: false))
        XCTAssertTrue(ProLimit.canSave(count: 150, isPro: true))
    }
}
