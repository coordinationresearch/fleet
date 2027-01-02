import Foundation


/// The four menu bar items' numbers for the cards on the phone's Fleet tab: the feed's `glance` part. Each item has its
/// own `at`, when its store last read (epoch seconds), and `problem`, the store's own failure line. Built with the
/// functions the items draw with (QuotasItem, PipelineItem, MacsItem, BatteryItem), so the phone shows the item's
/// numbers, not a second reading of them. A nil value is written as null.
///
/// A reading's freshness, for every item and part: a source finer than its item is dated inside the state (macs-history's
/// `longAt` and `hourlyAt`, a Mac with no key in Pipeline's `sessions`, a Mac's `stale_s`); a value whose source failed
/// with no last good time is written null (Pipeline's `last_hour` while a repo's merges are the last read); and every
/// failed source adds its line to the item's `problem`.
struct Glance: Codable, Equatable {
    var v = 1
    var quotas: Quotas?
    var pipeline: Pipeline?
    var macs: Macs?
    var battery: Battery?

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(v, forKey: .v)
        try c.encode(quotas, forKey: .quotas)
        try c.encode(pipeline, forKey: .pipeline)
        try c.encode(macs, forKey: .macs)
        try c.encode(battery, forKey: .battery)
    }

    /// The Quotas item: the Claude subs' percent left this week, the pace multiple in its band, when the runway runs
    /// dry, and one bar per sub in the item's order.
    struct Quotas: Codable, Equatable {
        var at: Double?
        var problem: String?
        var left_pct: Int?
        var pace: Double?
        /// 0 green (inside the band), 1 amber (under the floor), 2 red (over the ceiling).
        var pace_level: Int?
        /// The popover header's words: "lasts the week", "dry in 31h", "dry Fri 9 PM".
        var dry: String?
        var accounts: [Account]
        /// How many of `accounts` lead: the Claude subs, or the one leading in their stead. The rest are Codex and
        /// Devin, which the menu bar draws past its numbers.
        var main: Int? = nil

        struct Account: Codable, Equatable {
            var used: Double
            var pace: Double?
            var full: Bool

            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encode(used, forKey: .used)
                try c.encode(pace, forKey: .pace)
                try c.encode(full, forKey: .full)
            }
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(at, forKey: .at)
            try c.encode(problem, forKey: .problem)
            try c.encode(left_pct, forKey: .left_pct)
            try c.encode(pace, forKey: .pace)
            try c.encode(pace_level, forKey: .pace_level)
            try c.encode(dry, forKey: .dry)
            try c.encode(accounts, forKey: .accounts)
            try c.encode(main, forKey: .main)
        }
    }

    /// The Pipeline item: merges and lands per hour by project for the last 8 hours, the last hour's count over the land
    /// queue, and the sessions working now.
    struct Pipeline: Codable, Equatable {
        var at: Double?
        var problem: String?
        var last_hour: Int?
        /// The bars' projects, bottom up.
        var projects: [String]
        /// 8 rows, oldest first, each a count per name in `projects`.
        var hours: [[Int]]
        var queue: Queue?
        /// Sessions working now, by hosts.json key.
        var sessions: [String: Int]
        var cloud: Int
        var stuck: Int

        struct Queue: Codable, Equatable {
            var count: Int
            /// landing, waiting, late or stopped.
            var state: String
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(at, forKey: .at)
            try c.encode(problem, forKey: .problem)
            try c.encode(last_hour, forKey: .last_hour)
            try c.encode(projects, forKey: .projects)
            try c.encode(hours, forKey: .hours)
            try c.encode(queue, forKey: .queue)
            try c.encode(sessions, forKey: .sessions)
            try c.encode(cloud, forKey: .cloud)
            try c.encode(stuck, forKey: .stuck)
        }
    }

    /// The Macs item: one entry per Mac in the phone's order, the daily Mac first.
    struct Macs: Codable, Equatable {
        var at: Double?
        var problem: String?
        var macs: [Mac]

        struct Mac: Codable, Equatable {
            /// hosts.json's key and label.
            var key: String
            var name: String
            var role: String?
            var color: String?
            /// hosts.json's SF Symbol, its shape on every surface.
            var symbol: String?
            /// calm, busy, overloaded or unreachable.
            var status: String
            var per_core: Double?
            var load_level: Int
            var free_gb: Double?
            var free_level: Int
            /// The graph's corner (MacsItem.flag): 0 none, 1 amber, 2 red.
            var mark: Int
            /// Set when the entry is the Mac's last good reading, this many seconds old.
            var stale_s: Int?
            var tailscale: String?

            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encode(key, forKey: .key)
                try c.encode(name, forKey: .name)
                try c.encode(role, forKey: .role)
                try c.encode(color, forKey: .color)
                try c.encode(symbol, forKey: .symbol)
                try c.encode(status, forKey: .status)
                try c.encode(per_core, forKey: .per_core)
                try c.encode(load_level, forKey: .load_level)
                try c.encode(free_gb, forKey: .free_gb)
                try c.encode(free_level, forKey: .free_level)
                try c.encode(mark, forKey: .mark)
                try c.encode(stale_s, forKey: .stale_s)
                try c.encode(tailscale, forKey: .tailscale)
            }
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(at, forKey: .at)
            try c.encode(problem, forKey: .problem)
            try c.encode(macs, forKey: .macs)
        }
    }

    /// The Battery item, for the daily Mac.
    struct Battery: Codable, Equatable {
        var at: Double?
        var problem: String?
        /// The Mac's hosts.json label.
        var mac: String?
        var pct: Int?
        /// battery, charging, full (on the charger, not charging) or draining.
        var state: String?
        /// Older phones label charging minutes "to full". Send a limited charge as a pair they can skip.
        var minutes: Double?
        struct Target: Codable, Equatable {
            var pct: Int
            var minutes: Double
        }
        var target: Target? = nil
        /// BatteryItem.level: 0 plain, 1 amber, 2 red.
        var level: Int
        /// The battery saver's mode: out, check-in, or nil.
        var mode: String?

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(at, forKey: .at)
            try c.encode(problem, forKey: .problem)
            try c.encode(mac, forKey: .mac)
            try c.encode(pct, forKey: .pct)
            try c.encode(state, forKey: .state)
            try c.encode(minutes, forKey: .minutes)
            try c.encodeIfPresent(target, forKey: .target)
            try c.encode(level, forKey: .level)
            try c.encode(mode, forKey: .mode)
        }
    }

    /// The newest of the items' `at`, the glance file's own.
    var at: Double? { [quotas?.at, pipeline?.at, macs?.at, battery?.at].compactMap { $0 }.max() }
}

