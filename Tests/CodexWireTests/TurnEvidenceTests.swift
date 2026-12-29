import XCTest
import ResumeCore
@testable import CodexWire

final class TurnEvidenceTests: XCTestCase {
    let task = UUID(), failed = UUID(), latest = UUID(), client = UUID()
    let account = Account(identity:"fixture",label:"fixture",userID:"user",selectedID:"route")
    let text = "  原稿\ne\u{301}  \n"
    var binding: SubmissionBinding {
        SubmissionBinding(user:"user",workspace:"route",desktop:"fixture",task:task,interruptedTurn:failed)
    }
    func header(_ status:String = "inProgress", revision:String = "one",
                previous: UUID? = nil) throws -> TurnEvidence.Headers {
        let new: [String:Any] = ["id":latest.uuidString,"items":[],"itemsView":"notLoaded",
                                 "status":status,"completedAt":NSNull(),"error":NSNull()]
        let old: [String:Any] = ["id":(previous ?? failed).uuidString,"items":[],"itemsView":"notLoaded",
                                 "status":"failed","error":["codexErrorInfo":"usageLimitExceeded"]]
        return try .init(["data":[new,old],"itemsRevision":revision])
    }
    func page(_ changes: [String:Any] = [:], extra: [[String:Any]] = [], partial: Bool = false) -> [String:Any] {
        var message: [String:Any] = ["id":"msg","type":"userMessage","clientId":client.uuidString,
                                     "content":[["type":"text","text":text]]]
        message.merge(changes,uniquingKeysWith:{ _,new in new })
        let rows: [[String:Any]] = ([message] + extra).map { ["turnId":latest.uuidString,"item":$0] }
        return ["data":rows,"nextCursor":partial ? "more" as Any : NSNull()]
    }
    func evidence(_ items: [String:Any], _ phase: String = "inProgress") throws -> TurnEvidence {
        let before = try header(phase)
        return try TurnEvidence(thread:task,account:account,before:before,items:items,after:before)
    }
    func testIndependentAttributionAndExactTextAreBothRequired() throws {
        let sample = try evidence(page())
        XCTAssertNil(sample.receipt(for:binding,expectedClientID:nil,expectedText:text,successor:nil))
        XCTAssertNil(sample.receipt(for:binding,expectedClientID:UUID(),expectedText:text,successor:nil))
        XCTAssertNil(sample.receipt(for:binding,expectedClientID:client,expectedText:text,successor:UUID()))
        XCTAssertNil(sample.receipt(for:binding,expectedClientID:client,
                                    expectedText:text.precomposedStringWithCanonicalMapping,successor:nil))
        XCTAssertEqual(sample.receipt(for:binding,expectedClientID:client,expectedText:text,successor:nil)?.1,.started)
        let other = SubmissionBinding(user:"user",workspace:"other",desktop:"fixture",task:task,interruptedTurn:failed)
        XCTAssertNil(sample.receipt(for:other,expectedClientID:client,expectedText:text,successor:nil))
    }
    func testPartialMixedOrAdditionalMessagesDoNotPromoteReceipt() throws {
        let attachment: [[String:Any]] = [["type":"text","text":text],["type":"image","url":"fixture"]]
        let tag: [[String:Any]] = [["type":"text","text":text,"text_elements":[["type":"mention"]]]]
        for data in [page(partial:true),page(["content":attachment]),page(["content":tag]),
                     page(extra:[["id":"second","type":"userMessage"]]),page(["clientId":NSNull()])] {
            let sample = try evidence(data)
            XCTAssertNil(sample.receipt(for:binding,expectedClientID:client,expectedText:text,successor:nil))
        }
    }
    func testRevisionDriftChangedTurnAndWrongEventOwnerInvalidateRead() throws {
        let before = try header()
        for after in [try header(revision:"two"),try header("failed"),try header(previous:UUID())] {
            XCTAssertThrowsError(try TurnEvidence(thread:task,account:account,before:before,items:page(),after:after))
        }
        XCTAssertThrowsError(try header(previous:latest))
        XCTAssertThrowsError(try evidence(["data":[["turnId":failed.uuidString,"item":["type":"userMessage","id":"x"]]]]))
    }
    func testUnfinishedIndependentProjectionCanShowActivityWithoutTerminalStatus() throws {
        let data = page(extra:[["id":"reply","type":"agentMessage","text":"已开始"]])
        let sample = try evidence(data,"interrupted")
        XCTAssertEqual(sample.phase,.unresolved)
        XCTAssertTrue(sample.responseObserved)
        XCTAssertNil(sample.receipt(for:binding,expectedClientID:nil,expectedText:text,successor:nil))
        XCTAssertEqual(sample.receipt(for:binding,expectedClientID:client,expectedText:text,successor:nil)?.1,.delivered)
        XCTAssertFalse(sample.diagnostic.contains(client.uuidString))
        XCTAssertFalse(sample.diagnostic.contains(text))
    }
    func testCompletePageWithoutUserMessageIsRunningButHasNoReceipt() throws {
        let data = eventPage([
            ["id":"tool","type":"functionCallOutput","output":"fixture"],
            replyItem()
        ])
        let sample = try evidence(data)
        XCTAssertEqual(sample.phase,.running)
        XCTAssertTrue(sample.complete)
        XCTAssertEqual(sample.latest,latest)
        XCTAssertEqual(sample.previousQuotaFailure,failed)
        XCTAssertNil(sample.receipt(for:binding,expectedClientID:client,expectedText:text,successor:nil))
    }

