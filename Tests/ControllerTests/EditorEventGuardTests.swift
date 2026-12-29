import XCTest
import AppKit
@testable import DesktopProbe

final class EditorEventGuardTests: XCTestCase {
    func testFocusNavigationAndInputSourceChangesRemainLatched() throws {
        for (key, reason) in [(kAXFocusedUIElementChangedNotification,"焦点"),
                              (kAXMainWindowChangedNotification,"焦点"),
                              (kAXFocusedWindowChangedNotification,"焦点"),
                              (kAXTitleChangedNotification,"页面"),
                              (kAXUIElementDestroyedNotification,"控件"),
                              ("AXLoadComplete","页面"),
                              (EditorEventState.inputSourceChanged,"输入源")] {
            let state = EditorEventState()
            try state.verifyNow(active:true)
            state.changed(key)
            state.changed()
            XCTAssertThrowsError(try state.verify { true }) { error in
                guard case .paused(let text) = error as? Report else { return XCTFail(key) }
                XCTAssertTrue(text.contains(reason), key)
            }
        }
    }

    // Serialized, explicit GUI trial only. The only action targets the inject
    // button of the newly spawned, nonce-bound fixture, never the real client.
    func testIsolatedFocusRoundTrip() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RESUMEMAC_FOCUS_LAB"] == "1")
        guard AXIsProcessTrusted(), Activity.idleSeconds > 8 else { return XCTFail("需要 AX 和空闲桌面") }
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:sandbox,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:sandbox) }
        let child = Process(), nonce = UUID().uuidString
        child.executableURL = Bundle(for:Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("IsolatedSend")
        child.environment = ["ISOLATED_CHAT_ID":nonce]
        child.arguments = ["window","focusRoundTrip",nonce,sandbox.path]
        try child.run()
        defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }
        let pid = child.processIdentifier
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app,1)
        for _ in 0..<60 {
            if DesktopProbe.value(app,kAXFrontmostAttribute) as? Bool == true,
               DesktopProbe.value(app,kAXFocusedUIElementAttribute) != nil { break }
            try await Task.sleep(for:.milliseconds(50))
        }
        let window = try element(app,kAXFocusedWindowAttribute)
        let field = try element(app,kAXFocusedUIElementAttribute)
        let items = try XCTUnwrap(DesktopProbe.value(window,kAXChildrenAttribute) as? [AXUIElement])
        let button = try XCTUnwrap(items.first { DesktopProbe.value($0,kAXIdentifierAttribute) as? String == "inject" })
        var owner: pid_t = 0
        guard child.isRunning, DesktopProbe.value(window,kAXIdentifierAttribute) as? String == nonce,
              DesktopProbe.value(window,kAXTitleAttribute) as? String == nonce,
              DesktopProbe.value(field,kAXIdentifierAttribute) as? String == "composer",
              AXUIElementGetPid(button,&owner) == .success, owner == pid else { return XCTFail("独立窗口核对失败") }
        let listener = try EditorEventGuard(pid:pid,field:field,
            context:WindowControls(header:button, webArea:window, field:field))
        defer { listener.close() }
        try listener.verify()
        guard DesktopProbe.value(app,kAXFrontmostAttribute) as? Bool == true, Activity.idleSeconds > 8,
              AXUIElementPerformAction(button,kAXPressAction as CFString) == .success else { return XCTFail("模拟切换失败") }
        try await Task.sleep(for:.milliseconds(90))
        XCTAssertFalse(DesktopProbe.value(field,kAXFocusedAttribute) as? Bool == true)
        try await Task.sleep(for:.milliseconds(350))
        XCTAssertTrue(try CFEqual(element(app,kAXFocusedUIElementAttribute),field))
        XCTAssertEqual(DesktopProbe.value(field,kAXFocusedAttribute) as? Bool,true)
        XCTAssertThrowsError(try listener.verify()) { error in
            guard case .paused(let text) = error as? Report else { return XCTFail("漏掉焦点切换") }
            XCTAssertTrue(text.contains("焦点"),text)
        }
    }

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