// MARK: building each item

extension Glance {
    /// The Quotas item from what the menu bar draws: the bars before the percent sorted by what's left, as the item
    /// draws them, then Codex and Devin; the percent across the first group; and the picked window's pace in its band.
    static func quotas(claude: [Sub], others: [Sub], expectedClaude: Int = 0, pace: (ratio: Double, zone: Band.Zone)?,
                       dry: String?, at: Date?, problem: String?) -> Quotas {
        let (main, rest) = QuotasItem.bars(claude: claude, others: others, expectedClaude: expectedClaude)
        let bars = main.sorted { $0.left > $1.left } + rest
        let level = pace.map { paceLevel($0.zone) }
        return Quotas(at: at?.timeIntervalSince1970, problem: problem, left_pct: main.isEmpty ? nil : Fleet(subs: main).percentLeft,
                      pace: Self.number(pace?.ratio, 100), pace_level: level, dry: dry,
                      accounts: bars.map { Quotas.Account(used: Self.number($0.weekUsed, 10) ?? 0, pace: Self.number($0.pace, 10), full: $0.isFull) },
                      main: main.count)
    }

    /// A number for the glance, rounded to 1/`per`, or nil (null in the file) when there's none or it isn't finite, which
    /// JSON can't hold.
    static func number(_ v: Double?, _ per: Double? = nil) -> Double? {
        guard let v, v.isFinite else { return nil }
        return per.map { (v * $0).rounded() / $0 } ?? v
    }

    /// The pace's color as a level, from 0 inside the band.
    static func paceLevel(_ zone: Band.Zone) -> Int {
        switch zone {
        case .inside: 0
        case .under: 1
        case .over: 2
        }
    }

    /// The Quotas item from the store, with the header's dry line when it shows one (two or more Claude subs, and no unknown pool). Its
    /// `at` is the oldest last good read among the providers it draws a bar for: the store keeps a provider's last
    /// reading when a read fails and dates the store by any provider that answered, so a Claude that stopped answering
    /// beside a Codex that didn't would otherwise read as fresh. `problem` names the provider that failed.
    @MainActor
    static func quotas(_ store: QuotasStore, now: Date) -> Quotas {
        let subs = store.fleet.subs
        var dry: String?
        if subs.count > 1, !poolUnknown(store, now: now) {
            let runway = Runway.project(subs: subs, rates: store.runwayRates(minutes: store.pickedMinutes, now: now), extraSubs: 0, now: now)
            dry = QuotasView.dry(runway.dryHours.first, now: now)
        }
        return quotas(claude: store.claude, others: store.others, expectedClaude: store.expected.claude, pace: QuotasItem.pace(store),
                      dry: dry, at: readAt(drawn: store.claude + store.others, readAt: store.readAt) ?? store.updatedAt,
                      problem: store.problem)
    }

    /// Whether the header leads with the pool and it reads "?", with no forecast beside it.
    @MainActor
    static func poolUnknown(_ store: QuotasStore, now: Date) -> Bool {
        return false
    }

    /// The oldest last good read among the subs drawn, or nil when none is drawn: a sub read apart from its kind by its
    /// own `readAt`, every other by its provider's.
    static func readAt(drawn: [Sub], readAt: [Sub.Kind: Date]) -> Date? {
        Sub.oldestRead(drawn, readAt: readAt)
    }

