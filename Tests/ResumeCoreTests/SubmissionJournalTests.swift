import Foundation
import XCTest
@testable import ResumeCore

final class SubmissionJournalTests: XCTestCase {
    private func folder() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: u) }
        return u
    }
    private func binding() -> SubmissionBinding {
        SubmissionBinding(user: "user", workspace: "workspace", desktop: "desktop-instance", task: UUID(), interruptedTurn: UUID())
    }
    func testOnlyExplicitNonInvocationCanRetryAndOnlyTwice() throws {
        let dir = try folder(), b = binding()
        let journal = SubmissionJournal(directory: dir)
        let first = try journal.reserve(b)
        _ = try journal.prepared(b, token: first.token)
        XCTAssertThrowsError(try journal.reserve(b))
        _ = try journal.finish(b, token: first.token, evidence: .definitelyNotInvoked)
        let restarted = SubmissionJournal(directory: dir)
        let second = try restarted.reserve(b)
        XCTAssertEqual(second.attempt, 2)
        XCTAssertThrowsError(try journal.finish(b, token: first.token, evidence: .definitelyNotInvoked))
        _ = try restarted.finish(b, token: second.token, evidence: .definitelyNotInvoked)
        XCTAssertThrowsError(try SubmissionJournal(directory: dir).reserve(b))
    }
    func testFailureAfterStartKeepsOriginalSuccessorAndNeverReopensSubmission() throws {
        let dir = try folder(), b = binding(), successor = UUID()
        let journal = SubmissionJournal(directory:dir)
        let token = try journal.reserve(b).token
        _ = try journal.prepared(b,token:token)
        _ = try journal.arm(b,token:token)
        _ = try journal.finish(b,token:token,evidence:.uncertain)
        func read(_ receipt:SubmissionJournal.Receipt, id:UUID) throws -> SubmissionRecord {
            try SubmissionJournal(directory:dir).reconcile(b,request:token,successor:id,receipt:receipt)
        }
        let start = try read(.started,id:successor)
        XCTAssertNotNil(start.observedStartAt)
        XCTAssertThrowsError(try read(.failed,id:UUID()))
        XCTAssertEqual(try read(.delivered,id:successor),start)
        let failed = try read(.failed,id:successor)
        XCTAssertEqual(failed.stage,.failed)
        XCTAssertEqual(failed.observedStartAt,start.observedStartAt)
        XCTAssertEqual(try read(.started,id:successor),failed)
        XCTAssertEqual(failed.attempt,1)
        XCTAssertFalse(failed.canRetry)
        XCTAssertThrowsError(try SubmissionJournal(directory:dir).reserve(b))
    }
    func testCrashAtEachPreSubmissionBoundaryNeverDispatchesAgain() throws {
        for stage in 0...2 {
            let dir = try folder(), b = binding()
            let journal = SubmissionJournal(directory: dir)
            let r = try journal.reserve(b)
            if stage >= 1 { _ = try journal.prepared(b, token: r.token) }
            if stage >= 2 { _ = try journal.arm(b, token: r.token) }
            let restarted = SubmissionJournal(directory: dir)
            XCTAssertThrowsError(try restarted.reserve(b))
            XCTAssertThrowsError(try restarted.arm(b, token: r.token))
            XCTAssertFalse(try XCTUnwrap(restarted.read(b)).canRetry)
        }
    }
    func testUnknownAndAcceptedRemainBlockedAfterRestart() throws {
        for accepted in [false, true] {
            let dir = try folder(), b = binding(), successor = UUID()
            let journal = SubmissionJournal(directory: dir)
            let r = try journal.reserve(b)
            _ = try journal.arm(b, token: r.token)
            _ = try journal.finish(b, token: r.token, evidence: accepted ? .accepted(successor: successor) : .uncertain)
            XCTAssertThrowsError(try journal.finish(b, token: r.token, evidence: .definitelyNotInvoked))
            let restarted = SubmissionJournal(directory: dir)
            XCTAssertThrowsError(try restarted.reserve(b))
            XCTAssertEqual(try restarted.read(b)?.stage, accepted ? .submitted : .unknown)
        }
    }
    func testStartedRequiresCorrelatedSuccessor() throws {
        let journal = SubmissionJournal(directory: try folder()), b = binding(), successor = UUID()
        let r = try journal.reserve(b)
        XCTAssertThrowsError(try journal.finish(b, token: r.token, evidence: .started(successor: successor)))
        _ = try journal.arm(b, token: r.token)
        _ = try journal.finish(b, token: r.token, evidence: .accepted(successor: successor))
        XCTAssertThrowsError(try journal.finish(b, token: r.token, evidence: .started(successor: UUID())))
        XCTAssertEqual(try journal.finish(b, token: r.token, evidence: .started(successor: successor)).stage, .started)
    }
    func testReplyNamingInterruptedTurnIsNotEvidenceOfNewTurn() throws {
        let dir = try folder(), b = binding()
        let journal = SubmissionJournal(directory: dir)
        let r = try journal.reserve(b)
        _ = try journal.arm(b, token: r.token)
        let result = try journal.finish(b, token: r.token, evidence: .accepted(successor: b.interruptedTurn))
        XCTAssertEqual(result.stage, .unknown)
        XCTAssertNil(result.successorTurn)
        XCTAssertThrowsError(try journal.finish(b, token: r.token, evidence: .started(successor: b.interruptedTurn)))
        XCTAssertThrowsError(try SubmissionJournal(directory: dir).reserve(b))
    }
    func testIdentityChangeCannotReuseOldRecord() throws {
        let dir = try folder(), b = binding(), journal = SubmissionJournal(directory: try folder())
        let j = SubmissionJournal(directory: dir)
        _ = try j.reserve(b)
        let changed = SubmissionBinding(user: b.user, workspace: "other", desktop: b.desktop, task: b.task, interruptedTurn: b.interruptedTurn)
        XCTAssertThrowsError(try j.reserve(changed))
        let invalid = SubmissionBinding(user: "", workspace: b.workspace, desktop: b.desktop, task: b.task, interruptedTurn: b.interruptedTurn)
        XCTAssertThrowsError(try journal.reserve(invalid))
    }
    func testPersistenceFailureAndCorruptRecordNeverGrantReservation() throws {
        let dir = try folder(), b = binding()
        let file = dir.appendingPathComponent("not-a-directory")
        try Data().write(to: file)
        XCTAssertThrowsError(try SubmissionJournal(directory: file).reserve(b))
        let j = SubmissionJournal(directory: dir)
        _ = try j.reserve(b)
        let record = dir.appendingPathComponent(b.task.uuidString + "_" + b.interruptedTurn.uuidString + ".json")
        try Data("broken".utf8).write(to: record)
        XCTAssertThrowsError(try SubmissionJournal(directory: dir).reserve(b))
    }
    func testIndependentInstancesCannotReserveSameTurn() throws {
        let dir = try folder(), b = binding()
        _ = try SubmissionJournal(directory: dir).reserve(b)
        XCTAssertThrowsError(try SubmissionJournal(directory: dir).reserve(b))
    }
}

extension SubmissionJournalTests {
    func testPersistedOldTurnOrMissingSuccessorNeverCountsAsStarted() throws {
        for missing in [false, true] {
            let dir = try folder(), b = binding(), journal = SubmissionJournal(directory: dir)
            let reservation = try journal.reserve(b)
            _ = try journal.arm(b, token: reservation.token)
            _ = try journal.finish(b, token: reservation.token, evidence: .accepted(successor: UUID()))
            let file = dir.appendingPathComponent(b.task.uuidString + "_" + b.interruptedTurn.uuidString + ".json")
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            json["stage"] = "started"
            json["successorTurn"] = missing ? nil : b.interruptedTurn.uuidString
            try JSONSerialization.data(withJSONObject: json).write(to: file, options: .atomic)
            let restarted = SubmissionJournal(directory: dir)
            XCTAssertThrowsError(try restarted.read(b))
            XCTAssertThrowsError(try restarted.reserve(b))
        }
    }
}
