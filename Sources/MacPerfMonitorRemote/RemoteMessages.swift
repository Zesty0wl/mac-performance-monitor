import Compression
import Foundation
import MacPerfMonitorCore

/// What one Mac may ask another. This list is the whole of it: there is no
/// query language, file access or action.
public enum RemoteCall: Codable, Sendable, Equatable {
    /// Only a Mac that is not paired yet sends this.
    case pair(proof: Data, name: String)
    case status
    /// The newest machine reading, wanted again after `every` seconds. The
    /// processes come too when asked for, for a Mac that does not record.
    case live(every: TimeInterval, processes: Bool)
    case window(from: Date, to: Date, identities: [ProcessIdentity])
    case search(from: Date, to: Date, query: String)
    case processes(at: Date)
    case machineRow(at: Date)

    static let maximumSpan: TimeInterval = 91 * 86_400

    /// Whether the arguments are within what Explorer itself would ask.
    var isValid: Bool {
        func usable(_ date: Date) -> Bool {
            let seconds = date.timeIntervalSince1970
            return seconds.isFinite && (0...32_503_680_000).contains(seconds)
        }
        func usable(_ from: Date, _ to: Date) -> Bool {
            usable(from) && usable(to) && from <= to
                && to.timeIntervalSince(from) <= Self.maximumSpan
        }
        switch self {
        case .pair(let proof, let name): return proof.count == 32 && name.utf8.count <= 400
        case .status: return true
        case .live(let every, _): return every.isFinite && (0.2...3600).contains(every)
        case .window(let from, let to, let identities):
            return usable(from, to) && identities.count <= 8
                && identities.allSatisfy { $0.startTime.timeIntervalSince1970.isFinite }
        case .search(let from, let to, let query): return usable(from, to) && query.count <= 200
        case .processes(let date), .machineRow(let date): return usable(date)
        }
    }
}

public enum RemoteReply: Codable, Sendable {
    case paired(RemoteStatus)
    case status(RemoteStatus)
    case live(RemoteLive)
    case window(ExplorerWindowData)
    case search([ExplorerProcess])
    case processes([ExplorerProcessObservation])
    case machineRow(ExplorerMachineRecord?)
    case failed(RemoteFailure)
}

/// Why a request was turned down, in terms a viewer can explain.
public enum RemoteFailure: String, Codable, Sendable, Error {
    case notPaired, codeRejected, badRequest, unsupported, historyUnavailable, tooMuchData,
        tooSlow, failed

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = RemoteFailure(rawValue: raw) ?? .failed
    }
}

/// A Mac's description of itself, its newest machine reading and its warnings.
public struct RemoteStatus: Codable, Sendable {
    public var name: String
    public var chip: String
    public var systemVersion: String
    public var appVersion: String
    /// The other Mac's clock when it answered.
    public var time: Date
    public var hasHistory: Bool
    public var isRecording: Bool
    public var machineInterval: TimeInterval
    public var processInterval: TimeInterval
    /// Processes that Mac can see but not read, because Full Coverage is off
    /// or has stopped working there.
    public var unreadableProcesses: Int
    public var system: SystemSample?
    public var alerts: [Alert]

    public init(
        name: String, chip: String, systemVersion: String, appVersion: String, time: Date,
        hasHistory: Bool, isRecording: Bool, machineInterval: TimeInterval,
        processInterval: TimeInterval, unreadableProcesses: Int, system: SystemSample?,
        alerts: [Alert]
    ) {
        self.name = name
        self.chip = chip
        self.systemVersion = systemVersion
        self.appVersion = appVersion
        self.time = time
        self.hasHistory = hasHistory
        self.isRecording = isRecording
        self.machineInterval = machineInterval
        self.processInterval = processInterval
        self.unreadableProcesses = unreadableProcesses
        self.system = system
        self.alerts = alerts
    }

    private enum CodingKeys: String, CodingKey {
        case name, chip, systemVersion, appVersion, time, hasHistory, isRecording, machineInterval,
            processInterval, unreadableProcesses, system, alerts
    }

    /// Written by hand so that a kind of alert this version does not know is
    /// left out, rather than making the whole Mac unreadable.
    public init(from decoder: Decoder) throws {
        struct Known: Decodable {
            let alert: Alert?
            init(from decoder: Decoder) throws { alert = try? Alert(from: decoder) }
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        chip = try container.decode(String.self, forKey: .chip)
        systemVersion = try container.decode(String.self, forKey: .systemVersion)
        appVersion = try container.decode(String.self, forKey: .appVersion)
        time = try container.decode(Date.self, forKey: .time)
        hasHistory = try container.decode(Bool.self, forKey: .hasHistory)
        isRecording = try container.decode(Bool.self, forKey: .isRecording)
        machineInterval = try container.decode(TimeInterval.self, forKey: .machineInterval)
        processInterval = try container.decode(TimeInterval.self, forKey: .processInterval)
        unreadableProcesses = try container.decode(Int.self, forKey: .unreadableProcesses)
        system = try? container.decodeIfPresent(SystemSample.self, forKey: .system)
        alerts = try container.decode([Known].self, forKey: .alerts).compactMap(\.alert)
    }

    /// The same, with text made safe to show and numbers made safe to use.
    public func cleaned() -> RemoteStatus {
        func interval(_ value: TimeInterval, _ fallback: TimeInterval) -> TimeInterval {
            value.isFinite && (0.5...86_400).contains(value) ? value : fallback
        }
        var copy = self
        copy.name = RemoteText.name(name)
        copy.chip = RemoteText.line(chip, limit: 60)
        copy.systemVersion = RemoteText.line(systemVersion, limit: 30)
        copy.appVersion = RemoteText.line(appVersion, limit: 30)
        copy.machineInterval = interval(machineInterval, 15)
        copy.processInterval = interval(processInterval, 60)
        if !time.isPlausible { copy.time = Date(timeIntervalSince1970: 0) }
        if system?.timestamp.isPlausible == false { copy.system = nil }
        copy.unreadableProcesses = max(0, unreadableProcesses)
        copy.alerts = alerts.prefix(50).filter { alert in
            alert.date.isPlausible
                && [alert.evidence, alert.previousNotification].allSatisfy {
                    guard let evidence = $0 else { return true }
                    return evidence.start.isPlausible && evidence.end.isPlausible
                        && evidence.start <= evidence.end
                }
        }.map { alert in
            var alert = alert
            alert.title = RemoteText.line(alert.title, limit: 200)
            alert.body = RemoteText.line(alert.body, limit: 600)
            alert.processName = alert.processName.map { RemoteText.line($0, limit: 200) }
            alert.executablePath = nil
            return alert
        }
        return copy
    }
}

public struct RemoteLive: Codable, Sendable {
    public var system: SystemSample?
    public var processes: [ProcessSample]