    /// The Pipeline item: the last 8 of the item's 24 hours, turned into one row per hour, and the sessions working on
    /// each Mac that answered Live's last read, 0 included; a Mac that didn't is left out rather than counted as 0. The
    /// item has one `at`, so when Live's read (`liveAt`) is older than Pipeline's, the item is dated by Live's.
    /// `problem` joins every line that applies, the store's own first: Live never read, Live missed its 30-second reads
    /// for over 90 seconds, a Mac Live didn't read, and a repo whose merges are fleet.py's last good count because
    /// GitHub didn't answer. fleet.py gives no time for that count, so `last_hour` is null while one is.
    static func pipeline(_ r: PipelineReading?, macs: [LiveSeries.MacNow]?, liveAt: Date?, hosts: [Host], at: Date?, problem: String?,
                         now: Date) -> Pipeline {
        let day = PipelineItem.day24(r, now: now)
        let hours = (16..<24).map { i in day.map { $0.indices.contains(i) ? $0[i] : 0 } }
        var sessions: [String: Int] = [:], missing: [String] = []
        for host in hosts {
            let own = (macs ?? []).filter { Host.this(hosts, names: [$0.host])?.key == host.key }
            if own.isEmpty {
                missing.append(host.name)
            } else {
                sessions[host.key] = own.reduce(0) { $0 + $1.sessions }
            }
        }
        var at = at, lines = problem.map { [$0] } ?? []
        if macs != nil {
            if let read = at, let liveAt { at = min(read, liveAt) }
            if let liveAt, now.timeIntervalSince(liveAt) > 90 { lines.append("Live's session counts stopped updating") }
            if !missing.isEmpty { lines.append("Live didn't read \(missing.joined(separator: ", "))'s sessions") }
        } else {
            lines.append("Live hasn't read the sessions")
        }
        let stale = (r?.merges ?? [:]).filter { $0.value.stale == true }.keys.sorted()
        if !stale.isEmpty { lines.append("GitHub didn't answer for \(stale.map(ProjectName.title).joined(separator: ", ")): merges are the last read") }
        return Pipeline(at: at?.timeIntervalSince1970, problem: lines.isEmpty ? nil : lines.joined(separator: "; "),
                        last_hour: r?.lastHour, projects: PipelineItem.barProjects, hours: hours,
                        queue: r.map { Pipeline.Queue(count: PipelineItem.queueCount($0.queue), state: PipelineItem.queueState($0.queue)) },
                        sessions: sessions, cloud: r?.building.count ?? 0, stuck: r?.stuck.count ?? 0)
    }

    /// The Macs item: each Mac's top and bottom numbers with their levels and the graph's corner. The phone's order is
    /// hosts.json's with the daily Mac first, so the Mac this Fleet runs on, which menu.py's reading puts first here,
    /// goes back to its place.
    static func macs(_ r: MacsReading?, hosts: [Host], at: Date?, problem: String?, now: Date) -> Macs {
        let all = r?.macs ?? []
        let ordered = all.filter { $0.role == "daily" } + all.filter { $0.role != "daily" }
        return Macs(at: at?.timeIntervalSince1970, problem: problem, macs: ordered.map { m in
            Macs.Mac(key: m.key, name: m.name, role: m.role, color: m.color, symbol: m.symbol, status: m.status,
                     per_core: Self.number(m.per_core, 100), load_level: m.loadLevel,
                     free_gb: Self.number(m.free_gb, 10), free_level: m.freeLevel,
                     mark: MacsItem.flag(m, now: now.timeIntervalSince1970), stale_s: m.stale_s,
                     tailscale: hosts.first { $0.key == m.key }?.tailscale)
        })
    }

    /// The Battery item: the percent, minutes to the target while charging and minutes left otherwise, the numbers' level
    /// against the charge limit, and the saver's mode when it's on.
    static func battery(_ r: BatteryReading?, minutesLeft: Double?, charge: BatteryMath.Charge?, limit: LimitState, saver: String?,
                        mac: String?, at: Date?) -> Battery {
        let minutes = r?.state == .charging ? charge?.minutes : minutesLeft
        let rounded = Self.number(minutes, 10)
        var target: Battery.Target?
        if r?.state == .charging, let charge, charge.target < 100, let rounded {
            target = .init(pct: charge.target, minutes: rounded)
        }
        let state = r.map { batteryState($0.state) }
        return Battery(at: at?.timeIntervalSince1970, problem: r == nil ? "No battery reading" : nil, mac: mac, pct: r?.pct, state: state,
                       minutes: target == nil ? rounded : nil, target: target,
                       level: r.map { BatteryItem.level($0, minutes: minutes, limit: limit) } ?? 0,
                       mode: saver == "out" || saver == "check-in" ? saver : nil)
    }

    /// The glance's word for each state: on the charger and not charging is "full".
    static func batteryState(_ s: BatteryReading.State) -> String {
        switch s {
        case .ac: "full"
        case .charging: "charging"
        case .battery: "battery"
        case .draining: "draining"
        }
    }

    @MainActor
    static func battery(_ store: BatteryStore, mac: String?) -> Battery {
        battery(store.reading, minutesLeft: store.minutesLeft?.minutes, charge: store.chargeEstimate,
                limit: store.limitState, saver: store.saver?.mode, mac: mac, at: store.updatedAt)
    }
}
