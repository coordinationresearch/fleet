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
    /// last 3 hours, or a gap long enough to climb back over the drop or to run past the week's own reset.
    static func freeResets(_ samples: [(at: Date, used: [String: Double], resets: [String: Date])], ids: [String], now: Date) -> [String: Bool] {
        let sorted = samples.sorted { $0.at < $1.at }
        var out: [String: Bool] = [:]
        for id in ids {
            let seen = sorted.compactMap { s in s.used[id].flatMap { u in s.resets[id].map { (at: s.at, used: u, reset: $0) } } }
            guard let first = seen.first, let last = seen.last else { continue }
            var known = first.at <= freeReset.start && now.timeIntervalSince(last.at) <= 3 * 3600, used = false
            for (a, b) in zip(seen, seen.dropFirst()) where b.at >= freeReset.start {
                if Need.sameWindow(a.reset, b.reset) {
                    if resets(from: a.used, to: b.used, at: b.at) { used = true }
                    let gap = b.at.timeIntervalSince(max(a.at, freeReset.start)) / 3600
                    if gap > 1, a.used >= 10, b.used <= gap * Runway.capPerHour { known = false }
                } else if a.reset.timeIntervalSince(max(a.at, freeReset.start)) > 3600 {
                    known = false
                }
            }
            if used { out[id] = false } else if known { out[id] = true }
        }
        return out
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
                    let count = Text("\(left.count) free reset\(left.count == 1 ? "" : "s")").fontWeight(.semibold)
                        .foregroundStyle(Offer.freeReset.end.timeIntervalSince(now) < 24 * 3600 ? Theme.amber : .primary)
                    ViewThatFits(in: .horizontal) {
                        (count + Text(" · \(Format.until(Offer.freeReset.end, now: now)) left")).fixedSize()
                        count.fixedSize()
                    }
                    .tip(left.map(\.label).joined(separator: ", "))
                }
            }
            .font(.callout).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
        }
    }
}
