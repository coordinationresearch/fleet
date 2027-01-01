// Not in the private app's Release build: see PhoneListener.swift.
#if os(macOS) && (DEBUG || FLEET_PUBLIC)
import CryptoKit
import Foundation
import Security

/// The certificate TLS needs, made from the Mac's own key each time the listener starts. It's never saved or trusted
/// anywhere: the phone checks the public key against the pin in the code it scanned, and nothing else in here.
struct PhoneIdentity {
    /// What the QR code carries so the phone knows this Mac.
    let pin: Data
    let tls: sec_identity_t

    init(key raw: Data) throws {
        let key = try P256.Signing.PrivateKey(rawRepresentation: raw)
        let kind = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        // SecIdentityCreate pairs the two in memory. SecIdentityCreateWithCertificate would search the Keychain.
        guard let certificate = SecCertificateCreateWithData(nil, try Self.certificate(for: key) as CFData),
              let secret = SecKeyCreateWithData(key.x963Representation as CFData, kind as CFDictionary, nil),
              let identity = SecIdentityCreate(nil, certificate, secret),
              let tls = sec_identity_create(identity) else { throw PhoneWireError.malformed }
        self.tls = tls
        pin = PhoneTLS.pin(publicKey: key.publicKey.x963Representation)
    }

    /// A self-signed X.509 certificate for CN=Fleet, in DER. Every value is fixed but the key and its signature.
    static func certificate(for key: P256.Signing.PrivateKey) throws -> Data {
        let sequence: UInt8 = 0x30, set: UInt8 = 0x31, integer: UInt8 = 0x02, oid: UInt8 = 0x06
        let ecdsaWithSHA256 = der(sequence, der(oid, Data([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02])))
        let commonName = der(oid, Data([0x55, 0x04, 0x03])) + der(0x0c, Data("Fleet".utf8))
        let name = der(sequence, der(set, der(sequence, commonName)))
        // UTCTime, then GeneralizedTime's "no expiry" (RFC 5280, 4.1.2.5).
        let dates = der(sequence, der(0x17, Data("250101000000Z".utf8)) + der(0x18, Data("99991231235959Z".utf8)))
        let version3 = der(0xa0, der(integer, Data([2])))
        let body = der(sequence, version3 + der(integer, Data([1])) + ecdsaWithSHA256 + name + dates + name + key.publicKey.derRepresentation)
        let signature = try key.signature(for: body).derRepresentation
        return der(sequence, body + ecdsaWithSHA256 + der(0x03, Data([0]) + signature))
    }

    /// One DER value: its tag, its length and its bytes.
    private static func der(_ tag: UInt8, _ body: Data) -> Data {
        precondition(body.count < 65536)
        let n = body.count
        let length: [UInt8] = n < 128 ? [UInt8(n)] : n < 256 ? [0x81, UInt8(n)] : [0x82, UInt8(n >> 8), UInt8(n & 0xff)]
        return Data([tag]) + length + body
    }
}
#endif
