import Foundation

/// Projects Claude capacity hour by hour over the next week. Each hour's usage,
/// from `rates`, is drawn from the open sub that resets soonest, the way
/// cswap is used, and each sub frees its usage when its window resets.
struct Runway: Equatable, Sendable {
    struct Point: Equatable, Sendable, Codable { var hour: Int; var left: Double }

    var points: [Point]
    /// Hours from now when every sub is empty.
    var dryHours: [Int]

    static let hours = 7 * 24

    /// A new sub's first days come with a 5-hour window on top of the week. A full
    /// window is about 26 weekly points (cswap's log, 110 windows, Oct to Nov 2026),
    /// so a capped sub gives at most about 5 points an hour.
    static let capPoints = 26.0
    /// The cap went away 9 to 12 days after each account first appeared.
    static let capDays = 10
    static var capPerHour: Double { capPoints / 5 }

    static func project(subs: [Sub], burnPerHour: Double, extraSubs: Int, now: Date) -> Runway {
        project(subs: subs, rates: [burnPerHour], extraSubs: extraSubs, now: now)
    }

    /// Hour by hour over the next week, last week's use from cswap's steps, scaled so it averages
    /// `level` an hour: the picked window sets how much, last week sets when. Hour 0 repeats the
    /// hour a week before now. A flat `level` when the steps don't reach back 6 days or last week used nothing.
    /// `level` is at today's cost of a point: each hour ahead costs what an offer makes it (Offer).
    static func rates(steps: [Burn.Step], level: Double, now: Date) -> [Double] {
        guard let first = steps.first?.at, first < now.addingTimeInterval(-6 * 86_400) else { return Offer.spread(level, now: now) }
        let week = hourlyUse(steps: steps.map { Burn.Step(at: $0.at, points: $0.points / Offer.cost($0.at)) }, now: now)
        let mean = week.reduce(0, +) / Double(hours)
        guard mean > 0 else { return Offer.spread(level, now: now) }
        let work = level / Offer.cost(now) / mean
        // A projection also reads hour 168, the first hour of the pattern again, at its own cost.
        let ahead = Offer.cost(hour: hours, from: now) == Offer.cost(hour: 0, from: now) ? week : week + [week[0]]
        return ahead.enumerated().map { $1 * work * Offer.cost(hour: $0, from: now) }
    }

    /// Points used in each hour of the last week, oldest first: index 0 is the hour starting a week ago.
    static func hourlyUse(steps: [Burn.Step], now: Date) -> [Double] {
        let start = now.addingTimeInterval(-Sub.week)
        var week = Array(repeating: 0.0, count: hours)
        for s in steps where s.at >= start && s.at < now {
            week[min(hours - 1, Int(s.at.timeIntervalSince(start) / 3600))] += s.points
        }
        return week
    }

    /// Each past hour's pace against what `subs` sustain (1 is n × 100 points a week), averaged over
    /// the 3 hours around it so one busy hour doesn't flicker the line. Keyed by hour, -168 to -1.
    static func pace(steps: [Burn.Step], subs: Int, now: Date) -> [Int: Double] {
        let week = hourlyUse(steps: steps, now: now)
        let capacity = Double(max(1, subs)) * 100 / Double(hours)
        var out: [Int: Double] = [:]
        for i in week.indices {
            let near = week[max(0, i - 1)...min(hours - 1, i + 1)]
            out[i - hours] = near.reduce(0, +) / Double(near.count) / capacity
        }
        return out
    }

    /// Points left across `ids` at each hour of the last week, hour -168 to 0, from Fleet's samples:
    /// the latest within the hour before. Hours with no sample are left out, so the line shows the gap.
    /// A sub missing from a sample stands at its last one, and with none before it didn't exist yet and adds nothing; one
    /// whose reset had passed is full. A sample with none of `ids` is a refresh whose cswap read failed, not a fleet with
    /// nothing left, so it's skipped.
    static func past(_ samples: [(at: Date, used: [String: Double], resets: [String: Date])], ids: [String], now: Date) -> [Point] {
        var out: [Point] = []
        var i = 0, last: [String: (used: Double, reset: Date?)] = [:]
        let sorted = samples.filter { s in ids.contains { s.used[$0] != nil } }.sorted { $0.at < $1.at }
        for h in -hours...0 {
            let t = now.addingTimeInterval(Double(h) * 3600)
            while i < sorted.count, sorted[i].at <= t {
                for (id, used) in sorted[i].used { last[id] = (used, sorted[i].resets[id]) }
                i += 1
            }
            guard i > 0, t.timeIntervalSince(sorted[i - 1].at) <= 3600 else { continue }
            let left = ids.reduce(0.0) { sum, id in
                guard let s = last[id] else { return sum }
                if let r = s.reset, r <= t { return sum + 100 }
                return sum + 100 - s.used
            }
            out.append(Point(hour: h, left: left))
        }
        return out
    }

