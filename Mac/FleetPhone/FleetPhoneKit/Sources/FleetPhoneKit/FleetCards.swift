import Foundation


public enum Ink: Equatable, Hashable, Sendable {
    case plain
    case dim
    case good
    case warn
    case bad
    case landing
    case cloud
    case host(String?)
    case project(String)
    case mode(String)

    public static func level(_ level: Int) -> Ink { level >= 2 ? .bad : level == 1 ? .warn : .plain }

    public var isState: Bool {
        switch self {
        case .good, .warn, .bad, .landing, .mode: true
        case .plain, .dim, .cloud, .host, .project: false
        }
    }

    public func when(fresh: Bool) -> Ink { fresh || !isState ? self : .plain }
}

public struct QuotasCard: Equatable, Sendable {
    public struct Bar: Equatable, Sendable {
        public var left: Double
        public var tick: Double?
        public var full: Bool
    }

    public var left: String
    public var leftInk: Ink
    public var pace: String?
    public var paceInk: Ink
    public var dry: String?
    public var dryInk: Ink
    public var bars: [Bar]
    public var others: [Bar]
    public var room: String?
    public var roomShort: String?

    public init(_ q: Glance.Quotas) {
        left = q.leftPct.map { "\($0)%" } ?? "–%"
        leftInk = (q.leftPct.map { $0 < 15 } ?? false) ? .warn : .plain
        pace = q.pace.map { String(format: "%.1f×", min($0, 9.9)) }
        paceInk = switch q.paceLevel ?? 0 { case 1: .warn; case 2...: .bad; default: .good }
        dry = q.dry
        dryInk = (q.dry ?? "").hasPrefix("dry") ? .bad : .good
        let all = q.accounts.map { a in
            Bar(left: min(1, max(0, 100 - a.used) / 100), tick: a.pace.map { min(1, max(0, (100 - $0) / 100)) }, full: a.full)
        }
        let lead = q.main.map { min(max($0, 0), all.count) } ?? all.count
        bars = Array(all.prefix(lead))
        others = Array(all.dropFirst(lead))
        let open = q.accounts.prefix(lead).filter { !$0.full }.count
        room = lead == 0 ? nil : "\(open) of \(lead) have room"
        roomShort = lead == 0 ? nil : "\(open)/\(lead)"
    }
}

public struct PipelineCard: Equatable, Sendable {
    public var projects: [String]
    public var hours: [[Int]]
    public var top: Int
    public var lastHour: String
    public var queueMark: String
    public var queueInk: Ink
    public var queueCount: String?
    public var queueCountInk: Ink
    public var squares: [Ink]
    public var counts: [Count]
    public var working: Int?
    public var stuck: Int
    public var sessionsLine: String?

    public struct Count: Equatable, Sendable {
        public var label: String
        public var n: Int
        public var ink: Ink
    }

    public static let rows = 8

    public init(_ p: Glance.Pipeline, macs: [Glance.Macs.Mac] = []) {
        projects = p.projects
        let width = p.projects.count
        let shown = p.hours.suffix(Self.rows).map { row in Array((row + Array(repeating: 0, count: max(0, width - row.count))).prefix(width)) }
        hours = Array(repeating: Array(repeating: 0, count: width), count: Self.rows - shown.count) + shown
        top = max(hours.map { $0.reduce(0, +) }.max() ?? 0, 4)
        lastHour = p.lastHour.map(String.init) ?? "–"
        switch p.queue {
        case nil:
            (queueMark, queueInk, queueCount, queueCountInk) = ("Q", .dim, "–", .dim)
        case let q? where q.state == "stopped":
            (queueMark, queueInk, queueCount, queueCountInk) = ("Q!", .bad, nil, .bad)
        case let q?:
            let digits: Ink = q.count == 0 ? .dim : .plain
            let mark: Ink = switch q.state { case "late": .warn; case "landing": .landing; default: digits }
            (queueMark, queueInk, queueCount, queueCountInk) = ("Q", mark, "\(q.count)", digits)
        }
        let known = Set(macs.map(\.key))
        let order = macs.map { ($0.key, $0.name, Ink.host($0.color)) }
            + p.sessions.keys.filter { !known.contains($0) }.sorted().map { ($0, $0, Ink.host(nil)) }
        let perMac = order.compactMap { key, name, ink -> Count? in
            let n = p.sessions[key] ?? 0
            return n > 0 ? Count(label: name, n: n, ink: ink) : nil
        }
        var room = 999
        squares = ([(Ink.bad, p.stuck)] + perMac.map { ($0.ink, $0.n) } + [(.cloud, p.cloud)]).flatMap { ink, n in
            let n = min(max(n, 0), room)
            room -= n
            return Array(repeating: ink, count: n)
        }
        stuck = p.stuck
        counts = perMac + (p.cloud > 0 ? [Count(label: "cloud", n: p.cloud, ink: .cloud)] : [])
            + (p.stuck > 0 ? [Count(label: "stuck", n: p.stuck, ink: .bad)] : [])
        let unread = macs.filter { p.sessions[$0.key] == nil }.map(\.name)
        if p.sessions.isEmpty || macs.isEmpty || !p.sessions.keys.allSatisfy(known.contains) {
            sessionsLine = "Sessions not read"
        } else if !unread.isEmpty {
            sessionsLine = "Not read: " + unread.joined(separator: ", ")
        } else {
            sessionsLine = counts.isEmpty ? "No sessions working" : nil
        }
        let everyMacRead = sessionsLine == nil || sessionsLine == "No sessions working"
        working = everyMacRead ? perMac.map(\.n).reduce(p.cloud, +) : nil
    }
}

