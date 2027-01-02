import SwiftUI

/// What the Runway draws, worked out once a refresh, so scrolling back works nothing out again. Hours count from `now`;
/// points are as read, and drawn at what they buy (WorthLine).
struct RunwayLines: Equatable {
    struct Past: Equatable { var h: Double; var left: Double; var accounts: Int; var pace: Double? }
    struct Mark: Equatable { var h: Double; var count: Int }

    var now: Date
    var subs: Int
    var extra: Int
    /// Oldest first, as far back as Fleet has readings.
    var past: [Past]
    var base: [Runway.Point]
    var plus: [Runway.Point] = []
    var floor: [Runway.Point] = []
    var ceiling: [Runway.Point] = []
    var needs: [Int: Int] = [:]
    var weakest: Int? = nil
    /// Weekly resets, past and to come.
    var resets: [Double] = []
    /// Free resets, those within 14 hours as one mark.
    var free: [Mark] = []
    /// What it says under the chart while it shows the week ahead.
    var line = AttributedString()

    /// How far back it goes from where it rests with `shown` hours before now, in hours.
    func most(_ shown: Double) -> Double { max(0, -(past.first?.h ?? 0) - shown) }

    /// The history's clock hours, whose points and accounts were read together, then `pastLeft` (`week`) for now and any
    /// hour the history doesn't have: it counts today's accounts alone, so it's only right for one that has them all.
    static func past(week: [Runway.Point], pace: [Int: Double], subs: Int, history: QuotasHistory?, now: Date) -> [Past] {
        let kept = (history?.left.indices).map { rows in
            rows.compactMap { i -> Past? in
                guard let history, let left = history.left[i], let n = history.accounts[i] else { return nil }
                let h = history.date(i).timeIntervalSince(now) / 3600
                guard h < -0.5 else { return nil }
                return Past(h: h, left: left, accounts: n, pace: pace[Int(h.rounded())] ?? history.pace(i))
            }
        } ?? []
        let have = Set(kept.map { Int($0.h.rounded()) })
        let rest = week.filter { $0.hour == 0 || !have.contains($0.hour) }
            .map { Past(h: Double($0.hour), left: $0.left, accounts: subs, pace: pace[$0.hour]) }
        return (kept + rest).sorted { $0.h < $1.h }
    }

    /// The marks in `events`, those within `apart` hours as one, at the last of them.
    static func marks(_ dates: [Date], apart: Double, now: Date) -> [Mark] {
        var out: [Mark] = []
        for h in dates.sorted().map({ $0.timeIntervalSince(now) / 3600 }) {
            if let last = out.last, h - last.h < apart { out[out.count - 1] = Mark(h: h, count: last.count + 1) } else { out.append(Mark(h: h, count: 1)) }
        }
        return out
    }

    /// Marks whose counts would be drawn over each other as one, at the first of them, so none covers more than `within`.
    static func together(_ marks: [Mark], within: Double, x: (Double) -> Double) -> [Mark] {
        marks.reduce(into: []) { out, m in
            if let last = out.last, x(m.h) - x(last.h) < within { out[out.count - 1] = Mark(h: last.h, count: last.count + m.count) } else { out.append(m) }
        }
    }

    /// The lowest the visible past went, against the accounts there were.
    func lowest(from: Double, to: Double) -> Past? {
        past.filter { $0.h >= from && $0.h <= to && $0.accounts > 0 }.min { $0.left / Double($0.accounts) < $1.left / Double($1.accounts) }
    }

    /// The scale's top over `axis`: at rest the highest line and a little room, never above every account full; scrolled
    /// back, every account full, so the capacity there was shows too.
    func top(_ axis: HourAxis, resting: Bool) -> Double {
        func worth(_ h: Double, _ v: Double) -> Double { v / Offer.cost(now.addingTimeInterval(h * 3600)) }
        let seen = past.filter { $0.h >= axis.start && $0.h <= axis.end }
        let ahead = [base, plus, floor, ceiling].joined().filter { Double($0.hour) >= axis.start && Double($0.hour) <= axis.end }
        let peak = (seen.map { worth($0.h, $0.left) } + ahead.map { worth(Double($0.hour), $0.left) }).max() ?? 0
        let full = max(worth(0, Double(max(1, subs + extra) * 100)), seen.map { worth($0.h, Double($0.accounts * 100)) }.max() ?? 0)
        if resting { return InsightsSections.top(peak: peak, full: full) }
        let there = (seen.map { worth($0.h, Double($0.accounts * 100)) } + (axis.end > 0 ? [worth(0, Double(subs * 100))] : [])).max() ?? full
        // What more subs would leave can stand above the accounts there are.
        return max(there, peak) * 1.06
    }
}

