import AppKit
import XCTest
@testable import ResumeMac
@testable import CodexWire
@testable import DesktopProbe

@MainActor final class IntegratedControllerTests: XCTestCase {
    private let account = Account(identity:"fixture",label:"fixture",userID:"fixture-user",selectedID:"fixture-route")
    private let id = UUID()
    private let marker = "TEST0411"
    private func job(_ turn: String = "original", completed: Bool = false) -> Job {
        Job(id:id,title:"聊天 " + marker,turn:turn,phase:completed ? "completed" : "failed",
            modelBlocked:false,modelError:nil,quotaInterrupted:!completed)
    }
    private func setup(_ row: Job) -> Controller {
        let c = Controller()
        c.makeConsole = { ConsoleGuard(center:NotificationCenter(),idleSeconds:{ 60 }) }
        c.pasteLink("codex://threads/" + id.uuidString)
        c.account = account
        c.marker = marker
        c.readIdentity = { [account] in account }
        c.readUsage = { [account] in
            Usage(account:account,windows:[300,10080].map{.init(period:$0,used:1,reset:nil)},
                  ordinaryUsageAllowed:true,restrictionsClear:true,sampledAt:Date(),quotaID:"fixture-route")
        }
        c.readTasks = { target,_ in
            XCTAssertEqual(target,row.id)
            return ([row],nil)
        }
        c.inspectDesktop = { _,_,_,_ in XCTFail("不应进入桌面"); return .unknown("unexpected") }
        return c
    }

    func testExhaustionScansThenSameInterruptionReachesProbe() async {
        let c = setup(job())
        await c.register()
        XCTAssertEqual(c.registeredID,id)
        c.enabled = true
        let available = c.readUsage
        let reset = Date().addingTimeInterval(200)
        c.readUsage = { [account] in
            Usage(account:account,windows:[300,10080].map{.init(period:$0,used:100,reset:reset)},
                  ordinaryUsageAllowed:false,restrictionsClear:false,sampledAt:Date(),quotaID:"fixture-route")
        }
        let next = await c.check()
        XCTAssertEqual(next,reset.addingTimeInterval(60))
        XCTAssertEqual(c.candidates.map(\.turn),["original"])
        XCTAssertTrue(c.desktopStatus.contains("耗尽"))
        c.readUsage = available
        c.inspectDesktop = { row,marker,usage,_ in
            XCTAssertEqual(row.turn,"original")
            XCTAssertEqual(marker,"TEST0411")
            XCTAssertTrue(usage.allowed)
            throw Report.unknown("缺少 AXWebArea")
        }
        _ = await c.check(now:next)
        XCTAssertEqual(c.desktopStatus,"未知 · 缺少 AXWebArea")
    }

    func testUnmarkedWatchPinsDeadlineAndRejectsAnotherFailure() async {
        let row = job(UUID().uuidString)
        let c = setup(row)
        c.enabled = true
        let available = c.readUsage, reset = Date().addingTimeInterval(120)
        c.readUsage = { [account] in
            Usage(account:account,windows:[300,10080].map { .init(period:$0,used:100,reset:reset) },
                  ordinaryUsageAllowed:false,restrictionsClear:false,sampledAt:Date(),quotaID:"fixture-route")
        }
        c.inspectPreview = { _,_ in XCTFail("提前唤醒或不同回合不得预检"); return .unknown("unexpected") }
        _ = await c.check()
        c.didWake()
        c.readUsage = available
        let next = await c.check()
        XCTAssertEqual(next,reset.addingTimeInterval(60))
        XCTAssertTrue(c.desktopStatus.contains("等待重置"))
        let another = job(UUID().uuidString)
        c.readTasks = { _,_ in ([another],nil) }
        _ = await c.check()
        XCTAssertTrue(c.desktopStatus.contains("原中断已变化"))
        c.pause()
        c.enabled = true
        c.inspectPreview = { watch,_ in
            XCTAssertTrue(watch.job.matches(another))
            return .paused("仅检查元数据")
        }
        _ = await c.check()
        XCTAssertEqual(c.desktopStatus,"暂停 · 仅检查元数据")
    }