public struct MacsCard: Equatable, Sendable {
    public struct Row: Equatable, Sendable, Identifiable {
        public var id: String
        public var name: String
        public var symbol: String
        public var hostInk: Ink
        public var load: String
        public var loadInk: Ink
        public var free: String
        public var freeInk: Ink
        public var tileInk: Ink
        public var mark: Ink?
        public var off: Bool
        public var held: String?
        public var heldStale: Bool
        public var status: String?
        public var perCore: Double?
    }

    public var rows: [Row]

    public init(_ m: Glance.Macs) {
        rows = m.macs.map { mac in
            let off = mac.off
            let heldStale = mac.staleS.map { Double($0) >= GlanceItem.macs.staleAfter } ?? false
            let fresh = !heldStale
            return Row(id: mac.key, name: mac.name, symbol: mac.symbol ?? (mac.role == "daily" ? "laptopcomputer" : "server.rack"),
                       hostInk: .host(mac.color),
                       load: MacsCard.loadText(mac.perCore), loadInk: off ? .dim : Ink.level(mac.loadLevel).when(fresh: fresh),
                       free: MacsCard.freeText(mac.freeGb), freeInk: off ? .dim : Ink.level(mac.freeLevel).when(fresh: fresh),
                       tileInk: off ? .dim : Ink.level(mac.loadLevel).when(fresh: fresh),
                       mark: off || mac.mark <= 0 ? nil : Ink.level(mac.mark).when(fresh: fresh),
                       off: off, held: mac.staleS.map { Freshness.old(Double($0)) }, heldStale: heldStale,
                       status: mac.status, perCore: off ? nil : mac.perCore)
        }
    }

    public static func loadText(_ pc: Double?) -> String {
        guard let pc else { return "--" }
        return pc < 9.95 ? String(format: "%.1f", pc) : String(format: "%.0f", pc)
    }

    public static func freeText(_ gb: Double?) -> String { gb.map { "\(Int(held: $0.rounded()))" } ?? "--" }
}

public struct BatteryCard: Equatable, Sendable {
    public var mac: String?
    public var pct: String
    public var ink: Ink
    public var time: String?
    public var timeLabel: String?
    public var state: String
    public var symbol: String
    public var symbolInk: Ink
    public var mode: Mode?

    public struct Mode: Equatable, Sendable {
        public var symbol: String
        public var word: String
        public var ink: Ink
    }

    public init(_ b: Glance.Battery) {
        mac = b.mac
        pct = b.pct.map { "\($0)%" } ?? "–%"
        ink = Ink.level(b.level)
        let clock = b.minutes.map(BatteryCard.clock)
        switch b.state {
        case "charging":
            let label = b.target.map { "to \($0)%" } ?? "to full"
            (state, symbol, symbolInk, time, timeLabel) = ("Charging", "bolt.fill", .plain, clock, clock == nil ? nil : label)
        case "draining":
            (state, symbol, symbolInk, time, timeLabel) = ("Draining on the charger", "bolt.fill", .warn, clock ?? "–:––", "left")
        case "full":
            (state, symbol, symbolInk, time, timeLabel) = ("On the charger", "powerplug.fill", .plain, nil, nil)
        case "battery":
            (state, symbol, symbolInk, time, timeLabel) = ("On battery", BatteryCard.symbol(b.pct), ink, clock ?? "–:––", "left")
        default:
            (state, symbol, symbolInk, time, timeLabel) = (b.state ?? "No state", BatteryCard.symbol(b.pct), .plain, clock, nil)
        }
        mode = switch b.mode {
        case "out": Mode(symbol: "leaf.fill", word: "Out mode", ink: .mode("out"))
        case "check-in": Mode(symbol: "moon.fill", word: "Check-in mode", ink: .mode("check-in"))
        default: nil
        }
    }

    public static func clock(_ minutes: Double) -> String {
        let m = max(0, Int(held: minutes.rounded()))
        return "\(m / 60):" + String(format: "%02d", m % 60)
    }

    static func symbol(_ pct: Int?) -> String {
        guard let pct else { return "battery.0percent" }
        let step = pct >= 88 ? 100 : pct >= 63 ? 75 : pct >= 38 ? 50 : pct >= 13 ? 25 : 0
        return "battery.\(step)percent"
    }
}
