import XCTest
@testable import WindowTrial
@testable import CodexWire

final class WindowTrialTests: XCTestCase {
    let token = "X9abcDEF7123"
    var base: [String:Any] {
        ["id":Trial.base,"status":"completed","items":[["type":"agentMessage"]]]
    }
    var row:[String:Any] {
        ["id":Trial.id.uuidString,"name":Trial.original+" "+token,"turns":[base],"status":["type":"idle"]]
    }
    func testPreviewDefaultAndExplicitOnly() throws {
        XCTAssertFalse(try Trial([token]).execute)
        XCTAssertTrue(try Trial([token,"--execute-once"]).execute)
        for args in [[],["short"],[token+" "],[token,"--force"],[token,"--execute-once","extra"]] {
            XCTAssertThrowsError(try Trial(args))
        }
    }
    func testPinnedThreadAndExactTitle() throws {
        let trial = try Trial([token])
        try trial.check(row)
        for (key,val) in [("id",UUID().uuidString),("name",trial.title+" "),("name","other "+token)] {
            var bad = row; bad[key] = val
            XCTAssertThrowsError(try trial.check(bad))
        }
    }
    func testNoAdditionalTurnOrUserMessage() throws {
        let trial = try Trial([token])
        var bad = row
        for (key,val) in [("id",UUID().uuidString as Any),("status","failed" as Any),
                          ("items",[["type":"userMessage"]] as Any),("items",NSNull() as Any)] {
            var changed = base; changed[key] = val; bad["turns"] = [changed]
            XCTAssertThrowsError(try trial.check(bad))
        }
        bad["turns"] = [base,base]
        XCTAssertThrowsError(try trial.check(bad))
    }
    func testAttributionAndExpiry() throws {
        let account = Account(identity:"fixture",label:"fixture",userID:"u",selectedID:"a")
        var usage = Usage(account:account, windows:[300,10080].map{.init(period:$0,used:1,reset:nil)},
                          ordinaryUsageAllowed:true,restrictionsClear:true,sampledAt:Date(),quotaID:"a")
        try Trial.match(usage,"a",account)
        XCTAssertThrowsError(try Trial.match(usage,"b",account))
        var other = account; other.userID = "v"
        XCTAssertThrowsError(try Trial.match(usage,"a",other))
        usage.quotaID = nil
        XCTAssertThrowsError(try Trial.match(usage,"a",nil))
        let stale = Usage(account:account,windows:usage.windows,ordinaryUsageAllowed:true,
                          restrictionsClear:true,sampledAt:Date().addingTimeInterval(-16),quotaID:"a")
        XCTAssertThrowsError(try Trial.match(stale,"a",account))
    }
    func testPermanentReservationAcrossRestarts() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let l = Ledger(root:url)
        try l.unused()
        try l.reserve()
        defer { try? FileManager.default.removeItem(at:url) }
        for stage in [Ledger.Stage.invocationPossible,.unknown] {
            XCTAssertThrowsError(try Ledger(root:url).reserve())
            try l.mark(stage)
            XCTAssertThrowsError(try l.mark(stage))
        }
        XCTAssertThrowsError(try Ledger(root:url).unused())
    }
    func testOnlyImmediateSuccessorAndNeverProof() {
        let next:[String:Any] = ["id":UUID().uuidString,"status":"inProgress",
            "items":[["type":"userMessage","content":[["type":"text","text":Trial.text]]]]]
        var t = row; t["turns"] = [base,next]
        let result = Trial.observation(t)
        XCTAssertTrue(result.contains("successorObserved=true"))
        XCTAssertTrue(result.contains("attribution=unknown"))
        t["turns"] = [base,base,next]
        XCTAssertTrue(Trial.observation(t).contains("successorObserved=false"))
    }
}
