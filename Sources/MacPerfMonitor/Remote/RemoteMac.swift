import Combine
import Foundation
import MacPerfMonitorCore
import MacPerfMonitorRemote

/// A shared Mac this one is paired with, as a source for Explorer.
///
/// Times are corrected for the difference between the two clocks before
/// anything else sees them. A process's start time is the exception: it is
/// part of the process's identity on the other Mac, so it is passed back
/// unchanged.
@MainActor
final class RemoteMac: ObservableObject, Identifiable, ExplorerSource {
    enum State: Equatable {
        case idle, connecting, online
        case offline(String)

        var isOffline: Bool { if case .offline = self { return true } else { return false } }
    }

    /// Who needs this Mac's readings, which decides how often it is asked.
    enum Demand { case none, background, shown }

    @Published private(set) var record: PairedMac
    @Published private(set) var state = State.idle
    @Published private(set) var status: RemoteStatus?
    /// Seconds the other clock is ahead of this one; zero when they agree.
    @Published private(set) var clockOffset: TimeInterval = 0
    @Published private(set) var alerts: [MacPerfMonitorCore.Alert] = []
    /// The processes picked in Explorer. Kept for each Mac, because the same
    /// process ID means something else on another one.
    let selection = MonitorSelection()

    /// Called after every status answer.
    var onStatus: (RemoteMac) -> Void = { _ in }
    var onRecordChange: (RemoteMac) -> Void = { _ in }

    /// When this Mac stopped answering, on a clock that stops during sleep.
    private(set) var offlineSince: TimeInterval?
    private(set) var hasBeenOnline = false

    private let identity: RemoteIdentity
    private var client: RemoteClient?
    private var connecting: Task<RemoteClient, Error>?
    private var polling: Task<Void, Never>?
    private var demand = Demand.none
    private let reads = ReadQueue()
    private var live: RemoteLive?
    private var liveProcesses: (rows: [ProcessSample], date: Date)?
    /// The refresh rate chosen on this Mac, which is how often to ask.
    private let refreshInterval: () -> TimeInterval
    private var lastFailure: (date: Date, error: Error)?

    nonisolated let id: Fingerprint
    var name: String { record.name }

    init(
        record: PairedMac, identity: RemoteIdentity, client: RemoteClient? = nil,
        refreshInterval: @escaping () -> TimeInterval = SamplerModel.configuredTableInterval
    ) {
        self.record = record
        self.refreshInterval = refreshInterval
        self.identity = identity
        self.client = client
        id = record.fingerprint
    }

    func setNotifies(_ notifies: Bool) { record.notifies = notifies }

