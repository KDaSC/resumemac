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
    func testQuotaClockUsesRequestStartEvenIfReplyCrossesDeadline() throws {
        let exe = try fixture(Self.server("""
            if m == 'account/read': r['result']={'account':{'type':'chatgpt','email':'test@example.invalid'}}
            if m == 'account/rateLimits/read':
                before_reply = time.time()
                time.sleep(.03)
                r['result']={'rateLimits':{'primary':{'windowDurationMins':300,'usedPercent':2},
                                         'secondary':{'windowDurationMins':10080,'usedPercent':5}}}
            if m == 'fixture/boundary': r['result']={'time':before_reply}
        """))
        let rpc = try RPC(binary:exe,timeout:2)
        let sample = try rpc.usage()
        let during = try XCTUnwrap(rpc.call("fixture/boundary")["time"] as? Double)
        XCTAssertLessThanOrEqual(sample.sampledAt.timeIntervalSince1970,during)
    }

    func testMalformedQuotaCannotBridgeNumbersBooleansOrIgnoreBrokenBuckets() throws {
        let exe = try fixture(Self.server("""
            if m == 'account/read': r['result']={'account':{'type':'chatgpt','email':'test@example.invalid'}}
            if m == 'account/rateLimits/read':
                account_calls+=1
                b={'primary':{'windowDurationMins':300,'usedPercent':3},
                   'secondary':{'windowDurationMins':10080,'usedPercent':8}}
                q={'ordinaryUsageAllowed':True,'rateLimits':b}
                if account_calls==1: q['ordinaryUsageAllowed']=1
                if account_calls==2: b['primary']['usedPercent']=False
                if account_calls==3: q['rateLimitsByLimitId']={'codex':b,'other':False}
                if account_calls==4: q['rateLimitsByLimitId']={'codex':b,'other':{'primary':False}}
                if account_calls==5: b['secondary'].update(usedPercent=100,resetsAt=True)
                r['result']=q
        """))
        let rpc = try RPC(binary:exe,timeout:2)
        XCTAssertNil(try rpc.usage().ordinaryUsageAllowed)
        XCTAssertThrowsError(try rpc.usage())
        XCTAssertThrowsError(try rpc.usage())
        XCTAssertFalse(try rpc.usage().allowed)
        XCTAssertNil(try rpc.usage().windows[1].reset)
        XCTAssertTrue(try rpc.usage().allowed)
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
            status=['completed','interrupted','failed','failed'][i]
            error={'message':'This model is unavailable'} if i == 2 else ({'codexErrorInfo':'usageLimitExceeded','message':'Quota unavailable'} if i == 3 else None)
            r['result']={'thread':{'id':v,'status':{'type':'idle'},'turns':[{'id':v,'status':status,'error':error}]}}
        """))
        let page = try RPC(binary:exe, timeout:2).candidates()
        XCTAssertEqual(page.jobs.filter(\.resumable).map { $0.id.uuidString },["00000000-0000-0000-0000-000000000003"])
        XCTAssertEqual(page.jobs.filter(\.modelBlocked).map { $0.id.uuidString },["00000000-0000-0000-0000-000000000002"])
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

extension TransportTests {
    func testDelayedReceiptMatchesOnlyImmediateSuccessor() {
        func row(_ id: String, _ text: String, status: String = "inProgress") -> [String: Any] {
            ["id":id, "status":status, "items":[["type":"userMessage","content":[["type":"text","text":text]]]]]
        }
        let old = row("old","未完成", status:"interrupted")
        let fresh = row("next","继续")
        let different = row("other","手动消息")
        XCTAssertNil(RPC.successorReceipt(["turns":[old]],after:"old") { $0 == "继续" })
        XCTAssertEqual(RPC.successorReceipt(["turns":[old,fresh,different]],after:"old") { $0 == "继续" }?.id, "next")
        XCTAssertNil(RPC.successorReceipt(["turns":[old,different,fresh]],after:"old") { $0 == "继续" })
        XCTAssertNil(RPC.successorReceipt(["turns":[fresh]],after:"old") { $0 == "继续" })
    }
}

extension TransportTests {
    func testBackendPermissionMatrixThroughProductionParser() throws {
        for permission in ["False", "None", "True"] {
            for restricted in [false, true] {
                let exe = try fixture(Self.server("""
                    if m == 'account/read': r['result']={'userId':'fixture-user','account':{'type':'chatgpt','email':'fixture@example.invalid','workspaceName':'fixture'}}
                    if m == 'account/rateLimits/read':
                        r['result']={'ordinaryUsageAllowed':\(permission),'rateLimitsByLimitId':{'codex':{'rateLimitReachedType':\(restricted ? "'workspace_member_usage_limit_reached'" : "None"),'primary':{'windowDurationMins':300,'usedPercent':23},'secondary':{'windowDurationMins':10080,'usedPercent':43}}}}
                """))
                XCTAssertEqual(try RPC(binary:exe, timeout:2).usage().allowed, permission == "True" && !restricted)
            }
        }
    }
    func testObjectDesktopSourceIsDiscovered() throws {
        let exe = try fixture(Self.server("""
            v='00000000-0000-0000-0000-000000000001'
            if m == 'thread/list': r['result']={'data':[{'id':v,'source':{'custom':'chatgpt'},'status':{'type':'idle'}}]}
            if m == 'thread/read': r['result']={'thread':{'id':v,'status':{'type':'idle'},'turns':[{'id':'old','status':'failed','error':{'codexErrorInfo':'usageLimitExceeded','message':'Quota unavailable'}}]}}
        """))
        XCTAssertEqual(try RPC(binary:exe,timeout:2).candidates().jobs.count, 1)
    }
}
