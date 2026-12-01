// SPDX-License-Identifier: MIT
import Darwin
import XCTest

@testable import MacPerfMonitorCore

/// Stands in for the root helper without any privilege of its own: `/bin/ps`
/// is setuid root, so it reports the resident size and CPU time of root
/// processes, and `sysctl(KERN_PROC_PID)` gives anyone a process's exact start
/// time. It cannot read the footprint (that needs a task port), so its reads
/// carry no rusage, the way a helper read degrades when even root cannot get it.
/// Only the named processes are read, to keep the test quick.
private final class SetuidPSReader: PrivilegedReader, @unchecked Sendable {
    private let names: Set<String>

    init(names: Set<String>) { self.names = names }

    func readProcesses(pids: [Int32]) -> [Int32: RawProcessRead] {
        var wanted: [Int32: KernelInfo] = [:]
        for pid in pids {
            if let info = Self.kernelInfo(pid), names.contains(info.name) { wanted[pid] = info }
        }
        guard !wanted.isEmpty else { return [:] }
        let list = wanted.keys.map { String($0) }.joined(separator: ",")
        let output = Self.run(
            "/bin/ps", ["-o", "pid=,rss=,vsz=,utime=,stime=,nice=,stat=", "-p", list])
        var reads: [Int32: RawProcessRead] = [:]
        for line in output.split(separator: "\n") {
            let field = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard field.count >= 7, let pid = Int32(field[0]), let info = wanted[pid],
                let rss = UInt64(field[1]), let vsz = UInt64(field[2])
            else { continue }
            reads[pid] = RawProcessRead(
                pid: pid,
                task: TaskAllInfo(
                    name: info.name, ppid: info.ppid, uid: info.uid, startTime: info.start,
                    residentSize: rss * 1024, virtualSize: vsz * 1024,
                    cpuTimeUser: Self.nanoseconds(field[3]),
                    cpuTimeSystem: Self.nanoseconds(field[4]), threadCount: 0,
                    isSuspended: field[6].contains("T"), nice: Int32(field[5])))
        }
        return reads
    }

    private struct KernelInfo {
        var name: String
        var ppid: Int32
        var uid: uid_t
        var start: Date
    }

    private static func kernelInfo(_ pid: Int32) -> KernelInfo? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let name = withUnsafeBytes(of: info.kp_proc.p_comm) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        let started = info.kp_proc.p_un.__p_starttime
        return KernelInfo(
            name: name, ppid: info.kp_eproc.e_ppid, uid: info.kp_eproc.e_ucred.cr_uid,
            start: ProcessReader.startDate(
                seconds: UInt64(started.tv_sec), microseconds: UInt64(started.tv_usec)))
    }

    /// ps prints CPU time as [[dd-]hh:]mm:ss.ss.
    private static func nanoseconds(_ field: String) -> UInt64 {
        var seconds = 0.0
        for part in field.split(separator: "-").last?.split(separator: ":") ?? [] {
            seconds = seconds * 60 + (Double(part) ?? 0)
        }
        if field.contains("-"), let days = Double(field.split(separator: "-")[0]) {
            seconds += days * 86_400
        }
        return UInt64(seconds * 1_000_000_000)
    }

    private static func run(_ path: String, _ arguments: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

final class RootProcessCoverageTests: XCTestCase {
    /// With a privileged reader answering for real root processes, the sampler
    /// records fseventsd and launchd (uid 0, read for the user), and the runaway
    /// memory rule judges fseventsd's real size: it alerts exactly when
    /// fseventsd is above its 2 GB ceiling. On the Mac this was written on, on
    /// 2026-12-01, fseventsd held about 21 GB resident and the alert was critical.
    func testSamplerRecordsRootProcessesAndTheAlertJudgesFseventsd() throws {
        let names: Set<String> = ["fseventsd", "launchd"]
        let sampler = Sampler()
        sampler.setPrivilegedReader(SetuidPSReader(names: names))
        _ = sampler.tick()
        Thread.sleep(forTimeInterval: 1)
        let snapshot = sampler.tick()

        let fseventsd = try XCTUnwrap(snapshot.processes.first { $0.name == "fseventsd" })
        XCTAssertEqual(fseventsd.uid, 0)
        XCTAssertEqual(fseventsd.dataSource, .privilegedHelper)
        XCTAssertGreaterThan(fseventsd.residentSize, 0)
        XCTAssertEqual(fseventsd.executablePath?.hasPrefix("/System/"), true)
        let launchd = try XCTUnwrap(snapshot.processes.first { $0.pid == 1 })
        XCTAssertEqual(launchd.uid, 0)

        let engine = AlertEngine(refireCooldown: 0, notificationSpacing: 0)
        let fired = engine.evaluate(
            system: snapshot.system, processes: snapshot.processes,
            config: AlertConfig(
                criticalPressureEnabled: false, leakEnabled: true,
                sustainedProcessCPUEnabled: false, lowDiskSpaceEnabled: false),
            now: snapshot.system.timestamp)
        let alert = fired.first { $0.kind == .runawayMemory && $0.identity == fseventsd.id }
        let ceiling = try XCTUnwrap(RunawayMemory.ceiling(for: fseventsd))
        XCTAssertEqual(alert != nil, fseventsd.residentSize > ceiling)

        print(
            "root coverage: fseventsd pid \(fseventsd.pid) uid \(fseventsd.uid) resident \(ByteFormat.string(fseventsd.residentSize)) cpu \(String(format: "%.0f", fseventsd.cpuPercent))%; launchd pid 1 resident \(ByteFormat.string(launchd.residentSize)); runaway alert: \(alert.map { "\($0.severity): \($0.title). \($0.body)" } ?? "none")"
        )
    }
}
