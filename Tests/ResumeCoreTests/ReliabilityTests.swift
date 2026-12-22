import Foundation
import XCTest
@testable import ResumeCore

final class ReliabilityTests: XCTestCase {
    func testFinalCheckFailsClosedAfterQuotaOrContextChanged() {
        XCTAssertEqual(Policy.finalCheck(accountMatches: true, allowance: true, taskMatches: true, inputClear: true, sameWake: true), .ready)
        XCTAssertEqual(Policy.finalCheck(accountMatches: true, allowance: false, taskMatches: true, inputClear: true, sameWake: true), .quota)
        XCTAssertEqual(Policy.finalCheck(accountMatches: true, allowance: nil, taskMatches: true, inputClear: true, sameWake: true), .quotaUnknown)
        XCTAssertEqual(Policy.finalCheck(accountMatches: false, allowance: true, taskMatches: true, inputClear: true, sameWake: true), .account)
        XCTAssertEqual(Policy.finalCheck(accountMatches: true, allowance: true, taskMatches: false, inputClear: true, sameWake: true), .task)
        XCTAssertEqual(Policy.finalCheck(accountMatches: true, allowance: true, taskMatches: true, inputClear: false, sameWake: true), .input)
        XCTAssertEqual(Policy.finalCheck(accountMatches: true, allowance: true, taskMatches: true, inputClear: true, sameWake: false), .wake)
    }

    func testWindowOnlyRetriesWhenLoading() {
        XCTAssertTrue(WindowBlock.loading.shouldRetry)
        for reason in WindowBlock.allCases where reason != .loading {
            XCTAssertFalse(reason.shouldRetry)
        }
    }

    func testReceiptDeadlineAndDelayedConfirmation() {
        let sent = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(ReceiptProgress.resolve(previous: .pending, evidence: nil, now: sent, until: sent.addingTimeInterval(600)), .pending)
        XCTAssertEqual(ReceiptProgress.resolve(previous: .pending, evidence: "inProgress", now: sent.addingTimeInterval(50), until: sent.addingTimeInterval(600)), .started)
        XCTAssertEqual(ReceiptProgress.resolve(previous: .pending, evidence: "failed", now: sent.addingTimeInterval(50), until: sent.addingTimeInterval(600)), .rejected)
        XCTAssertEqual(ReceiptProgress.resolve(previous: .delivered, evidence: nil, now: sent.addingTimeInterval(600), until: sent.addingTimeInterval(600)), .expired)
        XCTAssertEqual(ReceiptProgress.resolve(previous: .pending, evidence: nil, now: sent.addingTimeInterval(600), until: sent.addingTimeInterval(600)), .expired)
    }

    func testPersistedReceiptDoesNotGrantAnotherSend() throws {
        let onDisk = try JSONEncoder().encode(ReceiptProgress.pending)
        let reloaded = try JSONDecoder().decode(ReceiptProgress.self, from: onDisk)
        XCTAssertEqual(reloaded, .pending)
        XCTAssertFalse(Policy.canRetry(.unknown, attempts: 1))
        XCTAssertFalse(Policy.canRetry(.submitted, attempts: 1))
    }
}

final class WatchSessionTests: XCTestCase {
    func testRestoreRequiresOriginalAccountAndNoScopeWidening() {
        let target = UUID()
        let stored = WatchSession(scope: .task(target), accountKey: "original")
        XCTAssertTrue(stored.belongs(to: "original"))
        XCTAssertFalse(stored.belongs(to: "another"))
        XCTAssertEqual(stored.scope.taskID, target)
        XCTAssertNil(WatchScope.all.taskID)
        XCTAssertEqual(try? JSONDecoder().decode(WatchSession.self, from: JSONEncoder().encode(stored)), stored)
    }

    func testBlockingOutcomeRemainsAvailableAfterOrdinaryPolling() {
        let item = WatchOutcome(at: Date(timeIntervalSince1970: 42), kind: .notSent, detail: "没有辅助功能权限")
        XCTAssertEqual(try? JSONDecoder().decode(WatchOutcome.self, from: JSONEncoder().encode(item)), item)
        XCTAssertEqual(item.kind, .notSent)
    }
}

extension WatchSessionTests {
    func testResumeRequiresAnActualQuotaFailure() {
        XCTAssertTrue(Policy.isQuotaInterruption(phase: "failed", message: "You’ve hit your usage limit. Try again at 1:10 AM."))
        XCTAssertTrue(Policy.isQuotaInterruption(phase: "interrupted", message: "rate_limit_exceeded"))
        XCTAssertFalse(Policy.isQuotaInterruption(phase: "interrupted", message: ""))
        XCTAssertFalse(Policy.isQuotaInterruption(phase: "failed", message: "The command failed"))
        XCTAssertFalse(Policy.isQuotaInterruption(phase: "completed", message: "You’ve hit your usage limit"))
    }

    func testConfirmedFailureIsNotReportedAsStarted() {
        let now = Date()
        XCTAssertEqual(ReceiptProgress.resolve(previous: .pending, evidence: "failed", now: now, until: now.addingTimeInterval(60)), .rejected)
        XCTAssertEqual(ReceiptProgress.resolve(previous: .delivered, evidence: "interrupted", now: now, until: now.addingTimeInterval(60)), .rejected)
    }
}
