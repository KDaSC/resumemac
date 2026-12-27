import XCTest
@testable import ResumeMac
@testable import CodexWire
@testable import DesktopProbe

@MainActor final class LinkControllerTests: XCTestCase {
    private let target = UUID()
    private let account = Account(identity:"fixture",label:"fixture",userID:"user",selectedID:"workspace")
    private let workspace = NotificationCenter()
    private var session: [String:Any]? = [
        kCGSessionUserIDKey:getuid(), kCGSessionOnConsoleKey:true, kCGSessionLoginDoneKey:true
    ]

    private func setup() -> Controller {
        let c = Controller()
        c.account = account
        c.selection = target
        c.makeConsole = { ConsoleGuard(center:NotificationCenter(),idleSeconds:{ 60 }) }
        c.watchCountdown = { [unowned self] in
            ConsoleGuard.watchCountdown(center:self.workspace,session:{ self.session },awake:{ true })
        }
        c.countdownTick = {}
        c.inspectLink = { _,_,_ in XCTFail("不应读取剪贴板"); throw Report.paused("unexpected") }
        c.inspectDesktop = { _,_,_,_ in XCTFail("不应进入标记诊断"); return .unknown("unexpected") }
        return c
    }

    func testManualLinkCheckRunsOnceWithoutRegisteringOrMonitoring() async throws {
        let c = setup()
        var ticks = 0
        c.countdownTick = { [workspace] in
            ticks += 1
            if ticks == 3 {
                workspace.post(name:NSWorkspace.didDeactivateApplicationNotification,object:nil)
                workspace.post(name:NSWorkspace.activeSpaceDidChangeNotification,object:nil)
                workspace.post(name:NSWorkspace.didActivateApplicationNotification,object:nil)
            }
        }
        c.all = true
        XCTAssertNil(c.diagnoseLink())
        c.all = false
        c.inspectLink = { [target,account] id,expected,_ in
            XCTAssertEqual(id,target)
            XCTAssertEqual(expected,account)
            return "链接匹配"
        }
        let task = try XCTUnwrap(c.diagnoseLink())
        XCTAssertTrue(c.running && c.enabled)
        XCTAssertNil(c.diagnoseLink())
        c.pasteLink(UUID().uuidString)
        XCTAssertEqual(c.selection,target)
        await task.value
        XCTAssertEqual(ticks,13)
        XCTAssertEqual(c.desktopStatus,"链接匹配")
        XCTAssertNil(c.registeredID)
        XCTAssertFalse(c.running || c.enabled)
        XCTAssertNil(c.next)
    }

    func testLockedOrUnreadableSessionStopsBeforeFirstTick() async throws {
        let c = setup()
        c.countdownTick = { XCTFail("锁屏时不应开始倒计时") }
        c.makeConsole = { XCTFail("不应绑定前台"); return ConsoleGuard(center:NotificationCenter()) }
        session?["CGSSessionScreenIsLocked"] = true
        let cli = await c.cliLinkResult(id:target)
        XCTAssertEqual(cli,.failure(.paused("屏幕已锁定")))
        let task = try XCTUnwrap(c.diagnoseLink())
        await task.value
        XCTAssertEqual(c.desktopStatus,"暂停 · 屏幕已锁定")
        XCTAssertFalse(c.enabled || c.running)
        session = nil
        let unknown = await c.cliLinkResult(id:target)
        XCTAssertEqual(unknown,.failure(.unknown("控制台会话不可读")))
    }

    func testScreenLockAndUnlockBetweenTicksInvalidatesBothEntryPoints() async throws {
        let c = setup()
        var ticks = 0
        c.countdownTick = { [workspace] in
            ticks += 1
            if ticks == 2 || ticks == 15 {
                workspace.post(name:Notification.Name("com.apple.screenIsLocked"),object:nil)
                workspace.post(name:Notification.Name("com.apple.screenIsUnlocked"),object:nil)
            }
        }
        let task = try XCTUnwrap(c.diagnoseLink())
        await task.value
        XCTAssertEqual(ticks,2)
        XCTAssertTrue(c.desktopStatus.contains("锁屏"))
        XCTAssertFalse(c.enabled || c.running)
        let cli = await c.cliLinkResult(id:target)
        XCTAssertEqual(ticks,15)
        guard case .failure(.paused(let reason)) = cli else { return XCTFail("最后一秒解锁也需暂停") }
        XCTAssertTrue(reason.contains("锁屏"))
    }

    func testPauseAndWakeCancelBeforeClipboardAccess() async throws {
        let c = setup()
        let task = try XCTUnwrap(c.diagnoseLink())
        c.pause()
        await task.value
        XCTAssertFalse(c.running || c.enabled)
        XCTAssertTrue(c.desktopStatus.contains("取消"))
        c.countdownTick = { [weak c] in c?.didWake() }
        let second = try XCTUnwrap(c.diagnoseLink())
        await second.value
        XCTAssertTrue(c.desktopStatus.contains("唤醒"))
        XCTAssertFalse(c.running || c.enabled)
    }

    func testCommandLinePreservesClipboardWarningAndRejectsStaleResult() async {
        let c = setup()
        c.inspectLink = { [target] id,expected,_ in
            XCTAssertEqual(id,target)
            XCTAssertNil(expected)
            throw Report.unknown("请检查剪贴板")
        }
        let first = await c.cliLinkResult(id:target)
        XCTAssertEqual(first,.failure(.unknown("请检查剪贴板")))
        let center = NotificationCenter()
        c.makeConsole = { ConsoleGuard(center:center,idleSeconds:{ 60 }) }
        c.inspectLink = { _,_,_ in
            center.post(name:Notification.Name("com.apple.screenIsLocked"),object:nil)
            return "过期结果"
        }
        guard case .failure(.paused) = await c.cliLinkResult(id:target) else {
            XCTFail("锁屏后不得显示已失效的结果")
            return
        }
    }
}
