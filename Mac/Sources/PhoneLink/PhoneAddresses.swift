// Not in the private app's Release build: see PhoneListener.swift.
#if os(macOS) && (DEBUG || FLEET_PUBLIC)
import Foundation
import Network
import SystemConfiguration

/// Where a phone can reach this Mac, for the QR code: its `.local` name, its addresses on the local network, and its
/// Tailscale address. Read from macOS's own lists, with no command run and nothing looked up.
enum PhoneAddresses {
    struct Interface: Equatable {
        let address: String
        /// Another program's tunnel or this Mac's loopback, rather than a network card.
        let tunnel: Bool
    }

    static func here() -> [String] {
        pick(localName: SCDynamicStoreCopyLocalHostName(nil) as String?, interfaces: interfaces())
    }

    /// The `.local` name, then network cards, then Tailscale. A tunnel counts only for an address in 100.64.0.0/10: a work
    /// VPN's address wouldn't reach the phone. An address the Mac gave itself (169.254) is last, since it seldom helps.
    static func pick(localName: String?, interfaces: [Interface]) -> [String] {
        let shared = interfaces.filter { $0.address.hasPrefix("100.") }
        let cards = interfaces.filter { !$0.tunnel && !$0.address.hasPrefix("100.") }
        let own = cards.filter { $0.address.hasPrefix("169.254.") }
        let all = [localName.map { $0.lowercased() + ".local" }].compactMap { $0 }
            + (cards.filter { !own.contains($0) } + shared + own).map(\.address)
        var seen = Set<String>()
        return Array(all.filter { PhoneCode.reachable($0) && seen.insert($0).inserted }.prefix(PhoneCode.mostAddresses))
    }

    /// Every IPv4 address of an interface that's up.
    private static func interfaces() -> [Interface] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var found: [Interface] = []
        var next = first
        while let entry = next?.pointee {
            next = entry.ifa_next
            guard let address = entry.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
                  entry.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let raw = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            guard let ip = IPv4Address(withUnsafeBytes(of: raw) { Data($0) }) else { continue }
            found.append(Interface(address: "\(ip)", tunnel: entry.ifa_flags & UInt32(IFF_POINTOPOINT | IFF_LOOPBACK) != 0))
        }
        return found
    }
}
#endif
