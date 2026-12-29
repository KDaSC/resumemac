import XCTest
@testable import ResumeMac
@testable import CodexWire

final class IndexedScanTests: XCTestCase {
    private func id(_ n: Int) -> UUID {
        UUID(uuidString: "aaaaaaa\(n)-1111-4111-8111-111111111111")!
    }

    // A private stdio peer. Rows 1 and 2 model the redacted build 46709
    // interruption and the same error followed by a newer turn.
    private func fixture(rejectList: Bool = false) throws -> RPC {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".py")
        try """
        #!/usr/bin/env python3
        import json,sys
        ids=['aaaaaaa%d-1111-4111-8111-111111111111'%i for i in range(10)]
        reads=[]
        headers=[]
        lists=0
        def row(i):
            t={'id':ids[i],'source':'vscode','threadSource':'agent_created_thread',
               'status':{'type':'notLoaded'},'ephemeral':False,'parentThreadId':None,
               'name':'private-title','preview':'private-message'}
            if i==3: t['source']={'subAgent':'review'}
            if i==4: t['parentThreadId']=ids[1]
            return t
        for line in sys.stdin:
            q=json.loads(line)
            if 'id' not in q: continue
            method=q['method']; p=q['params']; result={}
            if method=='account/read':
                result={'userId':'private-user','account':{'type':'chatgpt','email':'private-email'},
                        'workspaceRouting':{'chatgptAccountId':'private-account'}}
            elif method=='account/rateLimits/read':
                result={'accountId':'private-account','ordinaryUsageAllowed':False,
                        'rateLimits':{'primary':{'windowDurationMins':300,'usedPercent':100},
                                      'secondary':{'windowDurationMins':10080,'usedPercent':25}}}
            elif method=='thread/list':
                lists+=1
                scoped=(p.get('currentAccountOnly') is True and p.get('useStateDbOnly') is True
                        and p.get('archived') is False and p.get('sortKey')=='updated_at')
                if not scoped or \(rejectList ? "True" : "False"):
                    print(json.dumps({'id':q['id'],'error':{'code':-32602,'message':'private-error'}}),flush=True)
                    continue
                if 'includedThreadIds' in p:
                    assert len(p['includedThreadIds'])==1
                    i=ids.index(p['includedThreadIds'][0])
                    result={'data':[] if i==8 else [row(1 if i==9 else i)]}
                elif 'cursor' in p:
                    assert p['limit']==25 and p['cursor']=='second'
                    result={'data':[row(7)]}
                else:
                    assert p['limit'] in (20,25)
                    result={'data':[row(i) for i in [2,5,1,3,4,6]],'nextCursor':'second'}
            elif method=='thread/read':
                i=ids.index(p['threadId']); reads.append(i)
                t=row(i)
                if i==5: t['source']={'subAgent':'compact'}
                t['turns']=[{'id':'failure','status':'failed','error':{
                     'codexErrorInfo':'usageLimitExceeded','message':'private-error'}}]
                if i==2: t['turns'].append({'id':'later','status':'interrupted','error':None})
                if not p['includeTurns']: t['turns']=[]
                result={'thread':t}
            elif method=='thread/turns/list':
                assert p['itemsView']=='notLoaded' and p['sortDirection']=='desc' and p['limit']==2
                i=ids.index(p['threadId']); headers.append(i)
                head={'id':ids[0],'itemsView':'notLoaded','items':[],'status':'failed',
                      'error':{'codexErrorInfo':'usageLimitExceeded'}}
                data=[head]
                if i==2: data.insert(0,dict(head,id=ids[1],status='interrupted',error=None))
                result={'data':data,'itemsRevision':None if i==6 else 'snapshot'}
            elif method=='fixture/counts':
                result={'reads':reads,'headers':headers,'lists':lists}
            else: assert method=='initialize'
            print(json.dumps({'id':q['id'],'result':result}),flush=True)
        """.write(to:file, atomically:true, encoding:.utf8)
        try FileManager.default.setAttributes([.posixPermissions:0o700], ofItemAtPath:file.path)
        addTeardownBlock { try FileManager.default.removeItem(at:file) }
        return try RPC(binary:file, timeout:2)
    }

    func testReadOnlySummaryUsesLatestTurnAndRedacts() throws {
        let rpc = try fixture()
        let positive = try Launcher.readOnlyCheck(rpc, target:id(1))
        XCTAssertTrue(positive.contains("batchCandidates=1 morePending=true"))
        XCTAssertTrue(positive.contains("targetInRecent=true targetQuotaInterrupted=true targetInFirstBatch=true"))
        let continued = try Launcher.readOnlyCheck(rpc, target:id(2))
        XCTAssertTrue(continued.contains("targetInRecent=true targetQuotaInterrupted=false targetInFirstBatch=false"))
        let later = try Launcher.readOnlyCheck(rpc, target:id(7))
        XCTAssertTrue(later.contains("targetInRecent=false targetQuotaInterrupted=true targetInFirstBatch=false"))
        for output in [positive, continued, later] {
            XCTAssertFalse(output.contains("private-"))
            XCTAssertFalse(output.lowercased().contains("aaaaaaa"))
        }
    }

    func testIndexedPaginationKeepsScopeAndThreeDetailBudget() throws {
        let rpc = try fixture()
        XCTAssertEqual(try rpc.recentJobs().map(\.id), [2,5,1,6].map(id))
        let first = try rpc.candidates()
        XCTAssertEqual(first.jobs.map(\.id), [id(1)])
        XCTAssertEqual(try rpc.call("fixture/counts")["reads"] as? [Int], [2,5,1])
        let second = try rpc.candidates(startingAt:first.nextCursor)
        XCTAssertEqual(second.jobs.map(\.id), [id(6)])
        XCTAssertEqual(second.nextCursor, "second")
        let third = try rpc.candidates(startingAt:second.nextCursor)
        XCTAssertEqual(third.jobs.map(\.id), [id(7)])
        XCTAssertNil(third.nextCursor)
        XCTAssertEqual(try rpc.call("fixture/counts")["reads"] as? [Int], [2,5,1,6,7])
    }

    func testSelectedJobUsesBoundedHeadersAndNeverFallsBackToOldFailure() throws {
        let rpc = try fixture()
        XCTAssertTrue(try rpc.selectedJob(id(1)).resumable)
        XCTAssertFalse(try rpc.selectedJob(id(2)).resumable)
        XCTAssertThrowsError(try rpc.selectedJob(id(6)))
        XCTAssertEqual(try rpc.call("fixture/counts")["headers"] as? [Int],[1,2,6])
    }

    func testScopedMissMismatchAndSubagentsNeverReadDetail() throws {
        let rpc = try fixture()
        for n in [8,9,3,4] {
            XCTAssertThrowsError(try rpc.selectedJob(id(n))) { error in
                XCTAssertTrue(error is ThreadScopeError)
            }
        }
        XCTAssertEqual(try rpc.call("fixture/counts")["reads"] as? [Int], [])
        XCTAssertThrowsError(try rpc.selectedJob(id(5)))
    }

    func testRejectedScopeNeverRetriesUnfiltered() throws {
        let rpc = try fixture(rejectList:true)
        XCTAssertThrowsError(try rpc.recentJobs())
        XCTAssertThrowsError(try rpc.candidates())
        XCTAssertThrowsError(try rpc.selectedJob(id(1))) { error in
            XCTAssertTrue(error.localizedDescription.contains("无法确认当前账号"))
            XCTAssertFalse(error.localizedDescription.contains("private-"))
        }
        let counts = try rpc.call("fixture/counts")
        XCTAssertEqual(counts["lists"] as? Int, 3)
        XCTAssertEqual(counts["reads"] as? [Int], [])
    }
}
