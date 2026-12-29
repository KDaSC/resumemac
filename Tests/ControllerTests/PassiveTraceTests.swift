import XCTest
@testable import DesktopProbe
@testable import CodexWire
@testable import ResumeMac

final class PassiveTraceTests: XCTestCase {
    private let account = Account(identity: "secret-identity", label: "secret@example.com",
                                  userID: "secret-user", selectedID: "secret-route")
    private let start = Date(timeIntervalSince1970: 1_800_000_000.123456)

    private func usage(blocked: [Int: Date], sampledAt: Date? = nil) -> Usage {
        let windows = [300, 10_080].map { period in
            Usage.Window(period: period, used: blocked[period] == nil ? 10 : 100,
                         reset: blocked[period])
        }
        return Usage(account: account, windows: windows, ordinaryUsageAllowed: blocked.isEmpty,
                     restrictionsClear: blocked.isEmpty, sampledAt: sampledAt ?? start)
    }

    private func assertPrivate(_ text: String) {
        for secret in ["secret-identity", "secret@example.com", "secret-user", "secret-route"] {
            XCTAssertFalse(text.contains(secret), secret)
        }
    }

    func testInitialTraceReportsBothBlockedWindowsAndDeadlines() {
        let short = start.addingTimeInterval(300.987654)
        let long = start.addingTimeInterval(10_080.654321)
        let due = long.addingTimeInterval(60)
        let text = ResumePreview.initialTrace(
            usage: usage(blocked: [300: short, 10_080: long]), due: due)
        XCTAssertTrue(text.contains("initialSampledAt=\(ResumePreview.traceTime(start))"))
        XCTAssertTrue(text.contains("initialSampledAt=2027-01-15T08:00:00.123456Z"))
        XCTAssertTrue(text.contains(".123456Z"))
        XCTAssertTrue(text.contains("blockedWindows=2"))
        XCTAssertTrue(text.contains("blocked300Reset=\(ResumePreview.traceTime(short))"))
        XCTAssertTrue(text.contains("blocked10080Reset=\(ResumePreview.traceTime(long))"))
        XCTAssertTrue(text.contains("latestReset=\(ResumePreview.traceTime(long))"))
        XCTAssertTrue(text.contains("due=\(ResumePreview.traceTime(due))"))
        assertPrivate(text)
    }

    func testInitialTraceReportsOnlyTheSingleBlockedWindow() {
        for period in [300, 10_080] {
            let reset = start.addingTimeInterval(Double(period) + 0.75)
            let due = reset.addingTimeInterval(60)
            let text = ResumePreview.initialTrace(
                usage: usage(blocked: [period: reset]), due: due)
            let other = period == 300 ? 10_080 : 300
            XCTAssertTrue(text.contains("blockedWindows=1"))
            XCTAssertTrue(text.contains("blocked\(period)Reset=\(ResumePreview.traceTime(reset))"))
            XCTAssertFalse(text.contains("blocked\(other)Reset"))
            XCTAssertTrue(text.contains("latestReset=\(ResumePreview.traceTime(reset))"))
            XCTAssertTrue(text.contains("due=\(ResumePreview.traceTime(due))"))
        }
    }

    func testNoBlockedWindowNeverClaimsANaturalResetOrSixtySeconds() {
        let text = ResumePreview.initialTrace(usage: usage(blocked: [:]), due: nil)
        XCTAssertTrue(text.contains("blockedWindows=0"))
        XCTAssertTrue(text.contains("naturalReset=notObserved"))
        XCTAssertTrue(text.contains("due=none"))
        XCTAssertFalse(text.contains("blocked300Reset"))
        XCTAssertFalse(text.contains("blocked10080Reset"))
        XCTAssertFalse(text.contains("60"))
        let recheck = ResumePreview.recheckTrace(sampledAt: start.addingTimeInterval(30), due: nil)
        XCTAssertTrue(recheck.contains("recheckSampledAt=\(ResumePreview.traceTime(start.addingTimeInterval(30)))"))
        XCTAssertTrue(recheck.contains("naturalReset=notObserved"))
        XCTAssertFalse(recheck.contains("postResetRecheck"))
        XCTAssertFalse(recheck.contains("recheckAfterDueSeconds"))
        XCTAssertFalse(recheck.contains("60"))
        assertPrivate(text + recheck)
    }

