import Foundation
import XCTest
@testable import CodexWire

final class QueueRegressionTests: XCTestCase {
    func testTimeoutDoesNotBlockLaterItemsAndContinuationRetainsRetry() throws {
        let exe = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".py")
        try """
        #!/usr/bin/env python3
        import json,sys
        reads=0
        ids=['00000000-0000-0000-0000-00000000000'+str(i) for i in range(1,5)]
        for line in sys.stdin:
            x=json.loads(line)
            if 'id' not in x: continue
            m=x['method']; r={}
            if m=='thread/list':
                r={'data':[{'id':v,'source':{'custom':'chatgpt'},'status':{'type':'idle'}} for v in ids]}
            if m=='thread/read':
                v=x['params']['threadId']
                if v==ids[0]:
                    reads+=1
                    if reads==1: continue
                r={'thread':{'id':v,'status':{'type':'idle'},'turns':[{'id':'failed','status':'failed','error':{'codexErrorInfo':'usageLimitExceeded','message':'quota'}}]}}
            print(json.dumps({'id':x['id'],'result':r}),flush=True)
        """.write(to:exe,atomically:true,encoding:.utf8)
        try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:exe.path)
        defer { try? FileManager.default.removeItem(at:exe) }
        let rpc = try RPC(binary:exe,timeout:2)
        let before = Date()
        let first = try rpc.candidates()
        XCTAssertLessThan(Date().timeIntervalSince(before),4)
        XCTAssertEqual(first.jobs.map { $0.id.uuidString.suffix(1) },["2","3"])
        XCTAssertNotNil(first.nextCursor)
        let second = try rpc.candidates(startingAt:first.nextCursor)
        XCTAssertEqual(second.jobs.map { $0.id.uuidString.suffix(1) },["4"])
        XCTAssertNotNil(second.nextCursor)
        let third = try rpc.candidates(startingAt:second.nextCursor)
        XCTAssertEqual(third.jobs.map { $0.id.uuidString.suffix(1) },["1"])
        XCTAssertNil(third.nextCursor)
    }
}