/// The Runway's chart, which scrolls back to the first reading kept, with the line under it and the way into the history.
struct RunwayChart: View {
    var lines: RunwayLines
    /// Opens the Quotas history; nil where nothing can.
    var openHistory: (() -> Void)?
    /// Hours scrolled back from where it rests.
    @State private var back: Double
    /// The scale's top while a swipe is under way, so nothing rescales under his fingers.
    @State private var held: Double?
    /// Set as it goes back to the week ahead by itself, when the popover closes or the range changes, so the way isn't drawn.
    @State private var closing = false
    @Environment(\.popoverWiden) private var widen

    static let height = 128.0
    private static let labels = 34.0
    /// The picked range. Its forecast's rate can be from a longer one while reads fail, which moves nothing here.
    private let minutes: Int
    private let pastShown: Double

    /// Hours before now that show at rest: the picked range, at least 3 days and at most what there is.
    static func pastShown(minutes: Int, lines: RunwayLines) -> Double {
        max(Double(InsightsSections.pastHours), min(Double(minutes) / 60, -(lines.past.first?.h ?? 0)))
    }
    /// The week ahead keeps half the width however far back it goes: past a week, the hours before now are drawn narrower.
    static func axis(pastShown: Double, width: Double, left: Double = 0) -> HourAxis {
        let week = Double(Runway.hours), stretch = max(1, pastShown / week)
        return HourAxis(end: week, perHour: width / (pastShown + week * stretch), width: width, left: left, ahead: stretch)
    }
    private var most: Double { lines.most(pastShown) }

    init(lines: RunwayLines, minutes: Int, back: Double = 0, openHistory: (() -> Void)? = nil) {
        self.lines = lines
        self.minutes = minutes
        pastShown = Self.pastShown(minutes: minutes, lines: lines)
        self.openHistory = openHistory
        _back = State(initialValue: back)
    }

    private var labelWidth: Double { Self.labels * widen }
    /// The hours that show are the same at every width; only the drawing needs its own.
    private func axis(_ back: Double, width: Double = 0) -> HourAxis {
        Self.axis(pastShown: pastShown, width: max(1, width - labelWidth), left: labelWidth).scrolled(back)
    }
    private func top(_ back: Double) -> Double { lines.top(axis(back), resting: back < 1) }

    var body: some View {
        let shown = axis(back)
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { g in
                let axis = axis(back, width: g.size.width)
                RunwayCanvas(lines: lines, axis: axis, top: held ?? top(back), resting: back < 1)
                    .overlay {
                        SidewaysScroll(back: Binding(get: { back * axis.perHour }, set: { back = $0 / axis.perHour }), most: most * axis.perHour, closed: rest)
                            // A new one for each range, whose length differs, so it starts at its end.
                            .id(minutes)
                            .padding(.leading, labelWidth)
                    }
            }
                .frame(height: Self.height)
                .accessibilityElement()
                .accessibilityLabel("Points left over time")
                .accessibilityValue(said(shown))
                .accessibilityAdjustableAction { way in
                    withAnimation(.easeOut(duration: 0.2)) { back = min(most, max(0, back + (way == .decrement ? 48 : -48))) }
                }
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(back < 1 ? lines.line : pastLine(shown)).font(.callout).monospacedDigit()
                Spacer(minLength: 0)
                if back >= 1 {
                    Button("Now") { back = 0 }.buttonStyle(.link).font(.callout)
                }
                if let openHistory {
                    Button("History", action: openHistory).buttonStyle(.link).font(.callout).fixedSize()
                }
            }
        }
        .onChange(of: back) { was, _ in
            if closing { closing = false } else if held == nil { held = top(was) }
        }
        .task(id: back) {
            guard held != nil else { return }
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { held = nil }
        }
        // Another range starts on the week ahead.
        .onChange(of: minutes) { rest() }
        // The popover opens on the week ahead, wherever it was left; closing it comes through SidewaysScroll.
        .onDisappear { rest() }
    }

    private func rest() {
        held = nil
        guard back != 0 else { return }
        closing = true
        back = 0
    }

    /// The days that show while it's scrolled back, and how low they went.
    private func pastLine(_ axis: HourAxis) -> AttributedString {
        let from = max(axis.start, lines.past.first?.h ?? 0), to = min(axis.end, 0)
        func when(_ h: Double) -> Date { lines.now.addingTimeInterval(h * 3600) }
        var s = RangeText.days(when(from), when(to))
        if let low = lines.lowest(from: from, to: to) {
            let pct = Int((low.left / Double(low.accounts)).rounded())
            s += " · low **\(pct)%** \(Format.ago(when(low.h), now: lines.now)), \(Int(low.left.rounded())) of \((low.accounts * 100).formatted()) pts"
        }
        return (try? AttributedString(markdown: s)) ?? AttributedString(s)
    }

    private func said(_ axis: HourAxis) -> String { String((back < 1 ? lines.line : pastLine(axis)).characters) }
}

