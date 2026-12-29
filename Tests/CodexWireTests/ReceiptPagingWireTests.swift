import XCTest
import Foundation
import ResumeCore
@testable import CodexWire

final class ReceiptPagingWireTests: XCTestCase {
    let thread = UUID(), latest = UUID(), failed = UUID(), client = UUID()
    let text = "  原稿\ne\u{301}  \n"
    var binding: SubmissionBinding {
        .init(user: "user", workspace: "route", desktop: "fixture", task: thread, interruptedTurn: failed)
    }
    func receipt(_ rpc: RPC) throws -> (UUID, SubmissionJournal.Receipt)? {
        try rpc.turnEvidence(thread).receipt(for: binding, expectedClientID: client, expectedText: text, successor: nil)
    }
    func withMock(_ mode: String, _ body: (RPC) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("receipt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let exe = dir.appendingPathComponent("mock.py")
        let script = scriptTemplate
            .replacingOccurrences(of: "__MODE__", with: mode)
            .replacingOccurrences(of: "__THREAD__", with: thread.uuidString.lowercased())
            .replacingOccurrences(of: "__LATEST__", with: latest.uuidString.lowercased())
            .replacingOccurrences(of: "__FAILED__", with: failed.uuidString.lowercased())
            .replacingOccurrences(of: "__CLIENT__", with: client.uuidString.lowercased())
        try script.write(to: exe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)
        try body(RPC(binary: exe, timeout: 5))
    }
    func testTwoPagesConfirmStarted() throws {
        try withMock("ok") { rpc in
            let sample = try rpc.turnEvidence(thread)
            XCTAssertEqual(sample.phase, .running)
            XCTAssertEqual(sample.previousQuotaFailure, failed)
            XCTAssertTrue(sample.complete)
            XCTAssertTrue(sample.responseObserved)
            let r = sample.receipt(for: binding, expectedClientID: client, expectedText: text, successor: nil)
            XCTAssertEqual(r?.0, latest)
            XCTAssertEqual(r?.1, .started)
        }
    }
    func testCrossPageSecondUserMessageNotConfirmed() throws {
        try withMock("extraUser") { rpc in
            XCTAssertNil(try receipt(rpc))
        }
    }
    func testSecondHeaderRevisionChangeNotConfirmed() throws {
        try withMock("rev2") { rpc in
            XCTAssertThrowsError(try receipt(rpc)) { error in
                XCTAssertEqual((error as? Problem)?.message,"读取期间回合或账号已变化")
            }
        }
    }
    func testPermissionChangeStopsBeforeSecondPage() throws {
        for mode in ["switchAccount","invisible"] {
            try withMock(mode) { rpc in
                XCTAssertThrowsError(try receipt(rpc)) { error in
                    if mode == "switchAccount" {
                        guard case .identity = error as? ResumeWatch.Stop else { return XCTFail("应识别账号变化") }
                    } else {
                        guard case .notVisible = error as? ThreadScopeError else { return XCTFail("应识别任务范围变化") }
                    }
                }
                XCTAssertEqual(try rpc.call("fixture/pages")["count"] as? Int,1)
            }
        }
    }
}

private let scriptTemplate = #"""
#!/usr/bin/env python3
import sys, json
MODE, THREAD, LATEST, FAILED, CLIENT = "__MODE__", "__THREAD__", "__LATEST__", "__FAILED__", "__CLIENT__"
TEXT = "  原稿\ne\u0301  \n"
turns = items = 0
def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n"); sys.stdout.flush()
def ok(i, r): send({"id": i, "result": r})
def fail(i, c, m): send({"id": i, "error": {"code": c, "message": m}})
def headers():
    new = {"id": LATEST, "items": [], "itemsView": "notLoaded", "status": "inProgress", "completedAt": None, "error": None}
    old = {"id": FAILED, "items": [], "itemsView": "notLoaded", "status": "failed", "error": {"codexErrorInfo": "usageLimitExceeded"}}
    rev = "rev-two" if MODE == "rev2" and turns > 1 else "rev-one"
    return {"data": [new, old], "itemsRevision": rev}
def page1():
    msg = {"id": "msg", "type": "userMessage", "clientId": CLIENT, "content": [{"type": "text", "text": TEXT}]}
    rows = [{"turnId": LATEST, "item": msg}] + [{"turnId": LATEST, "item": {"id": "evt-%d" % n, "type": "commandExecution"}} for n in range(15)]
    return {"data": rows, "nextCursor": "next-1"}
def page2():
    if MODE == "extraUser":
        item = {"id": "msg2", "type": "userMessage", "clientId": CLIENT, "content": [{"type": "text", "text": TEXT}]}
    else:
        item = {"id": "reply", "type": "agentMessage", "text": "已开始"}
    return {"data": [{"turnId": LATEST, "item": item}], "nextCursor": None}
for line in sys.stdin:
    try: req = json.loads(line)
    except Exception: continue
    if "id" not in req: continue
    rid, method, p = req["id"], req.get("method"), req.get("params") or {}
    if method == "initialize": ok(rid, {})
    elif method == "fixture/pages": ok(rid, {"count": items})
    elif method == "account/read":
        route = "other" if MODE == "switchAccount" and items else "route"
        ok(rid, {"account": {"type": "chatgpt", "email": "fixture"}, "userId": "user", "workspaceRouting": {"chatgptAccountId": route}})
    elif method == "thread/list":
        if p.get("includedThreadIds") != [THREAD] or p.get("currentAccountOnly") is not True or p.get("archived") is not False: fail(rid, 10, "thread list scope")
        elif MODE == "invisible" and items: ok(rid, {"data": [], "nextCursor": None})
        else: ok(rid, {"data": [{"id": THREAD, "source": "cli", "status": {"type": "idle"}}], "nextCursor": None})
    elif method == "thread/read":
        if p.get("threadId") != THREAD: fail(rid, 11, "thread read id")
        else: ok(rid, {"thread": {"id": THREAD, "source": "cli"}})
    elif method == "thread/turns/list":
        if p.get("threadId") != THREAD: fail(rid, 12, "header thread id")
        else:
            turns += 1; ok(rid, headers())
    elif method == "thread/items/list":
        if (p.get("threadId") != THREAD or p.get("turnId") != LATEST or p.get("sortDirection") != "asc" or p.get("limit") != 16):
            fail(rid, 13, "items request mismatch"); continue
        items += 1
        if items == 1:
            if "cursor" in p: fail(rid, 14, "unexpected cursor")
            else: ok(rid, page1())
        elif items == 2:
            if p.get("cursor") != "next-1": fail(rid, 15, "wrong cursor")
            else: ok(rid, page2())
        else: fail(rid, 16, "unexpected page")
    else: fail(rid, 17, "unsupported")
"""#
