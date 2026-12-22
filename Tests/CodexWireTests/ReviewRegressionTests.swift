import Foundation
import XCTest
@testable import CodexWire

final class ReviewRegressionTests: XCTestCase {
    func testPermissionCannotBeInferredFromPercentages() {
        let account = Account(identity: "fixture", label: "fixture")
        let windows = [Usage.Window(period: 300, used: 23, reset: nil), Usage.Window(period: 10080, used: 43, reset: nil)]
        for permission: Bool? in [nil, false, true] {
            for clear in [false, true] {
                let u = Usage(account: account, windows: windows, ordinaryUsageAllowed: permission, restrictionsClear: clear, sampledAt: Date())
                XCTAssertEqual(u.allowed, permission == true && clear)
            }
        }
        XCTAssertFalse(Usage(account: account, windows: windows, ordinaryUsageAllowed: true, restrictionsClear: true, sampledAt: Date().addingTimeInterval(-16)).allowed)
        XCTAssertFalse(Usage(account: account, windows: Array(windows.prefix(1)), ordinaryUsageAllowed: true, restrictionsClear: true, sampledAt: Date()).allowed)
    }
    func testStructuredErrorOverridesHistoricalWording() throws {
        let exe = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try "#!/usr/bin/env python3\nimport sys,json\nfor line in sys.stdin:\n x=json.loads(line)\n if 'id' in x: print(json.dumps({'id':x['id'],'result':{}}),flush=True)\n".write(to: exe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)
        defer { try? FileManager.default.removeItem(at: exe) }
        let rpc = try RPC(binary: exe, timeout: 2)
        func job(_ code: String, _ phase: String = "failed", archived: Bool = false) -> Job? {
            rpc.job(["id": UUID().uuidString, "archived": archived, "status": ["type": "idle"], "turns": [["id": "old", "status": phase, "error": ["codexErrorInfo": code, "message": "earlier hit your usage limit"]]]], fallback: "fixture")
        }
        XCTAssertTrue(job("usageLimitExceeded")?.resumable == true)
        XCTAssertFalse(job("internalServerError")?.resumable == true)
        for phase in ["completed", "interrupted", "inProgress"] { XCTAssertFalse(job("usageLimitExceeded", phase)?.resumable == true) }
        XCTAssertNil(job("usageLimitExceeded", archived: true))
    }
}