/// Only what shows is drawn, so a swipe redraws ten days however long the history is.
struct RunwayCanvas: View, Animatable {
    var lines: RunwayLines
    var axis: HourAxis
    var top: Double
    var resting: Bool
    @Environment(\.colorScheme) private var scheme

    nonisolated var animatableData: Double {
        get { top }
        set { top = newValue }
    }

    private static let head = 13.0, foot = 15.0

    var body: some View {
        Canvas { c, size in
            guard axis.width > 1 else { return }
            let bottom = size.height - Self.foot, y = { (v: Double) in bottom - max(0, min(v / top, 1.02)) * (bottom - Self.head) }
            grid(c, size, bottom: bottom, y: y)
            c.drawLayer { c in
                c.clip(to: Path(CGRect(x: axis.left, y: 0, width: axis.width, height: size.height)))
                offers(c, bottom: bottom)
                plot(c, bottom: bottom, y: y)
            }
        }
    }

    private func when(_ h: Double) -> Date { lines.now.addingTimeInterval(h * 3600) }
    private func shows(_ h: Double) -> Bool { h > axis.start - 2 && h < axis.end + 2 }
    private func text(_ s: String, _ color: Color = .secondary) -> Text { Text(s).font(.caption2).foregroundStyle(color) }

    private func grid(_ c: GraphicsContext, _ size: CGSize, bottom: Double, y: (Double) -> Double) {
        // At rest, percent of the accounts' week as it buys today, the header's "left this week". Scrolled back there were
        // fewer accounts, so a percent of today's would mislead: points.
        let full = Double(max(1, lines.subs) * 100) / Offer.cost(lines.now), unit = resting ? full / 100 : 1
        for t in YScale(peak: top / unit).ticks where t * unit <= top * 1.001 {
            let at = y(t * unit)
            c.stroke(Path { $0.move(to: CGPoint(x: axis.left, y: at)); $0.addLine(to: CGPoint(x: size.width, y: at)) },
                     with: .color(.secondary.opacity(0.25)), lineWidth: 0.5)
            c.draw(text(resting ? "\(Int(t.rounded()))%" : Format.short(t)), at: CGPoint(x: axis.left - 4, y: at), anchor: .trailing)
        }
        // A line a day and a label every other, counted from now.
        let first = Int((axis.start / 24).rounded(.up)), last = Int((axis.end / 24).rounded(.down))
        guard first <= last else { return }
        // Days between lines, wide enough apart for a label on every other.
        func step(_ perHour: Double) -> Int { [1, 2, 4, 7, 14].first { Double($0) * 24 * perHour >= 19 } ?? 14 }
        let behind = step(axis.perHour), onward = step(axis.perHour * axis.ahead)
        for d in first...last where d.isMultiple(of: d < 0 ? behind : onward) {
            let h = Double(d) * 24, x = axis.x(h)
            c.stroke(Path { $0.move(to: CGPoint(x: x, y: Self.head)); $0.addLine(to: CGPoint(x: x, y: bottom)) },
                     with: .color(.secondary.opacity(0.25)), lineWidth: 0.5)
            guard d.isMultiple(of: 2 * (d < 0 ? behind : onward)), x > axis.left + 8, x < size.width - 12 else { continue }
            c.draw(text(d == 0 ? "now" : abs(d) <= 7 ? Format.weekday(when(h)) : Format.day(when(h))), at: CGPoint(x: x, y: size.height), anchor: .bottom)
        }
    }

