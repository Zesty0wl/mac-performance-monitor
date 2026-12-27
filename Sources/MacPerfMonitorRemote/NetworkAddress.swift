import Darwin
import Foundation
import Network

/// An IPv4 or IPv6 address as bytes. An IPv4 address written inside IPv6
/// (`::ffff:192.168.1.5`) becomes plain IPv4, so one rule covers both forms.
public struct NetworkAddress: Hashable, Sendable, CustomStringConvertible {
    public let bytes: [UInt8]

    init?(bytes: [UInt8]) {
        let mapped: [UInt8] = Array(repeating: 0, count: 10) + [0xff, 0xff]
        if bytes.count == 16, Array(bytes.prefix(12)) == mapped {
            self.bytes = Array(bytes.suffix(4))
        } else if bytes.count == 4 || bytes.count == 16 {
            self.bytes = bytes
        } else {
            return nil
        }
    }

    /// Accepts only full numeric addresses. A scope such as `%en0` is dropped.
    public init?(_ text: String) {
        let plain = String(text.prefix { $0 != "%" })
        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, plain, &v4) == 1 {
            self.init(bytes: withUnsafeBytes(of: v4) { Array($0) })
        } else if inet_pton(AF_INET6, plain, &v6) == 1 {
            self.init(bytes: withUnsafeBytes(of: v6) { Array($0) })
        } else {
            return nil
        }
    }

    init?(_ endpoint: NWEndpoint) {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let address): self.init(bytes: Array(address.rawValue))
        case .ipv6(let address): self.init(bytes: Array(address.rawValue))
        default: return nil
        }
    }

    public var isIPv4: Bool { bytes.count == 4 }

    public var description: String {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let family = isIPv4 ? AF_INET : AF_INET6
        guard inet_ntop(family, bytes, &buffer, socklen_t(buffer.count)) != nil else { return "" }
        return String(cString: buffer)
    }

    public var isLoopback: Bool { AddressRule.loopback.contains { $0.contains(self) } }
    /// Private and link-local ranges only. Everything else is refused.
    public var isLocal: Bool { AddressRule.localRanges.contains { $0.contains(self) } }
}

/// One entry in the list of addresses that may connect: a single address or a
/// range such as `192.168.1.0/24`.
public struct AddressRule: Hashable, Sendable, Codable, CustomStringConvertible {
    public let address: NetworkAddress
    public let prefix: Int

    public enum ParseError: Error, Equatable, LocalizedError {
        case malformed(String)
        case notLocal(String)

        public var errorDescription: String? {
            switch self {
            case .malformed(let text):
                return
                    "\"\(text)\" is not an address or range. Use a form like 192.168.1.20 or 192.168.1.0/24."
            case .notLocal(let text):
                return
                    "\"\(text)\" includes addresses outside a local network, so it is not allowed."
            }
        }
    }

    private init(unchecked address: NetworkAddress, prefix: Int) {
        var bytes = address.bytes
        for index in bytes.indices {
            let kept = min(8, max(0, prefix - index * 8))
            bytes[index] &= kept == 0 ? 0 : UInt8(truncatingIfNeeded: 0xff << (8 - kept))
        }
        self.address = NetworkAddress(bytes: bytes) ?? address
        self.prefix = prefix
    }

    /// Fails unless every address in the range is private, link-local or this
    /// Mac itself.
    public init(_ text: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count <= 2, let address = NetworkAddress(String(parts[0])) else {
            throw ParseError.malformed(trimmed)
        }
        let width = address.bytes.count * 8
        var prefix = width
        if parts.count == 2 {
            guard parts[1].allSatisfy(\.isNumber), let value = Int(parts[1]),
                (0...width).contains(value)
            else { throw ParseError.malformed(trimmed) }
            prefix = value
        }
        let rule = AddressRule(unchecked: address, prefix: prefix)
        guard (Self.localRanges + Self.loopback).contains(where: { $0.contains(rule) }) else {
            throw ParseError.notLocal(trimmed)
        }
        self = rule
    }

