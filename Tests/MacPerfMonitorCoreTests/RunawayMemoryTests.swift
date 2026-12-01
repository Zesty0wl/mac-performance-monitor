// SPDX-License-Identifier: MIT
import XCTest

@testable import MacPerfMonitorCore

final class RunawayMemoryTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_700_000_000)
    private let gb: UInt64 = 1_000_000_000
    private let gib: Double = 1_073_741_824
    private let fseventsdPath =
        "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/FSEvents.framework/Versions/A/Support/fseventsd"
    private var tick = 0

    /// Only the memory growth rules, so other default-on alerts cannot interfere.
    private let config = AlertConfig(
        criticalPressureEnabled: false, leakEnabled: true, sustainedProcessCPUEnabled: false,
        lowDiskSpaceEnabled: false)

    private func now() -> Date { start.addingTimeInterval(Double(tick) * 10) }

    /// fseventsd as the root helper reports it: uid 0, run from the system volume.
    private func daemon(
        _ footprint: UInt64, name: String = "fseventsd", path: String? = nil,
        readable: Bool = true, resident: UInt64? = nil
    ) -> ProcessSample {
        var sample = Make.process(
            timestamp: now(), pid: 357, startTime: start.addingTimeInterval(-86_400), name: name,
            footprint: readable ? footprint : 0, readable: readable)
        sample.executablePath = path ?? fseventsdPath
        sample.residentSize = resident ?? footprint
        sample.uid = 0
        sample.dataSource = .privilegedHelper
        return sample
    }

    private func evaluate(
        _ engine: AlertEngine, _ processes: [ProcessSample], config: AlertConfig? = nil
    ) -> [Alert] {
        tick += 1
        let stamped = processes.map { process -> ProcessSample in
            var copy = process
            copy.timestamp = now()
            return copy
        }
        return engine.evaluate(
            system: Make.system(timestamp: now(), totalRAM: 128 * 1_073_741_824),
            processes: stamped, config: config ?? self.config, now: now())
    }

    // MARK: - Daemon ceiling

    /// The synthetic case the alert exists for: fseventsd above 2 GB raises a
    /// runaway-memory alert at once, and a critical one when it is huge.
    func testFseventsdAboveTwoGBRaisesAlert() throws {
        let engine = AlertEngine(refireCooldown: 0, notificationSpacing: 0)
        XCTAssertTrue(evaluate(engine, [daemon(1_500_000_000)]).isEmpty)

        let fired = evaluate(engine, [daemon(3 * gb)])
        XCTAssertEqual(fired.map(\.kind), [.runawayMemory])
        let alert = try XCTUnwrap(fired.first)
        XCTAssertEqual(alert.severity, .warning)
        XCTAssertEqual(alert.processName, "fseventsd")
        XCTAssertEqual(alert.evidence?.signal, "daemonCeiling")
        XCTAssertEqual(alert.evidence?.baseline, 2_147_483_648)
        XCTAssertTrue(alert.body.contains(ByteFormat.string(2_147_483_648)), alert.body)
        XCTAssertEqual(alert.evidence?.current, Double(3 * gb))
        XCTAssertEqual(alert.title, "fseventsd is using far more memory than normal")
        XCTAssertTrue(alert.body.contains("Restarting the Mac resets it."), alert.body)
        XCTAssertEqual(AlertIncidentTracker.family(alert.kind), "memory")

        // Holding steady does not notify again; 36 GB (what fseventsd held on
        // 2026-12-01) is critical and does.
        XCTAssertTrue(evaluate(engine, [daemon(3 * gb)]).isEmpty)
        let critical = evaluate(engine, [daemon(36 * gb)])
        XCTAssertEqual(critical.map(\.kind), [.runawayMemory])
        XCTAssertEqual(critical.first?.severity, .critical)
        XCTAssertTrue(engine.activeKinds.contains(.runawayMemory))
    }

    func testCeilingClearsOnlyWellBelowTheLine() {
        let engine = AlertEngine(refireCooldown: 0, notificationSpacing: 0)
        XCTAssertEqual(evaluate(engine, [daemon(2_500_000_000)]).map(\.kind), [.runawayMemory])
        // Just under 2 GB: still open (the line drops to 1.6 GB once open).
        _ = evaluate(engine, [daemon(1_900_000_000)])
        XCTAssertTrue(engine.activeKinds.contains(.runawayMemory))
        // Well below, for longer than the recovery delay: resolved.
        for _ in 0..<70 { _ = evaluate(engine, [daemon(500_000_000)]) }
        XCTAssertFalse(engine.activeKinds.contains(.runawayMemory))
    }

    func testOnlyListedSystemDaemonsHaveACeiling() {
        let engine = AlertEngine(refireCooldown: 0, notificationSpacing: 0)
        // Large system processes that legitimately pass 2 GB.
        let windowServer = daemon(
            5 * gb, name: "WindowServer",
            path: "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer")
        // A program merely named fseventsd, outside the system volume.
        let impostor = daemon(5 * gb, path: "/Users/someone/bin/fseventsd")
        XCTAssertTrue(evaluate(engine, [windowServer, impostor]).isEmpty)
        XCTAssertNil(RunawayMemory.ceiling(for: windowServer))
        XCTAssertNil(RunawayMemory.ceiling(for: impostor))
    }

    /// A reader without the footprint (no task port) can still report the
    /// resident size, and that is checked against the ceiling instead.
    func testCeilingFallsBackToResidentSize() {
        let engine = AlertEngine(refireCooldown: 0, notificationSpacing: 0)
        let unreadable = daemon(0, readable: false, resident: 21 * gb)
        XCTAssertEqual(RunawayMemory.measuredBytes(unreadable), 21 * gb)
        XCTAssertEqual(evaluate(engine, [unreadable]).map(\.kind), [.runawayMemory])
    }

    func testMemoryGrowthSwitchTurnsTheRuleOff() {
        let engine = AlertEngine(refireCooldown: 0, notificationSpacing: 0)
        var off = config
        off.leakEnabled = false
        XCTAssertTrue(evaluate(engine, [daemon(36 * gb)], config: off).isEmpty)
        XCTAssertFalse(engine.activeKinds.contains(.runawayMemory))
    }

    func testObserveGrowthOnlyKeepsItAnObservation() {
        let engine = AlertEngine(refireCooldown: 0, notificationSpacing: 0)
        var quiet = config
        quiet.observeGrowthOnly = true
        XCTAssertTrue(evaluate(engine, [daemon(36 * gb)], config: quiet).isEmpty)
        XCTAssertFalse(engine.activeKinds.contains(.runawayMemory))
        XCTAssertTrue(engine.observations.contains { $0.condition.alert.kind == .runawayMemory })
    }

    // MARK: - Long growth

    private func hourly(_ gigabytes: [Double]) -> [(date: Date, bytes: Double)] {
        gigabytes.enumerated().map { index, value in
            (start.addingTimeInterval(Double(index) * 3600), value * Double(gb))
        }
    }

    /// fseventsd's first seven recorded hours of the 2026-11-13 uptime (PID 363,
    /// hourly averages from this app's history, 11-20 23:00 to 11-21 05:00).
    /// Replaying ten days of history, the rule flagged it, and nothing else,
    /// at the first hour it could.
    func testFlagsTheRecordedFseventsdLeak() throws {
        let recorded = [29.04, 31.39, 32.56, 33.33, 33.79, 34.97, 35.79]
        let growth = try XCTUnwrap(RunawayMemory.longGrowth(hourly(recorded)))
        XCTAssertEqual(growth.baseline, 30.215 * Double(gb), accuracy: 1e6)
        XCTAssertEqual(growth.current, 35.38 * Double(gb), accuracy: 1e6)
        XCTAssertGreaterThan(growth.slope * 3600, 0.8 * gib)
        XCTAssertGreaterThanOrEqual(growth.rSquared, 0.8)
        // One hour fewer is too short to judge.
        XCTAssertNil(RunawayMemory.longGrowth(hourly(Array(recorded.prefix(6)))))
    }

    func testFlagsASlowSteadyLeakFromSmall() throws {
        // 6 MB growing about 210 MB an hour: this uptime's average rate.
        let series = (0..<12).map { 0.006 + 0.21 * Double($0) }
        let growth = try XCTUnwrap(RunawayMemory.longGrowth(hourly(series)))
        XCTAssertGreaterThan(growth.growth, gib)
    }

    func testIgnoresAWorkingSetThatSteppedUpOnce() {
        // Flat at 1 GB, one jump to 3.5 GB, flat again.
        XCTAssertNil(RunawayMemory.longGrowth(hourly([1, 1, 1, 1, 3.5, 3.5, 3.5, 3.5, 3.5])))
    }

    func testIgnoresGrowthBelowTheFloor() {
        // 0.7 GB over ten hours, like a long Claude Code session.
        XCTAssertNil(RunawayMemory.longGrowth(hourly((0..<11).map { 0.3 + 0.07 * Double($0) })))
    }

    func testClearsOnceGrowthLevelsOff() {
        let rising = (0..<8).map { 1 + 0.5 * Double($0) }
        XCTAssertNotNil(RunawayMemory.longGrowth(hourly(rising)))
        let levelled = rising + [4.5, 4.5, 4.5, 4.5]
        XCTAssertNil(RunawayMemory.longGrowth(hourly(levelled)))
    }

    func testIgnoresNoisyUpAndDown() {
        XCTAssertNil(
            RunawayMemory.longGrowth(hourly([1, 3, 1.5, 3.5, 2, 4, 2.5, 4.5, 3, 5])))
    }

    func testEngineRaisesLongGrowthOnlyForALiveProcess() {
        let engine = AlertEngine(refireCooldown: 0, notificationSpacing: 0)
        var app = Make.process(
            timestamp: now(), pid: 4242, startTime: start.addingTimeInterval(-40_000),
            name: "Grower", footprint: 9 * gb)
        let growth = RunawayMemory.Growth(
            start: now().addingTimeInterval(-8 * 3600), end: now(), baseline: Double(2 * gb),
            current: Double(9 * gb), slope: Double(gb) / 3600, rSquared: 0.98)
        engine.setLongGrowth([app.id: growth], at: now())

        let fired = evaluate(engine, [app])
        XCTAssertEqual(fired.map(\.kind), [.runawayMemory])
        XCTAssertEqual(fired.first?.evidence?.signal, "longGrowth")
        XCTAssertEqual(fired.first?.title, "Grower keeps using more memory")
        XCTAssertEqual(
            fired.first?.body,
            "Usage grew from \(ByteFormat.string(2 * gb)) to \(ByteFormat.string(9 * gb)) in 8 hours and is still rising."
        )

        // Another process, or the same one after it exits: nothing new.
        app.pid = 4343
        XCTAssertTrue(evaluate(engine, [app]).isEmpty)
    }

    func testStaleLongGrowthFindingsAreDropped() {
        let engine = AlertEngine(refireCooldown: 0, notificationSpacing: 0)
        let app = Make.process(
            timestamp: now(), pid: 4242, startTime: start.addingTimeInterval(-40_000),
            name: "Grower", footprint: 9 * gb)
        let growth = RunawayMemory.Growth(
            start: now(), end: now(), baseline: 0, current: Double(9 * gb), slope: 1,
            rSquared: 1)
        engine.setLongGrowth([app.id: growth], at: now().addingTimeInterval(-3 * 3600))
        XCTAssertTrue(evaluate(engine, [app]).isEmpty)
    }
}
