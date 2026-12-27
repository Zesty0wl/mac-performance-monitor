import Foundation
import Security

/// Everything remote monitoring keeps: this Mac's key, who may view it, and
/// which Macs it may view.
public struct RemoteState: Codable, Sendable, Equatable {
    public var identity: RemoteIdentity
    public var isSharing = false
    public var port = RemoteHost.preferredPort
    public var rules: [AddressRule] = []
    public var viewers: [PairedViewer] = []
    public var macs: [PairedMac] = []

    public init(identity: RemoteIdentity) { self.identity = identity }
}

/// Stores `RemoteState` in the login keychain as one item, so the pairing list
/// is as hard to change as the key: another program would need the keychain's
/// permission to add itself as a viewer.
public struct RemoteVault: Sendable {
    public enum Failure: Error, Equatable {
        case keychain(OSStatus)
        case unreadable
    }

    private let service: String

    public init(service: String) { self.service = service }

    private var query: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service,
            kSecAttrAccount: "remote-monitoring",
        ]
    }

    /// Nil when nothing has been stored. Blocks, so never call it on the main
    /// thread: a locked keychain asks the person for its password.
    public func load() throws -> RemoteState? {
        var request = query
        request[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw Failure.keychain(status)
        }
        // Never replaced silently: that would drop every pairing.
        guard let state = try? JSONDecoder().decode(RemoteState.self, from: data) else {
            throw Failure.unreadable
        }
        return state
    }

    public func save(_ state: RemoteState) throws {
        let data = try JSONEncoder().encode(state)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData] = data
            item[kSecAttrLabel] = "Mac Performance Monitor remote monitoring"
            item[kSecAttrSynchronizable] = false
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure.keychain(status) }
    }

    public func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Failure.keychain(status)
        }
    }
}
