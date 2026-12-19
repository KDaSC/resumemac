import Foundation
import XCTest
@testable import CodexWire

final class TransportTests: XCTestCase {
    private func fixture(_ body: String) throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".py")
        try body.write(to:path, atomically:true, encoding:.utf8)
        try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:path.path)
        addTeardownBlock { try FileManager.default.removeItem(at:path) }
        return path
    }
    private static func server(_ cases: String) -> String {
        let rows = cases.split(separator:"\n")
        let indent = rows.map { $0.prefix(while: { $0 == " " }).count }.min() ?? 0
        let injected = rows.map { "    " + $0.dropFirst(indent) }.joined(separator:"\n")
        return """
        #!/usr/bin/env python3
        import json,sys,time
        account_calls = 0
        def out(p):
            sys.stdout.write(json.dumps(p)+'\\n')
            sys.stdout.flush()
        for line in sys.stdin:
            x=json.loads(line)
            if 'id' not in x: continue
            r={'id':x['id'],'result':{}}
            m=x['method']
        """ + "\n" + injected + "\n    out(r)\n"
    }
    func testShortResponseAndBufferedNotifications() throws {
        let exe = try fixture(Self.server("""
            out({'method':'irrelevant','params':{}})
            if m == 'account/read': r['result']={'account':{'type':'chatgpt','email':'test@example.invalid'}}
            if m == 'account/rateLimits/read':
                r['result']={'rateLimitsByLimitId':{'codex':{'primary':{'windowDurationMins':300,'usedPercent':69,'resetsAt':1700000000},'secondary':{'windowDurationMins':10080,'usedPercent':100,'resetsAt':1700040000}}}}
        """))
        let u = try RPC(binary:exe,timeout:2).usage()
        XCTAssertEqual(u.windows.map(\.period),[300,10080])
        XCTAssertEqual(u.windows.map(\.used),[69,100])
        XCTAssertFalse(u.allowed)
        XCTAssertEqual(u.exhausted.first!,Date(timeIntervalSince1970:1700040000))
    }
    func testTimeoutIncludesMethodAndDoesNotHang() throws {
        let exe = try fixture(Self.server("""
            if m == 'thread/list': continue
        """))
        let rpc = try RPC(binary:exe,timeout:3)
        let start = Date()
        XCTAssertThrowsError(try rpc.call("thread/list")) { error in
            XCTAssertEqual((error as? WireTimeout)?.method,"thread/list")
        }
        XCTAssertLessThan(Date().timeIntervalSince(start),5)
        XCTAssertNoThrow(try rpc.call("account/read"))
    }
    func testAccountChangeWhileReadingFailsClosed() throws {
        let exe = try fixture(Self.server("""
            if m == 'account/read':
                account_calls += 1
                r['result']={'account':{'type':'chatgpt','email':str(account_calls)+'@example.invalid'}}
        """))
        XCTAssertThrowsError(try RPC(binary:exe,timeout:2).usage()) { error in
            XCTAssertEqual(error.localizedDescription,"账号已变更")
        }
    }
    func testDoNotMistakeOtherBucketOrMissingWeekForSharedAllowance() throws {
        let exe = try fixture(Self.server("""
            if m == 'account/read': r['result']={'account':{'type':'chatgpt','email':'test@example.invalid'}}
            if m == 'account/rateLimits/read':
                r['result']={'rateLimitsByLimitId':{'codex':{'primary':{'windowDurationMins':300,'usedPercent':1}},'other':{'secondary':{'windowDurationMins':10080,'usedPercent':0}}}}
        """))
        XCTAssertThrowsError(try RPC(binary:exe,timeout:2).usage()) { error in
            XCTAssertEqual(error.localizedDescription,"5 小时或每周额度不完整")
        }
    }
    func testGlobalScanDoesNotResumeCompletedRunningOrWrongModelTasks() throws {
        let exe = try fixture(Self.server("""
        ids=['00000000-0000-0000-0000-00000000000'+str(k) for k in range(4)]
        if m == 'thread/list':
            r['result']={'data':[{'id':v,'source':'vscode','status':{'type':'active' if i == 1 else 'idle'}} for i,v in enumerate(ids)],'nextCursor':'page2'}
        if m == 'thread/read':
            v=x['params']['threadId']
            i=ids.index(v)
            status=['completed','interrupted','failed','interrupted'][i]
            error={'message':'This model is unavailable'} if i == 2 else None
            r['result']={'thread':{'id':v,'status':{'type':'idle'},'turns':[{'id':v,'status':status,'error':error}]}}
        """))
        let page = try RPC(binary:exe, timeout:2).candidates()
        XCTAssertEqual(page.jobs.count,1)
        XCTAssertEqual(page.jobs[0].id.uuidString,"00000000-0000-0000-0000-000000000003")
        XCTAssertEqual(page.nextCursor,"page2")
    }
    func testInstalledCodexReadOnlyInIsolatedProfile() throws {
        guard let path = ProcessInfo.processInfo.environment["RESUME_CLOUD_TEST_CODEX"] else {
            throw XCTSkip("仅云端隔离环境运行")
        }
        let rpc = try RPC(binary:URL(fileURLWithPath:path),timeout:8)
        XCTAssertNil(try rpc.account())
        let list = try rpc.call("thread/list", ["limit": 2, "archived": false])
        XCTAssertEqual((list["data"] as? [[String:Any]])?.count,0)
    }
    func testReceiptRequiresExactUserMessageInNewestTurn() throws {
        let exe = try fixture(Self.server(""))
        let rpc = try RPC(binary:exe,timeout:2)
        let thread: [String:Any] = ["turns":[["id":"a","status":"completed","items":[["type":"userMessage","content":[["text":"继续"]]]]],
                                                ["id":"b","status":"inProgress","items":[["type":"agentMessage","text":"继续"]]]]]
        let receipt = rpc.latest(thread,matching:"继续")
        XCTAssertEqual(receipt?.id,"b")
        XCTAssertEqual(receipt?.hasUserMessage,false)
    }
}
