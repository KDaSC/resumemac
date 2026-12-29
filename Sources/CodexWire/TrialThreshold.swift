import Foundation

/// Read-only classification for a dedicated near-limit trial. A candidate is
/// only a signal for independent review; it never authorizes sending.
package struct TrialThreshold: Sendable {
    package enum Decision: Equatable { case waiting, candidate, missed, invalid }

    private let baseline: ResumeWatch.Reading
    private let resets: [Int: Date]

    package init?(id: UUID, baseline: ResumeWatch.Reading, now: Date) {
        let usage = baseline.usage
        guard Self.completedJob(baseline.job, id: id),
              usage.attributionIssue == nil,
              usage.allowed(at: now),
              usage.sampledAt.timeIntervalSince1970.isFinite,
              let windows = Self.validWindows(usage, now: now),
              let primary = windows[300],
              let weekly = windows[10_080],
              let primaryReset = primary.reset, let weeklyReset = weekly.reset
        else { return nil }
        self.baseline = baseline
        resets = [300: primaryReset, 10_080: weeklyReset]
    }

    package func evaluate(_ reading: ResumeWatch.Reading, now: Date) -> Decision {
        let usage = reading.usage
        let job = reading.job
        guard Self.completedJob(job, id: baseline.job.id),
              job.turn == baseline.job.turn,
              job.title.utf8.elementsEqual(baseline.job.title.utf8),
              usage.account == baseline.usage.account,
              usage.attributionIssue == nil,
              usage.sampledAt.timeIntervalSince1970.isFinite,
              usage.sampledAt >= baseline.usage.sampledAt,
              usage.allowed(at: now),
              let windows = Self.validWindows(usage, now: now),
              windows[300]?.reset == resets[300],
              windows[10_080]?.reset == resets[10_080],
              let primary = windows[300]
        else { return .invalid }
        let remaining = 100 - primary.used
        if remaining > 4 { return .waiting }
        if remaining >= 2 { return .candidate }
        return .missed
    }

    private static func completedJob(_ job: Job, id: UUID) -> Bool {
        job.id == id && !job.title.isEmpty &&
            UUID(uuidString: job.turn) != nil &&
            job.phase == "completed" && !job.quotaInterrupted &&
            !job.modelBlocked && job.modelError == nil
    }

    /// Maps the two windows by period, so array order is irrelevant while
    /// duplicates, missing windows, non-finite values, and past/unknown resets
    /// are rejected.
    private static func validWindows(_ usage: Usage, now: Date) -> [Int: Usage.Window]? {
        guard usage.windows.count == 2, now.timeIntervalSince1970.isFinite else { return nil }
        var map: [Int: Usage.Window] = [:]
        for window in usage.windows {
            guard window.period == 300 || window.period == 10_080,
                  map[window.period] == nil,
                  window.used.isFinite, (0...100).contains(window.used),
                  let reset = window.reset,
                  reset.timeIntervalSince1970.isFinite, reset > now
            else { return nil }
            map[window.period] = window
        }
        guard map[300] != nil, map[10_080] != nil else { return nil }
        return map
    }
}
