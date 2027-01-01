import CryptoKit
import Foundation
import Network
import Security

/// What an iPhone and a Mac say to each other. Both apps compile this one file.
///
/// The connection is TLS 1.3, with a certificate the Mac makes for itself. The phone knows the Mac by its public key,
/// whose hash (the pin) was in the code it scanned. Then:
///
///  1. The phone sends a knock, 49 bytes: the version, its id and its key. No parser runs before the key is checked.
///  2. A paired phone asks for one part at a time, `{"v":1,"part":"macs","have":null}`, and gets that part's bytes.
///  3. A phone that is pairing knocks with the all-zero id and the code's one-time key, sends its name,
///     `{"v":1,"name":"Sam's iPhone"}`, and gets its lasting id and key. That ends the connection.
///
/// Everything after the knock is a frame: four bytes of length, most significant first, then that many bytes. A request
/// can only name a part. A phone that ends its sending side has hung up, even with an answer on the way. No message here can type, press, run or change anything on the Mac.
enum PhoneWire {
    static let version = 1
    static let port: UInt16 = 41837
    static let requestLimit = 512
    static let answerLimit = 1 << 20
    static let headerBytes = 4

    /// The answers that hold no reading, always these exact bytes. A reading is the feed's envelope, which has an `at`.
    static let same = Data(#"{"v":1,"same":true}"#.utf8)
    /// The Mac has no reading for that part yet.
    static let none = Data(#"{"v":1,"none":true}"#.utf8)
    /// The Mac doesn't know this id and key. It says the same for a wrong key, an unknown id, a removed phone and a
    /// used or expired code, and then closes the connection.
    static let refused = Data(#"{"v":1,"refused":true}"#.utf8)

    static func frame(_ body: Data) -> Data {
        let n = UInt32(body.count)
        return Data([UInt8(n >> 24), UInt8(n >> 16 & 0xff), UInt8(n >> 8 & 0xff), UInt8(n & 0xff)]) + body
    }

    /// The length in a frame's header; nil when it's empty or over the limit, which closes the connection.
    static func length(_ header: Data, limit: Int) -> Int? {
        guard header.count == headerBytes else { return nil }
        let n = header.reduce(0) { $0 << 8 | Int($1) }
        return (1...limit).contains(n) ? n : nil
    }

    static func encode(_ message: some Encodable) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(message)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data, limit: Int = requestLimit) throws -> T {
        guard data.count <= limit else { throw PhoneWireError.malformed }
        return try JSONDecoder().decode(type, from: data)
    }

    /// A device's name as it may be shown: one line, no control or invisible characters, at most 40 characters and
    /// 160 bytes, since one character can hold any number of accents and a code or a request has to fit its limit.
    static func name(_ raw: String, or fallback: String) -> String {
        let kept = raw.unicodeScalars.filter {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned: false
            default: true
            }
        }
        var short = String(String(String.UnicodeScalarView(kept)).prefix(40))
        while short.utf8.count > 160 { short.removeLast() }
        let name = short.trimmingCharacters(in: .whitespaces)
        // Accents and joiners alone would show as nothing.
        let shows = name.unicodeScalars.contains {
            $0.properties.isGraphemeBase && !$0.properties.isDefaultIgnorableCodePoint && !$0.properties.isWhitespace
        }
        return shows ? name : fallback
    }
}

enum PhoneWireError: Error { case malformed }

/// Everything a phone can ask for. A new part is a new case here, and a phone paired before it existed doesn't get it:
/// the Mac keeps each phone's parts in its record (PairedPhone).
enum PhonePart: String, Codable, CaseIterable, Sendable {
    case hello, glance, waiting, quotas, pipeline, macs, daily
    case pipelineHistory = "pipeline-history"
    case macsHistory = "macs-history"
}

struct PhoneRequest: Codable, Equatable, Sendable {
    let part: PhonePart
    /// The `at` of the reading the phone already has.
    let have: Double?

    init(_ part: PhonePart, have: Double? = nil) { self.part = part; self.have = have }

    private enum Keys: String, CodingKey, CaseIterable { case v, part, have }

    init(from decoder: any Decoder) throws {
        let c = try decoder.strict(Keys.self)
        part = try c.decode(PhonePart.self, forKey: .part)
        have = try c.decodeIfPresent(Double.self, forKey: .have)
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(PhoneWire.version, forKey: .v)
        try c.encode(part, forKey: .part)
        try c.encode(have, forKey: .have)
    }
}

/// What a phone sends after knocking with a one-time key: the name to show beside Remove.
struct PairRequest: Codable, Equatable, Sendable {
    let name: String

    init(name: String) { self.name = PhoneWire.name(name, or: "iPhone") }

    private enum Keys: String, CodingKey, CaseIterable { case v, name }

    init(from decoder: any Decoder) throws { self.init(name: try decoder.strict(Keys.self).decode(String.self, forKey: .name)) }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(PhoneWire.version, forKey: .v)
        try c.encode(name, forKey: .name)
    }
}

/// The lasting id and key, sent once.
struct PairAnswer: Codable, Equatable, Sendable {
    let id: PhoneID
    let key: PhoneKey

    init(id: PhoneID, key: PhoneKey) { self.id = id; self.key = key }

    private enum Keys: String, CodingKey, CaseIterable { case v, id, key }