    private func offers(_ c: GraphicsContext, bottom: Double) {
        for s in Offer.spans {
            let a = s.start.timeIntervalSince(lines.now) / 3600, b = s.end.timeIntervalSince(lines.now) / 3600
            OfferBand.draw(c, axis: axis, from: a, to: b, top: 0, bottom: bottom, text: "\(Int((1 / s.cost).rounded()))× usage")
        }
    }

    private func plot(_ c: GraphicsContext, bottom: Double, y: @escaping (Double) -> Double) {
        func line(_ points: [Runway.Point], _ color: Color, _ style: StrokeStyle) {
            let p = points.filter { shows(Double($0.hour)) }.map { WorthLine.Point(h: Double($0.hour), points: $0.left) }
            c.stroke(WorthLine.path(WorthLine.at(p, zero: lines.now), axis: axis, y: y), with: .color(color), style: style)
        }
        // Each empty hour is shaded by how many extra subs would fill it: light for +1, dark for more than +5. With extra
        // subs picked, the hours they still leave empty turn the dashed line's blue.
        for (h, need) in lines.needs.sorted(by: { $0.key < $1.key }) where shows(Double(h)) {
            let short = lines.extra > 0 && need > lines.extra
            c.fill(Path(roundedRect: CGRect(x: axis.x(Double(h)), y: Self.head, width: axis.perHour * axis.ahead + 0.3, height: bottom - Self.head), cornerRadius: 1),  // Not a bar: an hour that joins the next one
                   with: .color(short ? Theme.session.opacity(0.5) : Theme.redMark.opacity(InsightsSections.shade(need))))
        }
        let past = lines.past.filter { shows($0.h) }
        // A new run wherever the readings skip an hour, so a gap stays open.
        let runs = past.reduce(into: [[RunwayLines.Past]]()) { out, p in
            if let last = out.last?.last, p.h - last.h < 1.6 { out[out.count - 1].append(p) } else { out.append([p]) }
        }
        for run in runs {
            // What every account full would buy, a step up with each new one.
            var steps: [WorthLine.Point] = []
            for p in run {
                if let last = steps.last { steps.append(.init(h: p.h, points: last.points)) }
                steps.append(.init(h: p.h, points: Double(p.accounts * 100)))
            }
            c.stroke(WorthLine.path(WorthLine.at(steps, zero: lines.now), axis: axis, y: y), with: .color(.primary.opacity(0.45)), lineWidth: 1)
            for (a, b) in zip(run, run.dropFirst()) {
                let piece = WorthLine.at([.init(h: a.h, points: a.left), .init(h: b.h, points: b.left)], zero: lines.now)
                c.stroke(WorthLine.path(piece, axis: axis, y: y), with: .color(a.pace.map { BurnRow.heat($0, mark: true) } ?? Theme.claude),
                         style: StrokeStyle(lineWidth: 2, lineCap: .round))
            }
        }
        if shows(0) {
            c.stroke(Path { $0.move(to: CGPoint(x: axis.x(0), y: Self.head)); $0.addLine(to: CGPoint(x: axis.x(0), y: bottom)) },
                     with: .color(.secondary.opacity(0.7)), lineWidth: 1)
        }
        // Each sub's reset as a short tick on the baseline, so only day lines cross the chart.
        // Weeks of them in the narrow days would be one gray strip over the line, so there they're short, faint and apart.
        var last = -Double.infinity
        for h in lines.resets.sorted() where shows(h) && h >= axis.start {
            let x = axis.x(h), narrow = axis.ahead > 1 && h < 0
            if narrow, x - last < 4 { continue }
            last = x
            c.stroke(Path { $0.move(to: CGPoint(x: x, y: bottom)); $0.addLine(to: CGPoint(x: x, y: bottom - (narrow ? 5 : 11))) },
                     with: .color(.secondary.opacity(narrow ? 0.5 : 0.8)), lineWidth: narrow ? 1 : 1.5)
        }
        if axis.end > 0 {
            // Every account full, on through the week ahead: it halves where an offer ends.
            let full = [WorthLine.Point(h: 0, points: Double(lines.subs * 100)), .init(h: Double(Runway.hours), points: Double(lines.subs * 100))]
            c.stroke(WorthLine.path(WorthLine.at(full, zero: lines.now), axis: axis, y: y), with: .color(.primary.opacity(0.45)), lineWidth: 1)
            if lines.extra > 0 { line(lines.plus, Theme.session, StrokeStyle(lineWidth: 1.5, dash: [4, 3])) }
            line(lines.floor, Theme.amberMark.opacity(0.8), StrokeStyle(lineWidth: 1.2, dash: [3, 3]))
            line(lines.ceiling, Theme.redMark.opacity(0.8), StrokeStyle(lineWidth: 1.2, dash: [3, 3]))
            line(lines.base, .primary, StrokeStyle(lineWidth: 2, lineJoin: .round))
            if let w = lines.weakest, shows(Double(w)), let p = lines.base.first(where: { $0.hour == w }) {
                let at = CGPoint(x: axis.x(Double(w) + 0.5), y: y(p.left / Offer.cost(when(Double(w)))))
                c.fill(Path(ellipseIn: CGRect(x: at.x - 3.5, y: at.y - 3.5, width: 7, height: 7)), with: .color(.primary))
            }
        }
        for m in RunwayLines.together(lines.free.filter { $0.h >= axis.start && $0.h <= axis.end }, within: 34, x: axis.x) {
            // The hour after the reset, which holds what it gave back, so the mark sits on top of the jump.
            guard let p = past.first(where: { $0.h >= m.h }) ?? past.last else { continue }
            FreeMark.draw(c, at: CGPoint(x: axis.x(m.h), y: y(p.left / Offer.cost(when(p.h)))), count: m.count, floor: Self.head, axis: axis,
                          edges: Offer.spans.flatMap { [$0.start, $0.end] }.map { axis.x($0.timeIntervalSince(lines.now) / 3600) })
        }
    }
}

