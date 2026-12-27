import CryptoKit
import Foundation
import Security

/// The SHA-256 of a certificate, which is how one Mac recognises another.
public struct Fingerprint: Hashable, Sendable, Codable, CustomStringConvertible {
    public let data: Data

    init?(data: Data) {
        guard data.count == 32 else { return nil }
        self.data = Data(data)
    }

    init(certificate: Data) { data = Data(SHA256.hash(data: certificate)) }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let value = Fingerprint(data: try container.decode(Data.self)) else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "fingerprint length")
        }
        self = value
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(data)
    }

    public var description: String { data.map { String(format: "%02x", $0) }.joined() }
}

/// This Mac's own key and self-signed certificate for remote monitoring. The
/// certificate is only ever recognised by its fingerprint, never by who
/// signed it, so it names nobody and its dates do not matter.
public struct RemoteIdentity: Codable, Sendable, Equatable {
    let privateKey: Data
    let certificate: Data

    public var fingerprint: Fingerprint { Fingerprint(certificate: certificate) }

    enum Failure: Error { case key, signature, certificate, identity }

    public static func generate() throws -> RemoteIdentity {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256,
            kSecPrivateKeyAttrs: [kSecAttrIsPermanent: false],
        ]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, nil),
            let privateData = SecKeyCopyExternalRepresentation(key, nil) as Data?,
            let publicKey = SecKeyCopyPublicKey(key),
            let publicData = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?
        else { throw Failure.key }
        var serial = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        serial[0] = serial[0] & 0x7f | 0x40
        let body = certificateBody(publicKey: publicData, serial: serial)
        guard
            let signature = SecKeyCreateSignature(
                key, .ecdsaSignatureMessageX962SHA256, body as CFData, nil) as Data?
        else { throw Failure.signature }
        let certificate = DER.sequence(body, signatureAlgorithm, DER.bitString(signature))
        guard SecCertificateCreateWithData(nil, certificate as CFData) != nil else {
            throw Failure.certificate
        }
        return RemoteIdentity(privateKey: privateData, certificate: certificate)
    }

    /// The key and certificate in the form TLS needs, held only in memory.
    func secIdentity() throws -> sec_identity_t {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate, kSecAttrKeySizeInBits: 256,
        ]
        guard
            let key = SecKeyCreateWithData(privateKey as CFData, attributes as CFDictionary, nil),
            let certificate = SecCertificateCreateWithData(nil, certificate as CFData)
        else { throw Failure.key }
        guard let identity = SecIdentityCreate(nil, certificate, key),
            let wrapped = sec_identity_create(identity)
        else { throw Failure.identity }
        return wrapped
    }

    private static let signatureAlgorithm = DER.sequence(
        DER.objectID([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02]))

    private static func certificateBody(publicKey: Data, serial: Data) -> Data {
        let name = DER.sequence(
            DER.tagged(
                0x31,
                DER.sequence(
                    DER.objectID([0x55, 0x04, 0x03]),
                    DER.tagged(0x0c, Data("Mac Performance Monitor".utf8)))))
        let validity = DER.sequence(
            DER.tagged(0x17, Data("200101000000Z".utf8)),
            DER.tagged(0x17, Data("491231235959Z".utf8)))
        let keyInfo = DER.sequence(
            DER.sequence(
                DER.objectID([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01]),
                DER.objectID([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07])),
            DER.bitString(publicKey))
        return DER.sequence(
            DER.tagged(0xa0, DER.tagged(0x02, Data([2]))), DER.tagged(0x02, serial),
            signatureAlgorithm, name, validity, name, keyInfo)
    }
}

#if compiler(<6.2)
/// macOS has had this function since 10.12, but the SDKs before Xcode 26 do not declare it.
// swift-format-ignore: AlwaysUseLowerCamelCase
@_silgen_name("SecIdentityCreate")
private func SecIdentityCreate(
    _ allocator: CFAllocator?, _ certificate: SecCertificate, _ privateKey: SecKey
) -> SecIdentity?
#endif

/// The few ASN.1 forms a certificate needs.
private enum DER {
    static func tagged(_ tag: UInt8, _ content: Data) -> Data {
        var length = Data()
        if content.count < 0x80 {
            length.append(UInt8(content.count))
        } else {
            var remaining = content.count
            var bytes: [UInt8] = []
            while remaining > 0 {
                bytes.insert(UInt8(remaining & 0xff), at: 0)
                remaining >>= 8
            }
            length.append(0x80 | UInt8(bytes.count))
            length.append(contentsOf: bytes)
        }
        return Data([tag]) + length + content
    }

    static func sequence(_ parts: Data...) -> Data { tagged(0x30, parts.reduce(Data(), +)) }
    static func objectID(_ bytes: [UInt8]) -> Data { tagged(0x06, Data(bytes)) }
    static func bitString(_ content: Data) -> Data { tagged(0x03, Data([0]) + content) }
}
