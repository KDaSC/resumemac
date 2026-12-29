import XCTest
@testable import CodexWire

final class TrialThresholdTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let task = UUID()
    private let turn = UUID()

    private func account(user: String = "user", workspace: String = "workspace",
                         identity: String? = nil) -> Account {
        Account(identity: identity ?? "\(user)|\(workspace)", label:"",
                userID:user, selectedID:workspace)
    }

    private func job(id: UUID? = nil, title: String = "同名", turn: String? = nil,
                     phase: String = "completed", blocked: Bool = false,
                     error: String? = nil, interrupted: Bool = false) -> Job {
        Job(id: id ?? task, title: title, turn: turn ?? self.turn.uuidString,
            phase: phase, modelBlocked: blocked, modelError: error,
            quotaInterrupted: interrupted)
    }

    private func window(_ period: Int, used: Double, reset: Date?) -> Usage.Window {
        Usage.Window(period: period, used: used, reset: reset)
    }

    private func usage(at time: Date? = nil, account: Account? = nil,
                       quotaID: String? = "workspace", allowed: Bool? = true,
                       clear: Bool = true,
                       windows: [Usage.Window]? = nil) -> Usage {
        let t = time ?? now
        let defaults = [
            window(300, used: 90, reset: t.addingTimeInterval(600)),
            window(10_080, used: 10, reset: t.addingTimeInterval(1_200))
        ]
        return Usage(account: account ?? self.account(), windows: windows ?? defaults,
                     ordinaryUsageAllowed: allowed, restrictionsClear: clear,
                     sampledAt: t, quotaID: quotaID)
    }

    private func reading(usage: Usage? = nil, job: Job? = nil) -> ResumeWatch.Reading {
        .init(usage: usage ?? self.usage(), job: job ?? self.job())
    }

    private func threshold(_ reading: ResumeWatch.Reading, id: UUID? = nil,
                           now: Date? = nil) -> TrialThreshold? {
        TrialThreshold(id: id ?? task, baseline: reading, now: now ?? self.now)
    }

    private func decision(used5h: Double, weekly: Double = 10,
                          resets: (Date, Date)? = nil) -> TrialThreshold.Decision {
        let r5 = resets?.0 ?? now.addingTimeInterval(600)
        let rw = resets?.1 ?? now.addingTimeInterval(1_200)
        let base = reading()
        guard let watch = threshold(base) else { return .invalid }
        let current = reading(usage: usage(windows: [
            window(300, used: used5h, reset: r5),
            window(10_080, used: weekly, reset: rw)
        ]))
        return watch.evaluate(current, now: now)
    }

    func testBaselineMayAlreadyBeLowAndConstructorValidates() {
        let lowCandidate = reading(usage: usage(windows: [
            window(300, used: 98, reset: now.addingTimeInterval(600)),
            window(10_080, used: 10, reset: now.addingTimeInterval(1_200))
        ]))
        XCTAssertNotNil(threshold(lowCandidate))
        XCTAssertEqual(threshold(lowCandidate)?.evaluate(lowCandidate, now: now), .candidate)

        let lowMissed = reading(usage: usage(windows: [
            window(300, used: 99.5, reset: now.addingTimeInterval(600)),
            window(10_080, used: 10, reset: now.addingTimeInterval(1_200))
        ]))
        XCTAssertNotNil(threshold(lowMissed))
        XCTAssertEqual(threshold(lowMissed)?.evaluate(lowMissed, now: now), .missed)

        let r5 = now.addingTimeInterval(600), rw = now.addingTimeInterval(1_200)
        XCTAssertNil(threshold(reading(), id: UUID()))
        XCTAssertNil(threshold(reading(job: job(title: ""))))
        XCTAssertNil(threshold(reading(job: job(turn: "not-a-uuid"))))
        XCTAssertNil(threshold(reading(job: job(phase: "failed", interrupted: true))))
        XCTAssertNil(threshold(reading(job: job(phase: "inProgress"))))
        XCTAssertNil(threshold(reading(job: job(interrupted: true))))
        XCTAssertNil(threshold(reading(job: job(blocked: true))))
        XCTAssertNil(threshold(reading(job: job(error: "模型不可用"))))
        XCTAssertNil(threshold(reading(usage: usage(quotaID: "other"))))
        XCTAssertNil(threshold(reading(usage: usage(quotaID: nil))))
        XCTAssertNil(threshold(reading(usage: usage(allowed: false))))
        XCTAssertNil(threshold(reading(usage: usage(allowed: nil))))
        XCTAssertNil(threshold(reading(usage: usage(clear: false))))
        XCTAssertNil(threshold(reading(usage: usage(at: now.addingTimeInterval(-15)))))
        XCTAssertNil(threshold(reading(usage: usage(windows: [
            window(300, used: 50, reset: nil),
            window(10_080, used: 10, reset: rw)
        ]))))
        XCTAssertNil(threshold(reading(usage: usage(windows: [
            window(300, used: 50, reset: now),
            window(10_080, used: 10, reset: rw)
        ]))))
        XCTAssertNil(threshold(reading(usage: usage(windows: [
            window(300, used: 50, reset: Date(timeIntervalSince1970: .infinity)),
            window(10_080, used: 10, reset: rw)
        ]))))
        XCTAssertNil(threshold(reading(usage: usage(windows: [
            window(300, used: 50, reset: r5)
        ]))))
    }

    func testRemainingPercentageBoundaries() {
        XCTAssertEqual(decision(used5h: 0), .waiting)
        XCTAssertEqual(decision(used5h: 95.99), .waiting)
        XCTAssertEqual(decision(used5h: 96), .candidate)
        XCTAssertEqual(decision(used5h: 98), .candidate)
        XCTAssertEqual(decision(used5h: 98.01), .missed)
        XCTAssertEqual(decision(used5h: 99.99), .missed)
        XCTAssertEqual(decision(used5h: 100), .invalid)
    }

    func testSameTitleDifferentTaskOrTurnAndJobChangesInvalid() {
        let watch = threshold(reading())!
        let other = UUID()
        let r5 = now.addingTimeInterval(600), rw = now.addingTimeInterval(1_200)
        let current = usage(windows: [
            window(300, used: 98, reset: r5),
            window(10_080, used: 10, reset: rw)
        ])
        XCTAssertEqual(watch.evaluate(reading(usage: current), now: now), .candidate)
        for badJob in [
            job(id: other, title: "同名"),
            job(title: "同名", turn: UUID().uuidString),
            job(title: "同名 "),
            job(title: "不同名"),
            job(phase: "failed"),
            job(interrupted: true),
            job(blocked: true),
            job(error: "模型不可用")
        ] {
            XCTAssertEqual(watch.evaluate(reading(usage: current, job: badJob), now: now), .invalid)
        }
    }

    func testAccountAttributionAndPermissionChangesInvalid() {
        let watch = threshold(reading())!
        let r5 = now.addingTimeInterval(600), rw = now.addingTimeInterval(1_200)
        let windows = [
            window(300, used: 98, reset: r5),
            window(10_080, used: 10, reset: rw)
        ]
        let cases = [
            usage(account: account(user: "other"), windows: windows),
            usage(account: account(workspace: "other"), quotaID: "other", windows: windows),
            usage(quotaID: "other", windows: windows),
            usage(quotaID: nil, windows: windows),
            usage(allowed: false, windows: windows),
            usage(allowed: nil, windows: windows),
            usage(clear: false, windows: windows)
        ]
        // Codex account equality uses the stable user and workspace identifiers.
        let renamed = usage(account: account(identity: "new-label"), windows: windows)
        XCTAssertEqual(watch.evaluate(reading(usage: renamed), now: now), .candidate)
        for bad in cases {
            XCTAssertEqual(watch.evaluate(reading(usage: bad), now: now), .invalid)
        }
    }

    func testWindowsResetsLimitsAndWeeklyGate() {
        let r5 = now.addingTimeInterval(600), rw = now.addingTimeInterval(1_200)
        let watch = threshold(reading())!
        let valid = reading(usage: usage(windows: [
            window(10_080, used: 10, reset: rw),
            window(300, used: 98, reset: r5)
        ]))
        XCTAssertEqual(watch.evaluate(valid, now: now), .candidate)

        XCTAssertEqual(decision(used5h: 95.5, weekly: 99), .waiting)
        XCTAssertEqual(decision(used5h: 98.5, weekly: 99), .missed)
        XCTAssertEqual(decision(used5h: 90, weekly: 100), .invalid)

        let invalidWindows: [[Usage.Window]] = [
            [window(300, used: 98, reset: r5)],
            [window(10_080, used: 10, reset: rw)],
            [window(300, used: 98, reset: r5), window(300, used: 10, reset: rw)],
            [window(300, used: 98, reset: r5), window(60, used: 10, reset: rw)],
            [window(300, used: 98, reset: r5), window(10_080, used: 10, reset: rw),
             window(300, used: 1, reset: r5)],
            [window(300, used: 98, reset: r5.addingTimeInterval(1)), window(10_080, used: 10, reset: rw)],
            [window(300, used: 98, reset: r5), window(10_080, used: 10, reset: rw.addingTimeInterval(1))],
            [window(300, used: 98, reset: nil), window(10_080, used: 10, reset: rw)],
            [window(300, used: 98, reset: r5), window(10_080, used: 10, reset: nil)],
            [window(300, used: 98, reset: now.addingTimeInterval(-1)), window(10_080, used: 10, reset: rw)],
            [window(300, used: 98, reset: now), window(10_080, used: 10, reset: rw)],
            [window(300, used: 98, reset: Date(timeIntervalSince1970: .infinity)),
             window(10_080, used: 10, reset: rw)],
            [window(10_080, used: 98, reset: r5), window(300, used: 10, reset: rw)]
        ]
        for windows in invalidWindows {
            XCTAssertEqual(watch.evaluate(reading(usage: usage(windows: windows)), now: now), .invalid)
        }

        let later = now.addingTimeInterval(600)
        let stillFresh = reading(usage: usage(at: later, windows: [
            window(300, used: 98, reset: r5),
            window(10_080, used: 10, reset: rw)
        ]))
        XCTAssertEqual(watch.evaluate(stillFresh, now: later), .invalid)
    }

    func testStaleAndOutOfOrderSnapshotsInvalid() {
        let r5 = now.addingTimeInterval(600), rw = now.addingTimeInterval(1_200)
        let watch = threshold(reading())!
        let same = reading(usage: usage(windows: [
            window(300, used: 98, reset: r5),
            window(10_080, used: 10, reset: rw)
        ]))
        XCTAssertEqual(watch.evaluate(same, now: now), .candidate)
        XCTAssertEqual(watch.evaluate(same, now: now.addingTimeInterval(15)), .invalid)

        let earlier = reading(usage: usage(at: now.addingTimeInterval(-0.001), windows: [
            window(300, used: 98, reset: r5),
            window(10_080, used: 10, reset: rw)
        ]))
        XCTAssertEqual(watch.evaluate(earlier, now: now), .invalid)

        let future = reading(usage: usage(at: now.addingTimeInterval(1), windows: [
            window(300, used: 98, reset: r5),
            window(10_080, used: 10, reset: rw)
        ]))
        XCTAssertEqual(watch.evaluate(future, now: now), .invalid)
    }

    func testInvalidNumericValuesRejected() {
        let r5 = now.addingTimeInterval(600), rw = now.addingTimeInterval(1_200)
        let watch = threshold(reading())!
        let badValues: [Double] = [.nan, .infinity, -.infinity, -0.01, 100.5, 101]
        for used in badValues {
            let asPrimary = reading(usage: usage(windows: [
                window(300, used: used, reset: r5),
                window(10_080, used: 10, reset: rw)
            ]))
            XCTAssertEqual(watch.evaluate(asPrimary, now: now), .invalid)
            XCTAssertNil(threshold(asPrimary))

            let asWeekly = reading(usage: usage(windows: [
                window(300, used: 90, reset: r5),
                window(10_080, used: used, reset: rw)
            ]))
            XCTAssertEqual(watch.evaluate(asWeekly, now: now), .invalid)
            XCTAssertNil(threshold(asWeekly))
        }
        let exhausted = reading(usage: usage(windows: [
            window(300, used: 100, reset: r5),
            window(10_080, used: 10, reset: rw)
        ]))
        XCTAssertNil(threshold(exhausted))
        XCTAssertEqual(watch.evaluate(exhausted, now: now), .invalid)
    }
}