    func userItem(_ id: String = "msg", changes: [String:Any] = [:]) -> [String:Any] {
        let content: [[String:Any]] = [["type":"text","text":text]]
        var item: [String:Any] = ["id":id,"type":"userMessage","clientId":client.uuidString,
                                  "content":content]
        item.merge(changes,uniquingKeysWith:{ _,new in new })
        return item
    }
    func replyItem(_ id: String = "reply") -> [String:Any] {
        ["id":id,"type":"agentMessage","text":"已开始"]
    }
    func eventPage(_ items: [[String:Any]], nextCursor: Any? = NSNull()) -> [String:Any] {
        var result: [String:Any] = [
            "data": items.map { ["turnId":latest.uuidString,"item":$0] as [String:Any] }
        ]
        if let nextCursor = nextCursor { result["nextCursor"] = nextCursor }
        return result
    }
    func paginated(_ pages: [[String:Any]], phase: String = "inProgress",
                   before: TurnEvidence.Headers? = nil,
                   afterHeaders: (() throws -> TurnEvidence.Headers)? = nil)
        throws -> (evidence: TurnEvidence, requests: [String?]) {
        let initial: TurnEvidence.Headers
        if let before = before { initial = before } else { initial = try header(phase) }
        var requests: [String?] = []
        var index = 0
        let sample = try TurnEvidence(thread: task, account: account, before: initial, fetchPage: { cursor in
            requests.append(cursor)
            guard index < pages.count else { throw Problem("意外的翻页请求") }
            let current = pages[index]
            index += 1
            return current
        }, readAfter: {
            if let afterHeaders = afterHeaders { return try afterHeaders() }
            return initial
        })
        return (sample, requests)
    }

    func testPaginationReadsAcrossPagesWithExactAttributionAndResponseEvidence() throws {
        let first = eventPage([userItem()], nextCursor: "cursor-2")
        let second = eventPage([
            replyItem(),
            ["id":"tool","type":"commandExecution","aggregatedOutput":"工具输出"]
        ], nextCursor: NSNull())
        let loaded = try paginated([first, second])
        XCTAssertEqual(loaded.requests, [nil, "cursor-2"])
        XCTAssertTrue(loaded.evidence.complete)
        XCTAssertTrue(loaded.evidence.responseObserved)
        XCTAssertEqual(loaded.evidence.receipt(for: binding, expectedClientID: client,
                                               expectedText: text, successor: nil)?.0, latest)
        XCTAssertEqual(loaded.evidence.receipt(for: binding, expectedClientID: client,
                                               expectedText: text, successor: nil)?.1, .started)
        XCTAssertNil(loaded.evidence.receipt(for: binding, expectedClientID: client,
                                             expectedText: text.precomposedStringWithCanonicalMapping, successor: nil))
        XCTAssertNil(loaded.evidence.receipt(for: binding, expectedClientID: UUID(),
                                             expectedText: text, successor: nil))
    }

    func testGlobalFirstMessageAndAdditionalUserMessageAcrossPages() throws {
        let extra = try paginated([
            eventPage([userItem("first")], nextCursor: "2"),
            eventPage([userItem("second")], nextCursor: NSNull())
        ])
        XCTAssertTrue(extra.evidence.complete)
        XCTAssertNil(extra.evidence.receipt(for: binding, expectedClientID: client,
                                            expectedText: text, successor: nil))

        let lateFirst = try paginated([
            eventPage([["id":"tool","type":"commandExecution"]], nextCursor: "2"),
            eventPage([userItem()], nextCursor: NSNull())
        ])
        XCTAssertTrue(lateFirst.evidence.complete)
        XCTAssertNil(lateFirst.evidence.receipt(for: binding, expectedClientID: client,
                                                expectedText: text, successor: nil))
    }

