import Foundation
import Network

/// What the QR code on the Mac holds. Both apps compile this file. It isn't a link: another app could register a link's
/// scheme and take the key.
///
/// `{"at":["studio.local","192.168.1.20"],"fleet":1,"key":"<32 bytes>","name":"Studio","pin":"<32 bytes>","port":41837}`
struct PhoneCode: Codable, Equatable, Sendable {
    static let limit = 1024
    static let mostAddresses = 8

    let name: String
    let port: UInt16
    /// Where the Mac may answer: a `.local` name and addresses that are near (PhoneNet). The phone tries them all.
    let addresses: [String]
    /// The hash of the Mac's public key.
    let pin: Data
    /// The one-time key.
    let key: PhoneKey

    /// Nil when there's nowhere to reach the Mac, or a value the decoder would refuse.
    init?(name: String, port: UInt16, addresses: [String], pin: Data, key: PhoneKey) {
        let addresses = Array(addresses.filter(Self.reachable).prefix(Self.mostAddresses))
        guard !addresses.isEmpty, port >= 1024, pin.count == 32 else { return nil }
        self.name = PhoneWire.name(name, or: "Mac")
        self.port = port
        self.addresses = addresses
        self.pin = pin
        self.key = key
    }

    var text: String { get throws { String(decoding: try PhoneWire.encode(self), as: UTF8.self) } }

    /// Reads a scanned code. Anything unexpected is refused whole: another version, an unknown field, or an address that
    /// isn't near, so a code can't send the phone to a server on the internet.
    init(text: String) throws { self = try PhoneWire.decode(PhoneCode.self, from: Data(text.utf8), limit: Self.limit) }

    private enum Keys: String, CodingKey, CaseIterable { case fleet, name, port, at, pin, key }

    init(from decoder: any Decoder) throws {
        let c = try decoder.strict(Keys.self, version: Keys.fleet.rawValue)
        let at = try c.decode([String].self, forKey: .at)
        guard at.count <= Self.mostAddresses, at.allSatisfy(Self.reachable),
              let code = PhoneCode(name: try c.decode(String.self, forKey: .name), port: try c.decode(UInt16.self, forKey: .port),
                                   addresses: at, pin: try c.decode(Data.self, forKey: .pin), key: try c.decode(PhoneKey.self, forKey: .key))
        else { throw PhoneWireError.malformed }
        self = code
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(PhoneWire.version, forKey: .fleet)
        try c.encode(name, forKey: .name)
        try c.encode(port, forKey: .port)
        try c.encode(addresses, forKey: .at)
        try c.encode(pin, forKey: .pin)
        try c.encode(key, forKey: .key)
    }

    /// `studio.local`, or a near address written in full. IPv4Address also reads short forms such as "10.1", so the text
    /// has to be the one the address itself prints.
    static func reachable(_ address: String) -> Bool {
        if address.hasSuffix(".local") {
            let label = address.dropLast(6)
            return (1...63).contains(label.utf8.count) && label.utf8.allSatisfy {
                (0x30...0x39).contains($0) || (0x61...0x7a).contains($0) || $0 == 0x2d
            }
        }
        if let a = IPv4Address(address) { return "\(a)" == address && PhoneNet.near(v4: [UInt8](a.rawValue)) }
        if let a = IPv6Address(address) { return "\(a)" == address && a.asIPv4 == nil && PhoneNet.near(v6: [UInt8](a.rawValue)) }
        return false
    }
}