    public init(from decoder: Decoder) throws {
        try self.init(decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }

    public var description: String {
        prefix == address.bytes.count * 8 ? "\(address)" : "\(address)/\(prefix)"
    }

    public func contains(_ other: NetworkAddress) -> Bool {
        guard other.bytes.count == address.bytes.count else { return false }
        return AddressRule(unchecked: other, prefix: prefix).address == address
    }

    private func contains(_ other: AddressRule) -> Bool {
        other.prefix >= prefix && contains(other.address)
    }

    private static func fixed(_ text: String, _ prefix: Int) -> AddressRule {
        AddressRule(unchecked: NetworkAddress(text)!, prefix: prefix)
    }

    static let localRanges = [
        fixed("10.0.0.0", 8), fixed("172.16.0.0", 12), fixed("192.168.0.0", 16),
        fixed("169.254.0.0", 16), fixed("fc00::", 7), fixed("fe80::", 10),
    ]
    static let loopback = [fixed("127.0.0.0", 8), fixed("::1", 128)]

    /// Whether an incoming address may connect. A public address never may,
    /// whatever the list says.
    public static func permits(_ address: NetworkAddress, in rules: [AddressRule]) -> Bool {
        (address.isLocal || address.isLoopback) && rules.contains { $0.contains(address) }
    }
}

/// This Mac's own place on the network.
public enum LocalNetwork {
    public struct Interface: Sendable, Equatable {
        public var name: String
        public var address: NetworkAddress
        public var rule: AddressRule
    }

    /// Ethernet, Wi-Fi and Thunderbolt Bridge interfaces that are up. Leaves
    /// out VPN tunnels, AirDrop and virtual machine networks.
    public static func interfaces() -> [Interface] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var result: [Interface] = []
        for pointer in sequence(first: head, next: { $0?.pointee.ifa_next }) {
            guard let entry = pointer?.pointee, let raw = entry.ifa_addr,
                let mask = entry.ifa_netmask, entry.ifa_flags & UInt32(IFF_UP) != 0
            else { continue }
            let name = String(cString: entry.ifa_name)
            guard isPhysical(name), let address = address(raw), address.isLocal,
                let maskBytes = self.address(mask, family: raw.pointee.sa_family)?.bytes
            else { continue }
            let prefix = maskBytes.reduce(0) { $0 + $1.nonzeroBitCount }
            guard let rule = try? AddressRule("\(address)/\(prefix)") else { continue }
            result.append(Interface(name: name, address: address, rule: rule))
        }
        return result
    }

    static func isPhysical(_ name: String) -> Bool {
        if name.hasPrefix("en") { return true }
        // bridge0 is Thunderbolt Bridge. bridge100 and up belong to virtual
        // machines and Internet Sharing.
        guard name.hasPrefix("bridge"), let number = Int(name.dropFirst(6)) else { return false }
        return number < 100
    }

    private static func address(
        _ pointer: UnsafeMutablePointer<sockaddr>, family: sa_family_t? = nil
    ) -> NetworkAddress? {
        switch Int32(family ?? pointer.pointee.sa_family) {
        case AF_INET:
            return pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                withUnsafeBytes(of: $0.pointee.sin_addr) { NetworkAddress(bytes: Array($0)) }
            }
        case AF_INET6:
            return pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                withUnsafeBytes(of: $0.pointee.sin6_addr) { raw in
                    var bytes = Array(raw)
                    // The kernel keeps the interface number inside a
                    // link-local address.
                    if bytes[0] == 0xfe, bytes[1] & 0xc0 == 0x80 {
                        bytes[2] = 0
                        bytes[3] = 0
                    }
                    return NetworkAddress(bytes: bytes)
                }
            }
        default: return nil
        }
    }

    /// The IPv4 subnets this Mac is on, for a new sharing setup.
    public static func suggestedRules() -> [AddressRule] {
        var seen = Set<AddressRule>()
        return interfaces().filter(\.address.isIPv4).map(\.rule).filter { seen.insert($0).inserted }
    }

    /// Looks up a name and keeps only local addresses. Blocks, so never call
    /// it on the main thread.
    static func resolve(_ name: String) -> [NetworkAddress] {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(name, nil, &hints, &list) == 0 else { return [] }
        defer { freeaddrinfo(list) }
        var result: [NetworkAddress] = []
        for pointer in sequence(first: list, next: { $0?.pointee.ai_next }) {
            guard let raw = pointer?.pointee.ai_addr, let address = address(raw),
                address.isLocal, address.isIPv4, !result.contains(address)
            else { continue }
            result.append(address)
        }
        return result
    }
}