    /// Keeps only what Explorer shows about each process.
    public init(system: SystemSample?, processes: [ProcessSample]) {
        self.system = system
        self.processes = processes.prefix(3000).map { process in
            var process = process
            process.teamID = nil
            process.bundleID = nil
            process.uid = 0
            process.coalitionID = nil
            process.responsiblePID = nil
            process.nice = nil
            process.isSuspended = nil
            return process
        }
    }
}

/// Text that came from another Mac, made safe for a list, a notification or a
/// terminal.
public enum RemoteText {
    public static func line(_ text: String, limit: Int) -> String {
        let hidden: Set<Unicode.GeneralCategory> = [
            .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate,
            .unassigned,
        ]
        let scalars = text.unicodeScalars.prefix(limit * 8).map { scalar -> Unicode.Scalar in
            hidden.contains(scalar.properties.generalCategory) ? " " : scalar
        }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(String(view).prefix(limit)).trimmingCharacters(in: .whitespaces)
    }

    public static func name(_ text: String) -> String {
        let name = line(text, limit: 60)
        return name.isEmpty ? "Mac" : name
    }
}

struct RemoteRequest: Codable {
    var id: UInt32
    var call: RemoteCall
}

struct RemoteResponse: Codable {
    var id: UInt32
    var reply: RemoteReply
}

/// One message on the wire: its length, its size before compression (zero when
/// it is not compressed), then JSON.
enum RemoteFrame {
    static let headerLength = 8
    static let maximumRequest = 64 * 1024
    static let maximumPairingRequest = 4 * 1024
    static let maximumReply = 24 * 1024 * 1024
    static let maximumExpandedReply = 96 * 1024 * 1024

    enum Failure: Error { case tooLarge, damaged }

    static func encode<Value: Encodable>(_ value: Value, compress: Bool) throws -> Data {
        let encoder = JSONEncoder()
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "nan", negativeInfinity: "nan", nan: "nan")
        var body = try encoder.encode(value)
        guard body.count <= maximumExpandedReply else { throw Failure.tooLarge }
        var expanded = 0
        if compress, body.count > 1024,
            let smaller = try? (body as NSData).compressed(using: .lz4) as Data,
            smaller.count < body.count
        {
            expanded = body.count
            body = smaller
        }
        guard body.count <= maximumReply else { throw Failure.tooLarge }
        return header(length: body.count, expanded: expanded) + body
    }

    static func header(length: Int, expanded: Int) -> Data {
        var data = Data()
        for value in [UInt32(length), UInt32(expanded)] {
            withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    static func lengths(_ header: Data) -> (length: Int, expanded: Int)? {
        guard header.count == headerLength else { return nil }
        let bytes = Array(header).map(Int.init)
        return (
            bytes[0] << 24 | bytes[1] << 16 | bytes[2] << 8 | bytes[3],
            bytes[4] << 24 | bytes[5] << 16 | bytes[6] << 8 | bytes[7]
        )
    }

    static func decode<Value: Decodable>(
        _ type: Value.Type, body: Data, expanded: Int
    ) throws -> Value {
        var json = body
        if expanded > 0 {
            guard expanded <= maximumExpandedReply else { throw Failure.tooLarge }
            // Never writes past the size the header promised, whatever the
            // compressed data says.
            var output = Data(count: expanded)
            let written = output.withUnsafeMutableBytes { target in
                body.withUnsafeBytes { source in
                    compression_decode_buffer(
                        target.bindMemory(to: UInt8.self).baseAddress!, expanded,
                        source.bindMemory(to: UInt8.self).baseAddress!, body.count, nil,
                        COMPRESSION_LZ4)
                }
            }
            guard written == expanded else { throw Failure.damaged }
            json = output
        }
        // JSON in UTF-8 never holds a zero byte. The decoder also reads UTF-16
        // and UTF-32, in which the check on numbers would see nothing.
        guard !json.contains(0), RemoteNumbers.areUsable(json) else { throw Failure.damaged }
        let decoder = JSONDecoder()
        // "nan" is a reading that could not be taken. Nothing is infinite.
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "never", negativeInfinity: "-never", nan: "nan")
        return try decoder.decode(type, from: json)
    }
}
