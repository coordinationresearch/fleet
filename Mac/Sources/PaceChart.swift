import SwiftUI

/// The hours just burned beside the pace the coming hours allow, in points an hour at today's cost: a bar an hour for the
/// last day in the color of where it fell in that hour's range, the range behind them, the band from now on (its floor steps
/// down at each leg), and the last hours' pace across the hours it averages and on over the band.
struct PaceChart: View {
    static let hours = 24
    var band: Band
    /// The last hours' pace, and how many hours it averages.
    var now: Double
    var window: Double
    /// Points an hour, oldest first, the last ending now; nil for an hour nobody read.
    var past: [Double?]
    /// The range at each of those hours; nil where nobody sampled the accounts.
    var edges: [Band.Edges?] = []
    var color: Color
    /// The pace isn't known now, so nothing carries it on.
    var unread = false

    /// Each of the last 24 hours' points. An hour is unread when most of it is before cswap's log starts or after its
    /// reads began failing.
    static func past(_ steps: [Burn.Step], now: Date, since first: Date? = nil, dark: Date? = nil) -> [Double?] {
        var out = Array(repeating: 0.0, count: hours)
        for s in steps where s.at <= now {
            let ago = Int(now.timeIntervalSince(s.at) / 3600)
            if ago < hours { out[hours - 1 - ago] += s.points / Offer.cost(s.at) * Offer.cost(now) }
        }
        return out.enumerated().map { i, v in
            let middle = now.addingTimeInterval((Double(i - hours) + 0.5) * 3600)
            return (first.map { middle < $0 } ?? false) || (dark.map { middle > $0 } ?? false) ? nil : v
        }
    }

    /// Where each hour fell in its own range; nil without a reading of either.
    nonisolated static func zones(_ past: [Double?], _ edges: [Band.Edges?]) -> [Band.Zone?] {
        guard past.count == edges.count else { return past.map { _ in nil } }
        return zip(past, edges).map { v, e in v.flatMap { v in e.map { $0.zone(v) } } }
    }

    static func color(_ zone: Band.Zone) -> Color {
        switch zone { case .under: Theme.amber; case .inside: Theme.green; case .over: Theme.red }
    }

    private func rate(_ v: Double) -> String { String(format: v < 100 ? "%.1f" : "%.0f", v) }

