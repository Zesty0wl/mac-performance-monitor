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
        let health = MacHealth.judge(.init(system: system(), cpuPercent: 20, gpuPercent: 30))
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
        var health = MacHealth.judge(.init(system: system(), cpuPercent: 92, topCPU: build))
        XCTAssertEqual(health.status, .busy)
        XCTAssertEqual(health.findings.first?.cause, build.identity)
        XCTAssertTrue(health.detail?.contains("Xcode") ?? false)
        var small = build
        small.share = 0.1
        health = MacHealth.judge(.init(system: system(), cpuPercent: 92, topCPU: small))
        XCTAssertNil(health.findings.first?.cause)
        XCTAssertNil(health.detail)
    }

    func testTheMostSeriousFindingLeadsAndTheRestAreNamed() {
        let health = MacHealth.judge(
            .init(
                system: system(pressure: .warning, heat: .serious, freePercent: 8),
                cpuPercent: 95, topCPU: build))
        XCTAssertEqual(health.findings.map(\.area), [.heat, .memory, .storage, .processor])
        XCTAssertEqual(health.status, .attention)
        XCTAssertTrue(health.detail?.contains(health.findings[1].headline) ?? false)
    }

    func testLimitsFollowTheAlertSettings() {
        var limits = AlertConfig.default
        limits.highCPUThresholdPercent = 50
        limits.lowDiskSpaceThresholdPercent = 20
        let health = MacHealth.judge(
            .init(system: system(freePercent: 9), cpuPercent: 60, limits: limits))
        XCTAssertEqual(health.findings.map(\.status), [.attention, .busy])
    }
}
