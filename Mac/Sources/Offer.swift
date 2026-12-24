import SwiftUI

/// When a Claude point costs less than usual: Anthropic's usage offers, the same dates as offers/offers.py, which
/// spend-down and the pool read (OfferTests compares the two). During an offer that counts half, the same work moves the
/// weekly limit half as far, so a forecast turns past points into work (points / cost when spent) and work back into
/// points (work × cost of the hour it lands in). Paces and points left stay in points. A new sub's 5-hour window halves
/// with its week, so the points a window holds (Runway.capPoints) don't change.
enum Offer {
    struct Span: Equatable, Sendable { var start: Date; var end: Date; var cost: Double }

    /// Holiday 2026 (support.claude.com/en/articles/19096155, read 2026-12-21): Dec 21 11am PT to Jan 3 4pm PT.
    static let spans = [Span(start: at("2026-12-21T19:00:00Z"), end: at("2027-01-04T00:00:00Z"), cost: 0.5)]
    /// The same offer's free weekly reset, one an account, usable until Dec 24 11:59pm PT. It takes the account back to 0%
    /// used and leaves its reset time where it was.
    static let freeReset = (start: at("2026-12-21T19:00:00Z"), end: at("2026-12-25T08:00:00Z"))

    private static func at(_ s: String) -> Date { try! Date(s, strategy: .iso8601) }

    static func running(_ now: Date) -> Span? { spans.first { $0.start <= now && now < $0.end } }
    static func cost(_ t: Date) -> Double { running(t)?.cost ?? 1 }

    /// The average cost over the hour starting `hour` hours from `now`.
    static func cost(hour: Int, from now: Date) -> Double {
        let start = now.addingTimeInterval(Double(hour) * 3600)
        return 1 + spans.reduce(0) { sum, s in
            let inside = min(start.addingTimeInterval(3600), s.end).timeIntervalSince(max(start, s.start))
            return sum + (s.cost - 1) * max(0, inside) / 3600
        }
    }

    /// The last 24 hours' points as an hourly rate at today's cost, the points spread evenly over the day.
    static func rate(lastDay: Double, now: Date) -> Double {
        let mean = (1...24).reduce(0) { $0 + cost(hour: -$1, from: now) } / 24
        return lastDay / 24 * cost(now) / mean
    }

    /// A steady pace of `level` points an hour at today's cost, over the next week: the one number while the cost holds,
    /// else hour by hour to hour 168, which a projection also reads.
    static func spread(_ level: Double, now: Date) -> [Double] {
        let rel = (0...Runway.hours).map { cost(hour: $0, from: now) / cost(now) }
        return rel.allSatisfy { $0 == 1 } ? [level] : rel.map { $0 * level }
    }

    /// `from` to `to` cut where the cost changes.
    static func pieces(from: Date, to: Date) -> [Span] {
        let cuts = ([from, to] + spans.flatMap { [$0.start, $0.end] }.filter { from < $0 && $0 < to }).sorted()
        return zip(cuts, cuts.dropFirst()).filter { $0 < $1 }.map { Span(start: $0, end: $1, cost: cost($0)) }
    }

    /// Whether a week's use going from `was` to `used` at `t` is a free reset, not a reading that dipped.
    static func resets(from was: Double, to used: Double, at t: Date) -> Bool {
        t >= freeReset.start && t < freeReset.end.addingTimeInterval(3600) && used <= was - 10
    }

    /// Whether each of `ids` still has its free reset, from Fleet's samples: used once the week's use fell while its reset
    /// time stayed. Left out, as unknown, when Fleet could have missed that: no reading from before the offer, none in the
    /// last 3 hours, or a gap long enough to climb back over the drop or to run past the week's own reset. This Mac sleeps
    /// through such a gap every night, so `others`, one history a Mac, can answer for it. Each answers from its own readings
    /// alone: two Macs' readings can be minutes out of order, and one compared with the other's could look like a drop.
    static func freeResets(_ samples: [HistoryStore.Reading], others: [[HistoryStore.Reading]] = [], ids: [String], now: Date) -> [String: Bool] {
        var out: [String: Bool] = [:]
        for id in ids {
            let own = steps(samples, id), far = others.map { steps($0, id) }
            guard let first = own.first, let last = own.last else { continue }
            var known = first.at <= freeReset.start && now.timeIntervalSince(last.at) <= 3 * 3600, used = false
            for (a, b) in zip(own, own.dropFirst()) where b.at >= freeReset.start {
                switch pressed(a, b) {
                case .some(let press): used = used || press
                case .none:
                    let said = far.compactMap { pressed($0, between: a, and: b) }
                    if said.contains(true) { used = true } else if said.isEmpty { known = false }
                }
            }
            if used { out[id] = false } else if known { out[id] = true }
        }
        return out
    }


