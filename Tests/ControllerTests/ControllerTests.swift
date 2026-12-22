import XCTest
@testable import ResumeMac
@testable import CodexWire

@MainActor final class ControllerTests: XCTestCase {
    func testSameInterruptionAcrossReset() async {
        let c = Controller()
        let a = Account(identity: "fixture", label: "test")
        let id = UUID()
        c.pasteLink("codex://threads/" + id.uuidString)
        c.account = a
        c.enabled = true
        let reset = Date().addingTimeInterval(300)
        let job = Job(id: id, title: "test", turn: "failure", phase: "failed", modelBlocked: false, modelError: nil, quotaInterrupted: true)
        c.readTasks = { target, _ in
            XCTAssertEqual(target, id)
            return ([job], nil)
        }
        for blocked in [true, false] {
            c.readUsage = {
                Usage(account: a, windows: [300,10080].map {
                    .init(period: $0, used: blocked ? 100 : 0, reset: reset)
                }, ordinaryUsageAllowed: !blocked, restrictionsClear: !blocked, sampledAt: Date())
            }
            let next = await c.check()
            if blocked { XCTAssertEqual(next, reset.addingTimeInterval(60)) }
            XCTAssertEqual(c.usage?.allowed, !blocked)
            XCTAssertEqual(c.candidates.map(\.turn), ["failure"])
        }
        c.readUsage = { throw Problem("offline") }
        _ = await c.check()
        XCTAssertNil(c.usage)
        XCTAssertEqual(c.candidates.count, 1)
        c.readTasks = { _,_ in throw Problem("unknown") }
        _ = await c.check()
        XCTAssertTrue(c.candidates.isEmpty)
        XCTAssertTrue(c.taskStatus.contains("失败"))
    }

    func testGlobalPagesWhileExhaustedAndRevalidateOnReset() async {
        let c = Controller()
        let a = Account(identity: "fixture", label: "test")
        c.account = a
        c.readIdentity = { a }
        c.enabled = true
        c.all = true
        let now = Date()
        let reset = now.addingTimeInterval(1800)
        let due = reset.addingTimeInterval(60)
        let chats = (1...10).map { i in
            Job(id: UUID(), title: String(i), turn: "t\(i)", phase: "failed",
                modelBlocked: false, modelError: nil, quotaInterrupted: i == 4 || i == 10)
        }
        c.readUsage = {
            Usage(account: a, windows: [
                .init(period: 300, used: 100, reset: now.addingTimeInterval(600)),
                .init(period: 10080, used: 100, reset: reset)
            ], ordinaryUsageAllowed: false, restrictionsClear: false, sampledAt: now)
        }
        c.readTasks = { id, cursor in
            XCTAssertNil(id)
            let start = Int(cursor ?? "0")!
            let end = min(10, start + 3)
            return (chats[start..<end].filter(\.resumable), end == 10 ? nil : String(end))
        }
        var tick = now
        for i in 1...4 {
            tick = await c.check(now: tick)
            XCTAssertEqual(c.quotaDue, due)
            XCTAssertEqual(tick, i == 4 ? due : now.addingTimeInterval(Double(i * 60)))
            XCTAssertEqual(c.candidates.map(\.turn), i == 1 ? [] : i == 4 ? ["t4","t10"] : ["t4"])
            c.readUsage = { XCTFail("分页不应重读额度"); throw Problem("early") }
        }
        c.readUsage = {
            Usage(account: a, windows: [300,10080].map { .init(period: $0, used: 1, reset: nil) },
                  ordinaryUsageAllowed: true, restrictionsClear: true, sampledAt: Date())
        }
        let fourth = expectation(description: "检查第 4 条")
        let tenth = expectation(description: "检查第 10 条")
        c.readTasks = { id, _ in
            if id == chats[3].id {
                fourth.fulfill()
                return ([Job(id: chats[3].id, title: "4", turn: "manual", phase: "completed",
                             modelBlocked: false, modelError: nil, quotaInterrupted: false)], nil)
            }
            XCTAssertEqual(id, chats[9].id)
            tenth.fulfill()
            return ([chats[9]], nil)
        }
        _ = await c.check(now: tick)
        await fulfillment(of: [fourth, tenth], timeout: 1)
        XCTAssertEqual(c.usage?.allowed, true)
        XCTAssertEqual(c.candidates.map(\.turn), ["t10"])
    }
}
