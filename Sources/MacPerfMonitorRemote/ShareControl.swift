import Darwin
import Foundation
import Security

/// What `mpm share` may ask the running app. The app makes the change; `mpm`
/// itself holds no keys and writes nothing.
public enum ShareCommand: Codable, Sendable, Equatable {
    /// Nil keeps the current addresses, or this Mac's subnets the first time.
    case on(allow: [String]?)
    case off
    case pair
    case status
    case remove(name: String)
}

public struct ShareReport: Codable, Sendable, Equatable {
    public struct Viewer: Codable, Sendable, Equatable {
        public var name: String
        public var isConnected: Bool
        public var lastSeen: Date?
        public var address: String?
        public var isNew: Bool?
        /// The start of its key, which tells apart viewers with the same name.
        public var key: String?
        public init(
            name: String, isConnected: Bool, lastSeen: Date?, address: String? = nil,
            isNew: Bool? = nil, key: String? = nil
        ) {
            self.key = key
            self.address = address
            self.isNew = isNew
            self.name = name
            self.isConnected = isConnected
            self.lastSeen = lastSeen
        }
    }

    public var isSharing: Bool
    public var port: UInt16?
    public var allowed: [String]
    public var viewers: [Viewer]
    public var isRecording: Bool
    /// Only in the answer to `pair`.
    public var code: String?
    public var problem: String?

    public init(
        isSharing: Bool, port: UInt16?, allowed: [String], viewers: [Viewer], isRecording: Bool,
        code: String? = nil, problem: String? = nil
    ) {
        self.isSharing = isSharing
        self.port = port
        self.allowed = allowed
        self.viewers = viewers
        self.isRecording = isRecording
        self.code = code
        self.problem = problem
    }
}

public enum ShareAnswer: Codable, Sendable, Equatable {
    case report(ShareReport)
    case refused(String)
}

/// The app's end of the local channel: a socket in the app's own support
/// folder that only this user can open, and that only answers this build's
/// own `mpm`.
public final class ShareControlServer: @unchecked Sendable {
    public typealias Handler =
        @Sendable (ShareCommand, @escaping @Sendable (ShareAnswer) -> Void) -> Void

    private let path: String
    private let requirement: String?
    private let handler: Handler
    private let queue = DispatchQueue(label: "uk.co.bzwrd.macperfmonitor.share", qos: .utility)
    private var source: DispatchSourceRead?
    private var descriptor: Int32 = -1

    /// `requirement` is the code signing requirement a caller must meet. Nil,
    /// as for an unsigned build, refuses everyone.
    public init(directory: URL, requirement: String?, handler: @escaping Handler) {
        path = ShareControl.path(in: directory)
        self.requirement = requirement
        self.handler = handler
    }

    public func start() {
        queue.async { [self] in
            guard source == nil, let address = ShareControl.address(path) else { return }
            // Another copy of the app may be answering already.
            if let other = try? ShareControl.connect(path) {
                Darwin.close(other)
                return
            }
            unlink(path)
            let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard socket >= 0 else { return }
            // Nobody can connect before `listen`, by which time only this user
            // can open it.
            let bound = ShareControl.withAddress(address) { Darwin.bind(socket, $0, $1) }
            guard bound == 0, chmod(path, 0o600) == 0, listen(socket, 4) == 0 else {
                Darwin.close(socket)
                return
            }
            descriptor = socket
            let source = DispatchSource.makeReadSource(fileDescriptor: socket, queue: queue)
            source.setEventHandler { [weak self] in self?.accept() }
            source.setCancelHandler { Darwin.close(socket) }
            source.resume()
            self.source = source
        }
    }

    public func stop() {
        queue.sync {
            guard let source else { return }
            source.cancel()
            self.source = nil
            unlink(path)
        }
    }