/// The days an offer ran, behind a chart.
enum OfferBand {
    /// Whether words this wide are drawn in the band.
    static func fits(_ text: Double, in band: Double) -> Bool { text + 8 < band }

    static func draw(_ c: GraphicsContext, axis: HourAxis, from a: Double, to b: Double, top: Double, bottom: Double, text: String) {
        guard b > axis.start, a < axis.end else { return }
        let x0 = max(axis.left, axis.x(a)), x1 = min(axis.left + axis.width, axis.x(b))
        c.fill(Path(CGRect(x: x0, y: top, width: x1 - x0, height: bottom - top)), with: .color(Theme.attention.opacity(0.08)))  // Not a bar: a shaded stretch
        for x in [axis.x(a), axis.x(b)] where x >= axis.left && x <= axis.left + axis.width {
            c.stroke(Path { $0.move(to: CGPoint(x: x, y: top)); $0.addLine(to: CGPoint(x: x, y: bottom)) },
                     with: .color(Theme.attention.opacity(0.6)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        }
        guard !text.isEmpty else { return }
        let label = c.resolve(Text(text).font(.caption2.weight(.semibold)).foregroundStyle(Theme.attention))
        if fits(label.measure(in: CGSize(width: 400, height: 40)).width, in: x1 - x0) { c.draw(label, at: CGPoint(x: x0 + 5, y: top), anchor: .topLeading) }
    }
}

/// Free resets on the line of points left: a green dot and how many.
enum FreeMark {
    /// Where a label over `dot` is centered: the nearest place inside the plot with no offer's edge running through it.
    static func center(dot: Double, width: Double, edges: [Double], in plot: ClosedRange<Double>) -> Double {
        let half = width / 2, x = max(plot.lowerBound + half, min(plot.upperBound - half, dot))
        func clear(_ x: Double) -> Bool { edges.allSatisfy { abs($0 - x) >= half + 2 } }
        if clear(x) { return x }
        let beside: [Double] = edges.map { $0 - half - 3 } + edges.map { $0 + half + 3 }
        let free: [Double] = beside.filter { at in
            at - half >= plot.lowerBound && at + half <= plot.upperBound && clear(at)
        }
        return free.min { abs($0 - dot) < abs($1 - dot) } ?? x
    }

    static func draw(_ c: GraphicsContext, at p: CGPoint, count: Int, floor: Double, axis: HourAxis, edges: [Double]) {
        c.fill(Path(ellipseIn: CGRect(x: p.x - 3.5, y: p.y - 3.5, width: 7, height: 7)), with: .color(Theme.greenMark))
        let label = c.resolve(Text("↻\(count)").font(.caption2.weight(.semibold)).foregroundStyle(Theme.green))
        let x = center(dot: p.x, width: label.measure(in: CGSize(width: 100, height: 40)).width, edges: edges, in: axis.left...(axis.left + max(0, axis.width)))
        c.draw(label, at: CGPoint(x: x, y: max(floor + 6, p.y - 11)))
    }
}
