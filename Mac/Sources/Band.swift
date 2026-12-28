import Foundation

/// The pace that wastes nothing and the pace that doesn't run dry, in points an hour. cswap spends the account that resets soonest first, so every
/// reset is a deadline: the points left on it and on every account resetting before it must be gone by then.
/// `docs/plans/zero-waste.md` has the plan.
struct Band: Equatable, Sendable, Codable {
    struct Deadline: Equatable, Sendable, Codable {
        var name: String
        /// The account's `Sub.id`, since two accounts can show the same name. Nil from a Mac before 2026-12-26.
        var account: String?
        var reset: Date
        /// Points left on this account.
        var left: Double
        /// Points left on it and on every account resetting before it, and the weeks free resets gave back that end by then.
        var cumulative: Double
        var hours: Double
        /// Points the forecast spends by this reset.
        var forecast: Double
        /// The account's weekly reset, when `reset` is an unused free reset lapsing before it (Offer.deadline).
        var week: Date?
        /// Hours until the account's own weekly reset.
        var refill: Double { hours + (week?.timeIntervalSince(reset) ?? 0) / 3600 }
        /// Points an hour, from now to this reset, that spend everything due by then.
        var needed: Double { cumulative / hours }
        /// Points the forecast leaves to expire here.
        var short: Double { max(0, cumulative - forecast) }
    }

