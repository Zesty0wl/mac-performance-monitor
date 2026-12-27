import Foundation
import Network

/// A viewer this Mac has paired with.
public struct PairedViewer: Codable, Sendable, Equatable, Identifiable {
    public var fingerprint: Fingerprint
    public var name: String
    public var pairedAt: Date
    public var lastSeen: Date?
    /// Where it connected from when it paired, so somebody can check that the
    /// Mac behind the name is the one they meant.
    public var address: String?
    /// Set once somebody has seen this pairing in the app.
    public var isAcknowledged: Bool?
    public var id: Fingerprint { fingerprint }

    public init(
        fingerprint: Fingerprint, name: String, pairedAt: Date, lastSeen: Date? = nil,
        address: String? = nil
    ) {
        self.address = address
        self.fingerprint = fingerprint
        self.name = name
        self.pairedAt = pairedAt
        self.lastSeen = lastSeen
    }
}

/// The shared Mac's side. It listens, decides who may connect, and passes
/// each valid request to `answer`. It holds no data itself.
///
/// The order of checks: the address list before anything is read, then TLS
/// with a known certificate, then the pairing again for every request. While a
/// pairing code is open, an unknown certificate gets as far as answering the
/// code and no further.
public final class RemoteHost: @unchecked Sendable {
    public static let preferredPort: UInt16 = 47_391

    public enum State: Equatable, Sendable {
        case stopped
        case starting
        case listening(port: UInt16)
        case failed(String)
    }

    public enum Event: Sendable {
        case state(State)
        case paired(PairedViewer)
        /// The fingerprints with an open connection.
        case connected(Set<Fingerprint>)
        case pairingEnded
    }

    public struct Limits: Sendable {
        public var connections = 24
        public var connectionsPerViewer = 3
        public var pending = 12
        public var pendingPerAddress = 4
        /// Places beyond `pending` for addresses that hold none yet, so a few
        /// busy addresses cannot keep everyone else out.
        public var reserved = 4
        /// Requests read ahead from one connection.
        public var inbox = 16
        public var handshake: TimeInterval = 10
        public var idle: TimeInterval = 90
        public var burst = 30.0
        public var requestsPerSecond = 10.0
        /// New connections from one address: a few at once, then this often.
        public var arrivals = 40.0
        public var arrivalsPerSecond = 2.0
        public init() {}
    }

    public typealias Answer =
        @Sendable (RemoteCall, RemoteTicket, @escaping @Sendable (RemoteReply) -> Void) -> Void

    /// Refills steadily, up to a limit.
    private struct Allowance {
        var left: Double
        var at = Date()
        mutating func spend(limit: Double, rate: Double) -> Double {
            let now = Date()
            left = min(limit, left + max(0, now.timeIntervalSince(at)) * rate) - 1
            at = now
            return left
        }
    }

    /// What a viewer has used, whichever connection it came over.
    private struct Usage {
        var allowance: Allowance
        var isReading = false
        var waiting: [@Sendable () -> Void] = []
    }

    private final class Client: @unchecked Sendable {
        let connection: NWConnection
        let address: NetworkAddress
        let opened = Date()
        var fingerprint: Fingerprint?
        var lastUsed = Date()
        var answering = false
        /// Requests are answered in turn, but always read as they come, which
        /// is also how the host learns that a viewer has gone.
        var inbox: [(id: UInt32, call: RemoteCall?)] = []
        var isBusy = false
        /// Nothing more is read until the inbox has room.
        var isPaused = false
        var ticket: RemoteTicket?
        init(_ connection: NWConnection, address: NetworkAddress) {
            self.connection = connection
            self.address = address
        }
    }

    private let queue = DispatchQueue(
        label: "uk.co.bzwrd.macperfmonitor.remote.host", qos: .utility)
    private let identity: RemoteIdentity
    private let limits: Limits
    private let answer: Answer
    private let onEvent: @Sendable (Event) -> Void
    // Everything below is touched only on `queue`.
    private var listener: NWListener?
    private var rules: [AddressRule] = []
    private var viewers: [Fingerprint: PairedViewer] = [:]
    private var clients: [ObjectIdentifier: Client] = [:]
    private var usage: [Fingerprint: Usage] = [:]
    private var arrivals: [NetworkAddress: Allowance] = [:]
    /// Where each paired viewer last connected from, which may no longer be
    /// where it paired from.
    private var lastAddress: [Fingerprint: NetworkAddress] = [:]
    private var pairing: PairingSession?
    private var sweep: DispatchSourceTimer?
    private var lastConnected: Set<Fingerprint> = []

