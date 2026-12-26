import AppKit
import XCTest
@testable import DesktopProbe

final class ConsoleGuardTests: XCTestCase {
    private let workspace = NotificationCenter()
    private let screen = NotificationCenter()
    private let app = NotificationCenter()
    private let owner: uid_t = 501
    private let pid: pid_t = 42
    private var session: [String:Any] {
        [kCGSessionOnConsoleKey:true, kCGSessionLoginDoneKey:true, kCGSessionUserIDKey:owner]
    }
    private var valid: ConsoleEvidence {
        ConsoleEvidence(onConsole:true,loginDone:true,sameUser:true,locked:nil,awake:true,focused:true)
    }
    private func sample() -> ConsoleGuard {
        ConsoleGuard(center:workspace,screenCenter:screen,appCenter:app,idleSeconds:{ 120 })
    }

    func testOptionalLockFlagRequiresEveryOtherSignal() throws {
        try valid.validate()
        var evidence = valid
        evidence.locked = false
        try evidence.validate()
        evidence.locked = true
        XCTAssertThrowsError(try evidence.validate()) { XCTAssertEqual($0 as? Report,.paused("屏幕已锁定")) }
        for key in [\ConsoleEvidence.onConsole, \.loginDone, \.sameUser, \.awake, \.focused] {
            var bad = valid
            bad[keyPath:key] = nil
            XCTAssertThrowsError(try bad.validate()) { error in
                guard case .unknown = error as? Report else { return XCTFail("缺失证据须返回未知") }
            }
            bad[keyPath:key] = false
            XCTAssertThrowsError(try bad.validate()) { error in
                guard case .paused = error as? Report else { return XCTFail("明确冲突须暂停") }
            }
        }
    }

    func testSessionDictionaryRejectsBridgedNumbersAndInvalidTypes() throws {
        func check(_ data:[String:Any], user:uid_t = 501) throws {
            try ConsoleEvidence.read(data,user:user,awake:true) { true }.validate()
        }
        try check(session)
        var explicit = session
        explicit["CGSSessionScreenIsLocked"] = false
        try check(explicit)
        for (key,raw) in [(kCGSessionOnConsoleKey, NSNumber(value:1) as Any),
                          (kCGSessionLoginDoneKey, "true" as Any),
                          ("CGSSessionScreenIsLocked", NSNumber(value:0) as Any),
                          ("CGSSessionScreenIsLocked", NSNull() as Any),
                          (kCGSessionUserIDKey, NSNumber(value:501.0) as Any),
                          (kCGSessionUserIDKey, NSNumber(value:502) as Any)] {
            var bad = session
            bad[key] = raw
            XCTAssertThrowsError(try check(bad),key)
        }
        var bad = session
        bad[kCGSessionUserIDKey] = true
        XCTAssertThrowsError(try check(bad,user:1))
        bad = session
        bad["CGSSessionScreenIsLocked"] = true
        XCTAssertThrowsError(try ConsoleEvidence.read(bad,user:owner,awake:true) {
            XCTFail("锁屏时不应查询焦点")
            return true
        }.validate())
    }

    func testEveryDisplayMustBeIdentifiedAndAwake() {
        XCTAssertEqual(ConsoleEvidence.allAwake([2,1],main:1) { _ in true },true)
        XCTAssertEqual(ConsoleEvidence.allAwake([1,2],main:1) { $0 == 1 },false)
        for ids: [CGDirectDisplayID] in [[],[2,3],[1,1],[1,0]] {
            XCTAssertNil(ConsoleEvidence.allAwake(ids,main:1) { _ in true })
        }
    }

    func testSwitchWakeAndUnlockNeverRestoreAnOldSample() throws {
        for (center,names) in [
            (workspace, [NSWorkspace.willSleepNotification,NSWorkspace.didWakeNotification,
                         NSWorkspace.screensDidSleepNotification,NSWorkspace.screensDidWakeNotification,
                         NSWorkspace.sessionDidResignActiveNotification,NSWorkspace.sessionDidBecomeActiveNotification,
                         NSWorkspace.activeSpaceDidChangeNotification,
                         NSWorkspace.didActivateApplicationNotification,NSWorkspace.didDeactivateApplicationNotification]),
            (app, [NSApplication.didChangeScreenParametersNotification]),
            (screen, [Notification.Name("com.apple.screenIsLocked"),Notification.Name("com.apple.screenIsUnlocked")])
        ] {
            for name in names {
                let old = sample()
                try old.uninterrupted()
                center.post(name:name,object:nil)
                XCTAssertThrowsError(try old.uninterrupted(),name.rawValue)
                XCTAssertThrowsError(try old.uninterrupted())
                try sample().uninterrupted()
            }
        }
        let unchanged = sample()
        workspace.post(name:NSWorkspace.didLaunchApplicationNotification,object:nil)
        try unchanged.uninterrupted()
    }

    func testOriginalPIDAndBadSamplesAreLatchedAcrossRechecks() throws {
        let guardA = sample()
        try guardA.verify(pid:pid) { valid }
        try guardA.verify(pid:pid) { valid }
        XCTAssertThrowsError(try guardA.verify(pid:pid+1) { valid })
        XCTAssertThrowsError(try guardA.verify(pid:pid) { valid })
        let guardB = sample()
        var locked = valid
        locked.locked = true
        XCTAssertThrowsError(try guardB.verify(pid:pid) { locked })
        XCTAssertThrowsError(try guardB.verify(pid:pid) { valid })
        let guardC = sample()
        XCTAssertThrowsError(try guardC.verify(pid:pid) {
            screen.post(name:Notification.Name("com.apple.screenIsLocked"),object:nil)
            return valid
        })
        XCTAssertThrowsError(try guardC.uninterrupted())
    }

    func testIdleMustCoverEntireSampleAndPriorQuietWindow() {
        XCTAssertTrue(Activity.quiet(idle:20,elapsed:10))
        XCTAssertFalse(Activity.quiet(idle:18,elapsed:10))
        XCTAssertFalse(Activity.quiet(idle:9,elapsed:10))
        XCTAssertFalse(Activity.quiet(idle:.infinity,elapsed:1))
        XCTAssertFalse(Activity.quiet(idle:100,elapsed:-1))
        let busy = ConsoleGuard(center:workspace,idleSeconds:{ 8 })
        XCTAssertThrowsError(try busy.verify(pid:pid) {
            XCTFail("近期有用户活动时不应读取控制台")
            return valid
        })
    }
}
