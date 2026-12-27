import Foundation
import MacPerfMonitorCore

/// Lets the work behind a request stop when nobody is waiting for it any more.
public final class RemoteTicket: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var action: (@Sendable () -> Void)?

    public init() {}

    public var isCancelled: Bool { lock.withLock { cancelled } }

    /// Runs `action` when the viewer goes, or now if it already has.
    public func onCancel(_ action: @escaping @Sendable () -> Void) {
        let now = lock.withLock {
            if !cancelled { self.action = action }
            return cancelled
        }
        if now { action() }
    }

    func cancel() {
        let action = lock.withLock {
            cancelled = true
            defer { self.action = nil }
            return self.action
        }
        action?()
    }
}

/// Another Mac's answer is not trusted to make sense. Everything here either
/// removes what cannot be right or replaces the whole answer with a failure,
/// so that code written for this Mac's own readings can be used on it.
extension RemoteReply {
    static let maximumRows = 100_000

    func checked() -> RemoteReply {
        switch self {
        case .paired(let status): return .paired(status.cleaned())
        case .status(let status): return .status(status.cleaned())
        case .live(var live):
            if live.system?.timestamp.isPlausible == false { live.system = nil }
            live.processes = live.processes.prefix(3000).filter {
                $0.timestamp.isPlausible && $0.startTime.isPlausible
            }.map { process in
                var process = process
                process.name = RemoteText.line(process.name, limit: 200)
                process.executablePath = process.executablePath.map {
                    RemoteText.line($0, limit: 1100)
                }
                process.commandLabel = process.commandLabel.map { RemoteText.line($0, limit: 200) }
                return process
            }
            return .live(live)
        case .window(var data):
            data.system = data.system.prefix(Self.maximumRows).inOrder(
                date: \.date, duration: \.bucketDuration)
            data.processes = data.processes.prefix(8).filter(\.process.isPlausible).map {
                var history = $0
                history.process = history.process.cleaned()
                history.points = history.points.prefix(Self.maximumRows).inOrder(
                    date: \.date, duration: \.duration)
                for index in history.points.indices
                where !(0...1e12).contains(history.points[index].weight) {
                    history.points[index].weight = 0
                }
                return history
            }
            return .window(data)
        case .search(let rows):
            return .search(rows.prefix(500).filter(\.isPlausible).map { $0.cleaned() })
        case .processes(let rows):
            return .processes(
                rows.prefix(500).filter {
                    $0.process.isPlausible && $0.point.date.isPlausible
                        && (0...86_400).contains($0.point.duration)
                }.map {
                    var row = $0
                    row.process = row.process.cleaned()
                    return row
                })
        case .machineRow(let record):
            guard var record, record.date.isPlausible else { return .machineRow(nil) }
            record.source = RemoteText.line(record.source, limit: 100)
            record.fields = record.fields.prefix(400).map { field in
                var field = field
                field.name = RemoteText.line(field.name, limit: 100)
                field.value = field.value.map { RemoteText.line($0, limit: 200) }
                return field
            }
            return .machineRow(record)
        case .failed: return self
        }
    }
}

extension Date {
    /// Finite and between 1970 and 3000, so arithmetic on it is safe.
    public var isPlausible: Bool {
        let seconds = timeIntervalSince1970
        return seconds.isFinite && (0...32_503_680_000).contains(seconds)
    }
}

extension ExplorerProcess {
    var isPlausible: Bool {
        id.startTime.isPlausible && firstSeen.isPlausible && lastSeen.isPlausible
    }

    func cleaned() -> ExplorerProcess {
        var copy = self
        copy.name = RemoteText.line(name, limit: 200)
        copy.executablePath = executablePath.map { RemoteText.line($0, limit: 1100) }
        copy.architecture = RemoteText.line(architecture, limit: 30)
        return copy
    }
}

extension Sequence {
    /// Only rows with a usable time and length, each later than the last.
    func inOrder(
        date: KeyPath<Element, Date>, duration: KeyPath<Element, TimeInterval>
    ) -> [Element] {
        var last = Date.distantPast
        return filter {
            let when = $0[keyPath: date]
            guard when.isPlausible, when > last, (0...86_400).contains($0[keyPath: duration])
            else { return false }
            last = when
            return true
        }
    }
}

extension RemoteCall {
    /// The largest answer this question can need: bytes sent, then expanded.
    var replyLimit: (length: Int, expanded: Int) {
        let mega = 1024 * 1024
        switch self {
        case .pair, .status, .machineRow: return (mega, 2 * mega)
        case .live(_, let processes): return processes ? (6 * mega, 16 * mega) : (mega, mega)
        case .search, .processes: return (3 * mega, 8 * mega)
        case .window: return (RemoteFrame.maximumReply, RemoteFrame.maximumExpandedReply)
        }
    }

    /// Whether answering reads the database.
    var readsHistory: Bool {
        switch self {
        case .pair, .status, .live: return false
        case .window, .search, .processes, .machineRow: return true
        }
    }
}

enum RemoteNumbers {
    /// Whether every number in the JSON is below 10^18 in size. Larger ones
    /// are never real readings, and could overflow a sum or a conversion.
    static func areUsable(_ json: Data) -> Bool {
        json.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var index = 0
            let count = bytes.count
            func digits() -> Int {
                let start = index
                while index < count, (0x30...0x39).contains(bytes[index]) { index += 1 }
                return index - start
            }
            while index < count {
                let byte = bytes[index]
                if byte == 0x22 {
                    index += 1
                    while index < count, bytes[index] != 0x22 {
                        index += bytes[index] == 0x5c ? 2 : 1
                    }
                    index += 1
                } else if (0x30...0x39).contains(byte) {
                    let whole = digits()
                    if index < count, bytes[index] == 0x2e {
                        index += 1
                        _ = digits()
                    }
                    var exponent = 0
                    if index < count, bytes[index] == 0x65 || bytes[index] == 0x45 {
                        index += 1
                        var negative = false
                        if index < count, bytes[index] == 0x2b || bytes[index] == 0x2d {
                            negative = bytes[index] == 0x2d
                            index += 1
                        }
                        while index < count, (0x30...0x39).contains(bytes[index]) {
                            exponent = min(10_000, exponent * 10 + Int(bytes[index] - 0x30))
                            index += 1
                        }
                        if negative { exponent = -exponent }
                    }
                    if whole + exponent > 18 { return false }
                } else {
                    index += 1
                }
            }
            return true
        }
    }
}
