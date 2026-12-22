import XCTest
@testable import ResumeCore

@MainActor final class LocalNoticeTests: XCTestCase {
    enum Failure: Error { case injected }
    final class Center: LocalNoticeCenter {
        var permission = true
        var failAuthorization = false
        var failDelivery = false
        var delivered: [LocalNotice] = []
        func authorize() async throws -> Bool {
            if failAuthorization { throw Failure.injected }
            return permission
        }
        func deliver(_ notice: LocalNotice) async throws {
            if failDelivery { throw Failure.injected }
            delivered.append(notice)
        }
    }
    func testDeniedOrFailedAuthorizationDoesNotAttemptDelivery() async {
        let notice = LocalNotice(title: "fixture", body: "fixture")
        let center = Center()
        center.permission = false
        let denied = await NoticePipeline.send(notice, through: center)
        XCTAssertEqual(denied, .permissionDenied)
        XCTAssertTrue(center.delivered.isEmpty)
        center.failAuthorization = true
        let failed = await NoticePipeline.send(notice, through: center)
        XCTAssertEqual(failed, .authorizationFailed)
        XCTAssertTrue(center.delivered.isEmpty)
    }
    func testDeliveryFailureDiagnosticSurvivesEncoding() async throws {
        let center = Center()
        center.failDelivery = true
        let result = await NoticePipeline.send(LocalNotice(title: "fixture", body: "fixture"), through: center)
        XCTAssertEqual(result, .deliveryFailed)
        let row = NoticeDiagnostic(result: result)
        XCTAssertEqual(try JSONDecoder().decode(NoticeDiagnostic.self, from: JSONEncoder().encode(row)), row)
    }
}