    func testEarlyTaskOrQuotaFailureCannotEraseKnownReset() async {
        let row = job(UUID().uuidString)
        let c = setup(row)
        c.enabled = true
        let available = c.readUsage, read = c.readTasks
        let reset = Date().addingTimeInterval(-35)
        let due = reset.addingTimeInterval(60)
        c.readUsage = { [account] in
            Usage(account:account,windows:[300,10080].map { .init(period:$0,used:100,reset:reset) },
                  ordinaryUsageAllowed:false,restrictionsClear:false,sampledAt:Date(),quotaID:"fixture-route")
        }
        c.inspectPreview = { _,_ in XCTFail("不应提前预检"); return .unknown("unexpected") }
        c.readTasks = { _,_ in throw Problem("offline") }
        let initial = await c.check()
        XCTAssertEqual(initial,due)
        c.didWake()
        c.readUsage = available
        let missingTask = await c.check()
        XCTAssertEqual(missingTask,due)
        c.readTasks = read
        c.readUsage = { throw WireTimeout(method:"account/rateLimits/read") }
        let timedOut = await c.check()
        XCTAssertEqual(timedOut,due)
        c.readUsage = available
        let early = await c.check()
        XCTAssertEqual(early,due)
        XCTAssertTrue(c.desktopStatus.contains("等待重置"))
    }

    func testUnknownBlockingPeriodAndLaterResetCannotBeLostOnWake() async {
        let c = setup(job(UUID().uuidString))
        c.enabled = true
        c.inspectPreview = { _,_ in XCTFail("重置不明或未到时间"); return .unknown("unexpected") }
        let green = c.readUsage
        let reset = Date().addingTimeInterval(150)
        let later = reset.addingTimeInterval(220)
        func blocked(_ weekly:Date?) -> @Sendable () throws -> Usage {
            { [account] in
                Usage(account:account,windows:[.init(period:300,used:100,reset:reset),
                                                .init(period:10080,used:100,reset:weekly)],
                      ordinaryUsageAllowed:false,restrictionsClear:false,sampledAt:Date(),quotaID:"fixture-route")
            }
        }
        c.readUsage = blocked(nil)
        _ = await c.check()
        c.readUsage = green
        _ = await c.check()
        XCTAssertTrue(c.desktopStatus.contains("重置时间不明"))
        c.readUsage = blocked(later)
        _ = await c.check()
        c.didWake()
        c.readUsage = blocked(reset)
        let next = await c.check()
        XCTAssertEqual(next,later.addingTimeInterval(60))
        c.readUsage = green
        _ = await c.check()
        XCTAssertEqual(c.quotaDue,next)
        XCTAssertTrue(c.desktopStatus.contains("等待重置"))
    }

    func testFirstInterruptionStaysPinnedAcrossQuotaFailureAndLaterContinuation() async {
        let row = job(UUID().uuidString), replacement = job(UUID().uuidString)
        let c = setup(row)
        c.enabled = true
        let available = c.readUsage, original = c.readTasks
        c.inspectPreview = { _,_ in XCTFail("用户已继续过"); return .unknown("unexpected") }
        c.readUsage = { throw Problem("offline") }
        _ = await c.check()
        c.readTasks = { _,_ in ([replacement],nil) }
        c.readUsage = available
        _ = await c.check()
        XCTAssertTrue(c.candidates.isEmpty)
        XCTAssertTrue(c.desktopStatus.contains("原中断已变化"))
        // A subsequent stale backend view must not resurrect the original.
        c.readTasks = original
        _ = await c.check()
        XCTAssertTrue(c.candidates.isEmpty)
        XCTAssertTrue(c.desktopStatus.contains("原中断已变化"))
    }

    func testChangedTurnBlocksBeforeProbe() async {
        let c = setup(job())
        await c.register()
        let newer = job("new")
        c.readTasks = { _,_ in ([newer],nil) }
        c.enabled = true
        _ = await c.check()
        XCTAssertNil(c.registeredID)
        XCTAssertTrue(c.desktopStatus.contains("中断回合已变化"))
    }

    func testCompletedOnlyInManualModeAndMarkerMustBeExact() async {
        let c = setup(job(completed:true))
        c.marker = "TEST0411-extra"
        await c.register()
        XCTAssertNil(c.registeredID)
        c.marker = marker
        await c.register()
        c.enabled = true
        _ = await c.check()
        XCTAssertTrue(c.desktopStatus.contains("已完成"))
        c.inspectDesktop = { _,_,_,_ in .paused("输入区附近有疑似选字浮窗") }
        _ = await c.check(manual:true)
        XCTAssertEqual(c.desktopStatus,"暂停 · 输入区附近有疑似选字浮窗")
        XCTAssertTrue(c.candidates.isEmpty)
    }

