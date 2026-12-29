import Foundation
import ResumeCore

extension RPC {
    /// Only for a successor whose attribution was independently verified.
    /// A separate CLI can report "interrupted" on a still-running desktop turn.
    package static func observedOutcome(_ turn: [String:Any]) -> SubmissionJournal.Receipt? {
        if let error = turn["error"], !(error is NSNull) { return .failed }
        switch turn["status"] as? String {
        case "inProgress", "completed": return .started
        case "failed": return .failed
        case "interrupted":
            guard let end = turn["completedAt"] as? NSNumber,
                  end.doubleValue.isFinite, end.doubleValue > 0 else { return nil }
            return .failed
        default: return nil
        }
    }
}

/// A single selected interruption. No desktop or submission capabilities.
package struct ResumeWatch: Sendable {
    package struct Reading: Sendable {
        package let usage: Usage
        package let job: Job
        package init(rpc: RPC, id: UUID) throws {
            let quota = try rpc.usage()
            let job = try rpc.selectedJob(id)
            guard try rpc.account() == quota.account else { throw Stop.identity }
            self.init(usage: quota, job: job)
        }
        package init(usage: Usage, job: Job) { self.usage = usage; self.job = job }
    }

    package enum Stop: Error {
        case identity, interruption, stale, restricted, reset
    }

    package let job: Job
    package let account: Account
    package let due: Date?

    package init(id: UUID, initial: Reading, now: Date = Date(), notBefore: Date? = nil) throws {
        let quota = initial.usage
        guard quota.attributionIssue == nil else { throw Stop.identity }
        guard quota.fresh(at: now) else { throw Stop.stale }
        guard initial.job.id == id, initial.job.resumable, initial.job.phase == "failed",
              UUID(uuidString: initial.job.turn) != nil else { throw Stop.interruption }
        account = quota.account
        job = initial.job
        let resets = quota.exhausted
        if resets.isEmpty {
            guard quota.allowed(at:now) else { throw Stop.restricted }
            due = notBefore
        } else {
            guard let reset = Policy.resetDeadline(resets), reset > now else { throw Stop.reset }
            due = max(notBefore ?? .distantPast,reset)
        }
    }

    // Run on a worker. A wake or early return from the wait never grants permission.
    package func waitUntilDue(clock: () -> Date = Date.init,
                              sleep: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:)) throws {
        guard let due else { return }
        while true {
            try Task.checkCancellation()
            let left = due.timeIntervalSince(clock())
            if left <= 0 { return }
            sleep(min(left, 2))
        }
    }

    package func verify(_ sample: Reading, now: Date = Date()) throws {
        let quota = sample.usage
        guard quota.attributionIssue == nil, account == quota.account else { throw Stop.identity }
        guard job.matches(sample.job) else { throw Stop.interruption }
        if let due {
            guard now >= due, quota.sampledAt >= due else { throw Stop.stale }
        }
        guard quota.fresh(at: now) else { throw Stop.stale }
        guard quota.allowed(at:now) else { throw Stop.restricted }
        try Task.checkCancellation()
    }

    package func refresh(rpc: RPC) throws -> Reading {
        let sample = try Reading(rpc: rpc, id: job.id)
        try verify(sample)
        return sample
    }
}
