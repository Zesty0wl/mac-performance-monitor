import Foundation
import MacPerfMonitorCore
import SwiftUI
import XCTest

@testable import MacPerfMonitor
@testable import MacPerfMonitorRemote

@MainActor
final class RemoteMonitoringTests: XCTestCase {
    private func fingerprint(_ byte: UInt8) -> Fingerprint {
        Fingerprint(data: Data(repeating: byte, count: 32))!
    }

    // MARK: Clocks

    func testSmallClockDifferencesAreIgnoredAndLargeOnesAreKeptSteady() {
        func offset(_ current: Double, _ measured: Double, _ travel: Double = 0.01) -> Double {
            RemoteMac.offset(current: current, measured: measured, travel: travel)
        }
        XCTAssertEqual(offset(0, 0.3), 0)
        XCTAssertEqual(offset(0, 90), 90)
        XCTAssertEqual(offset(90, 90.2), 90)
        XCTAssertEqual(offset(90, 0.1), 0)
        // A slow answer cannot measure a small difference.
        XCTAssertEqual(offset(0, 2, 3), 0)
        XCTAssertEqual(offset(5, .nan), 5)
    }

    // MARK: A real host, history file and viewer

    func testHistoryArrivesInThisMacsTimeAndWithoutPrivateDetails() async throws {
        let ahead: TimeInterval = 3600
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("history.sqlite")
        let hostNow = Date().addingTimeInterval(ahead)
        // The database keeps start times as seconds since 1970.
        let started = Date(timeIntervalSince1970: (hostNow.timeIntervalSince1970 - 5000).rounded())
        let identity = ProcessIdentity(pid: 77, startTime: started)
        do {
            let store = try SampleStore(url: url)
            for step in 0..<20 {
                let time = hostNow.addingTimeInterval(Double(step - 20) * 10)
                var process = ProcessSample(
                    timestamp: time, pid: 77, ppid: 1, name: "ollama",
                    executablePath: "/usr/local/bin/ollama", bundleID: "ai.ollama",
                    teamID: "ABCDE12345", physFootprint: 1000, residentSize: 1000,
                    virtualSize: 1000, lifetimeMaxFootprint: 1000, cpuPercent: 40,
                    cpuTimeUser: 1, cpuTimeSystem: 1, threadCount: 1, fdTotal: 0, fdVnode: 0,
                    fdSocket: 0, fdPipe: 0, fdOther: 0, diskBytesRead: 0, diskBytesWritten: 0,
                    isTranslated: false, architecture: .arm64, startTime: started, uid: 501,
                    dataSource: .directUserRead, footprintReadable: true)
                process.gpuPercent = 60
                try store.insert(
                    Sampler.Snapshot(
                        system: RemoteFixtures.system(at: time, gpu: 60), processes: [process],
                        unreadableProcessCount: 0))
            }
        }

        let hostIdentity = try RemoteIdentity.generate()
        let viewerIdentity = try RemoteIdentity.generate()
        let answers = RemoteAnswers(url: url)
        let port = expectation(description: "listening")
        let open = Box<UInt16>(0)
        let host = RemoteHost(
            identity: hostIdentity,
            answer: { call, ticket, reply in
                guard case .status = call else {
                    return answers.history(
                        call, ticket: ticket, machineInterval: 10, processInterval: 60,
                        reply: reply)
                }
                reply(
                    .status(
                        RemoteStatus(
                            name: "Studio", chip: "Apple M9", systemVersion: "27", appVersion: "3",
                            time: Date().addingTimeInterval(ahead), hasHistory: true,
                            isRecording: true, machineInterval: 10, processInterval: 60,
                            unreadableProcesses: 0, system: nil,
                            alerts: [
                                .init(
                                    kind: .highGPU, title: "GPU", body: "", date: hostNow)
                            ])))
            },
            onEvent: {
                if case .state(.listening(let value)) = $0 {
                    open.value = value
                    port.fulfill()
                }
            })
        host.start(
            port: 48_400, rules: [try AddressRule("127.0.0.1")],
            viewers: [
                PairedViewer(
                    fingerprint: viewerIdentity.fingerprint, name: "Test", pairedAt: Date())
            ])
        defer { host.stop() }
        await fulfillment(of: [port], timeout: 5)
        let json = """
            {"fingerprint":"\(hostIdentity.fingerprint.data.base64EncodedString())",
             "name":"Old","addresses":["127.0.0.1"],"hostName":"","port":\(open.value)}
            """
        let mac = RemoteMac(
            record: try JSONDecoder().decode(PairedMac.self, from: Data(json.utf8)),
            identity: viewerIdentity)
        mac.setDemand(.shown)
        defer { mac.setDemand(.none) }

        let now = Date()
        let domain = now.addingTimeInterval(-300)...now
        let window = try await withCheckedThrowingContinuation { continuation in
            mac.loadExplorerWindow(domain: domain, identities: [identity]) {
                continuation.resume(with: $0)
            }
        }
        XCTAssertEqual(mac.state, .online)
        XCTAssertEqual(mac.name, "Studio")
        XCTAssertEqual(mac.clockOffset, ahead, accuracy: 1)
        XCTAssertEqual(window.domain, domain)
        XCTAssertGreaterThanOrEqual(window.system.count, 18)
        XCTAssertTrue(window.system.allSatisfy { domain.contains($0.date) })
        let process = try XCTUnwrap(window.processes.first)
        // The start time identifies the process there, so it is not corrected.
        XCTAssertEqual(process.process.id, identity)
        XCTAssertNil(process.process.teamID)
        XCTAssertNil(process.process.bundleID)
        XCTAssertEqual(process.points.last?.values[.gpu], 60)
        XCTAssertEqual(
            try XCTUnwrap(mac.alerts.first).date.timeIntervalSince(now), 0, accuracy: 2)

        let found = try await withCheckedThrowingContinuation { continuation in
            mac.searchExplorerProcesses(domain: domain, query: "olla") {
                continuation.resume(with: $0)
            }
        }
        XCTAssertEqual(found.map(\.id), [identity])
        let record = try await withCheckedThrowingContinuation { continuation in
            mac.loadExplorerMachineRecordAt(now) { continuation.resume(with: $0) }
        }
        XCTAssertLessThan(abs(try XCTUnwrap(record).date.timeIntervalSince(now)), 30)
    }