    func testRereadDetectsManualContinuation() async {
        let old = job(), newer = job("new",completed:true)
        let c = setup(old)
        await c.register()
        let rows = SequenceReader([old,newer])
        c.readTasks = { _,_ in ([rows.next()],nil) }
        c.enabled = true
        _ = await c.check()
        XCTAssertTrue(c.desktopStatus.contains("回查时原回合"))
    }
    func testRegistrationNeverFollowsContinuationRenameOrPause() async {
        let old = job()
        let renamed = Job(id:id,title:"改名 " + marker,turn:old.turn,phase:old.phase,
                          modelBlocked:false,modelError:nil,quotaInterrupted:true)
        for manual in [false,true] {
            for changed in [job("continued",completed:true),job(completed:true),renamed] {
                let c = setup(old)
                await c.register()
                c.enabled = true
                c.readTasks = { _,_ in ([changed],nil) }
                _ = await c.check(manual:manual)
                XCTAssertNil(c.registeredID)
                let next = job("new")
                c.readTasks = { _,_ in ([next],nil) }
                _ = await c.check(manual:manual)
                XCTAssertTrue(c.desktopStatus.contains("登记"))
            }
        }
        let c = setup(old)
        await c.register()
        c.pause()
        XCTAssertNil(c.registeredID)
    }

    func testRoutingMissingConflictAndNoNameFallback() async throws {
        let fields: [String:Any] = ["type":"chatgpt","workspaceName":"fixture-route"]
        let parsed = try XCTUnwrap(Account.parse(["account":fields,"userId":"fixture-user",
            "workspaceRouting":["chatgptAccountId":"fixture-route"]]))
        XCTAssertEqual(parsed,account)
        XCTAssertNotNil(Account.parse(["account":fields,"userId":"fixture-user"])?.keyIssue)
        XCTAssertNotNil(Account.parse(["account":fields,"workspaceRouting":["chatgptAccountId":"fixture-route"]])?.keyIssue)
        for owner in [nil,"other"] as [String?] {
            let c = setup(job())
            await c.register()
            c.readUsage = {
                Usage(account:parsed,windows:[300,10080].map{.init(period:$0,used:20,reset:nil)},
                      ordinaryUsageAllowed:true,restrictionsClear:true,sampledAt:Date(),quotaID:owner)
            }
            c.enabled = true
            _ = await c.check()
            XCTAssertEqual(c.candidates.count,1)
            XCTAssertEqual(c.usage?.windows.count,2)
            XCTAssertTrue(c.desktopStatus.contains(owner == nil ? "缺少" : "冲突"))
        }
    }

    func testAcceptanceUsesManualCheckAndRedacts() async {
        let c = setup(job(completed:true))
        c.inspectDesktop = { _,_,_,_ in .observed("空框未确认") }
        let output = await c.acceptance(id:id,suffix:marker,console:c.makeConsole())
        XCTAssertTrue(output.contains("空框未确认"))
        for secret in [marker,id.uuidString,"fixture","聊天 "+marker] { XCTAssertFalse(output.contains(secret)) }
        XCTAssertFalse(c.enabled)
    }

    func testConsoleChangeDuringRegistrationOrQuotaPreservesCandidatesButStopsProbe() async {
        let center = NotificationCenter()
        let c = setup(job())
        c.makeConsole = { ConsoleGuard(center:center,idleSeconds:{ 60 }) }
        let original = c.readIdentity
        c.readIdentity = {
            center.post(name:NSWorkspace.didDeactivateApplicationNotification,object:nil)
            center.post(name:NSWorkspace.didActivateApplicationNotification,object:nil)
            return try original()
        }
        let output = await c.acceptance(id:id,suffix:marker,console:c.makeConsole())
        XCTAssertTrue(output.contains("暂停"))
        XCTAssertEqual(c.candidates.map(\.turn),["original"])
        c.readIdentity = original
        let usage = c.readUsage
        c.readUsage = {
            center.post(name:NSWorkspace.screensDidSleepNotification,object:nil)
            center.post(name:NSWorkspace.screensDidWakeNotification,object:nil)
            return try usage()
        }
        c.enabled = true
        for manual in [true,false] {
            _ = await c.check(manual:manual)
            XCTAssertTrue(c.desktopStatus.contains("暂停"))
            XCTAssertEqual(c.usage?.allowed,true)
            XCTAssertEqual(c.candidates.map(\.turn),["original"])
        }
        c.all = true
        c.makeConsole = { XCTFail("全部任务仅扫描"); return ConsoleGuard(center:center,idleSeconds:{ 60 }) }
        let row = job()
        c.readTasks = { _,_ in ([row],nil) }
        _ = await c.check()
        XCTAssertTrue(c.desktopStatus.contains("只扫描"))
    }