    public init(
        identity: RemoteIdentity, limits: Limits = Limits(), answer: @escaping Answer,
        onEvent: @escaping @Sendable (Event) -> Void
    ) {
        self.identity = identity
        self.limits = limits
        self.answer = answer
        self.onEvent = onEvent
    }

    /// Tries the given port, then the ones after it, so an official release
    /// and somebody's own build can share from one Mac.
    public func start(port: UInt16, rules: [AddressRule], viewers: [PairedViewer]) {
        queue.async { [self] in
            stopNow()
            self.rules = rules
            self.viewers = Dictionary(viewers.map { ($0.fingerprint, $0) }) { $1 }
            onEvent(.state(.starting))
            listen(port: port, attemptsLeft: 10)
        }
    }

    public func stop() {
        queue.async { [self] in
            stopNow()
            onEvent(.state(.stopped))
        }
    }

    /// Applies a new list at once: connections it no longer allows are closed.
    public func update(rules: [AddressRule], viewers: [PairedViewer]) {
        queue.async { [self] in
            self.rules = rules
            self.viewers = Dictionary(viewers.map { ($0.fingerprint, $0) }) { $1 }
            for client in clients.values {
                let removed = client.fingerprint.map { self.viewers[$0] == nil } ?? false
                if removed || !AddressRule.permits(client.address, in: rules) { close(client) }
            }
        }
    }

    /// Opens a pairing code, replacing any other.
    public func openPairing(
        port: UInt16, addresses: [NetworkAddress], hostName: String
    ) -> PairingCode {
        let code = PairingCode(
            fingerprint: identity.fingerprint, port: port, addresses: addresses,
            hostName: hostName)
        queue.async { [self] in pairing = PairingSession(code: code) }
        return code
    }

    public func closePairing() {
        queue.async { [self] in endPairing() }
    }

    // MARK: On the queue

    private func endPairing() {
        guard pairing != nil else { return }
        pairing = nil
        for client in clients.values where client.fingerprint.map({ viewers[$0] == nil }) ?? false {
            close(client)
        }
        onEvent(.pairingEnded)
    }