    private func accept() {
        let client = Darwin.accept(descriptor, nil, nil)
        guard client >= 0 else { return }
        guard ShareControl.prepare(client) else {
            Darwin.close(client)
            return
        }
        guard ShareControl.isTrusted(client, requirement: requirement) else {
            ShareControl.write(
                ShareAnswer.refused(
                    "This copy of mpm does not belong to the running app. Use the mpm inside the same Mac Performance Monitor app."
                ), to: client)
            Darwin.close(client)
            return
        }
        guard let command = ShareControl.read(ShareCommand.self, from: client) else {
            Darwin.close(client)
            return
        }
        handler(command) { [queue] answer in
            queue.async {
                ShareControl.write(answer, to: client)
                Darwin.close(client)
            }
        }
    }

}

extension ShareControl {
    /// Whether the other end is this user's, and signed as `requirement` says.
    static func isTrusted(_ client: Int32, requirement: String?) -> Bool {
        var user: uid_t = 0
        var group: gid_t = 0
        guard getpeereid(client, &user, &group) == 0, user == getuid(), let requirement else {
            return false
        }
        // The audit token names one process for its whole life, unlike a
        // process ID, which can be reused between the check and the answer.
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(client, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
            length == MemoryLayout<audit_token_t>.size
        else { return false }
        let tokenData = withUnsafeBytes(of: token) { Data($0) }
        var code: SecCode?
        var rule: SecRequirement?
        guard
            SecCodeCopyGuestWithAttributes(
                nil, [kSecGuestAttributeAudit: tokenData] as CFDictionary, [], &code)
                == errSecSuccess, let code,
            SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess,
            let rule
        else { return false }
        return SecCodeCheckValidity(code, [], rule) == errSecSuccess
    }
}

public enum ShareControl {
    public enum Failure: Error { case notRunning, noAnswer, notTheApp }

    static let maximumMessage = 256 * 1024

    static func path(in directory: URL) -> String {
        directory.appendingPathComponent("share.sock").path
    }

    /// Sends one command to the running app and waits for its answer. The app
    /// must meet `requirement`, so another program that got to the socket first
    /// cannot hand out a pairing code of its own.
    public static func send(
        _ command: ShareCommand, directory: URL, requirement: String?
    ) throws -> ShareAnswer {
        let socket = try connect(path(in: directory))
        defer { Darwin.close(socket) }
        guard isTrusted(socket, requirement: requirement) else { throw Failure.notTheApp }
        // The app may have refused and gone already. Its answer can still be
        // read, and SIGPIPE was turned off before connecting.
        _ = prepare(socket, seconds: 60)
        write(command, to: socket)
        guard let answer = read(ShareAnswer.self, from: socket) else { throw Failure.noAnswer }
        return answer
    }

    static func connect(_ path: String) throws -> Int32 {
        guard let address = address(path) else { throw Failure.notRunning }
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socket >= 0 else { throw Failure.notRunning }
        _ = prepare(socket)
        guard withAddress(address, { Darwin.connect(socket, $0, $1) }) == 0 else {
            Darwin.close(socket)
            throw Failure.notRunning
        }
        return socket
    }

    /// False when the other end has already gone. macOS then refuses to turn
    /// SIGPIPE off, and writing to the socket would end the whole app.
    static func prepare(_ socket: Int32, seconds: Int = 5) -> Bool {
        var on: Int32 = 1
        guard
            setsockopt(
                socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0
        else { return false }
        var limit = timeval(tv_sec: seconds, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &limit, size)
        setsockopt(socket, SOL_SOCKET, SO_SNDTIMEO, &limit, size)
        return true
    }

    static func address(_ path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    static func withAddress(
        _ address: sockaddr_un, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32
    ) -> Int32 {
        var address = address
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    /// One JSON value ending in a newline.
    static func write<Value: Encodable>(_ value: Value, to socket: Int32) {
        guard var data = try? JSONEncoder().encode(value) else { return }
        data.append(0x0a)
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(socket, raw.baseAddress! + offset, raw.count - offset)
                guard count > 0 else { return }
                offset += count
            }
        }
    }

    static func read<Value: Decodable>(_ type: Value.Type, from socket: Int32) -> Value? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.last != 0x0a {
            let count = Darwin.read(socket, &buffer, buffer.count)
            guard count > 0, data.count + count <= maximumMessage else { return nil }
            data.append(contentsOf: buffer.prefix(count))
        }
        return try? JSONDecoder().decode(type, from: data)
    }
}
