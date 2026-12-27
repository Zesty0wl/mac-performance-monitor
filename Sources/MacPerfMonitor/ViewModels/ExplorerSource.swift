import Foundation
import MacPerfMonitorCore

/// Where Explorer gets its readings: this Mac today, and a paired Mac later
/// (docs/remote-monitoring-design.md). Everything specific to the Mac being
/// viewed belongs here, including how often it records, so the model never
/// applies this Mac's settings to another Mac's data.
///
/// Requests complete on the main thread.
@MainActor
protocol ExplorerSource: AnyObject {
    /// Whether stored history can be queried.
    var hasHistory: Bool { get }
    /// Whether the Mac is recording now. When it is not, the live edge comes
    /// from the samples in memory.
    var isRecordingHistory: Bool { get }
    /// Seconds between recorded machine rows.
    var machineRecordingInterval: TimeInterval { get }
    /// Seconds covered by one recorded process bucket.
    var processRecordingInterval: TimeInterval { get }

    /// Why this Mac is not answering, or nil when it is.
    var problem: String? { get }
    /// The newest machine reading.
    var liveSystem: SystemSample? { get }
    /// The newest full sample, with its processes.
    var latest: Sampler.Snapshot? { get }
    /// The processes running now, for search and names.
    var displayProcesses: [ProcessSample] { get }

    func loadExplorerWindow(
        domain: ClosedRange<Date>, identities: [ProcessIdentity],
        completion: @escaping (Result<ExplorerWindowData, Error>) -> Void)
    func searchExplorerProcesses(
        domain: ClosedRange<Date>, query: String,
        completion: @escaping (Result<[ExplorerProcess], Error>) -> Void)
    func loadExplorerProcessesAt(
        _ date: Date, completion: @escaping (Result<[ExplorerProcessObservation], Error>) -> Void)
    func loadExplorerMachineRecordAt(
        _ date: Date, completion: @escaping (Result<ExplorerMachineRecord?, Error>) -> Void)
}

extension ExplorerSource {
    var problem: String? { nil }
}

/// This Mac.
extension SamplerModel: ExplorerSource {
    var isRecordingHistory: Bool { AppComponentsManager.loggingEnabledFromDefaults() }
    var machineRecordingInterval: TimeInterval { Self.configuredHighResInterval() }
    var processRecordingInterval: TimeInterval { Self.configuredStandardResInterval() }
}
