import XCTest
@testable import ResumeMac
@testable import CodexWire
@testable import DesktopProbe

@MainActor final class LinkControllerTests: XCTestCase {
    private let target = UUID()
    private let account = Account(identity:"fixture",label:"fixture",userID:"user",selectedID:"workspace")

    private func setup() -> Controller {
        let c = Controller()
        c.account = account
        c.selection = target
        c.makeConsole = { ConsoleGuard(center:NotificationCenter(),idleSeconds:{ 60 }) }
        c.countdownTick = {}
        c.inspectLink = { _,_,_ in XCTFail("不应读取剪贴板"); throw Report.paused("unexpected") }
        c.inspectDesktop = { _,_,_,_ in XCTFail("不应进入标记诊断"); return .unknown("unexpected") }
        return c
    }

    func testManualLinkCheckRunsOnceWithoutRegisteringOrMonitoring() async throws {
        let c = setup()
        var ticks = 0
        c.countdownTick = { ticks += 1 }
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
