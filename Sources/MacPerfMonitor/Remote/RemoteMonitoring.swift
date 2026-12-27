import Combine
import Foundation
import MacPerfMonitorCore
import MacPerfMonitorIPC
import MacPerfMonitorRemote

/// Remote monitoring as a whole: sharing this Mac, and the Macs it may view.
///
/// Off until somebody turns it on. Until then it opens no network port and
/// does not touch the keychain.
@MainActor
final class RemoteMonitoring: ObservableObject {
    struct OpenCode: Equatable {
        var text: String
        var expires: Date
    }

    static let configuredKey = "remoteMonitoring.configured"
    static let keepsRunningKey = "remoteMonitoring.keepsRunning"

    @Published private(set) var isSharing = false
    @Published private(set) var hostState = RemoteHost.State.stopped
    @Published private(set) var rules: [AddressRule] = []
    @Published private(set) var viewers: [PairedViewer] = []
    @Published private(set) var connected: Set<Fingerprint> = []
    @Published private(set) var code: OpenCode?
    @Published private(set) var lastPaired: String?
    @Published private(set) var macs: [RemoteMac] = []
    @Published private(set) var problem: String?

    // What Explorer is showing.
    @Published private(set) var selectedID: Fingerprint?
    @Published private(set) var isComparing = false
    /// Macs ticked for comparison. This Mac is ticked separately.
    @Published private(set) var comparedIDs: Set<Fingerprint> = []
    @Published private(set) var comparesThisMac = true

    static let comparisonLimit = 8

    /// The app's own instance, for the menu bar panel.
    private(set) static weak var current: RemoteMonitoring?

    var onNotice: (RemoteNotice) -> Void = { _ in }

    private let model: SamplerModel
    private let vault: RemoteVault
    private let defaults: UserDefaults
    private let answers = RemoteAnswers()
    private let vaultQueue = DispatchQueue(
        label: "uk.co.bzwrd.macperfmonitor.remote.vault", qos: .userInitiated)
    private var state: RemoteState?
    private var preparing: Task<RemoteState, Error>?
    private var host: RemoteHost?
    private var control: ShareControlServer?
    private var servesLive = false
    private var remoteRate: (every: TimeInterval, asked: Date)?
    private var remoteRateEnd: Task<Void, Never>?
    private var explorerVisible = false
    private var notices = RemoteNotices()
    private var flush: Task<Void, Never>?

    init(
        model: SamplerModel, defaults: UserDefaults = .standard,
        vault: RemoteVault = RemoteVault(service: AppIdentity.bundleIdentifier + ".remote")
    ) {
        self.model = model
        self.defaults = defaults
        self.vault = vault
    }

    /// Whether the app has remote work to do with no window open.
    var keepsRunning: Bool { defaults.bool(forKey: Self.keepsRunningKey) }

    var connectedViewers: [PairedViewer] { viewers.filter { connected.contains($0.id) } }

    func start() {
        Self.current = self
        startControl()
        guard defaults.bool(forKey: Self.configuredKey) else { return }
        Task {
            guard (try? await prepare()) != nil else { return }
            if isSharing { startHost() }
        }
    }

    func stop() {
        control?.stop()
        host?.stop()
        for mac in macs { mac.disconnect() }
    }

    // MARK: Stored state

