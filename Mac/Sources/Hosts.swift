import Foundation
#if os(macOS)
import SystemConfiguration
#else
import Observation
#endif

/// Your Macs, from mac-load's hosts.json, the list `heavy` and the screen helper
/// use too. A new Mac needs only an entry there: its key is the start of its
/// hostname unless its `hostnames` list names the starts to match instead
/// (Nova holds "Laptop", the daily role, since 2026-11-25; Ember holds "Server"
/// under its new name and its old one, Server-MacBook-Pro), `label` is your name for it (Atlas, Ember), and
/// `ssh` the alias the other Macs reach it by.
/// `name` is the older word the hooks use ("the worker"), shown only when an
/// entry has no label.
struct Host: Equatable, Sendable {
    var key: String
    var name: String
    var ssh: String
    var role: String = "worker"
    var hostnames: [String] = []
    /// The worker that runs agent-driven UI, and where Check-in mode moves sessions (the battery saver's target).
    var ui = false
    /// Its tailnet name, where its screen helper answers (`<tailscale>.example.ts.net`).
    var tailscale: String?
    /// hosts.json's color name, which every view that tells the Macs apart draws it in.
    var color: String?
    /// Its ParaDev host id, as the launcher's status file names it.
    var hostID: String?
    /// False for a Mac no Claude session runs on (hosts.json's `"sessions": false`, the rented VForge since
    /// 2026-12-19), so the Claude accounts card doesn't ask for logins there.
    var sessions = true

    private struct Entry: Decodable {
        var name: String?; var label: String?; var ssh: String?; var role: String?; var hostnames: [String]?; var ui: Bool?
        var tailscale: String?; var color: String?; var hostID: String?; var sessions: Bool?

        enum CodingKeys: String, CodingKey {
            case name, label, ssh, role, hostnames, ui, tailscale, color, sessions
            case hostID = "host_id"
        }
    }

    static func parse(_ data: Data) -> [Host] {
        guard let all = try? JSONDecoder().decode([String: Entry].self, from: data) else { return [] }
        return all.compactMap { key, e in
            e.ssh.map { Host(key: key, name: e.label ?? e.name ?? key, ssh: $0, role: e.role ?? "worker",
                             hostnames: e.hostnames ?? [], ui: e.ui ?? false, tailscale: e.tailscale, color: e.color,
                             hostID: e.hostID, sessions: e.sessions ?? true) }
        }.sorted { $0.key < $1.key }
    }

    /// The installed copy first, outside the Desktop; the source folder as a fallback.
    static func all() -> [Host] {
        for dir in [Readers.macLoadInstalled, Readers.macLoad] {
            if let data = try? Data(contentsOf: dir.appendingPathComponent("hosts.json")) {
                let hosts = parse(data)
                if !hosts.isEmpty { return hosts }
            }
        }
        return []
    }

    /// The hosts.json beside a menu.py (the copy Fleet runs), else `all()`.
    static func near(menu: String) -> [Host] {
        let path = ((menu as NSString).deletingLastPathComponent as NSString).appendingPathComponent("hosts.json")
        if let data = FileManager.default.contents(atPath: path) {
            let hosts = parse(data)
            if !hosts.isEmpty { return hosts }
        }
        return all()
    }

    /// This Mac's names, the LocalHostName first: the hostname follows the network ("Mac-27.lan"). From gethostname,
    /// because ProcessInfo's hostName looks this Mac up in DNS, and macOS then asks for local network access.
    static var localNames: [String] {
        #if os(macOS)
        return [SCDynamicStoreCopyLocalHostName(nil) as String?, hostname].compactMap { $0 }
        #else
        // Not a Mac, so none of hosts.json's.
        return []
        #endif
    }

    private static var hostname: String? {
        var name = [UInt8](repeating: 0, count: 256)
        let ok = name.withUnsafeMutableBytes { gethostname($0.baseAddress!.assumingMemoryBound(to: CChar.self), 255) == 0 }
        return ok ? String(decoding: name.prefix { $0 != 0 }, as: UTF8.self) : nil
    }

