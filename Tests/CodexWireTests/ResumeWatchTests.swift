import XCTest
@testable import CodexWire

final class ResumeWatchTests: XCTestCase {
    func testIncompleteReconstructedTurnIsNotTerminal() {
        let active: [String:Any] = ["status":"interrupted","completedAt":NSNull(),"error":NSNull(),
                                   "items":[["type":"userMessage"],["type":"mcpToolCall"]]]
        XCTAssertNil(RPC.observedOutcome(active))
        var updated = active
        updated["status"] = "inProgress"
        XCTAssertEqual(RPC.observedOutcome(updated), .started)
        updated["error"] = ["message":"failed"]
        XCTAssertEqual(RPC.observedOutcome(updated), .failed)
        updated = active
        updated["completedAt"] = 123456
        XCTAssertEqual(RPC.observedOutcome(updated), .failed)
    }

    private let task = UUID(), turn = UUID()
    private func sample(_ time: Date, route: String = "scope", owner: String = "scope",
                        otherTurn: Bool = false, completed: Bool = false, allowed: Bool? = true,
                        blocked: [Date?] = []) -> ResumeWatch.Reading {
        let account = Account(identity:"user",label:"",userID:"user",selectedID:route)
        let windows = [300,10080].enumerated().map { i, period in
            Usage.Window(period:period,used:i < blocked.count ? 100 : 10,
                         reset:i < blocked.count ? blocked[i] : nil)
        }
        let quota = Usage(account:account,windows:windows,ordinaryUsageAllowed:allowed,
                          restrictionsClear:blocked.isEmpty,sampledAt:time,quotaID:owner)
        let job = Job(id:task,title:"同名",turn:(otherTurn ? UUID() : turn).uuidString,
                      phase:completed ? "completed" : "failed",modelBlocked:false,
                      modelError:nil,quotaInterrupted:!completed)
        return .init(usage:quota,job:job)
    }

    func testEarlyWakeCannotUsePreDeadlineQuota() throws {
        let now = Date(), start = now.addingTimeInterval(-110)
        let first = sample(start,allowed:false,blocked:[now.addingTimeInterval(-81),now.addingTimeInterval(-60)])
        let watch = try ResumeWatch(id:task,initial:first,now:start)
        XCTAssertEqual(watch.due, now)
        var clock = now.addingTimeInterval(-1), waits = 0
        try watch.waitUntilDue(clock:{ clock },sleep:{ interval in
            waits += 1
            clock.addTimeInterval(waits == 1 ? 0.5 : interval)
        })
        XCTAssertEqual(waits,2)
        XCTAssertThrowsError(try watch.verify(sample(now.addingTimeInterval(-0.1)),now:now))
        XCTAssertNoThrow(try watch.verify(sample(now),now:now))
    }

    func testChangedIdentityTurnOrRestrictionStops() throws {
        let now = Date()
        let watch = try ResumeWatch(id:task,initial:sample(now))
        for invalid in [sample(now,route:"other",owner:"other"),sample(now,owner:"other"),
                        sample(now,otherTurn:true),sample(now,completed:true),
                        sample(now,allowed:nil),sample(now,allowed:false),sample(now,blocked:[now]),
                        sample(now.addingTimeInterval(-15)),sample(now.addingTimeInterval(2))] {
            XCTAssertThrowsError(try watch.verify(invalid,now:now))
        }
        XCTAssertThrowsError(try ResumeWatch(id:task,initial:sample(now,blocked:[now,nil])))
        XCTAssertThrowsError(try ResumeWatch(id:task,initial:sample(now,completed:true)))
    }

    func testRecheckUsesOneClockAndRequiresPostDeadlineSample() throws {
        let now = Date(timeIntervalSince1970:1_800_000_000)
        let due = now.addingTimeInterval(180)
        let watch = try ResumeWatch(id:task,initial:sample(now),now:now,notBefore:due)
        XCTAssertThrowsError(try watch.verify(sample(due.addingTimeInterval(-0.01)),now:due))
        XCTAssertNoThrow(try watch.verify(sample(due),now:due))
        XCTAssertThrowsError(try watch.verify(sample(due,allowed:nil),now:due))
        XCTAssertThrowsError(try watch.verify(sample(due),now:due.addingTimeInterval(15)))
    }
}