    /// Loads the stored state, or makes this Mac's key the first time.
    @discardableResult
    private func prepare() async throws -> RemoteState {
        if let state { return state }
        if let preparing { return try await preparing.value }
        let task = Task { [vault, vaultQueue] in
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<RemoteState, Error>) in
                vaultQueue.async {
                    continuation.resume(
                        with: Result {
                            if let stored = try vault.load() { return stored }
                            let fresh = RemoteState(identity: try RemoteIdentity.generate())
                            try vault.save(fresh)
                            return fresh
                        })
                }
            }
        }
        preparing = task
        defer { preparing = nil }
        do {
            let loaded = try await task.value
            if let state { return state }
            state = loaded
            defaults.set(true, forKey: Self.configuredKey)
            macs = loaded.macs.map { makeMac($0, identity: loaded.identity) }
            problem = nil
            publish()
            updateDemand()
            return loaded
        } catch {
            AppLog.remote.error("could not read pairings: \(error, privacy: .public)")
            problem = t(
                "The keychain item that holds this Mac's pairings could not be read. Unlock the login keychain and try again."
            )
            throw error
        }
    }

    private func change(_ edit: (inout RemoteState) -> Void) {
        guard var next = state else { return }
        edit(&next)
        guard next != state else { return }
        state = next
        publish()
        vaultQueue.async { [vault, weak self] in
            do { try vault.save(next) } catch {
                AppLog.remote.error("could not save pairings: \(error, privacy: .public)")
                DispatchQueue.main.async {
                    self?.problem = t("The change could not be saved in the keychain.")
                }
            }
        }
    }

    private func publish() {
        guard let state else { return }
        if isSharing != state.isSharing { isSharing = state.isSharing }
        if rules != state.rules { rules = state.rules }
        if viewers != state.viewers { viewers = state.viewers }
        defaults.set(
            state.isSharing || state.macs.contains(where: \.notifies), forKey: Self.keepsRunningKey)
    }

    // MARK: Sharing this Mac

    func setSharing(_ on: Bool) {
        Task {
            guard let state = try? await prepare() else { return }
            if on {
                if state.rules.isEmpty {
                    change { $0.rules = LocalNetwork.suggestedRules() }
                }
                change { $0.isSharing = true }
                startHost()
            } else {
                change { $0.isSharing = false }
                stopHost()
            }
        }
    }

    func setRules(_ rules: [AddressRule]) {
        change { $0.rules = rules }
        host?.update(rules: rules, viewers: viewers)
    }

    /// Adds an address or range. Returns what is wrong with it, if anything.
    func addRule(_ text: String) -> String? {
        do {
            let rule = try AddressRule(text)
            if !rules.contains(rule) { setRules(rules + [rule]) }
            return nil
        } catch AddressRule.ParseError.notLocal {
            return t("Only addresses on a local network can be allowed.")
        } catch {
            return t("Enter an address like 192.168.1.20, or a range like 192.168.1.0/24.")
        }
    }

    /// Viewers that paired since somebody last looked at the list.
    var newViewers: [PairedViewer] { viewers.filter { $0.isAcknowledged == false } }

    func acknowledgeViewers() {
        change { state in
            for index in state.viewers.indices { state.viewers[index].isAcknowledged = nil }
        }
    }

    func removeViewer(_ id: Fingerprint) {
        change { $0.viewers.removeAll { $0.id == id } }
        host?.update(rules: rules, viewers: viewers)
    }

    private func startHost() {
        guard let state, host == nil else { return }
        let host = RemoteHost(
            identity: state.identity,
            answer: { [weak self] call, ticket, reply in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return reply(.failed(.failed)) }
                        self.answer(call, ticket: ticket, reply: reply)
                    }
                }
            },
            onEvent: { [weak self] event in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.handle(event) } }
            })
        self.host = host
        host.start(port: state.port, rules: state.rules, viewers: state.viewers)
    }

    private func stopHost() {
        host?.stop()
        host = nil
        hostState = .stopped
        connected = []
        code = nil
        setServesLive(false)
        endRemoteRate()
        answers.close()
    }

    private func answer(
        _ call: RemoteCall, ticket: RemoteTicket,
        reply: @escaping @Sendable (RemoteReply) -> Void
    ) {
        switch call {
        case .status:
            if model.isRecordingHistory { setServesLive(false) }
            reply(.status(model.remoteStatus()))
        case .live(let every, let processes):
            setServesLive(!model.isRecordingHistory)
            keepRemoteRate(every)
            reply(
                .live(
                    RemoteLive(
                        system: model.liveSystem,
                        processes: processes && !model.isRecordingHistory
                            ? model.latest?.processes ?? [] : [])))
        case .pair: reply(.failed(.badRequest))
        default:
            guard model.hasHistory else { return reply(.failed(.historyUnavailable)) }
            answers.history(
                call, ticket: ticket, machineInterval: model.machineRecordingInterval,
                processInterval: model.processRecordingInterval, reply: reply)
        }
    }

    /// Reads this Mac as often as the fastest viewer asks, and stops a few
    /// seconds after they do.
    private func keepRemoteRate(_ every: TimeInterval) {
        if let rate = remoteRate, rate.every < every, Date().timeIntervalSince(rate.asked) < 5 {
            return
        }
        remoteRate = (every, Date())
        model.setRemoteInterval(every)
        remoteRateEnd?.cancel()
        remoteRateEnd = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(5, min(every, 300) * 2)))
            if !Task.isCancelled { self?.endRemoteRate() }
        }
    }

    private func endRemoteRate() {
        remoteRateEnd?.cancel()
        remoteRateEnd = nil
        guard remoteRate != nil else { return }
        remoteRate = nil
        model.setRemoteInterval(nil)
        // Nor is anybody looking at the processes any more.
        setServesLive(false)
    }

    /// A Mac that is not recording reads its processes only while something is
    /// looking at them, so a viewer counts as something looking.
    private func setServesLive(_ on: Bool) {
        guard on != servesLive else { return }
        servesLive = on
        if on {
            model.addGPUConsumer()
            model.addProcessConsumer()
        } else {
            model.removeGPUConsumer()
            model.removeProcessConsumer()
        }
    }

    private func handle(_ event: RemoteHost.Event) {
        guard host != nil else { return }
        switch event {
        case .state(let state):
            hostState = state
            if case .listening(let port) = state { change { $0.port = port } }
            if case .failed(let reason) = state {
                AppLog.remote.error("sharing failed: \(reason, privacy: .public)")
            }
        case .paired(var viewer):
            viewer.isAcknowledged = false
            change { [viewer] state in
                state.viewers.removeAll { $0.id == viewer.id }
                state.viewers.append(viewer)
            }
            // In case the list was sent to the host while this was on its way.
            host?.update(rules: rules, viewers: viewers)
            lastPaired = viewer.name
            AppLog.remote.notice("paired a viewer")
            onNotice(
                RemoteNotice(
                    id: "paired.\(viewer.id)", title: t("%@ can now view this Mac", viewer.name),
                    body: t(
                        "It connected from %@. If you did not expect this, remove it in Settings > Sharing.",
                        viewer.address ?? "?"),
                    destination: .settings))
        case .connected(let now):
            let left = connected.subtracting(now)
            let changed = now.symmetricDifference(connected)
            connected = now
            let date = Date()
            change { state in
                // A minute is close enough, and saves a keychain write for each
                // connection.
                for index in state.viewers.indices
                where changed.contains(state.viewers[index].id)
                    && date.timeIntervalSince(state.viewers[index].lastSeen ?? .distantPast) > 60
                {
                    state.viewers[index].lastSeen = date
                }
            }
            if !left.isEmpty, now.isEmpty {
                setServesLive(false)
                endRemoteRate()
            }
        case .pairingEnded: code = nil
        }
    }

    func openPairing() {
        guard let host, case .listening(let port) = hostState else { return }
        lastPaired = nil
        let interfaces = LocalNetwork.interfaces().map(\.address)
        let v4 = interfaces.filter(\.isIPv4)
        let made = host.openPairing(
            port: port, addresses: v4.isEmpty ? interfaces : v4,
            hostName: ThisMac.localHostName)
        code = OpenCode(
            text: made.text, expires: Date().addingTimeInterval(PairingCode.lifetime))
    }

    func closePairing() {
        host?.closePairing()
        code = nil
    }

    // MARK: Viewing other Macs

    private func makeMac(
        _ record: PairedMac, identity: RemoteIdentity, client: RemoteClient? = nil
    ) -> RemoteMac {
        let mac = RemoteMac(record: record, identity: identity, client: client)
        mac.onRecordChange = { [weak self] mac in self?.store(mac) }
        mac.onStatus = { [weak self] mac in self?.review(mac) }
        return mac
    }

    private func store(_ mac: RemoteMac) {
        change { state in
            if let index = state.macs.firstIndex(where: { $0.id == mac.id }) {
                state.macs[index] = mac.record
            }
        }
    }

    /// Redeems a pasted code.
    func addMac(_ text: String) async throws -> RemoteMac {
        let code = try PairingCode(text)
        let identity = try await prepare().identity
        let paired = try await RemoteClient.pair(code, identity: identity, name: ThisMac.name)
        // The Macs talk again through the normal route, which also measures
        // the difference between their clocks.
        paired.client.close()
        if let old = macs.first(where: { $0.id == paired.mac.id }) { old.disconnect() }
        let mac = makeMac(paired.mac, identity: identity)
        macs.removeAll { $0.id == mac.id }
        macs.append(mac)
        change { state in
            state.macs.removeAll { $0.id == mac.id }
            state.macs.append(paired.mac)
        }
        updateDemand()
        return mac
    }

    func removeMac(_ id: Fingerprint) {
        macs.first { $0.id == id }?.setDemand(.none)
        macs.removeAll { $0.id == id }
        comparedIDs.remove(id)
        if selectedID == id { selectedID = nil }
        if macs.isEmpty { isComparing = false }
        notices.forget(id)
        change { $0.macs.removeAll { $0.id == id } }
    }

    func setNotifies(_ notifies: Bool, for mac: RemoteMac) {
        mac.setNotifies(notifies)
        store(mac)
        if !notifies { notices.forget(mac.id) }
        updateDemand()
    }

    var selectedMac: RemoteMac? {
        isComparing ? nil : macs.first { $0.id == selectedID }
    }

    var comparedMacs: [RemoteMac] {
        isComparing ? macs.filter { comparedIDs.contains($0.id) } : []
    }

    var comparisonCount: Int { comparedIDs.count + (comparesThisMac ? 1 : 0) }

    func select(_ id: Fingerprint?) {
        isComparing = false
        selectedID = id
        updateDemand()
    }

    func setComparing(_ on: Bool) {
        if on, comparedIDs.isEmpty {
            comparedIDs = Set(macs.prefix(Self.comparisonLimit - 1).map(\.id))
            comparesThisMac = true
        }
        isComparing = on
        updateDemand()
    }

    func toggleCompared(_ id: Fingerprint?) {
        if let id {
            if comparedIDs.remove(id) == nil, comparisonCount < Self.comparisonLimit {
                comparedIDs.insert(id)
            }
        } else if comparesThisMac {
            comparesThisMac = false
        } else if comparisonCount < Self.comparisonLimit {
            comparesThisMac = true
        }
        updateDemand()
    }

    func setExplorerVisible(_ visible: Bool) {
        guard visible != explorerVisible else { return }
        explorerVisible = visible
        updateDemand()
    }

    /// A Mac nobody is looking at is asked only if it may send notifications.
    private func updateDemand() {
        for mac in macs {
            mac.setDemand(
                explorerVisible ? .shown : (mac.record.notifies ? .background : .none))
        }
        let watching = macs.contains { $0.record.notifies }
        if watching, flush == nil {
            flush = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(15))
                    self?.sendNotices()
                }
            }
        } else if !watching {
            flush?.cancel()
            flush = nil
        }
    }

    private func review(_ mac: RemoteMac) {
        guard mac.record.notifies else { return }
        notices.saw(mac.alerts, from: mac.id, name: mac.name, at: Date())
    }

    /// At most one notification for each round, however many Macs have news.
    private func sendNotices() {
        let up = ProcessInfo.processInfo.systemUptime
        // With no network of our own, every Mac looks offline.
        if !LocalNetwork.interfaces().isEmpty {
            for mac in macs where mac.record.notifies {
                notices.offline(
                    mac.id, name: mac.name,
                    seconds: mac.hasBeenOnline ? mac.offlineSince.map { up - $0 } : nil)
            }
        }
        if let notice = notices.take() { onNotice(notice) }
    }

    // MARK: mpm share

    private func startControl() {
        let server = ShareControlServer(
            directory: MacPerfMonitorDatabase.defaultURL().deletingLastPathComponent(),
            requirement: HelperConstants.peerRequirement(
                forIdentifier: AppIdentity.bundleIdentifier + ".mpm")
        ) { [weak self] command, reply in
            Task { @MainActor in
                guard let self else { return reply(.refused("The app is closing.")) }
                reply(await self.perform(command))
            }
        }
        control = server
        server.start()
    }

    private func perform(_ command: ShareCommand) async -> ShareAnswer {
        AppLog.remote.notice("mpm share command received")
        if command == .status, !defaults.bool(forKey: Self.configuredKey) {
            return .report(report())
        }
        do { try await prepare() } catch {
            return .refused(
                "The login keychain could not be read. Unlock it on that Mac, then try again.")
        }
        switch command {
        case .status: return .report(report())
        case .on(let allow):
            var wanted = rules
            if let allow {
                do { wanted = try allow.map { try AddressRule($0) } } catch {
                    return .refused(error.localizedDescription)
                }
            }
            if wanted.isEmpty { wanted = LocalNetwork.suggestedRules() }
            guard !wanted.isEmpty else {
                return .refused("This Mac is not on a local network. Name addresses with --allow.")
            }
            setRules(wanted)
            change { $0.isSharing = true }
            startHost()
            await settle()
            return .report(report())
        case .off:
            change { $0.isSharing = false }
            stopHost()
            return .report(report())
        case .pair:
            guard isSharing else { return .refused("Turn sharing on first: mpm share on") }
            await settle()
            openPairing()
            guard let code else { return .refused("Sharing is not running. See: mpm share status") }
            var answer = report()
            answer.code = code.text
            return .report(answer)
        case .remove(let name):
            // By the start of its key first, since a viewer chooses its own name.
            let key = name.lowercased()
            var matches = viewers.filter {
                key.count >= 8 && $0.id.description.lowercased().hasPrefix(key)
            }
            if matches.isEmpty {
                matches = viewers.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            }
            guard matches.count < 2 else {
                return .refused(
                    "More than one paired viewer has that name. Use the key in brackets from: mpm share status"
                )
            }
            guard !matches.isEmpty else {
                return .refused(
                    "No paired viewer is called \"\(RemoteText.line(name, limit: 60))\".")
            }
            for viewer in matches { removeViewer(viewer.id) }
            return .report(report())
        }
    }

    /// Waits for the port to open or fail.
    private func settle() async {
        for _ in 0..<60 {
            if case .listening = hostState { return }
            if case .failed = hostState { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func report() -> ShareReport {
        var port: UInt16?
        var trouble = problem
        switch hostState {
        case .listening(let open): port = open
        case .failed(let reason): trouble = reason
        default: break
        }
        return ShareReport(
            isSharing: isSharing, port: port, allowed: rules.map(\.description),
            viewers: viewers.map {
                .init(
                    name: $0.name, isConnected: connected.contains($0.id), lastSeen: $0.lastSeen,
                    address: $0.address, isNew: $0.isAcknowledged == false,
                    key: String($0.id.description.prefix(8)))
            }, isRecording: model.isRecordingHistory, problem: trouble)
    }
}
