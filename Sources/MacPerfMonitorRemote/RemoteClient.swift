import Foundation
import Network

/// A shared Mac this one may view.
public struct PairedMac: Codable, Sendable, Equatable, Identifiable {
    public var fingerprint: Fingerprint
    public var name: String
    public var chip: String
    public var addresses: [NetworkAddress]
    public var hostName: String
    public var port: UInt16
    public var notifies: Bool
    public var id: Fingerprint { fingerprint }

    private enum CodingKeys: String, CodingKey {
        case fingerprint, name, chip, addresses, hostName, port, notifies
    }

    init(code: PairingCode, status: RemoteStatus, workingAddress: NetworkAddress?) {
        fingerprint = code.fingerprint
        name = status.name
        chip = status.chip
        addresses = code.addresses
        hostName = code.hostName
        port = code.port
        notifies = false
        if let workingAddress { prefer(workingAddress) }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        fingerprint = try container.decode(Fingerprint.self, forKey: .fingerprint)
        name = try container.decode(String.self, forKey: .name)
        chip = try container.decodeIfPresent(String.self, forKey: .chip) ?? ""
        addresses = try container.decode([String].self, forKey: .addresses)
            .compactMap { NetworkAddress($0) }
        hostName = try container.decode(String.self, forKey: .hostName)
        port = try container.decode(UInt16.self, forKey: .port)
        notifies = try container.decodeIfPresent(Bool.self, forKey: .notifies) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(fingerprint, forKey: .fingerprint)
        try container.encode(name, forKey: .name)
        try container.encode(chip, forKey: .chip)
        try container.encode(addresses.map(\.description), forKey: .addresses)
        try container.encode(hostName, forKey: .hostName)
        try container.encode(port, forKey: .port)
        try container.encode(notifies, forKey: .notifies)
    }

    /// Puts the address that last worked first.
    public mutating func prefer(_ address: NetworkAddress) {
        addresses.removeAll { $0 == address }
        addresses.insert(address, at: 0)
        addresses = Array(addresses.prefix(8))
    }
}

