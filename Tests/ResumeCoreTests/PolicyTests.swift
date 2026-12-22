import XCTest
@testable import ResumeCore

final class PolicyTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    func testHourlyFallbackAndResetBuffer() {
        XCTAssertEqual(Policy.next(now: now, exhaustedResets: []), now.addingTimeInterval(3600))
        XCTAssertEqual(Policy.next(now: now, exhaustedResets: [now.addingTimeInterval(100), now.addingTimeInterval(250)]),
                       now.addingTimeInterval(310))
        XCTAssertEqual(Policy.next(now: now, exhaustedResets: [nil]), now.addingTimeInterval(3600))
        XCTAssertEqual(Policy.next(now: now, exhaustedResets: [now.addingTimeInterval(-100)]), now.addingTimeInterval(3600))
    }
    func testOnlyExplicitlyFailedSubmissionCanRetry() {
        XCTAssertTrue(Policy.canRetry(.notSubmitted, attempts: 1))
        XCTAssertFalse(Policy.canRetry(.notSubmitted, attempts: 2))
        XCTAssertFalse(Policy.canRetry(.unknown, attempts: 1))
        XCTAssertFalse(Policy.canRetry(.submitted, attempts: 1))
    }
}
