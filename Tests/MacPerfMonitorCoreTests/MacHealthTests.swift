import XCTest

@testable import MacPerfMonitorCore

final class MacHealthTests: XCTestCase {
    private let build = MacHealth.User(
        name: "Xcode", identity: ProcessIdentity(pid: 40, startTime: .distantPast), share: 0.8)

    private func system(
        pressure: PressureLevel = .normal, heat: ThermalPressureState? = .nominal,
        freePercent: UInt64? = 50
    ) -> SystemSample {
        var sample = SystemSample(
            timestamp: Date(), totalRAM: 16, free: 1, active: 1, inactive: 1, wired: 1,
            speculative: 0, compressed: 1, appMemory: 1, cachedFiles: 1, swapTotal: 0,
            swapUsed: 0, pressureLevel: pressure, pressurePercent: 0, pageIns: 0, pageOuts: 0,
            compressions: 0, decompressions: 0)
        sample.thermalPressure = heat
        if let freePercent {
            sample.bootVolumeTotalBytes = 1_000_000
            sample.bootVolumeFreeBytes = freePercent * 10_000
            sample.bootVolumeAvailableBytes = freePercent * 10_000
        }
        return sample
    }

    func testAHealthyMacIsCalmAndSaysWhatWasChecked() {
        let health = MacHealth.judge(.init(system: system(), cpuBusy: false, gpuBusy: false))
        XCTAssertEqual(health.status, .calm)
        XCTAssertEqual(health.checked, [.processor, .graphics, .memory, .storage, .heat])
        XCTAssertTrue(health.findings.isEmpty)
    }

    func testAPartWithNoReadingIsNotCalledFine() {
        let health = MacHealth.judge(.init(system: system(heat: nil, freePercent: nil)))
        XCTAssertEqual(health.checked, [.memory])
        var unread = system(heat: nil, freePercent: nil)
        unread.pressureSampleValid = false
        XCTAssertEqual(MacHealth.judge(.init(system: unread)).status, .unknown)
        XCTAssertEqual(MacHealth.judge(.init(system: nil)).status, .unknown)
        XCTAssertNil(MacHealth.judge(.init(system: nil)).detail)
    }

    func testBusyNamesAnAppOnlyWhenItStandsOut() {
        var health = MacHealth.judge(.init(system: system(), cpuBusy: true, topCPU: build))
        XCTAssertEqual(health.status, .busy)
        XCTAssertEqual(health.findings.first?.cause, build.identity)
        XCTAssertTrue(health.detail?.contains("Xcode") ?? false)
        var small = build
        small.share = 0.1
        health = MacHealth.judge(.init(system: system(), cpuBusy: true, topCPU: small))
        XCTAssertNil(health.findings.first?.cause)
        XCTAssertNil(health.detail)
    }

    func testTheMostSeriousFindingLeadsAndTheRestAreNamed() {
        let health = MacHealth.judge(
            .init(
                system: system(pressure: .warning, heat: .serious, freePercent: 8),
                cpuBusy: true, topCPU: build))
        XCTAssertEqual(health.findings.map(\.area), [.heat, .memory, .storage, .processor])
        XCTAssertEqual(health.status, .attention)
        XCTAssertTrue(health.detail?.contains(health.findings[1].headline) ?? false)
    }

    func testANewMemoryWarningWaitsButACriticalLevelDoesNot() {
        var input = MacHealth.Input(system: system(pressure: .warning), memoryWarningHeld: false)
        XCTAssertFalse(MacHealth.judge(input).checked.contains(.memory), "not called fine either")
        XCTAssertTrue(MacHealth.judge(input).findings.isEmpty)
        input.system = system(pressure: .critical)
        XCTAssertEqual(MacHealth.judge(input).status, .attention)
    }

    func testLimitsFollowTheAlertSettings() {
        var limits = AlertConfig.default
        limits.lowDiskSpaceThresholdPercent = 20
        let health = MacHealth.judge(
            .init(system: system(freePercent: 9), cpuBusy: true, limits: limits))
        XCTAssertEqual(health.findings.map(\.status), [.attention, .busy])
    }

    /// The page and the notification must not disagree.
    func testSustainedLoadAgreesWithTheCPUAlert() {
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let loads =
            Array(repeating: 5.0, count: 12) + Array(repeating: 99.0, count: 15)
            + [84, 86, 84, 86, 84, 70, 69, 67, 40, 40, 90, 91, 40]
        var config = AlertConfig.default
        config.highCPUEnabled = true
        config.highCPUThresholdPercent = 85
        let engine = AlertEngine()
        var load = SustainedLoad()
        var changes = 0
        var previous = false
        for (index, value) in loads.enumerated() {
            let date = start.addingTimeInterval(Double(index))
            var sample = system()
            sample.timestamp = date
            _ = engine.evaluate(
                system: sample, processes: [], config: config,
                cpu: CPUSample(
                    timestamp: date, totalUsage: value / 100, userFraction: 0, systemFraction: 0,
                    idleFraction: 0, cores: [], performanceUsage: 0, efficiencyUsage: 0,
                    performanceCoreCount: 0, efficiencyCoreCount: 0, loadAverage1: 0,
                    loadAverage5: 0, loadAverage15: 0), now: date)
            load.add(value, at: date, limit: 85)
            XCTAssertEqual(
                load.isActive, engine.activeKinds.contains(.highCPU), "reading \(index)")
            if load.isActive != previous { changes += 1 }
            previous = load.isActive
        }
        XCTAssertEqual(changes, 2, "hovering at the limit must not flicker")
    }

    func testSustainedLoadIsUnknownUntilWatchedLongEnough() {
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        var load = SustainedLoad()
        XCTAssertNil(load.verdict)
        load.add(10, at: start, limit: 85)
        load.add(10, at: start.addingTimeInterval(5), limit: 85)
        XCTAssertNil(load.verdict)
        load.add(10, at: start.addingTimeInterval(9), limit: 85)
        XCTAssertEqual(load.verdict, false)
        load.add(nil, at: start.addingTimeInterval(10), limit: 85)
        XCTAssertNil(load.verdict)
    }
}