    /// Soonest first.
    var deadlines: [Deadline]
    /// The weeks unused free resets give back, each due at its account's weekly reset. Nil in a feed from an older build.
    var returned: [Deadline]? = nil
    /// Everything with an end: the accounts' points now, and the weeks given back.
    private var due: [Deadline] { deadlines + (returned ?? []) }
    /// The steady pace that wastes nothing this week: the most any deadline needs.
    var floor: Double
    /// The steady pace that just reaches the leanest reset with nothing left.
    var ceiling: Double
    /// The fastest steady pace that never runs dry over the coming week, spending the account that resets soonest first, as
    /// cswap does, so what expires on the way isn't counted on. `ceiling` never goes under the floor, which a reset an hour
    /// away can set at many times this. Nil with no account read.
    var lasting: Double? {
        guard !deadlines.isEmpty else { return nil }
        let week = Sub.week / 3600, sum = deadlines.reduce(0) { $0 + $1.left } + 100 * Double(resets.count + deadlines.count)
        var low = 0.0, high = sum / week
        for _ in 0..<40 {
            let mid = (low + high) / 2
            if lasts(mid) { low = mid } else { high = mid }
        }
        return low
    }
    /// Whether `perHour` finds points in every hour of the coming week: each account's own until its reset, then a new 100.
    private func lasts(_ perHour: Double) -> Bool {
        let week = Sub.week / 3600, given = Set(resets.map(\.refill))
        let accounts = deadlines.map { (reset: $0.refill, left: $0.left + ($0.week != nil && given.contains($0.refill) ? 100 : 0)) }.sorted { $0.reset < $1.reset }
        // In the order they're spent: each account's points now, by its reset, then its next week's, which open at that reset.
        var pots = accounts.map { (opens: 0.0, ends: $0.reset, left: $0.left) } + accounts.map { (opens: $0.reset, ends: $0.reset + week, left: 100.0) }
        var at = 0.0
        for end in accounts.map(\.reset).filter({ $0 < week }) + [week] {
            var need = perHour * (end - at)
            for i in pots.indices where pots[i].opens <= at && pots[i].ends >= end && need > 0 {
                let take = min(need, pots[i].left)
                pots[i].left -= take; need -= take
            }
            if need > 1e-6 { return false }
            at = end
        }
        return true
    }
    /// The fastest pace right now that can't run dry before the floor's reset and still leaves every later leg its own
    /// pace. A floor set by a reset hours away ends there and the pace drops after it, so it stops a fifth over the floor,
    /// except while free resets are unused: the points they give back are there to spend before they end. Only for a rate
    /// of the last few hours: held all week it runs dry.
    var ceilingNow: Double {
        let legs = legs, counted = deadlines.filter { $0.refill >= Self.soonest }
        guard let leg = legs.first else { return ceiling }
        let there = Self.there(deadlines), returns = resets
        let brief = counted.map { d in
            let later = legs.dropFirst().reduce(0) { $0 + $1.needed * max(0, min(d.refill, $1.hours) - ($1.hours - $1.lasts)) }
            return (there(d) - later) / min(d.refill, leg.hours)
        }.min() ?? 0
        let most = returns.map(\.hours).max().map { (deadlines.reduce(0) { $0 + $1.left } + 100 * Double(returns.count)) / $0 }
        return max(ceiling, min(brief, most ?? floor * 1.2))
    }
    /// The accounts with an unused free reset. Each is counted as used once the account runs out, or by its end.
    var resets: [Deadline] { Self.resets(deadlines) }
    private static func resets(_ deadlines: [Deadline]) -> [Deadline] {
        deadlines.filter { $0.week != nil && $0.hours >= soonest }
    }
    /// Before each weekly reset the fleet can spend what's left now, a week for each unused free reset, and every week
    /// that came back earlier.
    private static func there(_ deadlines: [Deadline]) -> (Deadline) -> Double {
        let total = deadlines.reduce(0) { $0 + $1.left } + 100 * Double(resets(deadlines).count)
        return { d in total + 100 * Double(deadlines.filter { $0.refill < d.refill - same }.count) }
    }
    /// The range at one past hour, in points at today's cost: under `low` points expired, over `high` the subs ran dry.
    struct Edges: Equatable, Sendable, Codable {
        var low: Double, high: Double
        func zone(_ perHour: Double) -> Zone { perHour < low ? .under : perHour > high ? .over : .inside }
    }
    /// The range at the middle of each of the last `hours` hours, oldest first, from Fleet's samples of every account's
    /// week. An account counts by its last sample within 3 hours, a full week if it reset since. Nil when none has one, as
    /// after a night's sleep, and while free resets were out, which the samples don't say who had left.
    static func past(_ readings: [HistoryStore.Reading], hours: Int, now: Date) -> [Edges?] {
        let readings = readings.sorted { $0.at < $1.at }
        return (0..<hours).map { i in
            let t = now.addingTimeInterval((Double(i - hours) + 0.5) * 3600)
            guard t < Offer.freeReset.start || t >= Offer.freeReset.end else { return nil }
            var last: [String: (used: Double, reset: Date)] = [:]
            for r in readings where r.at <= t && t.timeIntervalSince(r.at) <= 3 * 3600 {
                for (id, used) in r.used where id.hasPrefix("claude:") { if let reset = r.resets[id] { last[id] = (used, reset) } }
            }
            guard !last.isEmpty else { return nil }
            let band = from(deadlines: last.map { id, s in
                let fresh = s.reset <= t, reset = fresh ? s.reset.addingTimeInterval(Sub.week) : s.reset
                return Deadline(name: id, account: id, reset: reset, left: fresh ? 100 : max(0, 100 - s.used), cumulative: 0,
                                hours: reset.timeIntervalSince(t) / 3600, forecast: 0)
            }.sorted { ($0.hours, $0.name) < ($1.hours, $1.name) }, forecast: [])
            let cost = Offer.cost(now) / Offer.cost(t)
            return Edges(low: band.floor * cost, high: band.ceilingNow * cost)
        }
    }

    /// Points an hour the forecast spends over the next 15 hours.
    var forecast15: Double

    static let horizon = 15.0

    var next: Deadline? { deadlines.first }

    /// A pace to hold until a reset, after which less is enough.
    struct Leg: Equatable, Sendable {
        var needed: Double
        /// Hours from now to that reset, and from the leg before it.
        var hours: Double, lasts: Double
    }
    /// The least that wastes nothing, leg by leg, each slower than the one before. The first is the floor, which can
    /// be twice the next leg's when a reset is hours away, so the floor alone reads as the week's when it isn't.
    /// A week a free reset gives back is due at the account's weekly reset.
    var legs: [Leg] { Self.legs(due) }