    func testTheReaderCannotWriteAndNeedsAFile() throws {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).sqlite")
        XCTAssertThrowsError(try ExplorerHistoryReader(url: missing))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }

    // MARK: Notifications

    private func alert(
        _ kind: MacPerfMonitorCore.Alert.Kind, _ date: Date
    ) -> MacPerfMonitorCore.Alert {
        .init(kind: kind, title: "\(kind)", body: "Body", date: date)
    }

    func testAWarningIsReportedOnceUntilItHasBeenGoneAWhile() {
        var notices = RemoteNotices()
        let start = Date()
        let mac = fingerprint(1)
        notices.saw([alert(.highGPU, start)], from: mac, name: "A", at: start)
        XCTAssertEqual(notices.take()?.title, "A: highGPU")
        notices.saw([alert(.highGPU, start)], from: mac, name: "A", at: start + 30)
        notices.saw([], from: mac, name: "A", at: start + 60)
        notices.saw([alert(.highGPU, start + 90)], from: mac, name: "A", at: start + 90)
        XCTAssertNil(notices.take())
        notices.saw([], from: mac, name: "A", at: start + 900)
        notices.saw([alert(.highGPU, start + 930)], from: mac, name: "A", at: start + 930)
        XCTAssertNotNil(notices.take())
    }

    func testAWarningThatWasAlreadyOldIsNotNews() {
        var notices = RemoteNotices()
        let now = Date()
        notices.saw([alert(.swap, now - 7200)], from: fingerprint(1), name: "A", at: now)
        XCTAssertNil(notices.take())
    }

    func testEverythingNewArrivesAsOneNotification() {
        var notices = RemoteNotices()
        let now = Date()
        for index in 1...5 {
            notices.saw(
                [alert(.highGPU, now), alert(.highCPU, now)], from: fingerprint(UInt8(index)),
                name: "Mac \(index)", at: now)
        }
        notices.offline(fingerprint(6), name: "Mac 6", seconds: 130)
        let notice = notices.take()
        XCTAssertEqual(notice?.body.split(separator: "\n").count, 6)
        XCTAssertNil(notices.take())
    }

    func testOfflineIsReportedOnceAfterTwoMinutes() {
        var notices = RemoteNotices()
        let mac = fingerprint(1)
        notices.offline(mac, name: "A", seconds: nil)
        notices.offline(mac, name: "A", seconds: 60)
        XCTAssertNil(notices.take())
        notices.offline(mac, name: "A", seconds: 121)
        XCTAssertNotNil(notices.take())
        notices.offline(mac, name: "A", seconds: 500)
        XCTAssertNil(notices.take())
        notices.saw([], from: mac, name: "A", at: Date())
        notices.offline(mac, name: "A", seconds: 121)
        XCTAssertNotNil(notices.take())
    }

    func testANotificationLeadsBackToItsMac() throws {
        let now = Date()
        let request = try XCTUnwrap(AlertInvestigation(alerts: [alert(.highGPU, now)]))
        let payload = RemoteUserInfo.payload(for: .explorer(fingerprint(3), request))
        guard case .explorer(let mac, let found) = RemoteUserInfo.destination(from: payload) else {
            return XCTFail("no destination")
        }
        XCTAssertEqual(mac, fingerprint(3))
        XCTAssertEqual(found?.time, request.time)
        XCTAssertEqual(
            RemoteUserInfo.destination(from: RemoteUserInfo.payload(for: .settings)), .settings)
        XCTAssertNil(RemoteUserInfo.destination(from: ["other": 1]))
    }

    // MARK: Comparing

    func testAveragesAreWeightedByTimeNotByHowOftenAMacRecords() {
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        // Busy for the first half, read every second; idle after, every ten.
        let rows =
            (0..<50).map { RemoteFixtures.row(at: start + Double($0), gpu: 100) }
            + (0..<5).map { RemoteFixtures.row(at: start + 50 + Double($0) * 10, gpu: 0) }
        let average = DataExplorerModel.average(
            rows, in: start...(start + 100), gap: 15, value: { $0.gpuUtilization })
        XCTAssertEqual(try XCTUnwrap(average), 50, accuracy: 0.01)
        XCTAssertNil(
            DataExplorerModel.average([], in: start...(start + 1), gap: 15) { $0.gpuUtilization })
    }

    func testComparingDrawsOneNamedLineForEachMacAndLeavingRestoresTheCharts() async throws {
        let end = Date()
        func source(_ gpu: Double) -> StubSource {
            StubSource(
                rows: (0..<30).map {
                    RemoteFixtures.row(at: end.addingTimeInterval(Double($0 - 30) * 10), gpu: gpu)
                })
        }
        let first = source(90)
        let second = source(30)
        let broken = StubSource(rows: nil)
        let explorer = DataExplorerModel()
        let before = explorer.enabled
        explorer.start(source: first, identities: [])
        explorer.compare([
            ComparedMac(id: "a", name: "Alpha", chip: "M9", source: first),
            ComparedMac(id: "b", name: "Beta", chip: "M9", source: second),
            ComparedMac(id: "c", name: "Gamma", chip: "M9", source: broken),
        ])
        for _ in 0..<200
        where explorer.lanes.first(where: { $0.id == "gpu" })?.feed.model.series.count != 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let lane = try XCTUnwrap(explorer.lanes.first { $0.id == "gpu" })
        XCTAssertEqual(lane.feed.model.series.map(\.name), ["Alpha", "Beta", "Gamma"])
        XCTAssertFalse(explorer.lanes.contains { $0.definition.isProcess })
        let shares = try XCTUnwrap(explorer.shares["gpu"])
        XCTAssertEqual(try XCTUnwrap(shares[0].average), 90, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(shares[1].average), 30, accuracy: 0.01)
        XCTAssertNil(shares[2].average)
        XCTAssertEqual(Set(explorer.comparisonProblems.keys), ["c"])
        // Pointing at a Mac fades the others, also when the next name is
        // entered before the last one is left.
        func colors() -> [Color]? {
            explorer.lanes.first { $0.id == "gpu" }?.feed.model.series.map(\.color)
        }
        let plain = try XCTUnwrap(colors())
        explorer.highlight("a", isOver: true)
        explorer.highlight("b", isOver: true)
        explorer.highlight("a", isOver: false)
        XCTAssertEqual(explorer.highlightedMac, "b")
        for _ in 0..<200 where colors() == plain { try await Task.sleep(for: .milliseconds(5)) }
        let faded = try XCTUnwrap(colors())
        XCTAssertNotEqual(faded[0], plain[0])
        XCTAssertEqual(faded[1].resolve(in: .init()), plain[1].resolve(in: .init()))
        explorer.highlight("b", isOver: false)
        XCTAssertNil(explorer.highlightedMac)
        // A Mac keeps its colour when another leaves.
        let beta = explorer.color(forMac: "b")
        explorer.compare([ComparedMac(id: "b", name: "Beta", chip: "M9", source: second)])
        XCTAssertEqual(explorer.color(forMac: "b"), beta)
        explorer.compare([])
        XCTAssertFalse(explorer.isComparing)
        XCTAssertEqual(explorer.enabled, before)
        explorer.stop()
    }

    func testChartsFollowTheRefreshRateAndNotHowOftenAMacSaves() async throws {
        let start = Date()
        for (rate, expected) in [(0.25, 3), (60.0, 2)] {
            let source = StubSource(rows: [
                RemoteFixtures.row(at: start - 11, gpu: 10),
                RemoteFixtures.row(at: start - 1, gpu: 10),
            ])
            let explorer = DataExplorerModel()
            explorer.refreshInterval = { rate }
            explorer.start(source: source, identities: [])
            for _ in 0..<200 where explorer.system.isEmpty {
                try await Task.sleep(for: .milliseconds(10))
            }
            source.liveSystem = RemoteFixtures.system(at: start, gpu: 70)
            explorer.tick()
            XCTAssertEqual(explorer.system.count, expected, "at \(rate) s")
            explorer.stop()
        }
    }

    func testANewerQuestionReplacesOneThatWasNotSent() async throws {
        let queue = ReadQueue()
        let log = Box<[String]>([])
        func ask(_ kind: ReadQueue.Kind, _ name: String) {
            queue.add(kind) {
                log.value.append("dropped \(name)")
            } run: {
                log.value.append(name)
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        ask(.window, "one")
        await Task.yield()
        for _ in 0..<100 where log.value.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        ask(.window, "two")
        ask(.search, "words")
        ask(.window, "three")
        for _ in 0..<200 where log.value.count < 4 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(log.value, ["one", "dropped two", "three", "words"])
    }

    func testAFailedRequestForMissingRowsIsRetriedBeforeGoingLive() async throws {
        let start = Date()
        let source = StubSource(rows: [RemoteFixtures.row(at: start - 300, gpu: 10)])
        let explorer = DataExplorerModel()
        explorer.refreshInterval = { 0.25 }
        explorer.start(source: source, identities: [])
        for _ in 0..<200 where explorer.system.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        source.rows = nil
        source.liveSystem = RemoteFixtures.system(at: start, gpu: 70)
        explorer.tick()
        try await Task.sleep(for: .milliseconds(1000))
        explorer.tick()
        XCTAssertEqual(explorer.system.count, 1, "a live reading hid the hole")
        XCTAssertNotNil(explorer.error)
        source.rows = [
            RemoteFixtures.row(at: start - 300, gpu: 10),
            RemoteFixtures.row(at: start - 100, gpu: 20),
        ]
        for _ in 0..<40 where explorer.system.count < 3 {
            try await Task.sleep(for: .milliseconds(100))
            explorer.tick()
        }
        XCTAssertEqual(explorer.system.map(\.gpuUtilization), [10, 20, 70])
        XCTAssertNil(explorer.error)
        explorer.stop()
    }

    func testAShortBreakIsFilledFromWhatTheMacRecorded() async throws {
        let start = Date()
        let source = StubSource(rows: [RemoteFixtures.row(at: start - 13, gpu: 10)])
        let explorer = DataExplorerModel()
        explorer.refreshInterval = { 0.25 }
        explorer.start(source: source, identities: [])
        for _ in 0..<200 where explorer.system.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        source.liveSystem = RemoteFixtures.system(at: start - 12, gpu: 20)
        explorer.tick()
        XCTAssertEqual(explorer.system.count, 2)
        // Out of reach for 12 seconds, in which it saved a row.
        source.rows = [
            RemoteFixtures.row(at: start - 13, gpu: 10), RemoteFixtures.row(at: start - 3, gpu: 30),
        ]
        source.liveSystem = RemoteFixtures.system(at: start, gpu: 40)
        for _ in 0..<40 where explorer.system.count < 4 {
            try await Task.sleep(for: .milliseconds(100))
            explorer.tick()
        }
        XCTAssertEqual(explorer.system.map(\.gpuUtilization), [10, 20, 30, 40])
        explorer.stop()
    }

    func testAComparedMacThatStopsAnsweringIsNamedUntilItIsBack() async throws {
        let source = StubSource(rows: [RemoteFixtures.row(at: Date() - 1, gpu: 10)])
        let explorer = DataExplorerModel()
        explorer.refreshInterval = { 0.25 }
        explorer.start(source: source, identities: [])
        explorer.compare([ComparedMac(id: "a", name: "A", chip: "", source: source)])
        try await Task.sleep(for: .milliseconds(100))
        source.problem = "gone"
        explorer.tick()
        XCTAssertEqual(explorer.comparisonProblems, ["a": "gone"])
        source.problem = nil
        source.liveSystem = RemoteFixtures.system(at: Date(), gpu: 10)
        try await Task.sleep(for: .milliseconds(1000))
        explorer.tick()
        XCTAssertEqual(explorer.comparisonProblems, [:])
        explorer.stop()
    }

    func testAMomentJustPastWaitsForTheScanThatCoversIt() async throws {
        let now = Date()
        let source = StubSource(rows: [])
        source.scans = [now - 20]
        let explorer = DataExplorerModel()
        explorer.start(source: source, identities: [])
        explorer.inspect(now - 1)
        XCTAssertTrue(explorer.awaitsScan)
        source.scans.append(now)
        for _ in 0..<40 where explorer.awaitsScan { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertFalse(explorer.awaitsScan)
        XCTAssertEqual(explorer.observations.first?.point.date, now)
        explorer.inspect(now - 3600)
        XCTAssertFalse(explorer.awaitsScan, "waited for a scan that will never be made")
        explorer.stop()
    }

    func testReadingsMadeWhileWatchingDoNotOutweighSavedOnes() throws {
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let field = ExplorerSystemField(name: "", color: .blue) { $0.gpuUtilization }
        let rows =
            (0..<10).map { RemoteFixtures.row(at: start + Double($0) * 10, gpu: 0) }
            + (1...100).map { RemoteFixtures.row(at: start + 90 + Double($0), gpu: 100) }
        let weights = try XCTUnwrap(field.column(rows, interval: 10).weights)
        XCTAssertEqual(weights.prefix(10).reduce(0, +), 10, accuracy: 0.01)
        XCTAssertEqual(weights.suffix(100).reduce(0, +), 10, accuracy: 0.01)
    }

    func testALiveSpikeStaysOnALongPeriod() async throws {
        let start = Date()
        let source = StubSource(rows: [RemoteFixtures.row(at: start - 1, gpu: 10)])
        let explorer = DataExplorerModel()
        explorer.refreshInterval = { 0.25 }
        explorer.start(source: source, identities: [])
        explorer.zoom(6 * 3600 / explorer.span)
        for _ in 0..<200 where explorer.system.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        // One pixel of a 6 hour chart is longer than these are apart.
        for gpu in [10.0, 100, 10] {
            source.liveSystem = RemoteFixtures.system(at: Date(), gpu: gpu)
            explorer.tick()
            try await Task.sleep(for: .milliseconds(1000))
        }
        XCTAssertEqual(explorer.system.map(\.gpuUtilization), [10, 10, 100, 10])
        explorer.stop()
    }

    func testSavedRowsFillAHoleBeforeTheChartGoesLiveAgain() async throws {
        let start = Date()
        let source = StubSource(rows: [RemoteFixtures.row(at: start - 300, gpu: 10)])
        let explorer = DataExplorerModel()
        explorer.refreshInterval = { 0.25 }
        explorer.start(source: source, identities: [])
        for _ in 0..<200 where explorer.system.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        source.rows = [
            RemoteFixtures.row(at: start - 300, gpu: 10),
            RemoteFixtures.row(at: start - 200, gpu: 20),
            RemoteFixtures.row(at: start - 1, gpu: 20),
        ]
        source.liveSystem = RemoteFixtures.system(at: start, gpu: 70)
        explorer.tick()
        for _ in 0..<200 where explorer.system.count < 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(explorer.system.map(\.gpuUtilization), [10, 20, 20])
        try await Task.sleep(for: .milliseconds(1000))
        explorer.tick()
        XCTAssertEqual(explorer.system.last?.gpuUtilization, 70)
        explorer.stop()
    }

    func testSwitchingMacKeepsNothingFromThePreviousOne() async throws {
        let end = Date()
        let first = StubSource(rows: [RemoteFixtures.row(at: end - 20, gpu: 10)])
        let second = StubSource(rows: [])
        let explorer = DataExplorerModel()
        explorer.start(source: first, identities: [])
        for _ in 0..<200 where explorer.system.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(explorer.system.count, 1)
        explorer.switchSource(to: second, identities: [])
        XCTAssertTrue(explorer.system.isEmpty)
        XCTAssertTrue(explorer.isReading(from: second))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(explorer.system.isEmpty)
        explorer.stop()
    }
}

private enum RemoteFixtures {
    static func system(at time: Date, gpu: Double) -> SystemSample {
        var sample = SystemSample(
            timestamp: time, totalRAM: 100, free: 50, active: 1, inactive: 1, wired: 1,
            speculative: 0, compressed: 0, appMemory: 1, cachedFiles: 1, swapTotal: 0,
            swapUsed: 0, pressureLevel: .normal, pressurePercent: 10, pageIns: 0, pageOuts: 0,
            compressions: 0, decompressions: 0)
        sample.gpuUtilization = gpu
        return sample
    }

    static func observation(at time: Date) -> ExplorerProcessObservation {
        let sample = ProcessSample(
            timestamp: time, pid: 9, ppid: 1, name: "p", physFootprint: 1, residentSize: 1,
            virtualSize: 1, lifetimeMaxFootprint: 1, cpuPercent: 1, cpuTimeUser: 0,
            cpuTimeSystem: 0, threadCount: 1, fdTotal: 0, fdVnode: 0, fdSocket: 0, fdPipe: 0,
            fdOther: 0, diskBytesRead: 0, diskBytesWritten: 0, isTranslated: false,
            architecture: .arm64, startTime: time, uid: 501, dataSource: .directUserRead,
            footprintReadable: true)
        return ExplorerProcessObservation(
            process: ExplorerProcess(sample: sample), point: ExplorerProcessPoint(sample: sample))
    }

    static func row(at time: Date, gpu: Double) -> SystemHistoryPoint {
        SystemHistoryPoint(sample: system(at: time, gpu: gpu))
    }
}

private final class Box<Value>: @unchecked Sendable {
    var value: Value
    init(_ value: Value) { self.value = value }
}

@MainActor
private final class StubSource: ExplorerSource {
    struct Failure: Error {}
    var rows: [SystemHistoryPoint]?
    init(rows: [SystemHistoryPoint]?) { self.rows = rows }
    var hasHistory: Bool { true }
    var isRecordingHistory: Bool { true }
    var machineRecordingInterval: TimeInterval { 10 }
    var processRecordingInterval: TimeInterval { 60 }
    var liveSystem: SystemSample?
    var problem: String?
    var scans: [Date] = []
    var latest: Sampler.Snapshot? { nil }
    var displayProcesses: [ProcessSample] { [] }
    func loadExplorerWindow(
        domain: ClosedRange<Date>, identities: [ProcessIdentity],
        completion: @escaping (Result<ExplorerWindowData, Error>) -> Void
    ) {
        DispatchQueue.main.async { [rows] in
            guard let rows else { return completion(.failure(Failure())) }
            completion(
                .success(
                    ExplorerWindowData(
                        domain: domain, granularity: .raw, system: rows, processes: [])))
        }
    }
    func searchExplorerProcesses(
        domain: ClosedRange<Date>, query: String,
        completion: @escaping (Result<[ExplorerProcess], Error>) -> Void
    ) { completion(.success([])) }
    func loadExplorerProcessesAt(
        _ date: Date, completion: @escaping (Result<[ExplorerProcessObservation], Error>) -> Void
    ) {
        let scan = scans.first { $0 >= date } ?? scans.last
        completion(.success(scan.map { [RemoteFixtures.observation(at: $0)] } ?? []))
    }
    func loadExplorerMachineRecordAt(
        _ date: Date, completion: @escaping (Result<ExplorerMachineRecord?, Error>) -> Void
    ) { completion(.success(nil)) }
}