/// One open connection to a shared Mac. Only addresses on a local network are
/// ever tried, and only the Mac with the expected fingerprint is accepted.
public final class RemoteClient: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    public let address: NetworkAddress
    // Touched only on `queue`.
    private var nextID: UInt32 = 1
    private var waiting:
        [UInt32: (call: RemoteCall, answer: CheckedContinuation<RemoteReply, Error>)] =
            [:]
    private var answered = false
    private var closed = false

    private init(connection: NWConnection, address: NetworkAddress, queue: DispatchQueue) {
        self.connection = connection
        self.address = address
        self.queue = queue
    }

    deinit { connection.cancel() }

    /// Redeems a code. Returns the paired Mac and an open connection to it.
    public static func pair(
        _ code: PairingCode, identity: RemoteIdentity, name: String
    ) async throws -> (mac: PairedMac, client: RemoteClient, status: RemoteStatus) {
        let client = try await open(
            fingerprint: code.fingerprint, addresses: code.addresses, hostName: code.hostName,
            port: code.port, identity: identity, permissionWait: 60)
        let proof = PairingCode.proof(
            secret: code.secret, host: code.fingerprint, viewer: identity.fingerprint)
        do {
            guard case .paired(let status) = try await client.send(.pair(proof: proof, name: name))
            else { throw RemoteFailure.failed }
            let clean = status.cleaned()
            return (
                PairedMac(code: code, status: clean, workingAddress: client.address), client, clean
            )
        } catch {
            client.close()
            // The Mac answers TLS from strangers only while a code is open.
            if error as? RemoteConnectionError == .refused
                || error as? RemoteFailure == .codeRejected
            {
                throw RemoteConnectionError.codeExpired
            }
            throw error
        }
    }

    public static func connect(
        to mac: PairedMac, identity: RemoteIdentity
    ) async throws -> RemoteClient {
        try await open(
            fingerprint: mac.fingerprint, addresses: mac.addresses, hostName: mac.hostName,
            port: mac.port, identity: identity)
    }

    /// Tries the known addresses in order, then asks for the name's current
    /// ones.
    private static func open(
        fingerprint: Fingerprint, addresses: [NetworkAddress], hostName: String, port: UInt16,
        identity: RemoteIdentity, permissionWait: TimeInterval = 6
    ) async throws -> RemoteClient {
        var failure = RemoteConnectionError.unreachable
        func attempt(_ list: [NetworkAddress]) async throws -> RemoteClient? {
            for address in list where address.isLocal || address.isLoopback {
                try Task.checkCancellation()
                do {
                    return try await dial(
                        address, port: port, fingerprint: fingerprint, identity: identity,
                        permissionWait: permissionWait)
                } catch let error as RemoteConnectionError {
                    if error == .localNetworkDenied { throw error }
                    if error == .refused { failure = error }
                }
            }
            return nil
        }
        if let client = try await attempt(addresses) { return client }
        guard hostName.hasSuffix(".local") else { throw failure }
        let resolved = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: LocalNetwork.resolve(hostName))
            }
        }
        if let client = try await attempt(resolved.filter({ !addresses.contains($0) })) {
            return client
        }
        throw failure
    }

    private static func dial(
        _ address: NetworkAddress, port: UInt16, fingerprint: Fingerprint, identity: RemoteIdentity,
        permissionWait: TimeInterval
    ) async throws -> RemoteClient {
        let queue = DispatchQueue(
            label: "uk.co.bzwrd.macperfmonitor.remote.client", qos: .userInitiated)
        let parameters = try RemoteTransport.parameters(identity: identity, queue: queue) {
            $0 == fingerprint
        }
        guard let port = NWEndpoint.Port(rawValue: port) else {
            throw RemoteConnectionError.unreachable
        }
        let connection = NWConnection(
            host: NWEndpoint.Host(address.description), port: port, using: parameters)
        let client = RemoteClient(connection: connection, address: address, queue: queue)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                let once = Once(continuation)
                connection.stateUpdateHandler = { [weak connection] state in
                    guard let connection else { return }
                    switch state {
                    case .ready:
                        if RemoteTransport.peer(of: connection) == fingerprint {
                            once.finish(.success(()))
                        } else {
                            once.finish(.failure(RemoteConnectionError.refused))
                        }
                    case .waiting(let error):
                        let reason = classify(error, connection: connection)
                        guard reason == .localNetworkDenied else {
                            return once.finish(.failure(reason))
                        }
                        // The first time, macOS is still asking. The connection
                        // carries on by itself if the answer is yes.
                        queue.asyncAfter(deadline: .now() + permissionWait) {
                            once.finish(.failure(reason))
                        }
                    case .failed(let error):
                        once.finish(.failure(classify(error, connection: connection)))
                    case .cancelled:
                        once.finish(.failure(RemoteConnectionError.disconnected))
                    default: break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + 6) { [weak connection] in
                    if connection?.currentPath?.unsatisfiedReason == .localNetworkDenied { return }
                    once.finish(.failure(RemoteConnectionError.unreachable))
                }
            }
        } onCancel: {
            connection.cancel()
        }
        client.begin()
        return client
    }

    private static func classify(
        _ error: NWError, connection: NWConnection
    ) -> RemoteConnectionError {
        if connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
            return .localNetworkDenied
        }
        switch error {
        case .tls, .posix(.ECONNRESET), .posix(.EPIPE), .posix(.ENOTCONN), .posix(.ECONNABORTED):
            return .refused
        default: return .unreachable
        }
    }

    private func begin() {
        queue.async { [self] in
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .failed, .cancelled: self?.finish(.disconnected)
                default: break
                }
            }
            read()
        }
    }

    /// Sends a request and waits for its answer, which has been checked: see
    /// `RemoteReply.checked()`.
    public func send(_ call: RemoteCall, timeout: TimeInterval = 30) async throws -> RemoteReply {
        let reply = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<RemoteReply, Error>) in
            queue.async { [self] in
                guard !closed else {
                    return continuation.resume(throwing: RemoteConnectionError.disconnected)
                }
                let id = nextID
                nextID &+= 1
                do {
                    let data = try RemoteFrame.encode(
                        RemoteRequest(id: id, call: call), compress: false)
                    waiting[id] = (call, continuation)
                    connection.send(
                        content: data,
                        completion: .contentProcessed { [weak self] error in
                            if error != nil { self?.finish(.disconnected) }
                        })
                    queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                        // Replies come in order, so a late one holds up every
                        // other. Starting again is the clean way out.
                        if self?.waiting[id] != nil { self?.finish(.timedOut) }
                    }
                } catch { continuation.resume(throwing: error) }
            }
        }
        if case .failed(let failure) = reply { throw failure }
        return reply
    }

    public func close() {
        queue.async { [weak self] in self?.finish(.disconnected) }
    }

    private func read() {
        RemoteTransport.receive(
            connection,
            allows: { [weak self] length, expanded in
                // Nothing is accepted that was not asked for, or that is larger
                // than any question still open could need.
                self?.waiting.values.contains {
                    length <= $0.call.replyLimit.length && expanded <= $0.call.replyLimit.expanded
                } ?? false
            }
        ) { [weak self] result in
            guard let self, !self.closed else { return }
            guard case .success(let frame) = result,
                let response = try? RemoteFrame.decode(
                    RemoteResponse.self, body: frame.body, expanded: frame.expanded),
                let question = self.waiting.removeValue(forKey: response.id)
            else { return self.finish(.disconnected) }
            self.answered = true
            question.answer.resume(returning: response.reply.checked())
            self.read()
        }
    }

    private func finish(_ reason: RemoteConnectionError) {
        guard !closed else { return }
        closed = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        // With TLS 1.3 the viewer's own handshake can succeed before the other
        // Mac turns it away, so a close before any answer is a refusal.
        let error = !answered && reason == .disconnected ? .refused : reason
        let pending = waiting.values
        waiting = [:]
        for question in pending { question.answer.resume(throwing: error) }
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    init(_ continuation: CheckedContinuation<Void, Error>) { self.continuation = continuation }
    func finish(_ result: Result<Void, Error>) {
        lock.lock()
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(with: result)
    }
}
