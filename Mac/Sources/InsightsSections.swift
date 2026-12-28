import Charts
import SwiftUI

/// Under spend now: the 7-day runway, and the daily chart the Spend card draws for 30d and 90d picks. Sessions
/// by hour moved to Pipeline on November 23. The popover owns the keys and passes `extra` and `day` in.
struct InsightsSections: View, Equatable {
    var store: QuotasStore
    var extra: Int
    /// The day whose menu is open on the daily chart, from the pointer, a tap or the arrow keys.
    var day: String?
    /// Bumps on every refresh, so moving the selection in the list doesn't redraw these charts.
    var version: Int
    var setExtra: (Int) -> Void
    var setDay: (String?) -> Void
    /// Who started a day's dollars, in its menu.
    var startedBy: ((Date?, Double?) -> AnyView)? = nil
    /// On the phone, the tapped bar's place in the chart, which its menu points at.
    @State private var spot: CGRect? = nil
    /// Claude's spend today from the live ledger, and where today's pace ends it at midnight (LiveSeries.today).
    var todaySoFar: Double? = nil
    var todayProjected: Double? = nil
    /// The runway sits under spend now. `daily(n)` is the last `n` days' stats and chart without a card, which the
    /// Spend card draws for a 30d or 90d pick: Spend by day was its own section at the bottom until 2026-12-18, when
    /// the user merged it in, since a 30d pick drew the same bars twice.
    enum Part: Equatable, Sendable { case runway, daily(Int) }
    var part: Part = .runway
    /// The window whose rate the runway projects, picked in the burn row and kept across launches.
    @AppStorage("runwayMinutes") private var rateMinutes = TimeRange.d1.minutes

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.part == b.part && a.extra == b.extra && a.day == b.day && a.version == b.version
            && a.todaySoFar?.rounded() == b.todaySoFar?.rounded() && a.todayProjected?.rounded() == b.todayProjected?.rounded()
    }

    var body: some View {
        switch part {
        case .runway: runway
        case .daily(let n): daily(n)
        }
    }

    private var now: Date { store.updatedAt ?? .now }

    // MARK: runway

    private var runway: some View {
        let fleet = store.fleet
        // cswap's log gives every window; before it loads, only Fleet's own 24 hours exist.
        let rates = store.runwayRates(minutes: rateMinutes, now: now)
        let window = store.burn.flatMap { TimeRange(rawValue: $0.rateWindow(rateMinutes))?.label } ?? "24h"
        let base = Runway.project(subs: fleet.subs, rates: rates, extraSubs: 0, now: now)
        let plus = Runway.project(subs: fleet.subs, rates: rates, extraSubs: extra, now: now)
        let needs = Runway.extraNeeded(subs: fleet.subs, rates: rates, now: now)
        let past = store.pastLeft.filter { $0.hour >= -Self.pastHours }
        // A new segment wherever the samples skip an hour, so a gap stays open.
        let segment = Self.segments(past)
        // Each past hour's pace, colored as the burn tiles are; without cswap's log, plain blue.
        let pace = store.burnSteps.isEmpty ? [:] : Runway.pace(steps: store.burnSteps, subs: fleet.subs.count, now: now)
        let pieces = Self.pieces(past, segment: segment)
        let weakest = base.weakest(extraNeeded: needs)
        let resets = resetHours(fleet)
        // Left at each hour if the fleet ran at the floor: where the projection sits above it at a reset, points expire.
        let floorLine = store.band.map { Runway.project(subs: fleet.subs, rates: [$0.floor], extraSubs: 0, now: now) }
        // Left at each hour at the ceiling, the menu bar's 1×: it reaches 0 at the leanest reset.
        let ceilingLine = store.band.map { Runway.project(subs: fleet.subs, rates: [$0.ceiling], extraSubs: 0, now: now) }
        let lines = [past, base.points, extra > 0 ? plus.points : [], floorLine?.points ?? [], ceilingLine?.points ?? []]
        let top = Self.top(peak: lines.joined().map(\.left).max() ?? 0, full: Double(max(1, fleet.subs.count + extra) * 100))
        let picker = Menu("\(fleet.subs.count) + \(extra) subs") {
            ForEach(0...5, id: \.self) { n in Button("+\(n) · \(Self.emptyText(needs, extra: n))") { setExtra(n) } }
        }
        .menuStyle(.borderlessButton).fixedSize()
        // To the menu's left, over the header's gap, so the menu stays put when the keys show.
        .overlay(alignment: .leading) {
            HStack(spacing: 2) { KeyCap("-"); KeyCap("+") }.fixedSize().alignmentGuide(.leading) { $0[.trailing] + 3 }
        }
        // The picker is a control, so it stays open or closed.
        return Card(title: "Runway at the last \(window)'s rate", key: "Runway", summary: { picker }, note: { picker }) {
            Chart {
                // Each empty hour is shaded by how many extra subs would fill it: light for +1, dark for more than +5.
                ForEach(needs.keys.sorted(), id: \.self) { h in
                    // With extra subs picked, the hours they still leave empty turn the dashed line's blue.
                    let short = extra > 0 && needs[h]! > extra
                    RectangleMark(xStart: .value("h", h), xEnd: .value("h", h + 1))
                        .foregroundStyle(short ? Theme.session.opacity(0.5) : Theme.red.opacity(Self.shade(needs[h]!)))
                        .cornerRadius(2)
                }
                // The past, one short piece per hour, each in its hour's pace color.
                ForEach(pieces, id: \.from.hour) { piece in
                    let color = pace[piece.from.hour].map { BurnRow.heat($0) } ?? Theme.claude
                    ForEach([piece.from, piece.to], id: \.hour) { p in
                        LineMark(x: .value("h", p.hour), y: .value("left", p.left), series: .value("s", "past\(piece.from.hour)"))
                            .foregroundStyle(color).lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round))
                    }
                }
                RuleMark(x: .value("now", 0)).foregroundStyle(Color.secondary.opacity(0.7))
                // Each sub's reset as a short tick on the baseline, so only day lines cross the chart.
                ForEach(resets, id: \.self) { h in
                    RuleMark(x: .value("reset", h), yStart: .value("left", 0), yEnd: .value("left", top * 0.12))
                        .foregroundStyle(Color.secondary.opacity(0.8)).lineStyle(StrokeStyle(lineWidth: 1.5))
                }
                if extra > 0 {
                    ForEach(plus.points, id: \.hour) { p in
                        LineMark(x: .value("h", p.hour), y: .value("left", p.left), series: .value("s", "plus"))
                            .foregroundStyle(Theme.session).lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    }
                }
                if let floorLine {
                    ForEach(floorLine.points, id: \.hour) { p in
                        LineMark(x: .value("h", p.hour), y: .value("left", p.left), series: .value("s", "floor"))
                            .foregroundStyle(Theme.amber.opacity(0.8)).lineStyle(StrokeStyle(lineWidth: 1.2, dash: [3, 3]))
                    }
                }
                if let ceilingLine {
                    ForEach(ceilingLine.points, id: \.hour) { p in
                        LineMark(x: .value("h", p.hour), y: .value("left", p.left), series: .value("s", "ceiling"))
                            .foregroundStyle(Theme.red.opacity(0.8)).lineStyle(StrokeStyle(lineWidth: 1.2, dash: [3, 3]))
                    }
                }
                ForEach(base.points, id: \.hour) { p in
                    LineMark(x: .value("h", p.hour), y: .value("left", p.left), series: .value("s", "base"))
                        .foregroundStyle(Color.primary).lineStyle(StrokeStyle(lineWidth: 2))
                }
                if let w = weakest, let p = base.points.first(where: { $0.hour == w }) {
                    PointMark(x: .value("h", Double(w) + 0.5), y: .value("left", p.left))
                        .symbolSize(40).foregroundStyle(Color.primary)
                }
            }
            .chartXScale(domain: -Self.pastHours...Runway.hours)
            .chartYScale(domain: 0...top)
            .chartXAxis {
                // A grid line every day; a label every other day, one on now, so ten days fit the width.
                AxisMarks(values: Array(stride(from: -Self.pastHours, through: Runway.hours, by: 24))) { _ in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color.secondary.opacity(0.25))
                }
                AxisMarks(values: Array(stride(from: -Self.pastHours + 24, through: Runway.hours - 24, by: 48))) { v in
                    AxisValueLabel {
                        if let h = v.as(Int.self) { Text(h == 0 ? "now" : Format.weekday(now.addingTimeInterval(Double(h) * 3600))) }
                    }
                }
            }
            // Labeled as percent of the fleet's week, the header's "left this week": 100% is every current sub full.
            .chartYAxis {
                let full = Double(max(1, fleet.subs.count) * 100)
                let pct = top / full * 100
                AxisMarks(position: .leading, values: YScale(peak: pct).ticks.filter { $0 <= pct }.map { $0 * full / 100 }) { v in
                    AxisGridLine()
                    AxisTick()
                    AxisValueLabel { if let p = v.as(Double.self) { Text("\(Int((p / full * 100).rounded()))%") } }
                }
            }
            .frame(height: 110)
            Text(runwayLine(base, plus, needs: needs, weakest: weakest)).font(.callout)
            HStack(spacing: 6) {
                Legend(colors: [BurnRow.heat(0.7), BurnRow.heat(1), BurnRow.heat(1.3)], text: "Pace")
                HStack(spacing: 4) {
                    Rectangle().fill(Color.secondary).frame(width: 1.5, height: 8)
                    Text("Reset").foregroundStyle(.secondary).lineLimit(1).fixedSize()
                }
                if store.band != nil {
                    Legend(color: Theme.amber, text: "Floor")
                    Legend(color: Theme.red, text: "Ceiling")
                }
                Legend(color: .primary, text: fleet.subs.count == 1 ? "1 sub" : "\(fleet.subs.count) subs")
                if extra > 0 { Legend(color: Theme.session, text: "+\(extra)") }
                // Empty hours run light to dark by how many extra subs would fill them, as one gradient like Pace's.
                Legend(colors: (1...6).map { k in extra > 0 && k > extra ? Theme.session.opacity(0.5) : Theme.red.opacity(Self.shade(k)) },
                       text: "Empty")
            }
            .font(.caption)
        }
    }


    /// Hours of history before now: enough to see the recent trend, so the week ahead gets most of the width.
    static let pastHours = 3 * 24

    /// The y-axis top: the highest line plus a little headroom, never above every sub full.
    static func top(peak: Double, full: Double) -> Double { min(full, max(peak * 1.08, 100)) }

    /// Each past hour's segment number, starting a new one after every skipped hour.
    private static func segments(_ points: [Runway.Point]) -> [Int: Int] {
        var out: [Int: Int] = [:]
        var n = 0
        for (i, p) in points.enumerated() {
            if i > 0, p.hour - points[i - 1].hour > 1 { n += 1 }
            out[p.hour] = n
        }
        return out
    }

    /// Neighboring past points as one-hour pieces, none across a gap.
    struct Piece { var from: Runway.Point; var to: Runway.Point }
    private static func pieces(_ points: [Runway.Point], segment: [Int: Int]) -> [Piece] {
        zip(points, points.dropFirst()).compactMap { a, b in segment[a.hour] == segment[b.hour] ? Piece(from: a, to: b) : nil }
    }

    /// Hours of the next week still empty with `extra` subs added, and their share of it.
    private static func emptyText(_ needs: [Int: Int], extra: Int) -> String {
        let h = needs.values.filter { $0 > extra }.count
        return h == 0 ? "never empty" : "\(h)h empty (\(Int((Double(h) / Double(Runway.hours) * 100).rounded()))%)"
    }

    /// Red opacity for an empty hour that `k` extra subs would fill, from clearly visible at +1 to near solid past +5.
    private static func shade(_ k: Int) -> Double { [0.30, 0.42, 0.54, 0.66, 0.78, 0.90][min(max(k, 1), 6) - 1] }

    private func runwayLine(_ base: Runway, _ plus: Runway, needs: [Int: Int], weakest: Int?) -> AttributedString {
        var s: String
        let at = { (h: Int) in Format.when(now.addingTimeInterval(Double(h) * 3600), now: now) }
        if let w = weakest, let k = needs[w] {
            let fix = k > 5 ? "more than +5" : "+\(k)"
            s = "Weakest **\(at(w))**, needs **\(fix)**. \(base.dryHours.count)h empty this week."
        } else if let w = weakest, let p = base.points.first(where: { $0.hour == w }) {
            s = "Lasts the week. Lowest **\(at(w))**, \(Int(p.left.rounded())) pts left."
        } else {
            s = "Lasts the week."
        }
        if extra > 0 { s += " With +\(extra): **\(plus.dryHours.count)h** empty." }
        return (try? AttributedString(markdown: s)) ?? AttributedString(s)
    }

    private func resetHours(_ fleet: Fleet) -> [Double] {
        var out: [Double] = []
        for sub in fleet.subs {
            guard let reset = sub.weekReset else { continue }
            let h = reset.timeIntervalSince(now) / 3600
            if h > 0 && h < Double(Runway.hours) { out.append(h) }
        }
        return out
    }

    // MARK: spend

    /// The days a `daily(n)` chart draws, oldest first: the popover's left and right keys step through the same.
    static func dailyKeys(_ store: QuotasStore, _ n: Int) -> [String] { store.spendHistory.suffix(n).map(\.date) }

    private func daily(_ n: Int) -> some View {
        // Today's Claude part from the live ledger when it's ahead of CodexBar's, which lags hours behind.
        let todayKey = Archive.dayName(.now)
        let days = store.spendHistory.suffix(n).map { d -> Day in
            var d = d
            if d.date == todayKey, let s = todaySoFar { d.claude = max(d.claude, s) }
            return d
        }
        let average = RollingAverage.spend(store.spendHistory, shown: days.map(\.date), today: todayKey)
        let projected = todayProjected.flatMap { p in days.last.flatMap { $0.date == todayKey && p > $0.claude ? p : nil } }
        let sel = days.first { $0.date == day }
        let usesClaude: Bool = days.contains { $0.claude > 0 }
        let usesCodex: Bool = days.contains { $0.codex > 0 || $0.codexShort != nil }
        let rate = store.dollarsPerPoint
        // Unused points as API-price dollars, at each provider's own rate over the last 14 days.
        func wasted(_ key: String) -> Double {
            let u = store.unused[key] ?? UnusedDay()
            return u.claude * (rate.claude ?? 0) / Offer.cost(Archive.noon(key)) + u.codex * (rate.codex ?? 0)
        }
        let unusedPoints = days.reduce(0) { $0 + (store.unused[$1.date]?.total ?? 0) }
        // Unused counts only the days the weekly history reaches, and says how many, so a 90-day pick over 40 days of
        // history isn't read as 90 days with little unused.
        let since: String? = store.weeksSince.map { Archive.dayName($0) }
        let covered: [Day] = since.map { s in days.filter { $0.date >= s } } ?? []
        // What today's Claude subs sustain in a day (n × 100 / 7 points), in dollars at the last 14 days' rate.
        let target = rate.claude.map { Double(store.fleet.subs.count) * 100 / 7 * $0 / Offer.cost(.now) }
        let peak = max(target ?? 0, days.map { $0.claude + $0.codex + wasted($0.date) }.max() ?? 0,
                       projected.map { $0 + (days.last?.codex ?? 0) + wasted(todayKey) } ?? 0)
        func claudeColor(_ v: Double) -> Color { target.map { LiveSpend.barColor(v / max($0, 0.01)) } ?? Theme.claude }
        // No Today stat: hovering today's bar says it. A shorter span beside the picked one, then unused.
        func stat(_ k: Int) -> some View {
            let span = days.suffix(k)
            let total = span.reduce(0) { $0 + $1.total }
            return Stat(label: "\(span.count) days", value: Day.money(total, short: Day.short(span)), sub: "\(Format.money(total / Double(max(1, span.count))))/day")
        }
        func menu(_ d: Day) -> SpendMenu {
            var parts: [SpendMenu.Part] = []
            // A service with no spend over the days shown isn't in use, so it isn't named.
            if usesClaude { parts.append(.init(color: claudeColor(d.claude), text: "\(Format.money(d.claude)) Claude")) }
            if usesCodex {
                parts.append(.init(color: Theme.codex, text: "\(Day.money(d.codex, short: d.codexShort != nil)) Codex", tip: d.codexShort ?? ""))
            }
            // Shown on every day while the days shown had any, so the grey always has its name beside it.
            if unusedPoints >= 0.5 {
                let u = store.unused[d.date] ?? UnusedDay()
                parts.append(.init(color: Theme.unused, text: "\(Format.money(wasted(d.date))) unused",
                                   tip: "\(Int(u.claude.rounded())) Claude and \(Int(u.codex.rounded())) Codex points left when their weeks reset this day"))
            }
            return SpendMenu(title: dayLabel(d.date), total: Day.money(d.total, short: d.codexShort != nil), parts: parts, startedBy: startedBy?(Archive.noon(d.date), d.total))
        }
        // Built before the view, in typed steps: Xcode 26 can't type-check it inside one.
        let unusedMoney: Double = covered.reduce(0.0) { $0 + wasted($1.date) }
        let coveredPoints: Double = covered.reduce(0) { $0 + (store.unused[$1.date]?.total ?? 0) }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                stat(n >= 90 ? 30 : 14)
                stat(n)
                if since == nil {
                    Stat(label: "Unused", value: "–", sub: "no weekly history yet")
                } else {
                    Stat(label: "Unused \(covered.count) days", value: Format.money(unusedMoney), sub: "\(Format.short(coveredPoints)) pts at resets")
                }
            }
            Chart {
                ForEach(days) { d in
                    // Claude's part is colored against the line, as the 24-hour spend bars are.
                    // Solid colors: dimming the other days turned red and amber brown on the dark popover.
                    BarMark(x: .value("day", d.date), y: .value("spend", d.claude))
                        .foregroundStyle(claudeColor(d.claude)).cornerRadius(2)
                    BarMark(x: .value("day", d.date), y: .value("spend", d.codex))
                        .foregroundStyle(Theme.codex).cornerRadius(2)
                    // Quota that expired unused that day, stacked on the spend in the same dollars.
                    BarMark(x: .value("day", d.date), y: .value("spend", wasted(d.date)))
                        .foregroundStyle(Theme.unused).cornerRadius(2)
                }
                // Today's projection: a faint bar from what's spent up to where today's pace ends at midnight.
                if let projected, let t = days.last {
                    let top = t.claude + t.codex + wasted(t.date)
                    BarMark(x: .value("day", t.date), yStart: .value("spend", top), yEnd: .value("spend", top + projected - t.claude))
                        .foregroundStyle(claudeColor(projected).opacity(0.35)).cornerRadius(2)
                }
                if let target {
                    RuleMark(y: .value("target", target)).foregroundStyle(Theme.onFill.opacity(0.9))
                        .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 2]))
                }
                TrendLine(points: average.map { (x: $0.date, y: $0.usd) })
            }
            .chartLegend(.hidden)
            .chartYAxis(.hidden)
            .chartXAxis(.hidden)
            // Fixed, so nothing the pointer adds can rescale the bars.
            // The average counts too: a spike just before the first day can carry it over every bar.
            .chartYScale(domain: 0...max(peak, average.map(\.usd).max() ?? 0, 1))
            .chartOverlay { proxy in
                GeometryReader { g in
                    if let sel, let bar = proxy.positionRange(forX: sel.date) {
                        BarTick(x: bar.lowerBound, width: bar.upperBound - bar.lowerBound, under: g.size.height)
                    }
                    ChartPicker { x in
                        guard let x, let s: String = proxy.value(atX: x) else { if day != nil { setDay(nil) }; return }
                        if let bar = proxy.positionRange(forX: s) {
                            spot = CGRect(x: bar.lowerBound, y: 0, width: bar.upperBound - bar.lowerBound, height: g.size.height)
                        }
                        if s != day { setDay(s) }
                    }
                    .accessibilityLabel("Spend by day, last \(n) days")
                }
            }
            .frame(height: 90)
            .panel(isPresented: Binding(get: { sel != nil }, set: { if !$0 { setDay(nil) } }), arrowEdge: .leading, spot: spot) {
                if let sel { menu(sel) }
            }
            // The ends' dates under the chart rather than as axis labels, which centered on the first bar and ran off the edge.
            HStack {
                Text(days.first.map { dayLabel($0.date) } ?? "")
                Spacer()
                // The dashed line's value, between the ends.
                if let target { Text("╌ \(Format.money(target))/day target"); Spacer() }
                // Where today's pace ends it at midnight, which the Today stat said until 2026-12-18: the faint bar has no axis.
                Text(projected.map { "today, ~\(Format.money($0 + (days.last?.codex ?? 0))) by 12am" } ?? "today")
            }
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func dayLabel(_ key: String) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        return f.date(from: key).map { $0.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()) } ?? key
    }
}

