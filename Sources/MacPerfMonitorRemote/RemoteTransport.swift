import Foundation
import Network
import Security

/// The encrypted channel both ends use: TLS 1.3 only, a certificate from each
/// side, and the other side recognised by fingerprint. No certificate
/// authority, no session reuse, no older protocol.
enum RemoteTransport {
    static let applicationProtocol = "mpm-remote/1"

    static func parameters(
        identity: RemoteIdentity, queue: DispatchQueue,
        verify: @escaping @Sendable (Fingerprint) -> Bool
    ) throws -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_local_identity(options, try identity.secIdentity())
        sec_protocol_options_set_peer_authentication_required(options, true)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_tls_false_start_enabled(options, false)
        sec_protocol_options_add_tls_application_protocol(options, applicationProtocol)
        sec_protocol_options_set_verify_block(
            options,
            { _, trust, complete in
                let trust = sec_trust_copy_ref(trust).takeRetainedValue()
                guard
                    let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                    let leaf = chain.first
                else { return complete(false) }
                complete(verify(Fingerprint(certificate: SecCertificateCopyData(leaf) as Data)))
            }, queue)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 5
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.includePeerToPeer = false
        parameters.prohibitedInterfaceTypes = [.cellular]
        return parameters
    }

    /// Who is at the other end of an open connection, read back from the
    /// connection itself rather than assumed from the handshake.
    static func peer(of connection: NWConnection) -> Fingerprint? {
        guard
            let metadata = connection.metadata(definition: NWProtocolTLS.definition)
                as? NWProtocolTLS.Metadata
        else { return nil }
        let security = metadata.securityProtocolMetadata
        guard sec_protocol_metadata_get_negotiated_tls_protocol_version(security) == .TLSv13
        else { return nil }
        var leaf: Data?
        sec_protocol_metadata_access_peer_certificate_chain(security) { certificate in
            guard leaf == nil else { return }
            let reference = sec_certificate_copy_ref(certificate).takeRetainedValue()
            leaf = SecCertificateCopyData(reference) as Data
        }
        return leaf.map(Fingerprint.init(certificate:))
    }

    /// Reads one message, once `allows` has accepted its length and its size
    /// when expanded.
    static func receive(
        _ connection: NWConnection, allows: @escaping @Sendable (Int, Int) -> Bool,
        completion: @escaping @Sendable (Result<(body: Data, expanded: Int), Error>) -> Void
    ) {
        connection.receive(
            minimumIncompleteLength: RemoteFrame.headerLength,
            maximumLength: RemoteFrame.headerLength
        ) { header, _, _, error in
            guard let header, let size = RemoteFrame.lengths(header) else {
                return completion(.failure(error ?? RemoteConnectionError.disconnected))
            }
            guard size.length > 0, allows(size.length, size.expanded) else {
                return completion(.failure(RemoteFrame.Failure.tooLarge))
            }
            connection.receive(
                minimumIncompleteLength: size.length, maximumLength: size.length
            ) { body, _, _, error in
                guard let body, body.count == size.length else {
                    return completion(.failure(error ?? RemoteConnectionError.disconnected))
                }
                completion(.success((body, size.expanded)))
            }
        }
    }
}

public enum RemoteConnectionError: Error, Equatable, Sendable {
    case disconnected
    /// The other Mac closed the connection before answering: this address is
    /// not on its list, or this Mac is no longer paired with it.
    case refused
    case unreachable
    case localNetworkDenied
    case timedOut
    case codeExpired
}