    private static func legs(_ due: [Deadline]) -> [Leg] {
        var out: [Leg] = [], spent = 0.0, at = 0.0
        while true {
            let ahead = due.filter { $0.hours >= soonest && $0.hours > at && $0.cumulative > spent }
            guard let d = ahead.max(by: { ($0.cumulative - spent) / ($0.hours - at) < ($1.cumulative - spent) / ($1.hours - at) }) else { return out }
            out.append(Leg(needed: (d.cumulative - spent) / (d.hours - at), hours: d.hours, lasts: d.hours - at))
            (spent, at) = (d.cumulative, d.hours)
        }
    }
    /// The top of the band in each leg, then after the last one. The first is `ceilingNow`. Each later one is the fastest
    /// pace that still reaches every reset, and each account's next one a week on, after the tops before it were spent, so
    /// no path inside the band runs dry.
    var tops: [Double] {
        let refills = deadlines.map(\.refill), week = Sub.week / 3600
        let total = deadlines.reduce(0) { $0 + $1.left } + 100 * Double(resets.count)
        // Each coming reset, and what can be spent before it: what's there now and every week that came back earlier.
        let counted = (refills + refills.map { $0 + week }).filter { $0 >= Self.soonest }.map { at in
            (at: at, there: total + 100 * Double((refills + refills.map { $0 + week }).filter { $0 < at - Self.same }.count))
        }
        var out: [Double] = [], spent = 0.0, at = 0.0
        for leg in legs + [Leg(needed: 0, hours: .infinity, lasts: .infinity)] {
            let most = out.last.map { last in
                counted.filter { $0.at > at + Self.same }.map { ($0.there - spent) / ($0.at - at) }.min() ?? last
            } ?? ceilingNow
            out.append(max(leg.needed, most))
            spent += out[out.count - 1] * leg.lasts
            at = leg.hours
        }
        return out
    }
    /// What `perHour` held from now leaves to expire, spending the soonest deadline first: `now`, by the account the points
    /// are on (its `Sub.id`, which `lost(_:in:)` looks up), and `later`, of the weeks free resets give back, which no account holds yet. A reset minutes away counts here,
    /// though not for the floor: it takes this pace first, and what it loses is lost.
    func expiring(at perHour: Double) -> (now: [String: Double], later: Double) { expiring(spending: [perHour]) }
    /// The same for a pace that changes: `hourly[h]` is spent in the hour starting `h` hours from now.
    func expiring(spending hourly: [Double]) -> (now: [String: Double], later: Double) {
        var spent = 0.0, now: [String: Double] = [:], later = 0.0
        let all = deadlines.map { ($0, false) } + (returned ?? []).map { ($0, true) }
        for (d, back) in all.sorted(by: { $0.0.hours < $1.0.hours }) where d.hours > 0 {
            let take = min(d.left, max(0, Self.points(hourly, hours: d.hours) - spent)), lost = d.left - take
            spent += take
            guard lost > 0.5 else { continue }
            if back { later += lost } else { now[d.account ?? d.name, default: 0] += lost }
        }
        return (now, later)
    }
    /// What one account loses of `expiring(at:).now`: nil when nothing. By its name where the deadlines hold no account.
    static func lost(_ sub: Sub, in now: [String: Double]) -> Double? { now[sub.id] ?? now[sub.label] }
    enum Zone: Sendable { case under, inside, over }
    func zone(_ perHour: Double) -> Zone { perHour < floor ? .under : perHour > ceiling ? .over : .inside }
    /// The zone of a rate over the last few hours, against ceilingNow.
    func zoneNow(_ perHour: Double) -> Zone { perHour < floor ? .under : perHour > ceilingNow ? .over : .inside }
    /// Burn against the ceiling, the menu bar's number: over 1× runs dry before the resets refill.
    func ratio(_ perHour: Double) -> Double { ceiling > 0.05 ? perHour / ceiling : 0 }

