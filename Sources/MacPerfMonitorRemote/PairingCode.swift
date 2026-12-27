import CryptoKit
import Foundation

/// What a shared Mac hands to a viewer, once, to introduce the two: the shared
/// Mac's fingerprint, a random secret, and where to find it.
public struct PairingCode: Equatable, Sendable {
    public static let lifetime: TimeInterval = 600
    static let prefix = "MPM1-"
    static let secretLength = 16

    public var fingerprint: Fingerprint
    var secret: Data
    public var port: UInt16
    public var addresses: [NetworkAddress]
    /// The Mac's `.local` name, which survives a change of address.
    public var hostName: String

    public enum ParseError: Error, Equatable {
        case notACode, newerVersion, damaged
    }

    init(
        fingerprint: Fingerprint, port: UInt16, addresses: [NetworkAddress], hostName: String,
        secret: Data? = nil
    ) {
        self.fingerprint = fingerprint
        self.secret =
            secret
            ?? SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        self.port = port
        self.addresses = Array(addresses.prefix(8))
        self.hostName = String(decoding: Data(hostName.utf8).prefix(100), as: UTF8.self)
    }

    public var text: String {
        var data = fingerprint.data + secret
        data.append(UInt8(port >> 8))
        data.append(UInt8(port & 0xff))
        data.append(UInt8(addresses.count))
        for address in addresses {
            data.append(UInt8(address.bytes.count))
            data.append(contentsOf: address.bytes)
        }
        let name = Data(hostName.utf8)
        data.append(UInt8(name.count))
        data.append(name)
        data.append(contentsOf: Data(SHA256.hash(data: data)).prefix(4))
        return Self.prefix
            + data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// Reads a pasted code. Line breaks and spaces picked up on the way are
    /// ignored; any other damage is caught by the checksum.
    public init(_ text: String) throws {
        let compact = text.filter { !$0.isWhitespace }
        guard compact.count < 1000 else { throw ParseError.notACode }
        guard compact.hasPrefix(Self.prefix) else {
            let looksNewer = compact.range(of: "^MPM[0-9]+-", options: .regularExpression) != nil
            throw looksNewer ? ParseError.newerVersion : ParseError.notACode
        }
        var base = compact.dropFirst(Self.prefix.count).replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        base += String(repeating: "=", count: (4 - base.count % 4) % 4)
        guard let data = Data(base64Encoded: base), data.count > 4 else {
            throw ParseError.damaged
        }
        let body = Data(data.dropLast(4))
        guard Data(SHA256.hash(data: body)).prefix(4) == data.suffix(4) else {
            throw ParseError.damaged
        }
        var rest = body[...]
        func take(_ count: Int) throws -> Data {
            guard rest.count >= count else { throw ParseError.damaged }
            defer { rest = rest.dropFirst(count) }
            return Data(rest.prefix(count))
        }
        guard let fingerprint = Fingerprint(data: try take(32)) else { throw ParseError.damaged }
        let secret = try take(Self.secretLength)
        let portBytes = try take(2)
        let port = UInt16(portBytes[0]) << 8 | UInt16(portBytes[1])
        var addresses: [NetworkAddress] = []
        for _ in 0..<(try take(1)[0]) {
            guard let address = NetworkAddress(bytes: Array(try take(Int(try take(1)[0])))) else {
                throw ParseError.damaged
            }
            addresses.append(address)
        }
        let name = String(decoding: try take(Int(try take(1)[0])), as: UTF8.self)
        guard port > 0, rest.isEmpty else { throw ParseError.damaged }
        self.init(
            fingerprint: fingerprint, port: port, addresses: addresses, hostName: name,
            secret: secret)
    }

    /// Proves knowledge of the secret, for these two certificates only.
    static func proof(secret: Data, host: Fingerprint, viewer: Fingerprint) -> Data {
        var hmac = HMAC<SHA256>(key: SymmetricKey(data: secret))
        hmac.update(data: Data("mpm-pair-1".utf8))
        hmac.update(data: host.data)
        hmac.update(data: viewer.data)
        return Data(hmac.finalize())
    }
}

/// The one code a shared Mac may have open. It ends when it is used, when it
/// expires, or after a few wrong answers.
struct PairingSession {
    /// The secret cannot be guessed, so this only bounds the work. A low
    /// number would let anyone on the network end every code as it is made.
    static let maximumFailures = 100
    let code: PairingCode
    let expires: Date
    private(set) var failures = 0

    init(code: PairingCode, now: Date = Date()) {
        self.code = code
        expires = now.addingTimeInterval(PairingCode.lifetime)
    }

    func isOpen(at now: Date) -> Bool { now < expires && failures < Self.maximumFailures }

    mutating func accepts(proof: Data, viewer: Fingerprint, at now: Date) -> Bool {
        guard isOpen(at: now) else { return false }
        let expected = PairingCode.proof(
            secret: code.secret, host: code.fingerprint, viewer: viewer)
        var difference = UInt8(proof.count == expected.count ? 0 : 1)
        for (a, b) in zip(proof, expected) { difference |= a ^ b }
        if difference != 0 { failures += 1 }
        return difference == 0
    }
}
