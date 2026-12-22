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
    /// Points an hour the forecast spends over the next 15 hours.
    var forecast15: Double

    static let horizon = 15.0

    var next: Deadline? { deadlines.first }
    /// The deadline the forecast misses by the most points an hour, when any.
    var shortest: Deadline? {
        deadlines.filter { $0.short > 0.5 && $0.hours >= Self.soonest }.max { $0.short / $0.hours < $1.short / $1.hours }
    }
    /// Points an hour the forecast falls short by, at the worst deadline.
    var shortRate: Double { shortest.map { $0.short / $0.hours } ?? 0 }

    enum Zone: Sendable { case under, inside, over }
    func zone(_ perHour: Double) -> Zone { perHour < floor ? .under : perHour > ceiling ? .over : .inside }
    /// Burn against the ceiling, the menu bar's number: over 1× runs dry before the resets refill.
    func ratio(_ perHour: Double) -> Double { ceiling > 0.05 ? perHour / ceiling : 0 }

    /// Deadlines closer than this aren't counted: a reset minutes away would ask for any pace at all.
    static let soonest = 0.25

    static func from(subs: [Sub], forecast: [Double], now: Date) -> Band {
        let open = subs.compactMap { s -> (Sub, Double)? in
            guard let r = s.weekReset, !s.needsLogin else { return nil }
            let h = r.timeIntervalSince(now) / 3600
            return h > 0 ? (s, h) : nil
        }.sorted { $0.1 < $1.1 }
        var cumulative = 0.0
        var deadlines: [Deadline] = []
        for (s, h) in open {
            cumulative += s.left
            let spent = points(forecast, hours: h)
            deadlines.append(Deadline(name: s.label, reset: s.weekReset!, left: s.left, cumulative: cumulative, hours: h, forecast: spent))
        }
        let counted = deadlines.filter { $0.hours >= Self.soonest }
        let floor = counted.map(\.needed).max() ?? 0
        // Before each reset the fleet can spend what's left now plus every week that came back earlier.
        let total = open.reduce(0) { $0 + $1.0.left }
        let ceilings: [Double] = counted.map { d in
            let back = deadlines.filter { $0.hours < d.hours }.count
            return (total + 100 * Double(back)) / d.hours
        }
        let ceiling = ceilings.min() ?? 0
        return Band(deadlines: deadlines, floor: floor, ceiling: max(ceiling, floor),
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