    private func stopNow() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        sweep?.cancel()
        sweep = nil
        for client in clients.values {
            client.ticket?.cancel()
            client.connection.cancel()
        }
        clients = [:]
        usage = [:]
        arrivals = [:]
        pairing = nil
        reportConnected()
    }

    private func listen(port: UInt16, attemptsLeft: Int) {
        do {
            let parameters = try RemoteTransport.parameters(identity: identity, queue: queue) {
                [weak self] fingerprint in self?.mayHandshake(fingerprint) ?? false
            }
            guard let requested = NWEndpoint.Port(rawValue: port) else {
                throw RemoteConnectionError.unreachable
            }
            let listener = try NWListener(using: parameters, on: requested)
            listener.newConnectionLimit = NWListener.InfiniteConnectionLimit
            listener.newConnectionHandler = { [weak self] in self?.accept($0) }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, listener === self.listener else { return }
                switch state {
                case .ready:
                    self.startSweep()
                    self.onEvent(.state(.listening(port: listener.port?.rawValue ?? port)))
                case .failed(let error), .waiting(let error):
                    listener.stateUpdateHandler = nil
                    listener.cancel()
                    self.listener = nil
                    if case .posix(.EADDRINUSE) = error, attemptsLeft > 0, port < .max {
                        self.listen(port: port + 1, attemptsLeft: attemptsLeft - 1)
                    } else {
                        self.onEvent(.state(.failed(error.localizedDescription)))
                    }
                default: break
                }
            }
            self.listener = listener
            listener.start(queue: queue)
        } catch {
            onEvent(.state(.failed(error.localizedDescription)))
        }
    }

    /// Runs on `queue`, which TLS was told to use.
    private func mayHandshake(_ fingerprint: Fingerprint) -> Bool {
        viewers[fingerprint] != nil || pairing?.isOpen(at: Date()) == true
    }

    private func accept(_ connection: NWConnection) {
        // Nothing has been read from the connection yet. Cancelling one that
        // was never started closes it without a TLS handshake.
        guard let address = NetworkAddress(connection.endpoint),
            AddressRule.permits(address, in: rules), clients.count < limits.connections,
            arrivals[address, default: Allowance(left: limits.arrivals)]
                .spend(limit: limits.arrivals, rate: limits.arrivalsPerSecond) >= 0
        else { return connection.cancel() }
        // A stranger counts as pending even after TLS, so it cannot take the
        // places kept for paired viewers.
        let pending = clients.values.filter { isStranger($0) }
        let isKnown =
            viewers.values.contains { $0.address == address.description }
            || lastAddress.contains { $0.value == address && viewers[$0.key] != nil }
        let held = pending.filter { $0.address == address }.count
        guard isKnown || pending.count < limits.pending + (held == 0 ? limits.reserved : 0),
            held < limits.pendingPerAddress
        else { return connection.cancel() }
        let client = Client(connection, address: address)
        clients[ObjectIdentifier(client)] = client
        connection.stateUpdateHandler = { [weak self, weak client] state in
            guard let self, let client else { return }
            switch state {
            case .ready: self.opened(client)
            case .failed, .cancelled, .waiting: self.close(client)
            default: break
            }
        }
        connection.start(queue: queue)
    }

    private func isStranger(_ client: Client) -> Bool {
        client.fingerprint.map { viewers[$0] == nil } ?? true
    }

    private func opened(_ client: Client) {
        guard client.fingerprint == nil,
            let fingerprint = RemoteTransport.peer(of: client.connection),
            mayHandshake(fingerprint),
            clients.values.filter({ $0.fingerprint == fingerprint }).count
                < limits.connectionsPerViewer
        else { return close(client) }
        client.fingerprint = fingerprint
        client.lastUsed = Date()
        if viewers[fingerprint] != nil { lastAddress[fingerprint] = client.address }
        reportConnected()
        read(client)
    }

    /// Requests are read as they come and answered in turn. With too many
    /// waiting, reading pauses, and TCP holds the viewer back.
    private func read(_ client: Client) {
        RemoteTransport.receive(
            client.connection,
            allows: { [weak self, weak client] length, expanded in
                guard let self, let client else { return false }
                let limit =
                    self.isStranger(client)
                    ? RemoteFrame.maximumPairingRequest : RemoteFrame.maximumRequest
                return length <= limit && expanded == 0
            }
        ) { [weak self, weak client] in
            guard let self, let client else { return }
            guard case .success(let frame) = $0,
                let request = Self.request(frame.body)
            else { return self.close(client) }
            guard self.clients[ObjectIdentifier(client)] != nil else { return }
            client.inbox.append(request)
            self.handleNext(client)
            if client.inbox.count < self.limits.inbox {
                self.read(client)
            } else {
                client.isPaused = true
            }
        }
    }

    private func handleNext(_ client: Client) {
        guard !client.isBusy, !client.inbox.isEmpty else { return }
        client.isBusy = true
        let request = client.inbox.removeFirst()
        if client.isPaused {
            client.isPaused = false
            read(client)
        }
        handle(request, from: client)
    }

    /// A request this version does not know is answered, not dropped, so a
    /// newer viewer can say what is wrong.
    private static func request(_ body: Data) -> (id: UInt32, call: RemoteCall?)? {
        if let request = try? RemoteFrame.decode(RemoteRequest.self, body: body, expanded: 0) {
            return (request.id, request.call)
        }
        struct Header: Decodable { var id: UInt32 }
        return (try? JSONDecoder().decode(Header.self, from: body)).map { ($0.id, nil) }
    }

    private func handle(_ request: (id: UInt32, call: RemoteCall?), from client: Client) {
        guard let fingerprint = client.fingerprint, clients[ObjectIdentifier(client)] != nil
        else { return }
        client.lastUsed = Date()
        if case .pair(let proof, let name)? = request.call {
            return pair(proof: proof, name: name, id: request.id, client: client)
        }
        guard viewers[fingerprint] != nil else {
            return send(.failed(.notPaired), id: request.id, to: client, thenClose: true)
        }
        guard let call = request.call else {
            return send(.failed(.unsupported), id: request.id, to: client)
        }
        guard call.isValid else {
            return send(.failed(.badRequest), id: request.id, to: client)
        }
        // Holds the request for as long as it takes the viewer to be back
        // within its rate. Reconnecting does not reset that.
        let left = usage[fingerprint, default: Usage(allowance: Allowance(left: limits.burst))]
            .allowance.spend(limit: limits.burst, rate: limits.requestsPerSecond)
        let delay = left >= 0 ? 0 : -left / limits.requestsPerSecond
        let ticket = RemoteTicket()
        client.ticket = ticket
        client.answering = true
        queue.asyncAfter(deadline: .now() + delay) { [weak self, weak client] in
            guard let self, !ticket.isCancelled else { return }
            let work: @Sendable () -> Void = { [weak self, weak client] in
                guard let self else { return }
                guard !ticket.isCancelled else { return self.finishedReading(call, fingerprint) }
                self.answer(call, ticket) { [weak self, weak client] reply in
                    guard let self else { return }
                    self.queue.async {
                        self.finishedReading(call, fingerprint)
                        guard let client else { return }
                        client.answering = false
                        client.ticket = nil
                        // The viewer may have been removed while this was read.
                        guard self.viewers[fingerprint] != nil else { return self.close(client) }
                        self.send(reply, id: request.id, to: client)
                    }
                }
            }
            guard call.readsHistory else { return work() }
            // One read of the database at a time for each viewer, however many
            // connections it has.
            if self.usage[fingerprint]?.isReading == true {
                self.usage[fingerprint]?.waiting.append(work)
            } else {
                self.usage[fingerprint]?.isReading = true
                work()
            }
        }
    }

    private func finishedReading(_ call: RemoteCall, _ fingerprint: Fingerprint) {
        guard call.readsHistory, let viewer = usage[fingerprint] else { return }
        guard !viewer.waiting.isEmpty else {
            usage[fingerprint]?.isReading = false
            return
        }
        let next = usage[fingerprint]?.waiting.removeFirst()
        // Not called directly: a long run of cancelled reads would nest.
        if let next { queue.async(execute: next) }
    }

    private func pair(proof: Data, name: String, id: UInt32, client: Client) {
        guard let fingerprint = client.fingerprint else { return close(client) }
        let accepted =
            proof.count == 32
            && pairing?.accepts(proof: proof, viewer: fingerprint, at: Date()) == true
        guard accepted else {
            send(.failed(.codeRejected), id: id, to: client, thenClose: true)
            return
        }
        pairing = nil
        let viewer = PairedViewer(
            fingerprint: fingerprint, name: RemoteText.name(name), pairedAt: Date(),
            lastSeen: Date(), address: client.address.description)
        viewers[fingerprint] = viewer
        lastAddress[fingerprint] = client.address
        // Anyone else who was part-way through answering the code is dropped.
        for other in clients.values
        where other.fingerprint.map({ viewers[$0] == nil }) ?? false { close(other) }
        onEvent(.paired(viewer))
        onEvent(.pairingEnded)
        reportConnected()
        answer(.status, RemoteTicket()) { [weak self, weak client] reply in
            guard let self, let client else { return }
            self.queue.async {
                if case .status(let status) = reply {
                    self.send(.paired(status), id: id, to: client)
                } else {
                    self.send(reply, id: id, to: client)
                }
            }
        }
    }

    private func send(
        _ reply: RemoteReply, id: UInt32, to client: Client, thenClose: Bool = false
    ) {
        guard clients[ObjectIdentifier(client)] != nil else { return }
        let data: Data
        do {
            data = try RemoteFrame.encode(RemoteResponse(id: id, reply: reply), compress: true)
        } catch {
            let failure: RemoteFailure =
                error as? RemoteFrame.Failure == .tooLarge ? .tooMuchData : .failed
            guard
                let fallback = try? RemoteFrame.encode(
                    RemoteResponse(id: id, reply: .failed(failure)), compress: false)
            else { return close(client) }
            data = fallback
        }
        client.lastUsed = Date()
        client.connection.send(
            content: data,
            completion: .contentProcessed { [weak self, weak client] error in
                guard let self, let client else { return }
                if error != nil || thenClose {
                    self.close(client)
                } else {
                    client.lastUsed = Date()
                    client.isBusy = false
                    self.handleNext(client)
                }
            })
    }

    private func close(_ client: Client) {
        guard clients.removeValue(forKey: ObjectIdentifier(client)) != nil else { return }
        client.ticket?.cancel()
        client.connection.stateUpdateHandler = nil
        client.connection.cancel()
        reportConnected()
    }

    private func reportConnected() {
        let connected = Set(clients.values.compactMap(\.fingerprint).filter { viewers[$0] != nil })
        guard connected != lastConnected else { return }
        lastConnected = connected
        onEvent(.connected(connected))
    }

    private func startSweep() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.sweepNow(Date()) }
        timer.resume()
        sweep?.cancel()
        sweep = timer
    }

    private func sweepNow(_ now: Date) {
        if let pairing, !pairing.isOpen(at: now) { endPairing() }
        arrivals = arrivals.filter { now.timeIntervalSince($0.value.at) < 60 }
        usage = usage.filter {
            $0.value.isReading || now.timeIntervalSince($0.value.allowance.at) < 60
        }
        for client in clients.values {
            if isStranger(client), now.timeIntervalSince(client.opened) > limits.handshake {
                close(client)
            } else if !client.answering, now.timeIntervalSince(client.lastUsed) > limits.idle {
                close(client)
            }
        }
    }
}