    /// Deadlines closer than this aren't counted: a reset minutes away would ask for any pace at all.
    static let soonest = 0.25
    /// Resets this close, in hours, are the same one: two readings of a reset differ by fractions of a second.
    private static let same = 0.01

    static func from(subs: [Sub], forecast: [Double], now: Date) -> Band {
        let open = subs.compactMap { s -> (Sub, Double)? in
            guard let r = Offer.deadline(s, now: now), !s.needsLogin else { return nil }
            let h = r.timeIntervalSince(now) / 3600
            return h > 0 ? (s, h) : nil
        }.sorted { $0.1 < $1.1 }
        return from(deadlines: open.map { s, h in
            Deadline(name: s.label, account: s.id, reset: now.addingTimeInterval(h * 3600), left: s.left, cumulative: 0, hours: h, forecast: 0,
                     week: s.weekReset.flatMap { $0.timeIntervalSince(now) / 3600 > h ? $0 : nil })
        }, forecast: forecast)
    }

    /// The band over deadlines sorted soonest first, their `cumulative` and `forecast` filled in here.
    static func from(deadlines: [Deadline], forecast: [Double]) -> Band {
        let free = resets(deadlines)
        /// `d` with everything due by its reset, and what the forecast spends by then.
        func filled(_ d: Deadline) -> Deadline {
            var d = d
            d.cumulative = deadlines.filter { $0.hours <= d.hours + same }.reduce(0) { $0 + $1.left }
                + 100 * Double(free.filter { $0.refill <= d.hours + same }.count)
            d.forecast = points(forecast, hours: d.hours)
            return d
        }
        let returned = free.compactMap { d in
            d.week.map { filled(Deadline(name: d.name, account: d.account, reset: $0, left: 100, cumulative: 0, hours: d.refill, forecast: 0)) }
        }
        // Two resets at one moment still add up row by row, so only the weeks given back are taken from `filled`.
        var left = 0.0
        let rows = deadlines.map { d in
            var row = filled(d)
            left += d.left
            row.cumulative = left + 100 * Double(free.filter { $0.refill <= d.hours + same }.count)
            return row
        }
        let floor = legs(rows + returned).first?.needed ?? 0
        let there = there(deadlines)
        let steady = deadlines.filter { $0.refill >= Self.soonest }.map { there($0) / $0.refill }.min() ?? 0
        return Band(deadlines: rows, returned: returned, floor: floor, ceiling: max(steady, floor),
                    forecast15: points(forecast, hours: horizon) / horizon)
    }

    /// Points the hourly forecast spends over the next `hours`, the last hour counted in part.
    static func points(_ forecast: [Double], hours: Double) -> Double {
        guard !forecast.isEmpty else { return 0 }
        var sum = 0.0, h = 0
        while Double(h) < hours {
            sum += forecast[h % forecast.count] * min(1, hours - Double(h))
            h += 1
        }
        return sum
    }

    /// The next week hour by hour: the same clock hours over the last two weeks, averaged over the weeks
    /// cswap's log covers. So 2am is judged by past 2ams, not by this afternoon's rate. The same work each hour, at what
    /// a point costs then (Offer).
    static func forecast(steps: [Burn.Step], since first: Date?, now: Date) -> [Double] {
        let weeks = (1...2).filter { k in first.map { $0 <= now.addingTimeInterval(-Double(k) * Sub.week) } ?? true }
        guard !weeks.isEmpty else { return [] }
        var out = Array(repeating: 0.0, count: Runway.hours)
        for k in weeks {
            let start = now.addingTimeInterval(-Double(k) * Sub.week)
            for s in steps where s.at >= start && s.at < start.addingTimeInterval(Sub.week) {
                out[min(Runway.hours - 1, Int(s.at.timeIntervalSince(start) / 3600))] += s.points / Offer.cost(s.at)
            }
        }
        return out.enumerated().map { $1 / Double(weeks.count) * Offer.cost(hour: $0, from: now) }
    }
}