/// A popover section that folds to its header, as `Fold` does. Closed, the header says what's inside: `summary`, a
/// small graphic and its numbers, which every card has, so an empty one stops a debug build.
/// Open, the rows say it, so the header shows only `note`: a control, or a number the open rows don't show
///.
struct Card<Summary: View, Note: View, Content: View>: View {
    var title: String
    /// The name his click on it is kept under: the title, unless the title changes with a picked range.
    var key: String
    /// Whether the card starts open, until he clicks it.
    var opens = true
    @ViewBuilder var summary: () -> Summary
    @ViewBuilder var note: () -> Note
    @ViewBuilder var content: () -> Content

    private let folds = FoldState("Quotas")
    @Environment(\.cardsOpen) private var cardsOpen
    private var open: Bool { folds.isOpen(key, opens || cardsOpen) }

    init(title: String, key: String? = nil, opens: Bool = true, @ViewBuilder summary: @escaping () -> Summary,
         @ViewBuilder note: @escaping () -> Note, @ViewBuilder content: @escaping () -> Content) {
        assert(Summary.self != EmptyView.self, "Card \(title) needs a summary beside its chevron")
        self.title = title
        self.key = key ?? title
        self.opens = opens
        self.summary = summary
        self.note = note
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SectionTitle.below) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Button { folds.click(key, from: open) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        SectionTitle(title)
                        FoldChevron(open: open)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .accessibilityValue(open ? "Expanded" : "Collapsed")
                Spacer()
                if open { note().font(.caption) } else { summary().font(.caption) }
            }
            if open { content().fadesIn() }
        }
        .padding(.horizontal, 4).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension EnvironmentValues {
    /// Every card starts open, as a fold's `expandAll` does: for snapshots and the phone's demo screenshots.
    @Entry var cardsOpen = false
}

extension Card where Note == EmptyView {
    /// A card whose open rows say everything its summary does.
    init(title: String, key: String? = nil, opens: Bool = true, @ViewBuilder summary: @escaping () -> Summary,
         @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, key: key, opens: opens, summary: summary, note: { EmptyView() }, content: content)
    }
}

struct Stat: View {
    var label: String, value: String, sub: String
    /// The value's color, such as Fable's indigo; the label and sub stay grey so they read on the dark popover.
    var color: Color = .primary
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.bold)).monospacedDigit().foregroundStyle(color)
            Text(sub).font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A swatch and its label; several colors draw a wider gradient swatch.
struct Legend: View {
    var colors: [Color], text: String
    var round = false
    init(color: Color, text: String, round: Bool = false) { self.init(colors: [color], text: text, round: round) }
    init(colors: [Color], text: String, round: Bool = false) { self.colors = colors; self.text = text; self.round = round }
    var body: some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: round ? 4 : 2)
                .fill(LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing))
                .frame(width: colors.count > 1 ? 14 : 8, height: 8)
            Text(text).foregroundStyle(.secondary).lineLimit(1).fixedSize()
        }
    }
}
