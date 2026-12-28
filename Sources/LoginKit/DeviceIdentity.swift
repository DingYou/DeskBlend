import CryptoKit
import Foundation
import Network
import Security

package enum IdentityError: LocalizedError {
    case invalid, keychain(OSStatus), tls
    package var errorDescription: String? {
        switch self {
        case .invalid: "设备身份无效，已停止连接。"
        case .keychain(let status): "无法访问本机钥匙串（\(status)），请先解锁钥匙串。"
        case .tls: "无法建立双向 TLS 身份。"
        }
    }
}

/// DER containers only. Key generation, signing and TLS are entirely Apple
/// APIs. This single-purpose self-signed certificate proves possession, while
/// the application authenticates the public key using the comparison code.
private enum Certificate {
    private static func tlv(_ tag: UInt8, _ body: Data) -> Data {
        let n = body.count
        var data = Data([tag])
        if n < 128 { data.append(UInt8(n)) }
        else if n < 256 { data.append(contentsOf: [0x81, UInt8(n)]) }
        else { data.append(contentsOf: [0x82, UInt8(n >> 8), UInt8(truncatingIfNeeded: n)]) }
        data.append(body)
        return data
    }
    private static func sequence(_ items: Data...) -> Data { tlv(0x30, items.reduce(Data(), +)) }

    static func make(_ key: P256.Signing.PrivateKey) throws -> SecCertificate {
        let name = sequence(tlv(0x31, sequence(tlv(6, Data([0x55, 4, 3])), tlv(12, Data("DeskBlend".utf8)))))
        let algo = sequence(tlv(6, Data([0x2a, 0x86, 0x48, 0xce, 0x3d, 4, 3, 2]))) // ecdsa-with-SHA256
        let validity = sequence(tlv(0x17, Data("250101000000Z".utf8)), tlv(0x18, Data("20750101000000Z".utf8)))
        var serial = Data(UUID().uuidString.utf8.prefix(16))
        serial[0] &= 0x7f
        let body = sequence(tlv(0xa0, tlv(2, Data([2]))), tlv(2, serial), algo, name, validity, name,
                            key.publicKey.derRepresentation)
        let signature = try key.signature(for: body)
        let cert = sequence(body, algo, tlv(3, Data([0]) + signature.derRepresentation))
        guard let result = SecCertificateCreateWithData(nil, cert as CFData) else { throw IdentityError.invalid }
        return result
    }
}

package struct DeviceIdentity: @unchecked Sendable {
    package let pin: String
    package let identity: SecIdentity
    package var serviceName: String { "db-" + pin.prefix(24) }

    package init(key: P256.Signing.PrivateKey) throws {
        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                                     kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
                                     kSecAttrKeySizeInBits as String: 256]
        let cert = try Certificate.make(key)
        guard let privateKey = SecKeyCreateWithData(key.x963Representation as CFData, attrs as CFDictionary, nil),
              let identity = SecIdentityCreate(nil, cert, privateKey), let pin = Self.pin(for: cert) else {
            throw IdentityError.invalid
        }
        self.identity = identity
        self.pin = pin
    }

    package static func pin(for certificate: SecCertificate) -> String? {
        guard let key = SecCertificateCopyKey(certificate),
              let raw = SecKeyCopyExternalRepresentation(key, nil) as Data?,
              let point = try? P256.Signing.PublicKey(x963Representation: raw) else { return nil }
        return SHA256.hash(data: point.x963Representation).map { String(format: "%02x", $0) }.joined()
    }

    package static func peerPin(_ connection: NWConnection) -> String? {
        guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return nil }
        var chain: [SecCertificate] = []
        guard sec_protocol_metadata_access_peer_certificate_chain(tls.securityProtocolMetadata, { entry in
            chain.append(sec_certificate_copy_ref(entry).takeRetainedValue())
        }), chain.count == 1, let cert = chain.first else { return nil }
        return pin(for: cert)
    }

    package func parameters(queue: DispatchQueue, pairedPin: String? = nil, login: Bool = false,
                            audio: Bool = false) throws -> NWParameters {
        guard !(login && audio), !(login || audio) || pairedPin != nil else { throw IdentityError.invalid }
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        guard let native = sec_identity_create(identity) else { throw IdentityError.tls }
        sec_protocol_options_set_local_identity(options, native)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_peer_authentication_required(options, true)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        let protocolName = audio ? "deskblend-audio/1" :
            (login ? "deskblend-login/1" : (pairedPin == nil ? "deskblend/1" : "deskblend-share/1"))
        sec_protocol_options_add_tls_application_protocol(options, protocolName)
        // Pairing accepts a previously unknown key only into the quarantined
        // handshake state. Never issue a control capability in this callback.
        let local = pin
        sec_protocol_options_set_verify_block(options, { _, trust, finish in
            let ref = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let certs = SecTrustCopyCertificateChain(ref) as? [SecCertificate], certs.count == 1,
                  let cert = certs.first, let fingerprint = DeviceIdentity.pin(for: cert),
                  local != fingerprint, pairedPin == nil || pairedPin == fingerprint else { finish(false); return }
            finish(true)
        }, queue)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 2
        tcp.connectionTimeout = 5
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.includePeerToPeer = false
        parameters.serviceClass = audio ? .interactiveVoice : (pairedPin == nil || login ? .interactiveVideo : .background)
        return parameters
    }
}