    func testSameConsoleIsRecheckedBeforePublishingObservation() async {
        let center = NotificationCenter()
        let console = ConsoleGuard(center:center,idleSeconds:{ 60 })
        let c = setup(job(completed:true))
        c.makeConsole = { XCTFail("CLI 已有采样会话"); return console }
        c.inspectDesktop = { _,_,_,guardAtProbe in
            XCTAssertTrue(guardAtProbe === console)
            center.post(name:Notification.Name("com.apple.screenIsLocked"),object:nil)
            return .observed("不得显示")
        }
        let output = await c.acceptance(id:id,suffix:marker,console:console)
        XCTAssertTrue(output.contains("暂停"))
        XCTAssertTrue(c.desktopStatus.contains("暂停"))
        XCTAssertFalse(output.contains("不得显示"))
        XCTAssertFalse(c.desktopStatus.contains("不得显示"))
    }

    func testUnverifiedThreadScopeStopsRegistrationAndRecheck() async {
        let c = setup(job())
        let verified = c.readTasks
        c.readTasks = { _,_ in throw ThreadScopeError.notVisible }
        let report = await c.acceptance(id:id,suffix:marker,console:c.makeConsole())
        XCTAssertTrue(report.contains("未在当前账号"))
        XCTAssertNil(c.registeredID)
        c.readTasks = verified
        await c.register()
        XCTAssertEqual(c.registeredID,id)
        c.enabled = true
        let rows = SequenceReader([job(),job("changed")])
        c.readTasks = { _,_ in
            let row = rows.next()
            guard row.turn == "original" else { throw ThreadScopeError.unavailable }
            return ([row],nil)
        }
        _ = await c.check()
        XCTAssertTrue(c.desktopStatus.contains("无法确认当前账号"))
        XCTAssertNil(c.registeredID)
        XCTAssertTrue(c.candidates.isEmpty)
    }

    func testFreshnessBoundsAndWakeInvalidateObservation() async throws {
        let c = setup(job())
        let u = try c.readUsage()
        for age in [-1.0,0,14.99,15] {
            XCTAssertEqual(u.fresh(at:u.sampledAt.addingTimeInterval(age)),age >= 0 && age < 15)
        }
        await c.register()
        c.enabled = true
        c.inspectDesktop = { _,_,_,_ in
            DispatchQueue.main.sync { c.didWake() }
            return .observed("不得显示")
        }
        _ = await c.check()
        XCTAssertTrue(c.desktopStatus.contains("唤醒"))
    }

}

private final class SequenceReader: @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [Job]
    init(_ rows:[Job]) { self.rows = rows }
    func next() -> Job { lock.lock(); defer { lock.unlock() }; return rows.removeFirst() }
}

final class IntegratedControllerTestsShell: XCTestCase {
    func testOnlyShellRetriesAndWindowChangeStops() throws {
        var calls = 0
        let ready: Int = try Probe.waitForBody(retry:true,sleep:{ _ in }) {
            calls += 1
            return calls == 2 ? 1 : nil
        }
        XCTAssertEqual(ready,1)
        XCTAssertEqual(calls,2)
        calls = 0
        XCTAssertThrowsError(try Probe.waitForBody(retry:true,sleep:{ _ in }) { () -> Int? in
            calls += 1
            return nil
        }) { error in
            guard case Report.unknown = error else { return XCTFail() }
        }
        XCTAssertEqual(calls,5)
        calls = 0
        XCTAssertThrowsError(try Probe.waitForBody(retry:true,sleep:{ _ in }) { () throws -> Int? in
            calls += 1
            if calls == 2 { throw Report.paused("焦点窗口已切换") }
            return nil
        }) { error in XCTAssertEqual(error as? Report,.paused("焦点窗口已切换")) }
        XCTAssertEqual(calls,2)
    }
}