    func setDemand(_ new: Demand) {
        guard new != demand else { return }
        demand = new
        polling?.cancel()
        polling = nil
        guard new != .none else { return disconnect() }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                let asked = ContinuousClock.now
                guard let pause = await self?.poll() else { return }
                // Waits in short steps, so a faster rate takes effect at once.
                while !Task.isCancelled, let self {
                    let wanted = pause ?? self.refreshInterval()
                    let left = Duration.seconds(wanted) - (ContinuousClock.now - asked)
                    guard left > .zero else { break }
                    try? await Task.sleep(for: min(left, .seconds(pause == nil ? 1 : wanted)))
                }
            }
        }
    }

    func disconnect() {
        reads.clear()
        connecting?.cancel()
        connecting = nil
        client?.close()
        client = nil
        live = nil
        liveProcesses = nil
        offlineSince = nil
        lastFailure = nil
        state = .idle
    }

    /// Asks once. Returns the seconds between questions, or nil to follow the
    /// refresh rate.
    private func poll() async -> TimeInterval?? {
        do {
            guard demand == .shown else {
                try await refreshStatus()
                return .some(30)
            }
            if status == nil || Date().timeIntervalSince(statusDate) > 10 {
                try await refreshStatus()
            }
            let every = max(0.25, refreshInterval())
            // The list of processes is large, and changes slowly.
            let processes =
                !isRecordingHistory
                && Date().timeIntervalSince(liveProcesses?.date ?? .distantPast) >= 2
            if case .live(let live) = try await ask(.live(every: every, processes: processes)) {
                self.live = live
                if processes { liveProcesses = (live.processes, Date()) }
                if isRecordingHistory { liveProcesses = nil }
            }
            return .some(nil)
        } catch {
            return .some(demand == .shown ? 5 : 30)
        }
    }

    private var statusDate = Date.distantPast

    private func refreshStatus() async throws {
        let sent = Date()
        guard case .status(let status) = try await ask(.status) else { return }
        accept(status, sent: sent)
    }

    private func accept(_ raw: RemoteStatus, sent: Date) {
        let received = Date()
        let travel = received.timeIntervalSince(sent)
        if raw.time.isPlausible {
            let measured = raw.time.timeIntervalSince(sent.addingTimeInterval(travel / 2))
            clockOffset = Self.offset(current: clockOffset, measured: measured, travel: travel)
        }
        let status = raw.cleaned()
        self.status = status
        statusDate = received
        let offset = -clockOffset
        let alerts = status.alerts.map { $0.shifted(by: offset) }
        if alerts != self.alerts { self.alerts = alerts }
        if status.name != record.name || status.chip != record.chip {
            record.name = status.name
            record.chip = status.chip
            onRecordChange(self)
        }
        onStatus(self)
    }

    /// Small differences are measurement noise and are ignored, and a known
    /// one is kept until it has clearly changed. A correction that wandered
    /// would draw the same reading twice, a moment apart.
    nonisolated static func offset(
        current: TimeInterval, measured: TimeInterval, travel: TimeInterval
    ) -> TimeInterval {
        guard measured.isFinite, travel >= 0 else { return current }
        let noise = max(0.5, travel)
        if abs(measured - current) <= noise { return current }
        return abs(measured) <= noise ? 0 : measured
    }

    // MARK: Asking

    func ask(_ call: RemoteCall) async throws -> RemoteReply {
        let client = try await connected()
        do {
            return try await client.send(call)
        } catch let error as RemoteFailure {
            throw error
        } catch {
            if self.client === client { self.client = nil }
            failed(error)
            throw error
        }
    }

    private func connected() async throws -> RemoteClient {
        if let client { return client }
        // A question left over from before must not reopen the connection.
        guard demand != .none else { throw RemoteConnectionError.disconnected }
        if let lastFailure, Date().timeIntervalSince(lastFailure.date) < 3 {
            throw lastFailure.error
        }
        if let connecting { return try await connecting.value }
        if !state.isOffline { state = .connecting }
        let task = Task { [record, identity] in
            let client = try await RemoteClient.connect(to: record, identity: identity)
            // The clocks are compared before any history is asked for.
            let sent = Date()
            guard case .status(let status) = try await client.send(.status, timeout: 10) else {
                throw RemoteConnectionError.disconnected
            }
            try Task.checkCancellation()
            self.opened(client)
            self.accept(status, sent: sent)
            return client
        }
        connecting = task
        defer { if connecting == task { connecting = nil } }
        do {
            return try await task.value
        } catch {
            if !task.isCancelled { failed(error) }
            throw error
        }
    }

    private func opened(_ client: RemoteClient) {
        self.client = client
        state = .online
        hasBeenOnline = true
        offlineSince = nil
        lastFailure = nil
        if record.addresses.first != client.address {
            record.prefer(client.address)
            onRecordChange(self)
        }
    }

    private func failed(_ error: Error) {
        guard demand != .none else { return }
        lastFailure = (Date(), error)
        state = .offline(RemoteWording.describe(error))
        if offlineSince == nil { offlineSince = ProcessInfo.processInfo.systemUptime }
        live = nil
        liveProcesses = nil
    }

    // MARK: ExplorerSource

    var hasHistory: Bool { status?.hasHistory ?? true }
    var isRecordingHistory: Bool { status.map { $0.hasHistory && $0.isRecording } ?? true }
    var machineRecordingInterval: TimeInterval { status?.machineInterval ?? 15 }
    var processRecordingInterval: TimeInterval { status?.processInterval ?? 60 }

    var problem: String? {
        if case .offline(let reason) = state { return reason }
        return nil
    }

    var liveSystem: SystemSample? {
        // The last status outlives the connection, and is not a live reading.
        guard !state.isOffline else { return nil }
        guard var system = live?.system ?? status?.system else { return nil }
        system.timestamp.addTimeInterval(-clockOffset)
        // A reading cannot be from the future.
        return system.timestamp.timeIntervalSinceNow < 5 ? system : nil
    }

    var latest: Sampler.Snapshot? {
        guard liveProcesses != nil, let system = liveSystem else { return nil }
        return Sampler.Snapshot(
            system: system, processes: displayProcesses,
            unreadableProcessCount: status?.unreadableProcesses ?? 0)
    }

    var displayProcesses: [ProcessSample] {
        (liveProcesses?.rows ?? []).map {
            var process = $0
            process.timestamp.addTimeInterval(-clockOffset)
            return process
        }
    }

    private func load<Value>(
        _ kind: ReadQueue.Kind, _ call: @escaping (TimeInterval) -> RemoteCall,
        empty: @escaping () -> Value,
        completion: @escaping (Result<Value, Error>) -> Void,
        read: @escaping (RemoteReply, TimeInterval) -> Value?
    ) {
        reads.add(kind) {
            completion(.failure(CancellationError()))
        } run: { [self] in
            do {
                // Connect first, so the clock difference is known.
                _ = try await connected()
                let offset = clockOffset
                guard let value = read(try await ask(call(offset)), offset) else {
                    throw RemoteFailure.failed
                }
                completion(.success(value))
            } catch RemoteFailure.historyUnavailable {
                completion(.success(empty()))
            } catch {
                completion(.failure(RemoteWording.Problem(error)))
            }
        }
    }

    func loadExplorerWindow(
        domain: ClosedRange<Date>, identities: [ProcessIdentity],
        completion: @escaping (Result<ExplorerWindowData, Error>) -> Void
    ) {
        load(
            .window,
            {
                .window(
                    from: domain.lowerBound.addingTimeInterval($0),
                    to: domain.upperBound.addingTimeInterval($0), identities: identities)
            },
            empty: {
                ExplorerWindowData(domain: domain, granularity: .raw, system: [], processes: [])
            }, completion: completion
        ) { reply, offset in
            guard case .window(let data) = reply else { return nil }
            return data.shifted(by: -offset, domain: domain)
        }
    }

    func searchExplorerProcesses(
        domain: ClosedRange<Date>, query: String,
        completion: @escaping (Result<[ExplorerProcess], Error>) -> Void
    ) {
        load(
            .search,
            {
                .search(
                    from: domain.lowerBound.addingTimeInterval($0),
                    to: domain.upperBound.addingTimeInterval($0), query: String(query.prefix(200)))
            }, empty: { [] }, completion: completion
        ) { reply, offset in
            guard case .search(let rows) = reply else { return nil }
            return rows.map { $0.shifted(by: -offset) }
        }
    }

    func loadExplorerProcessesAt(
        _ date: Date, completion: @escaping (Result<[ExplorerProcessObservation], Error>) -> Void
    ) {
        load(
            .processes, { .processes(at: date.addingTimeInterval($0)) }, empty: { [] },
            completion: completion
        ) { reply, offset in
            guard case .processes(let rows) = reply else { return nil }
            return rows.map { row in
                var row = row
                row.process = row.process.shifted(by: -offset)
                row.point.date.addTimeInterval(-offset)
                return row
            }
        }
    }

    func loadExplorerMachineRecordAt(
        _ date: Date, completion: @escaping (Result<ExplorerMachineRecord?, Error>) -> Void
    ) {
        load(
            .machineRow, { .machineRow(at: date.addingTimeInterval($0)) }, empty: { nil },
            completion: completion
        ) { reply, offset -> ExplorerMachineRecord?? in
            guard case .machineRow(var record) = reply else { return nil }
            record?.date.addTimeInterval(-offset)
            return .some(record)
        }
    }
}