    static func project(subs: [Sub], rates: [Double], extraSubs: Int, now: Date) -> Runway {
        struct Pool {
            var used: Double
            var resetHour: Double
            /// Capped subs only: points used in the current 5-hour window, and when it ends.
            var capped = false
            var windowUsed = 0.0
            var windowEnd = 0.0
        }
        // A sub cswap shows a 5-hour reading for is still capped; it stays so for the week,
        // as does every extra sub, since the cap outlasts a week.
        var pools = subs.map { s in
            Pool(used: s.weekUsed, resetHour: (s.weekReset?.timeIntervalSince(now) ?? Sub.week) / 3600,
                 capped: s.sessionUsed != nil,
                 windowUsed: (s.sessionUsed ?? 0) / 100 * capPoints,
                 windowEnd: (s.sessionReset?.timeIntervalSince(now) ?? 0) / 3600)
        }
        pools += Array(repeating: Pool(used: 0, resetHour: Double(hours), capped: true), count: extraSubs)
        var points: [Point] = []
        var dry: [Int] = []
        for hour in 0...hours {
            for i in pools.indices where pools[i].resetHour <= Double(hour) {
                pools[i].used = 0
                pools[i].resetHour += Double(hours)
            }
            var need = rates.isEmpty ? 0 : rates[hour % rates.count]
            for i in pools.indices.sorted(by: { pools[$0].resetHour < pools[$1].resetHour }) where need > 0 {
                var room = 100 - pools[i].used
                if pools[i].capped {
                    if Double(hour) >= pools[i].windowEnd { pools[i].windowUsed = 0; pools[i].windowEnd = Double(hour) + 5 }
                    room = min(room, capPoints - pools[i].windowUsed)
                }
                let take = max(0, min(need, room))
                pools[i].used += take
                pools[i].windowUsed += take
                need -= take
            }
            if need > 0.01 { dry.append(hour) }
            points.append(Point(hour: hour, left: pools.reduce(0) { $0 + 100 - $1.used }))
        }
        return Runway(points: points, dryHours: dry)
    }

    /// For each empty hour at today's subs, the fewest extra subs that fill
    /// it, up to `most`; `most + 1` means even that many don't.
    static func extraNeeded(subs: [Sub], burnPerHour: Double, now: Date, most: Int = 5) -> [Int: Int] {
        extraNeeded(subs: subs, rates: [burnPerHour], now: now, most: most)
    }

    static func extraNeeded(subs: [Sub], rates: [Double], now: Date, most: Int = 5) -> [Int: Int] {
        let dry = project(subs: subs, rates: rates, extraSubs: 0, now: now).dryHours
        var out = Dictionary(uniqueKeysWithValues: dry.map { ($0, most + 1) })
        for k in stride(from: most, through: 1, by: -1) {
            let still = Set(project(subs: subs, rates: rates, extraSubs: k, now: now).dryHours)
            for h in dry where !still.contains(h) { out[h] = k }
        }
        return out
    }

    /// Extra subs to buy now so the week never runs dry at this rate, counting
    /// them as capped: 0 when it lasts, `most + 1` when even `most` don't.
    static func buyNow(subs: [Sub], burnPerHour: Double, now: Date, most: Int = 5) -> Int {
        buyNow(subs: subs, rates: [burnPerHour], now: now, most: most)
    }

    static func buyNow(subs: [Sub], rates: [Double], now: Date, most: Int = 5) -> Int {
        extraNeeded(subs: subs, rates: rates, now: now, most: most).values.max() ?? 0
    }

    /// The hour this week with the least left: among empty hours, the one that
    /// takes the most extra subs to fill; otherwise the lowest point of the line.
    func weakest(extraNeeded: [Int: Int]) -> Int? {
        if let worst = extraNeeded.max(by: { ($0.value, -$0.key) < ($1.value, -$1.key) }) { return worst.key }
        return points.min(by: { $0.left < $1.left })?.hour
    }
}
