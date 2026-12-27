import XCTest
@testable import DesktopProbe

final class EditorEventGuardTests: XCTestCase {
    func testImmediateCheckRejectsChangesAfterLastDeliveryAndInactiveObservers() throws {
        let state = EditorEventState()
        try state.verify { true }
        try state.verifyNow(active:true)
        state.changed()
        XCTAssertThrowsError(try state.verifyNow(active:true)) { error in
            guard case .paused = error as? Report else { return XCTFail("即时复查漏掉变化") }
        }
        let lost = EditorEventState()
        XCTAssertThrowsError(try lost.verifyNow(active:false))
        XCTAssertThrowsError(try lost.verifyNow(active:true))
        let closed = EditorEventState()
        XCTAssertTrue(closed.close())
        XCTAssertThrowsError(try closed.verifyNow(active:true))
    }

    func testAnyObservedChangeSurvivesMatchingFinalSnapshot() throws {
        let state = EditorEventState()
        try state.verify { true }
        XCTAssertThrowsError(try state.verify {
            state.changed()
            return true
        }) { error in
            guard case .paused = error as? Report else { return XCTFail("观察到变化必须暂停") }
        }
        XCTAssertThrowsError(try state.verify { true })
        try EditorEventState().verify { true }
    }

    func testTimeoutAndCloseArePermanentAndSafeForLateCallbacks() {
        let stalled = EditorEventState()
        XCTAssertThrowsError(try stalled.verify { false }) { error in
            guard case .unknown = error as? Report else { return XCTFail("通知未送达时不能确认") }
        }
        XCTAssertThrowsError(try stalled.verify { true })

        let closed = EditorEventState()
        XCTAssertThrowsError(try closed.verify {
            XCTAssertTrue(closed.close())
            closed.changed()
            return true
        })
        XCTAssertFalse(closed.close())
        XCTAssertThrowsError(try closed.verify { true })
    }
}