    func testRecheckBoundaryUsesFractionalSecondsWithoutRounding() {
        let due = Date(timeIntervalSince1970: 1_800_000_100.250000)
        let before = ResumePreview.recheckTrace(sampledAt: due.addingTimeInterval(-0.0005), due: due)
        XCTAssertTrue(before.contains("recheckAfterDueSeconds=-0.000500"))
        XCTAssertTrue(before.contains("dueReached=false"))
        XCTAssertTrue(before.contains("naturalReset=notObserved"))
        XCTAssertTrue(before.contains(".249500Z"))
        let exact = ResumePreview.recheckTrace(sampledAt: due, due: due)
        XCTAssertTrue(exact.contains("recheckAfterDueSeconds=0.000000"))
        XCTAssertTrue(exact.contains("dueReached=true"))
        XCTAssertTrue(exact.contains("postResetRecheck=verified"))
        XCTAssertFalse(exact.contains("naturalReset"))
        XCTAssertFalse(exact.contains("naturalReset=observed"))
        let after = ResumePreview.recheckTrace(sampledAt: due.addingTimeInterval(0.0005), due: due)
        XCTAssertTrue(after.contains("recheckAfterDueSeconds=0.000500"))
        XCTAssertTrue(after.contains("postResetRecheck=verified"))
        XCTAssertFalse(after.contains("naturalReset"))
        assertPrivate(before + exact + after)
    }

    func testTraceTimeRejectsInvalidHugeAndOutOfRangeDates() {
        let invalid = [
            Date(timeIntervalSince1970: .nan),
            Date(timeIntervalSince1970: .infinity),
            Date(timeIntervalSince1970: -.infinity),
            Date(timeIntervalSince1970: 1e300),
            Date(timeIntervalSince1970: -1e300),
            Date(timeIntervalSince1970: -62_135_596_801),
            Date(timeIntervalSince1970: 253_402_300_800)
        ]
        for date in invalid {
            XCTAssertEqual(ResumePreview.traceTime(date), "unknown")
        }
        XCTAssertNotEqual(ResumePreview.traceTime(
            Date(timeIntervalSince1970: -62_135_596_800)), "unknown")
        XCTAssertNotEqual(ResumePreview.traceTime(
            Date(timeIntervalSince1970: 253_402_300_799)), "unknown")
        let extreme = ResumePreview.initialTrace(
            usage: usage(blocked: [300: Date(timeIntervalSince1970: .infinity)],
                         sampledAt: Date(timeIntervalSince1970: .nan)),
            due: Date(timeIntervalSince1970: 1e300))
        XCTAssertTrue(extreme.contains("initialSampledAt=unknown"))
        XCTAssertTrue(extreme.contains("blocked300Reset=unknown"))
        XCTAssertTrue(extreme.contains("latestReset=unknown"))
        XCTAssertTrue(extreme.contains("due=unknown"))
        let recheck = ResumePreview.recheckTrace(
            sampledAt: Date(timeIntervalSince1970: .nan),
            due: Date(timeIntervalSince1970: 1e300))
        XCTAssertTrue(recheck.contains("recheckSampledAt=unknown"))
        XCTAssertTrue(recheck.contains("recheckAfterDueSeconds=unknown"))
        assertPrivate(extreme + recheck)
    }

    func testCountdownAbortsOnLockWithoutInspection() {
        let locked = Report.paused("屏幕已锁定")
        var checks = 0, waits = 0, inspections = 0
        XCTAssertThrowsError(try Launcher.inspectAfterCountdown(
            check: {
                checks += 1
                if checks == 3 { throw locked }
            },
            wait: { interval in
                XCTAssertEqual(interval, 1)
                waits += 1
            },
            inspect: {
                inspections += 1
                return "unexpected"
            })) { error in
                XCTAssertEqual(error as? Report, locked)
            }
        XCTAssertEqual(checks, 3)
        XCTAssertEqual(waits, 2)
        XCTAssertEqual(inspections, 0)

        checks = 0; waits = 0; inspections = 0
        XCTAssertThrowsError(try Launcher.inspectAfterCountdown(
            check: { checks += 1; throw locked },
            wait: { _ in waits += 1 },
            inspect: { inspections += 1; return "unexpected" }))
        XCTAssertEqual(checks, 1)
        XCTAssertEqual(waits, 0)
        XCTAssertEqual(inspections, 0)
    }

    func testCountdownGuardsEachSecondAndInspectsOnce() throws {
        var checks = 0, waits = 0, inspections = 0
        var lastEvent = ""
        let result = try Launcher.inspectAfterCountdown(
            check: {
                XCTAssertEqual(lastEvent, checks == 0 ? "" : "wait")
                checks += 1
                lastEvent = "check"
            },
            wait: { interval in
                XCTAssertEqual(interval, 1)
                XCTAssertEqual(lastEvent, "check")
                waits += 1
                lastEvent = "wait"
            },
            inspect: {
                XCTAssertEqual(lastEvent, "check")
                inspections += 1
                lastEvent = "inspect"
                return "sameReadOnlyScope=true"
            })
        XCTAssertEqual(result, "sameReadOnlyScope=true")
        XCTAssertEqual(checks, 21)
        XCTAssertEqual(waits, 20)
        XCTAssertEqual(inspections, 1)
        XCTAssertEqual(lastEvent, "inspect")
    }
}