/// Asks a Mac for history one question at a time. That Mac answers them so
/// anyway, and waiting here lets a newer question replace one of the same kind
/// that has not been sent, as when somebody zooms several times in a row.
@MainActor
final class ReadQueue {
    enum Kind { case window, search, processes, machineRow }
    private var isRunning = false
    private var waiting: [(kind: Kind, drop: () -> Void, run: () async -> Void)] = []

    func clear() {
        let dropped = waiting
        waiting = []
        dropped.forEach { $0.drop() }
    }

    func add(_ kind: Kind, drop: @escaping () -> Void, run: @escaping () async -> Void) {
        if let index = waiting.firstIndex(where: { $0.kind == kind }) {
            let old = waiting[index]
            waiting[index] = (kind, drop, run)
            old.drop()
        } else {
            waiting.append((kind, drop, run))
        }
        guard !isRunning else { return }
        isRunning = true
        Task {
            while !waiting.isEmpty { await waiting.removeFirst().run() }
            isRunning = false
        }
    }
}

extension ExplorerWindowData {
    func shifted(by seconds: TimeInterval, domain: ClosedRange<Date>) -> ExplorerWindowData {
        var copy = self
        copy.domain = domain
        if seconds != 0 {
            for index in copy.system.indices { copy.system[index].date.addTimeInterval(seconds) }
        }
        // Rows from before the window that reach into it are kept.
        func belongs(_ date: Date, _ duration: TimeInterval) -> Bool {
            date <= domain.upperBound.addingTimeInterval(5)
                && date.addingTimeInterval(duration)
                    >= domain.lowerBound.addingTimeInterval(-86_400)
        }
        copy.system.removeAll { !belongs($0.date, $0.bucketDuration) }
        for index in copy.processes.indices {
            copy.processes[index].process = copy.processes[index].process.shifted(by: seconds)
            if seconds != 0 {
                for point in copy.processes[index].points.indices {
                    copy.processes[index].points[point].date.addTimeInterval(seconds)
                }
            }
            copy.processes[index].points.removeAll { !belongs($0.date, $0.duration) }
        }
        return copy
    }
}