    init(from decoder: any Decoder) throws {
        let c = try decoder.strict(Keys.self)
        id = try c.decode(PhoneID.self, forKey: .id)
        key = try c.decode(PhoneKey.self, forKey: .key)
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(PhoneWire.version, forKey: .v)
        try c.encode(id, forKey: .id)
        try c.encode(key, forKey: .key)
    }
}

/// 16 random bytes that name a phone. All zero stands for a phone that has no id yet.
struct PhoneID: Hashable, Codable, Sendable {
    static let bytes = 16
    static let pairing = PhoneID(Data(count: bytes))!
    let data: Data

    init?(_ data: Data) {
        guard data.count == Self.bytes else { return nil }
        self.data = Data(data)
    }

    static func random() -> PhoneID { PhoneID(SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) })! }

    init(from decoder: any Decoder) throws {
        guard let id = PhoneID(try decoder.singleValueContainer().decode(Data.self)) else { throw PhoneWireError.malformed }
        self = id
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(data)
    }
}

/// A 256-bit key, one-time or lasting. It prints as "key", so no log or error can carry it.
struct PhoneKey: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    static let bytes = 32
    let data: Data

    init?(_ data: Data) {
        guard data.count == Self.bytes else { return nil }
        self.data = Data(data)
    }

    static func random() -> PhoneKey { PhoneKey(SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })! }

    /// What the Mac keeps in place of the key. The key is 256 random bits, so its hash can't be guessed back.
    var hash: SHA256Digest { SHA256.hash(data: data) }

    var description: String { "key" }
    var debugDescription: String { "key" }
    var customMirror: Mirror { Mirror(self, children: []) }

    init(from decoder: any Decoder) throws {
        guard let key = PhoneKey(try decoder.singleValueContainer().decode(Data.self)) else { throw PhoneWireError.malformed }
        self = key
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(data)
    }
}

/// The first thing a phone sends.
struct PhoneKnock: Sendable {
    static let bytes = 1 + PhoneID.bytes + PhoneKey.bytes
    let id: PhoneID
    let key: PhoneKey

    init(id: PhoneID, key: PhoneKey) { self.id = id; self.key = key }

    init?(_ data: Data) {
        let data = Data(data)
        guard data.count == Self.bytes, data[0] == UInt8(PhoneWire.version),
              let id = PhoneID(data[1..<(1 + PhoneID.bytes)]), let key = PhoneKey(data[(1 + PhoneID.bytes)...]) else { return nil }
        self.init(id: id, key: key)
    }

    var data: Data { Data([UInt8(PhoneWire.version)]) + id.data + key.data }
}

/// Both ends' TLS settings. A ticket could resume a connection without a new handshake, so there are none.
enum PhoneTLS {
    static func mac(_ identity: sec_identity_t) -> NWParameters {
        let tls = strict()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
        return NWParameters(tls: tls)
    }

    /// The phone's end: it trusts the one Mac whose public key has this hash, and no certificate authority.
    static func phone(pin: Data) -> NWParameters {
        let tls = strict()
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, done in
            let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
            guard let leaf = chain?.first, let key = SecCertificateCopyKey(leaf),
                  let raw = SecKeyCopyExternalRepresentation(key, nil) else { return done(false) }
            done(Self.pin(publicKey: raw as Data) == pin)
        }, DispatchQueue(label: "fleet.phone.pin"))
        return NWParameters(tls: tls)
    }

    /// The hash of a public key's 65 bytes (X9.63).
    static func pin(publicKey: Data) -> Data { Data(SHA256.hash(data: publicKey)) }

    private static func strict() -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        let o = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(o, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(o, .TLSv13)
        sec_protocol_options_set_tls_tickets_enabled(o, false)
        sec_protocol_options_set_tls_resumption_enabled(o, false)
        return tls
    }
}

/// Which addresses count as near: the local network's, link-local ones, and 100.64.0.0/10, which Tailscale uses. The Mac
/// takes connections from no others, and a code that names any other is refused. This Mac's own loopback isn't near.
enum PhoneNet {
    static func near(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let a): return near(v4: [UInt8](a.rawValue))
        case .ipv6(let a): return a.asIPv4.map { near(v4: [UInt8]($0.rawValue)) } ?? near(v6: [UInt8](a.rawValue))
        case .name: return false
        @unknown default: return false
        }
    }

    static func near(v4 a: [UInt8]) -> Bool {
        guard a.count == 4 else { return false }
        switch (a[0], a[1]) {
        case (10, _), (192, 168), (169, 254), (172, 16...31), (100, 64...127): return true
        default: return false
        }
    }

    /// fc00::/7 (unique local, Tailscale's among them) and fe80::/10 (link-local).
    static func near(v6 a: [UInt8]) -> Bool {
        guard a.count == 16 else { return false }
        return a[0] & 0xfe == 0xfc || (a[0] == 0xfe && a[1] & 0xc0 == 0x80)
    }
}

private struct AnyKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

extension Decoder {
    /// A message's fields, once it has this version in `v` and no field but these.
    func strict<K: CodingKey & CaseIterable & RawRepresentable>(_ keys: K.Type, version field: String = "v") throws -> KeyedDecodingContainer<K>
    where K.RawValue == String {
        let all = try container(keyedBy: AnyKey.self)
        guard Set(all.allKeys.map(\.stringValue)).isSubset(of: K.allCases.map(\.rawValue)),
              try all.decode(Int.self, forKey: AnyKey(stringValue: field)!) == PhoneWire.version else { throw PhoneWireError.malformed }
        return try container(keyedBy: K.self)
    }
}
