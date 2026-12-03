// SPDX-License-Identifier: MIT
import XCTest

@testable import MacPerfMonitorCore

final class HelperCoverageWatchTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    func testNoGapWhileTheHelperReadsProcesses() {
        var watch = HelperCoverageWatch()
        watch.update(
            now: start, wanted: true, awaitingApproval: false, helperReads: 412, unreadable: 3)
        XCTAssertNil(watch.gap)
    }

    /// What the app saw from 2026-11-24 16:17: coverage on, about 480 processes
    /// unreadable, and not one read through the helper.
    func testGapOpensWhenTheHelperReadsNothing() throws {
        var watch = HelperCoverageWatch()
        watch.update(
            now: start, wanted: true, awaitingApproval: false, helperReads: 0, unreadable: 480)
        let gap = try XCTUnwrap(watch.gap)
        XCTAssertEqual(gap.since, start)
        XCTAssertEqual(gap.reason, .notResponding)

        // The gap keeps its start; the reason follows the helper's state.
        watch.update(
            now: start.addingTimeInterval(60), wanted: true, awaitingApproval: true,
            helperReads: 0, unreadable: 480)
        XCTAssertEqual(watch.gap?.since, start)
        XCTAssertEqual(watch.gap?.reason, .awaitingApproval)

        // One scan read through the helper closes it.
        watch.update(
            now: start.addingTimeInterval(120), wanted: true, awaitingApproval: false,
            helperReads: 470, unreadable: 10)
        XCTAssertNil(watch.gap)
    }

    func testNoGapWhenCoverageIsNotWantedOrNothingIsMissing() {
        var watch = HelperCoverageWatch()
        watch.update(
            now: start, wanted: false, awaitingApproval: false, helperReads: 0, unreadable: 480)
        XCTAssertNil(watch.gap)
        watch.update(
            now: start, wanted: true, awaitingApproval: false, helperReads: 0, unreadable: 0)
        XCTAssertNil(watch.gap)
    }

    // MARK: - Alert

    private let config = AlertConfig(
        criticalPressureEnabled: false, leakEnabled: false, sustainedProcessCPUEnabled: false,
        lowDiskSpaceEnabled: false)

    private func evaluate(
        _ engine: AlertEngine, at offset: TimeInterval, _ gap: CoverageGap?
    ) -> [Alert] {
        let now = start.addingTimeInterval(offset)
        return engine.evaluate(
            system: Make.system(timestamp: now), processes: [], config: config, now: now,
            coverage: gap)
    }

    func testAGapLongerThanTenMinutesRaisesAnAlert() throws {
        let engine = AlertEngine(refireCooldown: 0, notificationSpacing: 0)
        let gap = CoverageGap(since: start, reason: .notResponding)
        XCTAssertTrue(evaluate(engine, at: 60, gap).isEmpty)
        XCTAssertTrue(evaluate(engine, at: 590, gap).isEmpty)

        let fired = evaluate(engine, at: 600, gap)
        XCTAssertEqual(fired.map(\.kind), [.coverageLost])
        let alert = try XCTUnwrap(fired.first)
        XCTAssertEqual(alert.id, "coverage.lost")
        XCTAssertEqual(alert.severity, .warning)
        XCTAssertEqual(alert.title, "System processes are not being recorded")
        XCTAssertTrue(alert.body.contains("Repair full coverage"), alert.body)
        XCTAssertEqual(alert.evidence?.start, start)
        XCTAssertEqual(AlertIncidentTracker.family(alert.kind), "coverage")

        // Still open: no repeat. Awaiting approval is a different cause: notify.
        XCTAssertTrue(evaluate(engine, at: 700, gap).isEmpty)
        let approval = evaluate(
            engine, at: 800, CoverageGap(since: start, reason: .awaitingApproval))
        XCTAssertEqual(approval.map(\.kind), [.coverageLost])
        XCTAssertTrue(approval.first?.body.contains("Login Items") ?? false)

        // Coverage back: the alert resolves after its short recovery delay.
        _ = evaluate(engine, at: 900, nil)
        _ = evaluate(engine, at: 1000, nil)
        XCTAssertFalse(engine.activeKinds.contains(.coverageLost))
    }
}