    private typealias Step = (at: Date, used: Double, reset: Date)

    private static func steps(_ samples: [HistoryStore.Reading], _ id: String) -> [Step] {
        samples.compactMap { s in s.used[id].flatMap { u in s.resets[id].map { (at: s.at, used: u, reset: $0) } } }.sorted { $0.at < $1.at }
    }

    /// Whether a free reset was used between two readings, or nil when one could have been without showing.
    private static func pressed(_ a: Step, _ b: Step) -> Bool? {
        let from = max(a.at, freeReset.start)
        guard Need.sameWindow(a.reset, b.reset) else { return a.reset.timeIntervalSince(from) > 3600 ? nil : false }
        if resets(from: a.used, to: b.used, at: b.at) { return true }
        let gap = b.at.timeIntervalSince(from) / 3600
        return gap > 1 && a.used >= 10 && b.used <= gap * Runway.capPerHour ? nil : false
    }

    /// The same for the gap between this Mac's readings `a` and `b`, from another Mac's. A drop it saw in there counts
    /// however little else it saw; no drop counts only when its readings reach past both ends. Its account must share this
    /// one's weekly reset, since the same name can be another account there.
    private static func pressed(_ steps: [Step], between a: Step, and b: Step) -> Bool? {
        let from = max(a.at, freeReset.start)
        let pairs = zip(steps, steps.dropFirst()).filter { $1.at > from && $0.at < b.at }
        guard !pairs.isEmpty, pairs.allSatisfy({ p in
            [p.0, p.1].allSatisfy { Need.sameWindow($0.reset, a.reset) || Need.sameWindow($0.reset, b.reset) }
        }) else { return nil }
        let said = pairs.map { pressed($0, $1) }
        if said.contains(true) { return true }
        guard let first = steps.first, let last = steps.last, first.at <= from, last.at >= b.at else { return nil }
        return said.contains(nil) ? nil : false
    }

    /// When the account's points stop being worth saving, as spend-down counts it (offers.py's deadline): its weekly reset,
    /// or the offer's end while its free reset is unused, since a reset gives back only what was spent before it.
    static func deadline(_ sub: Sub, now: Date) -> Date? {
        guard sub.freeReset == true, now >= freeReset.start, now < freeReset.end else { return sub.weekReset }
        return sub.weekReset.map { min($0, freeReset.end) }
    }

    /// The row's line for an account that still has its free reset, with when it expires, as Codex's row has for its banked
    /// one. The header has the same deadline, but the user looked for it on the row. Nothing for a used one
    /// or one Fleet can't tell.
    static func rowLine(_ sub: Sub, now: Date = .now) -> String? {
        guard sub.freeReset == true, now >= freeReset.start, now < freeReset.end else { return nil }
        return "1 free reset · expires in \(Format.until(freeReset.end, now: now))"
    }
}

/// The header's line while an offer runs: how far a point goes and how long it lasts, then the free resets still unused
/// and how long they do. The hover names their accounts, fullest first.
struct OfferLine: View {
    var subs: [Sub]
    var now: Date = .now

    var body: some View {
        if let span = Offer.running(now) {
            let left = subs.filter { $0.freeReset == true }.sorted { $0.weekUsed > $1.weekUsed }
            let times = Text("\(Int((1 / span.cost).rounded()))× usage").fontWeight(.semibold).foregroundStyle(.primary)
            let until = Text(" · \(Format.until(span.end, now: now)) left")
            HStack(spacing: 8) {
                (times + until).fixedSize()
                Spacer(minLength: 0)
                if !left.isEmpty, now < Offer.freeReset.end {
                    let noun = "reset\(left.count == 1 ? "" : "s")", hours = Format.until(Offer.freeReset.end, now: now)
                    let count = { (words: String) in
                        Text("\(left.count) \(words)").fontWeight(.semibold)
                            .foregroundStyle(Offer.freeReset.end.timeIntervalSince(now) < 24 * 3600 ? Theme.amber : .primary)
                    }
                    // "Expire", since "left" beside a count didn't say they lapse. A narrow header drops words, never
                    // the deadline: the account rows are folded away.
                    let expire = left.count == 1 ? "expires" : "expire"
                    ViewThatFits(in: .horizontal) {
                        (count("free " + noun) + Text(" \(expire) in \(hours)")).fixedSize()
                        (count(noun) + Text(" \(expire) in \(hours)")).fixedSize()
                        (count(noun) + Text(" · \(hours)")).fixedSize()
                    }
                    .tip(left.map(\.label).joined(separator: ", "))
                }
            }
            .font(.callout).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
        }
    }
}
