import Foundation

/// One weekly window of one Claude account, found by its reset time. Samples
/// from CodexBar and from Quotas' own history land in the same window when
/// their reset times agree, so the opaque CodexBar keys never need a name.
struct UsageWindow: Equatable, Sendable {
    var reset: Date
    /// Usage from 0 at the window's start, never going down.
    var curve: [UsagePoint]
    /// When a free reset started this part of the week, else nil.
    var restarted: Date? = nil
    /// True for the part a free reset ended early: nothing expired with it, since the part after it runs to the reset.
    var replaced = false
    var start: Date { restarted ?? reset.addingTimeInterval(-Sub.week) }
}

/// A week of Claude use counted in subs: the points used over the hours some
/// account had room, stretched to a full week. Hours with every account full
/// don't count, so a week the fleet ran dry isn't read as a light one.
struct WeekNeed: Equatable, Sendable, Codable {
    var end: Date
    var used: Double
    var dryHours: Int
    var subs: Double
}

enum Advice: Equatable, Sendable {
    case add(Int), drop(Int), keep
}

enum Need {
    struct Sample: Sendable { var reset: Date; var point: UsagePoint }

    /// Whether two reset times are one window's. Readings of one window differ by up to a minute, and accounts reset
    /// as little as an hour apart: matching within 3 hours drew one account's line on another's card.
    static func sameWindow(_ a: Date, _ b: Date) -> Bool { abs(a.timeIntervalSince(b)) < 300 }

    /// Groups samples into windows by reset time. With `freeResets`, a week an offer's free reset restarted is two windows
    /// with one reset time, the second from the first reading after it (Offer).
    static func windows(_ samples: [Sample], freeResets: Bool = false) -> [UsageWindow] {
        var groups: [(reset: Date, points: [UsagePoint])] = []
        for s in samples.sorted(by: { $0.reset < $1.reset }) {
            guard s.point.at < s.reset, s.point.at >= s.reset.addingTimeInterval(-Sub.week) else { continue }
            if let last = groups.indices.last, sameWindow(s.reset, groups[last].reset) {
                groups[last].points.append(s.point)
            } else {
                groups.append((s.reset, [s.point]))
            }
        }
        return groups.flatMap { g -> [UsageWindow] in
            let start = g.reset.addingTimeInterval(-Sub.week)
            var curve = [UsagePoint(at: start, used: 0)], first: UsageWindow?
            for p in g.points.sorted(by: { $0.at < $1.at }) where p.at > curve.last!.at {
                if freeResets, first == nil, Offer.resets(from: curve.last!.used, to: p.used, at: p.at) {
                    first = UsageWindow(reset: g.reset, curve: curve, replaced: true)
                    curve = [UsagePoint(at: p.at.addingTimeInterval(-1), used: 0), p]
                } else {
                    curve.append(UsagePoint(at: p.at, used: max(curve.last!.used, p.used)))
                }
            }
            let last = UsageWindow(reset: g.reset, curve: curve, restarted: first == nil ? nil : curve[0].at)
            return (first.map { [$0] } ?? []) + [last]
        }
    }

    /// The last `count` weeks ending at `now`, newest first.
    static func weeks(_ windows: [UsageWindow], now: Date, count: Int = 4) -> [WeekNeed] {
        (0..<count).map { i in
            let end = now.addingTimeInterval(-Double(i) * Sub.week)
            let start = end.addingTimeInterval(-Sub.week)
            let live = windows.filter { $0.reset > start && $0.start < end }
            let used = live.reduce(0) { sum, w in
                sum + HistoryStore.value(w.curve, at: min(end, w.reset)) - HistoryStore.value(w.curve, at: max(start, w.start))
            }
            var known = 0, dry = 0
            for h in 0..<168 {
                let t = start.addingTimeInterval(Double(h) * 3600 + 1800)
                let open = live.filter { $0.start <= t && t < $0.reset }
                guard !open.isEmpty else { continue }
                known += 1
                if open.allSatisfy({ HistoryStore.value($0.curve, at: t) >= 98 }) { dry += 1 }
            }
            // At least 8 hours of room, so a week that was nearly all dry doesn't blow up.
            let roomy = Double(max(known - dry, 8))
            return WeekNeed(end: end, used: used, dryHours: dry, subs: known > 0 ? used / roomy * 168 / 100 : 0)
        }
    }

    /// Add subs if any week needed more than there are; drop them if every week needed at least one fewer.
    static func advice(_ weeks: [WeekNeed], have: Int) -> Advice {
        guard let most = weeks.map(\.subs).max(), have > 0 else { return .keep }
        let need = Int(most.rounded(.up))
        if need > have { return .add(need - have) }
        if need < have { return .drop(have - need) }
        return .keep
    }
}