    var body: some View {
        // A burst hours ago is cut at the top rather than flattening the band it's compared with.
        // An earlier range over this one's, as before a reset cleared a high floor, still shows where its green began.
        let top = max(band.ceilingNow * 1.7, now * 1.25, (edges.compactMap { $0?.low }.max() ?? 0) * 1.15, 1), zones = Self.zones(past, edges)
        Canvas { ctx, size in
            let axis: CGFloat = 14, gutter: CGFloat = 30
            let h = size.height - axis, w = size.width - gutter, mid = w / 2, hour = mid / CGFloat(Self.hours)
            let y = { (v: Double) in h * (1 - CGFloat(min(max(v, 0), top) / top)) }
            func text(_ s: String, _ c: Color, _ at: CGPoint, _ anchor: UnitPoint) {
                ctx.draw(Text(s).font(.caption2).foregroundStyle(c).monospacedDigit(), at: at, anchor: anchor)
            }
            // Ahead: what each hour allows.
            var x = mid, widest = (high: CGFloat(0), low: CGFloat(0), end: w, wide: CGFloat(0))
            for (leg, most) in zip(band.legs + [Band.Leg(needed: 0, hours: .infinity, lasts: .infinity)], band.tops) where x < w {
                let end = min(w, x + hour * CGFloat(min(leg.lasts, 1000)))
                let low = y(leg.needed), high = y(most)
                ctx.fill(Path(CGRect(x: x, y: 0, width: end - x, height: high)), with: .color(Theme.redMark.opacity(0.22)))  // Not a bar: a band
                ctx.fill(Path(CGRect(x: x, y: high, width: end - x, height: low - high)), with: .color(Theme.greenMark.opacity(0.32)))  // Not a bar: a band
                ctx.fill(Path(CGRect(x: x, y: low, width: end - x, height: h - low)), with: .color(Theme.amberMark.opacity(0.28)))  // Not a bar: a band
                if end - x >= widest.wide { widest = (high, low, end, end - x) }
                x = end
            }
            // Behind, the range each hour had, fainter than the one ahead, with its edges drawn as lines.
            if edges.count == past.count {
                var floors = Path(), tops = Path(), was: Band.Edges?
                for (i, e) in edges.enumerated() {
                    defer { was = e }
                    guard let e else { continue }
                    let left = CGFloat(i) * hour, low = y(e.low), high = y(e.high)
                    ctx.fill(Path(CGRect(x: left, y: 0, width: hour, height: high)), with: .color(Theme.redMark.opacity(0.1)))  // Not a bar: a band
                    ctx.fill(Path(CGRect(x: left, y: high, width: hour, height: low - high)), with: .color(Theme.greenMark.opacity(0.14)))  // Not a bar: a band
                    ctx.fill(Path(CGRect(x: left, y: low, width: hour, height: h - low)), with: .color(Theme.amberMark.opacity(0.1)))  // Not a bar: a band
                    func edge(_ p: inout Path, _ at: CGFloat) {
                        if was == nil { p.move(to: CGPoint(x: left, y: at)) } else { p.addLine(to: CGPoint(x: left, y: at)) }
                        p.addLine(to: CGPoint(x: left + hour, y: at))
                    }
                    edge(&floors, low); edge(&tops, high)
                }
                ctx.stroke(tops, with: .color(Theme.redMark.opacity(0.55)), lineWidth: 1)
                ctx.stroke(floors, with: .color(Theme.amberMark.opacity(0.55)), lineWidth: 1)
            }
            // What was burned, each hour in its zone's color; with no ranges sent, the hours the pace averages in its color. A
            // bar cut at the top has a gap under its tip.
            for (i, v) in past.enumerated() {
                let left = CGFloat(i) * hour + 0.75, wide = hour - 1.5
                guard let v else {
                    var hatch = Path(), at = h
                    while at > 0 { hatch.move(to: CGPoint(x: left, y: at)); hatch.addLine(to: CGPoint(x: left + wide, y: max(0, at - wide))); at -= 6 }
                    ctx.stroke(hatch, with: .color(.primary.opacity(0.18)), lineWidth: 0.75)
                    continue
                }
                guard v > 0 else { continue }
                let c = zones[i].map(Self.color) ?? (edges.isEmpty && Double(past.count - i) <= window ? color : Color.primary.opacity(0.28))
                let from = v > top ? 7 : y(v)
                ctx.fill(BarShape().path(in: CGRect(x: left, y: from, width: wide, height: h - from)), with: .color(Theme.mark(c)))
                if v > top { ctx.fill(BarShape().path(in: CGRect(x: left, y: 0, width: wide, height: 5)), with: .color(Theme.mark(c))) }
            }
            let mark = unread ? -1 : y(now)
            if !unread {
                var line = Path()
                line.move(to: CGPoint(x: edges.isEmpty ? mid : max(0, mid - hour * CGFloat(window)), y: mark)); line.addLine(to: CGPoint(x: w, y: mark))
                ctx.stroke(line, with: .color(.primary), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                ctx.fill(Path(ellipseIn: CGRect(x: mid - 3.5, y: mark - 3.5, width: 7, height: 7)), with: .color(.primary))
            }
            ctx.fill(Path(CGRect(x: 0, y: h, width: w, height: 0.5)), with: .color(Color.primary.opacity(0.3)))  // Not a bar: the baseline
            // The band's edges now, in numbers beside the end of the chart, then what lies past each, in the widest step's zones.
            let floor = band.legs.first?.needed ?? 0, high = min(y(band.ceilingNow), h - 18), low = max(y(floor), high + 12)
            text(rate(band.ceilingNow), .secondary, CGPoint(x: size.width, y: high), .trailing)
            if floor > 0.05 { text(rate(floor), .secondary, CGPoint(x: size.width, y: low), .trailing) }
            for (word, c, from, to) in [("runs dry", Theme.red, 0, widest.high), ("no waste", Theme.green, widest.high, widest.low), ("expires", Theme.amber, widest.low, h)] {
                if let at = Self.label(from: from, to: to, clear: mark) { text(word, c, CGPoint(x: widest.end - 4, y: at), .trailing) }
            }
            text("24h ago", .secondary, CGPoint(x: 0, y: size.height), .bottomLeading)
            if let peak = past.compactMap({ $0 }).max(), peak > top {
                text("peak \(rate(peak))", .secondary, CGPoint(x: mid / 2 + 14, y: size.height), .bottom)
            }
            text("now", .secondary, CGPoint(x: mid, y: size.height), .bottom)
            text("in 24h", .secondary, CGPoint(x: w, y: size.height), .bottomTrailing)
        }
        .frame(height: 112)
        .accessibilityElement()
        .accessibilityLabel(Self.spoken(band: band, past: past, edges: edges))
    }

    /// The chart in words for VoiceOver: the range to stay in, step by step over the day drawn, then the hours behind it.
    static func spoken(band: Band, past: [Double?], edges: [Band.Edges?] = []) -> String {
        func rate(_ v: Double) -> String { String(format: "%.1f", v) }
        var range: [String] = [], at = 0.0
        for (leg, top) in zip(band.legs + [Band.Leg(needed: 0, hours: .infinity, lasts: .infinity)], band.tops) where at < Double(hours) {
            range.append("\(rate(leg.needed)) to \(rate(top))" + (leg.hours < Double(hours) ? " for \(Format.span(hours: leg.lasts))" : ""))
            at = leg.hours
        }
        let counted = zones(past, edges).compactMap { $0 }, count = { (z: Band.Zone) in counted.filter { $0 == z }.count }
        let read = past.compactMap { $0 }, unread = past.count - read.count
        return "Points an hour that waste nothing and don't run dry: " + range.joined(separator: ", then ") + "."
            + (read.isEmpty ? "" : " The last \(past.count) hours peaked at \(rate(read.max() ?? 0)); the last hour was \(past.last.flatMap { $0 }.map(rate) ?? "unread").")
            + (unread > 0 && !read.isEmpty ? " Hours unread: \(unread)." : "")
            + (counted.isEmpty ? "" : " Of \(counted.count) hours, \(count(.over)) ran over their range, \(count(.inside)) inside and \(count(.under)) under.")
    }

    /// The middle of a zone's label, 12 points tall: the zone's own middle, or the middle of its larger part beside the
    /// dashed line at `clear` when that would cross it. Nil when it doesn't fit.
    static func label(from: CGFloat, to: CGFloat, clear: CGFloat) -> CGFloat? {
        let tall: CGFloat = 12, middle = (from + to) / 2
        guard to - from >= tall else { return nil }
        guard clear > from, clear < to, abs(clear - middle) < tall / 2 + 2 else { return middle }
        let above = clear - 2 - from, below = to - clear - 2
        guard max(above, below) >= tall else { return nil }
        return above > below ? from + above / 2 : to - below / 2
    }
}