    func testDuplicateItemIDAndWrongOwnerAcrossPagesInvalidateRead() throws {
        XCTAssertThrowsError(try paginated([
            eventPage([userItem("same")], nextCursor: "2"),
            eventPage([replyItem("same")], nextCursor: NSNull())
        ]))
        let wrong: [String:Any] = [
            "data": [["turnId":failed.uuidString,"item":replyItem()] as [String:Any]],
            "nextCursor": NSNull()
        ]
        XCTAssertThrowsError(try paginated([
            eventPage([userItem()], nextCursor: "2"),
            wrong
        ]))
    }

    func testCursorCycleStopsWithoutConfirmation() throws {
        let looped = try paginated([
            eventPage([userItem(), replyItem("r1")], nextCursor: "a"),
            eventPage([replyItem("r2")], nextCursor: "b"),
            eventPage([replyItem("r3")], nextCursor: "a"),
            eventPage([replyItem("r4")], nextCursor: NSNull())
        ])
        XCTAssertEqual(looped.requests, [nil, "a", "b"])
        XCTAssertFalse(looped.evidence.complete)
        XCTAssertNil(looped.evidence.receipt(for: binding, expectedClientID: client,
                                             expectedText: text, successor: nil))
    }

    func testPageLimitKeepsContinuationIncompleteButAcceptsFourthPageNull() throws {
        let continued: [[String:Any]] = (1...5).map { index in
            let items: [[String:Any]] = index == 1 ? [userItem()] : [replyItem("reply-\(index)")]
            let next: Any = index == 5 ? NSNull() : "p\(index + 1)"
            return eventPage(items, nextCursor: next)
        }
        let bounded = try paginated(continued)
        XCTAssertEqual(bounded.requests, [nil, "p2", "p3", "p4"])
        XCTAssertTrue(bounded.evidence.diagnostic.contains("pagesRead=4 eventsRead=4"))
        XCTAssertFalse(bounded.evidence.complete)
        XCTAssertNil(bounded.evidence.receipt(for: binding, expectedClientID: client,
                                              expectedText: text, successor: nil))

        var terminal = Array(continued.prefix(4))
        terminal[3] = eventPage([replyItem("last")], nextCursor: NSNull())
        let confirmed = try paginated(terminal)
        XCTAssertEqual(confirmed.requests, [nil, "p2", "p3", "p4"])
        XCTAssertTrue(confirmed.evidence.complete)
        XCTAssertEqual(confirmed.evidence.receipt(for: binding, expectedClientID: client,
                                                  expectedText: text, successor: nil)?.1, .started)
    }

    func testAmbiguousContinuationAndOversizedPageNeverConfirm() throws {
        var missing = eventPage([userItem(), replyItem()])
        missing.removeValue(forKey: "nextCursor")
        for page in [missing,
                     eventPage([userItem(), replyItem()], nextCursor: 7),
                     eventPage([userItem(), replyItem()], nextCursor: " \n\t")] {
            let loaded = try paginated([page])
            XCTAssertEqual(loaded.requests, [nil])
            XCTAssertFalse(loaded.evidence.complete)
            XCTAssertNil(loaded.evidence.receipt(for: binding, expectedClientID: client,
                                                 expectedText: text, successor: nil))
        }

        let empty = try paginated([
            eventPage([userItem()], nextCursor: "2"),
            eventPage([], nextCursor: "3"),
            eventPage([replyItem()], nextCursor: NSNull())
        ])
        XCTAssertEqual(empty.requests, [nil, "2"])
        XCTAssertFalse(empty.evidence.complete)
        XCTAssertNil(empty.evidence.receipt(for: binding, expectedClientID: client,
                                            expectedText: text, successor: nil))

        let oversized = [userItem()] + (1...16).map { replyItem("r\($0)") }
        XCTAssertThrowsError(try paginated([eventPage(oversized)]))
        XCTAssertThrowsError(try paginated([
            eventPage([userItem()], nextCursor: "2"),
            eventPage(oversized, nextCursor: NSNull())
        ]))
    }

    func testPaginationKeepsRevisionAndAccountScopeChecks() throws {
        let before = try header()
        let pageThatWouldMatch = eventPage([userItem(), replyItem()])
        XCTAssertThrowsError(try paginated([pageThatWouldMatch], before: before, afterHeaders: {
            try self.header(revision: "two")
        }))
        XCTAssertThrowsError(try paginated([pageThatWouldMatch], before: before, afterHeaders: {
            try self.header("failed")
        }))
        let changed = Account(identity:"fixture",label:"fixture",userID:"other",selectedID:"route")
        let scoped = try TurnEvidence(thread: task, account: changed, before: before, fetchPage: { _ in
            pageThatWouldMatch
        }, readAfter: { before })
        XCTAssertNil(scoped.receipt(for: binding, expectedClientID: client,
                                    expectedText: text, successor: nil))
    }
}
