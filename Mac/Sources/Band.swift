import Foundation

/// The pace that wastes nothing and the pace that doesn't run dry, in points an hour. cswap spends the account that resets soonest first, so every
/// reset is a deadline: the points left on it and on every account resetting before it must be gone by then.
/// `docs/plans/zero-waste.md` has the plan.
struct Band: Equatable, Sendable, Codable {
    struct Deadline: Equatable, Sendable, Codable {
        var name: String
        var reset: Date
        /// Points left on this account.
        var left: Double
        /// Points left on it and on every account resetting before it.
        var cumulative: Double
        var hours: Double
        /// Points the forecast spends by this reset.
        var forecast: Double
        /// The account's weekly reset, when `reset` is an unused free reset lapsing before it (Offer.deadline).
        var week: Date?
        /// Hours until the week comes back whether or not anyone uses the free reset.
        var refill: Double { hours + (week?.timeIntervalSince(reset) ?? 0) / 3600 }
        /// Points an hour, from now to this reset, that spend everything due by then.
        var needed: Double { cumulative / hours }
        /// Points the forecast leaves to expire here.
        var short: Double { max(0, cumulative - forecast) }
    }

    /// Soonest first.
    var deadlines: [Deadline]
    /// The steady pace that wastes nothing this week: the most any deadline needs.
    var floor: Double
    /// The steady pace that just reaches the leanest reset with nothing left.
    var ceiling: Double
    /// The fastest pace right now: up to a fifth over the floor while that can't run dry, since a floor set by a reset
    /// hours away ends there and the pace drops after it. Only for a rate of the last few hours: held all week it runs dry.
    var ceilingNow: Double {
        let legs = legs, counted = deadlines.filter { $0.refill >= Self.soonest }
        guard let leg = legs.first else { return ceiling }
        // The most until the floor's reset that still leaves every later leg its own pace.
        let there = Self.there(deadlines)
        let brief = counted.map { d in
            let later = legs.dropFirst().reduce(0) { $0 + $1.needed * max(0, min(d.refill, $1.hours) - ($1.hours - $1.lasts)) }
            return (there(d) - later) / min(d.refill, leg.hours)
        }.min() ?? 0
        return max(ceiling, min(brief, floor * 1.2))
    }
    /// Before each weekly reset the fleet can spend what's left now plus every week that came back earlier. A free reset
    /// isn't counted: it gives points back only if someone presses it.
    private static func there(_ deadlines: [Deadline]) -> (Deadline) -> Double {
        let total = deadlines.reduce(0) { $0 + $1.left }
        return { d in total + 100 * Double(deadlines.filter { $0.refill < d.refill }.count) }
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
    var legs: [Leg] { Self.legs(deadlines) }

    private static func legs(_ deadlines: [Deadline]) -> [Leg] {
        var out: [Leg] = [], spent = 0.0, at = 0.0
        while true {
            let ahead = deadlines.filter { $0.hours >= soonest && $0.hours > at && $0.cumulative > spent }
            let pace = { (d: Deadline) in (d.cumulative - spent) / (d.hours - at) }
            guard let d = ahead.max(by: { pace($0) < pace($1) }) else { return out }
            out.append(Leg(needed: pace(d), hours: d.hours, lasts: d.hours - at))
            (spent, at) = (d.cumulative, d.hours)
        }
    }
    /// The deadline the forecast misses by the most points an hour, when any.
    var shortest: Deadline? {
        deadlines.filter { $0.short > 0.5 && $0.hours >= Self.soonest }.max { $0.short / $0.hours < $1.short / $1.hours }
    }
    /// Points an hour the forecast falls short by, at the worst deadline.
    var shortRate: Double { shortest.map { $0.short / $0.hours } ?? 0 }

    enum Zone: Sendable { case under, inside, over }
    func zone(_ perHour: Double) -> Zone { perHour < floor ? .under : perHour > ceiling ? .over : .inside }
    /// The zone of a rate over the last few hours, against ceilingNow.
    func zoneNow(_ perHour: Double) -> Zone { perHour < floor ? .under : perHour > ceilingNow ? .over : .inside }
    /// Burn against the ceiling, the menu bar's number: over 1× runs dry before the resets refill.
    func ratio(_ perHour: Double) -> Double { ceiling > 0.05 ? perHour / ceiling : 0 }

    /// Deadlines closer than this aren't counted: a reset minutes away would ask for any pace at all.
    static let soonest = 0.25

    static func from(subs: [Sub], forecast: [Double], now: Date) -> Band {
        let open = subs.compactMap { s -> (Sub, Double)? in
            guard let r = Offer.deadline(s, now: now), !s.needsLogin else { return nil }
            let h = r.timeIntervalSince(now) / 3600
            return h > 0 ? (s, h) : nil
        }.sorted { $0.1 < $1.1 }
        var cumulative = 0.0
        var deadlines: [Deadline] = []
        for (s, h) in open {
            cumulative += s.left
            let spent = points(forecast, hours: h)
            deadlines.append(Deadline(name: s.label, reset: now.addingTimeInterval(h * 3600), left: s.left, cumulative: cumulative, hours: h, forecast: spent,
                                      week: s.weekReset.flatMap { $0.timeIntervalSince(now) / 3600 > h ? $0 : nil }))
        }
        let counted = deadlines.filter { $0.hours >= Self.soonest }
        let floor = counted.map(\.needed).max() ?? 0
        let there = there(deadlines)
        let steady = deadlines.filter { $0.refill >= Self.soonest }.map { there($0) / $0.refill }.min() ?? 0
        return Band(deadlines: deadlines, floor: floor, ceiling: max(steady, floor),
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
