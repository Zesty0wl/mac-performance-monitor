import Foundation
import MacPerfMonitorCore
import MacPerfMonitorRemote
import SystemConfiguration

/// Answers paired viewers from this Mac's newest sample and its history.
///
/// Reads only. History comes from a database connection that cannot write, on
/// a queue of its own, one query at a time. Nothing here can reach the
/// privileged helper.
final class RemoteAnswers: @unchecked Sendable {
    static let timeLimit: TimeInterval = 15
    static let pointLimit = 20_000

    private let queue = DispatchQueue(
        label: "uk.co.bzwrd.macperfmonitor.remote.history", qos: .utility)
    private let url: URL
    private var reader: ExplorerHistoryReader?
    private let lock = NSLock()
    private var running: (id: Int, reader: ExplorerHistoryReader)?
    private var lastID = 0

    init(url: URL = MacPerfMonitorDatabase.defaultURL()) { self.url = url }

    func history(
        _ call: RemoteCall, machineInterval: TimeInterval, processInterval: TimeInterval,
        reply: @escaping @Sendable (RemoteReply) -> Void
    ) {
        queue.async { [self] in
            do {
                if reader == nil { reader = try ExplorerHistoryReader(url: url) }
                guard let reader else { return reply(.failed(.historyUnavailable)) }
                let id = begin(reader)
                defer { end(id) }
                reply(
                    try Self.read(
                        call, from: reader, machineInterval: machineInterval,
                        processInterval: processInterval))
            } catch ProcessHistoryReadError.pointLimitExceeded {
                reply(.failed(.tooMuchData))
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                reply(.failed(.historyUnavailable))
            } catch {
                let interrupted = "\(error)".localizedCaseInsensitiveContains("interrupt")
                AppLog.remote.error("history request failed: \(error, privacy: .public)")
                reply(.failed(interrupted ? .tooSlow : .failed))
            }
        }
    }

    /// Closes the database when sharing stops.
    func close() { queue.async { self.reader = nil } }

    private func begin(_ reader: ExplorerHistoryReader) -> Int {
        lock.withLock {
            lastID += 1
            running = (lastID, reader)
            let id = lastID
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.timeLimit) {
                self.lock.withLock {
                    if self.running?.id == id { self.running?.reader.interrupt() }
                }
            }
            return id
        }
    }

    private func end(_ id: Int) {
        lock.withLock { if running?.id == id { running = nil } }
    }

    static func read(
        _ call: RemoteCall, from reader: ExplorerHistoryReader, machineInterval: TimeInterval,
        processInterval: TimeInterval
    ) throws -> RemoteReply {
        switch call {
        case .window(let from, let to, let identities):
            var data = try reader.window(
                from...to, identities: identities, maximumPointCount: pointLimit)
            for index in data.processes.indices {
                data.processes[index].process = data.processes[index].process.forViewer
            }
            return .window(data)
        case .search(let from, let to, let query):
            return .search(try reader.search(from...to, query: query).map(\.forViewer))
        case .processes(let date):
            return .processes(
                try reader.observations(at: date, freshness: max(60, processInterval)).map {
                    var row = $0
                    row.process = row.process.forViewer
                    return row
                })
        case .machineRow(let date):
            return .machineRow(
                try reader.record(at: date, freshness: max(15, machineInterval * 3)))
        case .pair, .status, .live: return .failed(.badRequest)
        }
    }
}

extension ExplorerProcess {
    /// Without the details Explorer never shows.
    var forViewer: ExplorerProcess {
        var copy = self
        copy.teamID = nil
        copy.bundleID = nil
        copy.uid = 0
        return copy
    }
}

@MainActor
extension SamplerModel {
    func remoteStatus() -> RemoteStatus {
        RemoteStatus(
            name: ThisMac.name, chip: ThisMac.chip,
            systemVersion: ThisMac.systemVersion, appVersion: AppInfo.version, time: Date(),
            hasHistory: hasHistory, isRecording: isRecordingHistory,
            machineInterval: machineRecordingInterval, processInterval: processRecordingInterval,
            unreadableProcesses: latest?.unreadableProcessCount ?? 0, system: liveSystem,
            alerts: activeAlerts.map { alert in
                var alert = alert
                alert.executablePath = nil
                return alert
            })
    }
}

/// How this Mac introduces itself.
enum ThisMac {
    static var name: String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? ProcessInfo.processInfo.hostName
    }

    static var localHostName: String {
        (SCDynamicStoreCopyLocalHostName(nil) as String?).map { "\($0).local" } ?? ""
    }

    static let chip: String = {
        var size = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0 else {
            return ""
        }
        var bytes = [CChar](repeating: 0, count: size)
        sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0)
        return String(cString: bytes)
    }()

    static let systemVersion: String = {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let patch = version.patchVersion > 0 ? ".\(version.patchVersion)" : ""
        return "\(version.majorVersion).\(version.minorVersion)\(patch)"
    }()
}