extension ExplorerProcess {
    func shifted(by seconds: TimeInterval) -> ExplorerProcess {
        var copy = self
        copy.firstSeen.addTimeInterval(seconds)
        copy.lastSeen.addTimeInterval(seconds)
        return copy
    }
}

extension MacPerfMonitorCore.Alert {
    func shifted(by seconds: TimeInterval) -> Self {
        guard seconds != 0 else { return self }
        var copy = self
        copy.date.addTimeInterval(seconds)
        copy.evidence?.start.addTimeInterval(seconds)
        copy.evidence?.end.addTimeInterval(seconds)
        copy.previousNotification?.start.addTimeInterval(seconds)
        copy.previousNotification?.end.addTimeInterval(seconds)
        return copy
    }
}

/// What went wrong, in words that say what to do about it.
enum RemoteWording {
    struct Problem: LocalizedError {
        let errorDescription: String?
        init(_ error: Error) { errorDescription = RemoteWording.describe(error) }
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case let error as PairingCode.ParseError:
            switch error {
            case .notACode: return t("That is not a pairing code. A code starts with MPM1.")
            case .newerVersion:
                return t("That code comes from a newer version. Update the app on this Mac.")
            case .damaged: return t("Part of the code is missing or wrong. Copy it again.")
            }
        case let error as RemoteConnectionError:
            switch error {
            case .refused:
                return t(
                    "The Mac turned this one away. Check there that this Mac's address is allowed and that it is still a paired viewer."
                )
            case .codeExpired:
                return t(
                    "The code was not accepted. It may be out of date or already used. If you did not use it, check the paired viewers on that Mac, then make a new one."
                )
            case .localNetworkDenied:
                return t(
                    "macOS is blocking local network access. Allow it in System Settings > Privacy & Security > Local Network."
                )
            case .unreachable:
                return t(
                    "The Mac did not answer. Check that it is awake, on this network, and sharing.")
            case .timedOut: return t("The Mac took too long to answer.")
            case .disconnected: return t("The connection to the Mac ended.")
            }
        case let error as RemoteFailure:
            switch error {
            case .tooMuchData:
                return t(
                    "That is too much data to send. Choose a shorter period or fewer processes.")
            case .tooSlow: return t("The Mac took too long to answer.")
            case .unsupported, .badRequest:
                return t("The two Macs have different app versions. Update the older one.")
            case .notPaired:
                return t(
                    "The Mac turned this one away. Check there that this Mac's address is allowed and that it is still a paired viewer."
                )
            default: return t("The Mac could not answer that request.")
            }
        default: return error.localizedDescription
        }
    }
}