    /// The entry for the Mac with these names, as mac-load's hostload.match_mac picks it: the first name
    /// that starts with one of an entry's `hostnames`, or its key when it has none.
    static func this(_ hosts: [Host], names: [String] = localNames) -> Host? {
        for name in names.map({ $0.lowercased() }) {
            if let hit = hosts.first(where: { h in
                (h.hostnames.isEmpty ? [h.key] : h.hostnames).contains { name.hasPrefix($0.lowercased()) }
            }) { return hit }
        }
        return nil
    }

    /// The names of the `hosts` that none of `answered`, the hostnames a reading came from, belongs to.
    static func silent(_ hosts: [Host], answered: [String]) -> [String] {
        let heard = Set(answered.compactMap { this(hosts, names: [$0])?.key })
        return hosts.filter { !heard.contains($0.key) }.map(\.name)
    }

    /// Every Mac but this one.
    static func others(_ hosts: [Host], hostname: String? = nil) -> [Host] {
        let here = this(hosts, names: hostname.map { [$0] } ?? localNames)
        return hosts.filter { $0.key != here?.key }
    }
}

#if !os(macOS)
/// The Macs as the phone knows them. It has no hosts.json, so its copy of the stores (FleetFeed) sets them from the
/// feed's glance, and the Pipeline screen names and colors each Mac's sessions with them (SessionBand.macs). A view
/// that reads them draws again when they arrive.
@MainActor
@Observable
final class PhoneHosts {
    static let shared = PhoneHosts()
    var hosts: [Host] = []
}
#endif

/// Each other Mac's cswap logins, read over SSH from cswap's usage cache, a plain
/// file, so it needs no keychain. A login cswap struck as dead there needs
/// `claude auth login` and `cswap add` on that Mac.
enum RemoteLogins {
    /// Per Mac, each account's email and whether its login is dead. A Mac that
    /// didn't answer is left out.
    struct Reading: Equatable, Sendable { var host: Host; var dead: [String: Bool] }

    private struct Cache: Decodable { var accounts: [String: Row] }
    private struct Row: Decodable { var email: String?; var authDeadStrikes: Int? }

    static func parse(_ data: Data) -> [String: Bool]? {
        guard let cache = try? JSONDecoder().decode(Cache.self, from: data) else { return nil }
        var out: [String: Bool] = [:]
        for row in cache.accounts.values { if let e = row.email { out[e] = (row.authDeadStrikes ?? 0) >= 1 } }
        return out
    }

    /// The Macs whose logins count: the others that run sessions. A Mac with none needs no login, and asking for one
    /// there put "Not on VForge" on every account.
    static func hosts(_ all: [Host], hostname: String? = nil) -> [Host] { Host.others(all, hostname: hostname).filter(\.sessions) }

    static func read(_ hosts: [Host]) async -> [Reading] {
        await withTaskGroup(of: Reading?.self) { group in
            for host in hosts {
                group.addTask {
                    guard let data = await Readers.run("/usr/bin/ssh", ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", host.ssh,
                                                                     "cat ~/.claude-swap-backup/cache/usage.json"], timeout: 20),
                          let dead = parse(data) else { return nil }
                    return Reading(host: host, dead: dead)
                }
            }
            var out: [Reading] = []
            for await r in group { if let r { out.append(r) } }
            return out.sorted { $0.host.key < $1.host.key }
        }
    }

    /// Marks each sub with the Macs where its login is dead or missing.
    static func annotate(_ subs: [Sub], with readings: [Reading]) -> [Sub] {
        subs.map { sub in
            guard let email = sub.email else { return sub }
            var s = sub
            for r in readings {
                switch r.dead[email] {
                case .some(true): s.loginExpiredOn.append(r.host.name)
                case .none: s.missingOn.append(r.host.name)
                case .some(false): break
                }
            }
            if !s.loginExpiredOn.isEmpty { s.extras.append("Login expired on " + s.loginExpiredOn.joined(separator: ", ")) }
            if !s.missingOn.isEmpty { s.extras.append("Not on " + s.missingOn.joined(separator: ", ")) }
            return s
        }
    }
}
