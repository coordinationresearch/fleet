import Charts
import SwiftUI

/// The Quotas popover's card for spend over the window picked in the burn row (TimeRange.picks, 2h to 90d):
/// API-price dollars per bucket on every Mac (per day from QuotasStore's spend history past 7 days), Claude's part colored against
/// the dashed line its subs sustain (its tallest labeled with how many times the line it reaches) with Codex's stacked on
/// it, and the window's pace: cswap's measured points an hour against what the subs sustain, the Burn row's number for the
/// same window. Until 2026-12-08 the pace was the dollars times the last 24 hours' points per dollar, which read
/// 2.2× beside a 1.3× tile, since points per dollar swings hour to hour. The runway card follows the same pick.
/// Three stats lead it, chosen by the pick: a shorter window beside the picked one, then Fable's part, or for 30d and
/// 90d the quota that went unused. Codex's part is a fourth where it
/// spent any. For those two the popover hands in `daily`, the stacked chart by day that was the Spend by day section.
struct LiveSpend: View {
    /// Nil, or a ledger not read yet, still draws a 30d or 90d pick from `daily`, which reads the spend history alone.
    var live: LiveStore?
    /// Every day's spend, oldest first, for the ranges past the live ledger's 7 days.
    var days: [Day] = []
    /// cswap's measured burn, which the pace reads; with none, or a log that doesn't reach back over the window, no pace shows.
    var burn: Burn? = nil
    /// With a band, the pace reads against the ceiling in the band's colors, as the Burn tile and the menu bar do.
    var band: Band? = nil
    /// The stats and chart for a 30d or 90d pick, in place of this card's own bars: InsightsSections' `daily` part.
    var daily: AnyView? = nil
    /// Who started the window's dollars, in the menu the bar at a time opens (StartedBy, from Pipeline's ledger reading).
    var startedBy: ((Date?, Double?) -> AnyView)? = nil
    /// The time whose bar's menu is open, kept as a time so a new reading moves the bar and not the pick, and on the
    /// phone the bar's place in the chart, which the menu points at.
    @State private var pointed: Date? = nil
    @State private var spot: CGRect? = nil
    /// Where the bars are in the chart, past the dollar labels.
    @State private var plot: CGRect = .zero
    /// The window the burn row picked; the runway card reads the same key.
    @AppStorage("runwayMinutes") private var picked = TimeRange.d1.minutes
    /// The window to draw in place of the pick: the popover passes 30d when it draws no Burn row to pick with.
    var pick: Int? = nil
    private var minutes: Int { pick ?? picked }

    /// The key of the 7-day average the 30d and 90d charts draw.
    private var averageKey: TrendKey? {
        guard minutes > TimeRange.d7.minutes, daily != nil else { return nil }
        let shown = days.suffix((TimeRange(rawValue: minutes) ?? .d30).days).map(\.date)
        return RollingAverage.spend(days, shown: shown, today: Archive.dayName(.now)).last
            .map { TrendKey(label: "7-day avg", value: Day.money($0.usd, short: $0.short) + "/d") }
    }

    var body: some View {
        if let live, let l = live.series {
            card(l, pace: live.pace)
        } else if minutes > TimeRange.d7.minutes, let daily {
            let range = TimeRange(rawValue: minutes) ?? .d30
            let shown = Array(days.suffix(range.days))
            Card(title: "Spend · last \(range.label)", key: "Spend", summary: {
                MiniBars(values: MiniBars.binned(shown.map(\.total)), color: Self.tint(claude: shown.map(\.claude)))
                Text("\(Self.dollars(shown.reduce(0) { $0 + $1.total }))\(Day.short(shown) ? "+" : "") last \(shown.count)d").foregroundStyle(.secondary).monospacedDigit()
            }, note: { averageKey }) {
                daily
            }
        }
    }

    private func card(_ l: LiveSeries, pace: LivePace?) -> some View {
        let range = TimeRange(rawValue: minutes) ?? .d1
        // Past 7 days the live ledger runs out, so the bars are days from the spend history.
        let daily = minutes > TimeRange.d7.minutes
        let size = daily ? 1440 : LiveSeries.bucketMinutes[minutes] ?? 60
        let shown = daily ? Array(days.suffix(range.days)) : []
        // Claude and Codex both, as the daily chart's stats count them. Codex's part is left out of a window some Mac hasn't
        // read whole, and the sums say "+".
        let codex = daily ? nil : l.codex
        let codexUSD: Double? = codex?.dollars(minutes: minutes)
        let claudeBuckets: [Double] = daily ? shown.map(\.claude) : l.usdBuckets[minutes] ?? []
        let codexBuckets: [Double] = codexUSD == nil ? [] : codex?.buckets[minutes] ?? []
        let buckets: [Double] = daily ? shown.map(\.total) : claudeBuckets.indices.map { claudeBuckets[$0] + (codexBuckets[safe: $0] ?? 0) }
        let n = buckets.count
        let more: String = daily ? (Day.short(shown) ? "+" : "") : Self.more(codex, minutes)
        let claude: Double = l.usdMinutes[minutes] ?? claudeBuckets.reduce(0, +)
        let total: Double = daily ? buckets.reduce(0, +) : claude + (codexUSD ?? 0)
        // Over the days there are, so 36 days of spend under a 90-day pick isn't read as a slow quarter.
        let spanMinutes = daily ? Double(max(1, n) * 1440) : Double(minutes)
        let measured = burn.flatMap { $0.covers(minutes) ? $0 : nil }
        let ceiling = band.flatMap { $0.floor > 0.05 ? $0 : nil }
        let ratio = measured.map { m in ceiling.map { $0.ratio(m.perHour[minutes] ?? 0) } ?? m.ratio(minutes) }
        let paceColor: (Double) -> Color = { r in
            guard let c = ceiling, let m = measured else { return Self.color(r) }
            return QuotasView.color(c.zone(m.perHour[minutes] ?? 0))
        }
        let line = pace?.sustainable(minutes: Double(size))
        let peak = claudeBuckets.indices.max { claudeBuckets[$0] < claudeBuckets[$1] }
        // Headroom over the tallest bar for its "+130%" label.
        let y = YScale(peak: max((buckets.max() ?? 0) * 1.2, line ?? 0), floor: 0.01, whole: false)
        let span = n * size, gap = Double(size) * 0.12
        // Built before the view, in typed steps: Xcode 26 can't type-check them inside one.
        let spanLabel: String = daily && n < range.days ? "last \(n)d" : "last \(range.label)"
        let rateLabel: String = daily ? "\(Self.dollars(total / Double(max(1, n))))/day" : "\(Self.dollars(total * 60 / spanMinutes))/h"
        // Fable's part, only where every Mac's Fable ledger reaches back over the window; past 7 days there's none.
        let fable: Double? = daily ? nil : l.fable(minutes: minutes)
        let fableBuckets: [Double] = fable == nil ? [] : l.fableBuckets[minutes] ?? []
        // The next shorter pick beside the picked one, each as dollars an hour so the two compare.
        let shorter: Int? = Self.shorter[minutes]
        let shorterUSD: Double? = shorter.flatMap { m in l.usdMinutes[m].map { $0 + (codex?.dollars(minutes: m) ?? 0) } }
        // Codex shows once it spent any, or when nobody can say; Fable's part of nothing doesn't.
        let codexStat = codex.flatMap { c in codexUSD == 0 && c.unpriced(minutes: minutes).isEmpty ? nil : Self.codex(c, minutes: minutes, of: total) }
        let fableShown = claude > 0 || codexStat == nil
        // The header's bars cover the card's whole span, in at most 24.
        let recent = MiniBars.binned(buckets)
        // Colored by Claude's part alone, as the open chart is: the line is what the Claude subs sustain.
        let claudeRecent = MiniBars.binned(claudeBuckets)
        let tint = Self.tint(claude: claudeBuckets)
        let paceText = ratio.map { Text(Format.vsPace($0)).fontWeight(.semibold).foregroundStyle(paceColor($0)) }
        return Card(title: "Spend · last \(range.label)", key: "Spend", summary: {
            MiniBars(values: recent, color: tint,
                     colors: recent.count == buckets.count ? line.map { l in claudeRecent.map { $0 > 0 ? Self.barColor($0 / max(l, 0.01)) : Theme.codex } } : nil)
            // No pace read yet: the span's dollars, so the closed header still says something.
            paceText ?? Text("\(Self.dollars(total))\(more) \(spanLabel)").foregroundStyle(.secondary).monospacedDigit()
        }, note: {
            // Open, the chart and its line below say the dollars; only the pace ratio adds to them.
            HStack(spacing: 10) {
                averageKey
                if let paceText { paceText.lineLimit(1) }
            }
        }) {
            if daily, let dailyView = self.daily {
                dailyView
            } else {
                // In thousands past $1k, as the daily stats are: five digits don't read at a glance.
                HStack(alignment: .top) {
                    if let shorter, let label = TimeRange(rawValue: shorter)?.label {
                        Stat(label: "Last \(label)", value: shorterUSD.map { Format.money($0) + Self.more(codex, shorter) } ?? "–",
                             sub: shorterUSD.map { "\(Self.dollars($0 * 60 / Double(shorter)))/h" } ?? "no reading yet")
                    }
                    Stat(label: daily ? "\(n) days" : "Last \(range.label)", value: Format.money(total) + more, sub: rateLabel)
                    if !daily, fableShown {
                        // In the bars' indigo, so it keys them too.
                        Stat(label: "Fable", value: fable.map(Format.money) ?? "–",
                             sub: fable.map { "\(Int((100 * $0 / max(total, 0.01)).rounded()))% of spend" } ?? "not split on every Mac",
                             color: Theme.fable)
                    }
                    // In the teal of its part of the bars.
                    if let codexStat {
                        Stat(label: "Codex", value: codexStat.value, sub: codexStat.sub, color: Theme.codex).tip(codexStat.tip)
                    }
                }
                bars(claudeBuckets, codex: codexBuckets, fableBuckets: fableBuckets, line: line, peak: peak, y: y, span: span, size: size, gap: gap, n: n, l: l)
            }
        }
    }

    /// The pick shown beside each picked window, a step shorter.
    static let shorter: [Int: Int] = [TimeRange.h2.minutes: TimeRange.m30.minutes, TimeRange.d1.minutes: TimeRange.h2.minutes,
                                      TimeRange.d7.minutes: TimeRange.d1.minutes]

    /// The Codex stat of a window: its dollars and their part of `total`, or "–" with why nobody can say. The names of
    /// the models with no price, and what a Mac couldn't read, are its tooltip.
    static func codex(_ c: CodexSpend, minutes: Int, of total: Double) -> (value: String, sub: String, tip: String) {
        let name = { (host: String) in
            let known = SessionBand.mac(host)
            return known == SessionBand.other.label ? host : known
        }
        let unpriced = c.unpriced(minutes: minutes)
        guard let usd = c.dollars(minutes: minutes) else {
            let why = c.errors.sorted { $0.key < $1.key }.map { "\(name($0.key)): \($0.value)" }.joined(separator: "\n")
            let sub = c.unread.isEmpty ? "read \(FlowReading.duration(c.coveredHours * 60)) back" : "not read on \(c.unread.map(name).sorted().joined(separator: ", "))"
            return ("–", sub, why)
        }
        guard unpriced.isEmpty else {
            return (usd > 0 ? Format.money(usd) + "+" : "–", unpriced.count == 1 ? "1 model unpriced" : "\(unpriced.count) models unpriced",
                    unpriced.joined(separator: ", "))
        }
        return (Format.money(usd), "\(Int((100 * usd / max(total, 0.01)).rounded()))% of spend", "")
    }

    /// "+" after a sum that leaves some of Codex's dollars out: a Mac hasn't read them all, or a model has no price.
    static func more(_ c: CodexSpend?, _ minutes: Int) -> String {
        guard let c else { return "" }
        return c.dollars(minutes: minutes) == nil || !c.unpriced(minutes: minutes).isEmpty ? "+" : ""
    }

    /// The closed header's bars: amber, or Codex's teal where Claude spent nothing.
    static func tint(claude: [Double]) -> Color { claude.contains { $0 > 0 } ? Theme.amber : Theme.codex }

    /// A bar's times: "2:12pm to 3:12pm", "Sat 2:12pm to 9:12pm".
    static func times(_ i: Int, of n: Int, size: Int, minutes: Int, end: Date) -> String {
        "\(label((i - n) * size, minutes: minutes, end: end)) to \(Format.time(end.addingTimeInterval(Double((i + 1 - n) * size) * 60)))"
    }

    /// The middle of a bar, counted back from the reading's own end, never from now: an old reading's bars keep their times.
    static func middle(_ i: Int, of n: Int, size: Int, end: Date) -> Date { end.addingTimeInterval((Double(i - n) + 0.5) * Double(size) * 60) }

    /// The bar holding `t`, nil once it's off the chart.
    static func bar(holding t: Date, of n: Int, size: Int, end: Date) -> Int? {
        let i = n + Int((t.timeIntervalSince(end) / Double(size * 60)).rounded(.down))
        return (0..<n).contains(i) ? i : nil
    }

    /// The bar under `x`, nil off the plot or with no bars.
    static func bar(at x: Double, of n: Int, from left: Double, width: Double) -> Int? {
        guard n > 0, width > 0, x >= left, x <= left + width else { return nil }
        return min(n - 1, Int((x - left) / width * Double(n)))
    }

    private func menu(_ i: Int, _ buckets: [Double], codex: [Double], fable: [Double], line: Double?, size: Int, n: Int, l: LiveSeries) -> some View {
        let claude = buckets[safe: i] ?? 0, codexPart = codex[safe: i] ?? 0, fablePart = fable[safe: i] ?? 0
        var parts = [SpendMenu.Part(color: line.map { Self.barColor(claude / max($0, 0.01)) } ?? Theme.amber, text: "\(Self.dollars(claude)) Claude")]
        if fablePart > 0 { parts.append(.init(color: Theme.fable, text: "\(Self.dollars(fablePart)) of it Fable")) }
        // "–" where a Mac hasn't read all of the window's Codex.
        if let c = l.codex {
            if c.dollars(minutes: minutes) == nil { parts.append(.init(color: Theme.codex, text: "– Codex")) }
            else if codex.contains(where: { $0 > 0 }) { parts.append(.init(color: Theme.codex, text: "\(Self.dollars(codexPart)) Codex")) }
        }
        // No total for the split: its columns are the ledger's whole hours, which this bar straddles.
        return SpendMenu(title: Self.times(i, of: n, size: size, minutes: minutes, end: l.end), total: Self.dollars(claude + codexPart) + Self.more(l.codex, minutes), parts: parts,
                         startedBy: startedBy?(Self.middle(i, of: n, size: size, end: l.end), nil))
    }

    private func bars(_ buckets: [Double], codex: [Double], fableBuckets: [Double], line: Double?, peak: Int?, y: YScale, span: Int, size: Int, gap: Double, n: Int, l: LiveSeries) -> some View {
            let bar = pointed.flatMap { Self.bar(holding: $0, of: n, size: size, end: l.end) }
            return Chart {
                ForEach(Array(buckets.enumerated()), id: \.offset) { i, v in
                    // A span on x with one y value draws a floating pill at that value; bars need yStart at 0.
                    RectangleMark(xStart: .value("minute", Double((i - n) * size) + gap),
                                  xEnd: .value("minute", Double((i - n + 1) * size) - gap),
                                  yStart: .value("dollars", 0.0), yEnd: .value("dollars", v))
                        .foregroundStyle(line.map { Self.barColor(v / max($0, 0.01)) } ?? Theme.amber)
                        .cornerRadius(2)
                }
                // Codex's dollars on top of Claude's. The line is what the Claude subs sustain, so they don't color against it.
                ForEach(Array(codex.enumerated()), id: \.offset) { i, v in
                    if v > 0 {
                        RectangleMark(xStart: .value("minute", Double((i - n) * size) + gap),
                                      xEnd: .value("minute", Double((i - n + 1) * size) - gap),
                                      yStart: .value("dollars", buckets[safe: i] ?? 0), yEnd: .value("dollars", (buckets[safe: i] ?? 0) + v))
                            .foregroundStyle(Theme.codex)
                            .cornerRadius(2)
                    }
                }
                // How far Claude's tallest bar goes over the line, above the whole bar.
                if let peak, let line, buckets[peak] / max(line, 0.01) >= 1.1 {
                    PointMark(x: .value("minute", (Double(peak - n) + 0.5) * Double(size)), y: .value("dollars", buckets[peak] + (codex[safe: peak] ?? 0)))
                        .symbolSize(0)
                        .annotation(position: .top, spacing: 1) {
                            Text(Format.vsTarget(buckets[peak] / max(line, 0.01)))
                                .font(.caption2.weight(.bold)).monospacedDigit().foregroundStyle(Theme.red)
                        }
                }
                // Fable's dollars as the bottom of each bar, in indigo.
                ForEach(Array(fableBuckets.enumerated()), id: \.offset) { i, v in
                    if v > 0 {
                        RectangleMark(xStart: .value("minute", Double((i - n) * size) + gap),
                                      xEnd: .value("minute", Double((i - n + 1) * size) - gap),
                                      yStart: .value("dollars", 0.0), yEnd: .value("dollars", min(v, buckets.indices.contains(i) ? buckets[i] : v)))
                            .foregroundStyle(Theme.fable)
                            .cornerRadius(2)
                    }
                }
                if let line {
                    // White, not .primary: inside a chart .primary resolves to the accent blue, which barely showed.
                    RuleMark(y: .value("sustainable", line)).foregroundStyle(Theme.onFill.opacity(0.9))
                        .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 2]))
                }
            }
            .chartXAxis { AxisMarks(values: [-span * 3 / 4, -span / 2, -span / 4]) { v in
                AxisValueLabel { Text(Self.label(v.as(Int.self) ?? 0, minutes: minutes, end: l.end)) }
            } }
            .chartYScale(domain: y.domain)
            // Every other tick, so the dollar labels don't stack on a short chart.
            .chartYAxis { AxisMarks(position: .leading, values: y.ticks.enumerated().filter { $0.offset % 2 == 0 }.map(\.element)) { v in
                AxisGridLine(); AxisValueLabel { Text(Self.dollars(v.as(Double.self) ?? 0)) }
            } }
            .chartXScale(domain: -span...0)
            .chartBackground { proxy in
                GeometryReader { g in
                    let frame = proxy.plotFrame.map { g[$0] } ?? .zero
                    Color.clear.onChange(of: frame, initial: true) { plot = frame }
                }
            }
            .frame(height: 84)
            // Swift Charts keeps an axis label while its value stays the same; the values here are offsets
            // from the reading's end, so without this the times froze at the first draw (40 minutes stale on 2026-11-25).
            .id(l.start)
            // Outside the id, or the menu would close with the chart each new minute.
            .overlay {
                ChartPicker { x in
                    guard let x, let i = Self.bar(at: x, of: n, from: plot.minX, width: plot.width) else { pointed = nil; return }
                    let t = Self.middle(i, of: n, size: size, end: l.end), step = plot.width / Double(n)
                    if pointed != t { pointed = t }
                    spot = CGRect(x: plot.minX + Double(i) * step, y: plot.minY, width: step, height: plot.height)
                }
                .accessibilityLabel("Spend, last \(TimeRange(rawValue: minutes)?.label ?? "")")
                // As wide as the bar, whose gaps are 12% of its slot.
                let step = plot.width / Double(n)
                if let bar { BarTick(x: plot.minX + (Double(bar) + 0.12) * step, width: 0.76 * step, under: plot.maxY) }
            }
            .panel(isPresented: Binding(get: { bar != nil }, set: { if !$0 { pointed = nil } }), arrowEdge: .leading, spot: spot) {
                if let bar { menu(bar, buckets, codex: codex, fable: fableBuckets, line: line, size: size, n: n, l: l) }
            }
    }



    /// A bucket edge `offset` minutes back from the reading's end: a time within 12 hours, a weekday and time beyond.
    static func label(_ offset: Int, minutes: Int, end: Date) -> String {
        let d = end.addingTimeInterval(Double(offset) * 60)
        return minutes > TimeRange.d7.minutes ? Format.day(d) : minutes > 720 ? Format.weekday(d) + " " + Format.time(d) : d.formatted(date: .omitted, time: .shortened)
    }

    /// Spend against what the subs sustain: red at 1.1× or more, amber near 1×, green below 0.9×.
    static func color(_ ratio: Double) -> Color {
        ratio >= 1.1 ? Theme.red : ratio >= 0.9 ? Theme.amber : Theme.green
    }

    /// A bar's color against the line: the pace bands, with red heating from red-orange at 1.1× to full red at
    /// 2.5× and over. Opacity read as maroon on the dark popover, so it blends hue and stays opaque.
    static func barColor(_ ratio: Double) -> Color {
        guard ratio >= 1.1 else { return color(ratio) }
        let f = 0.4 + 0.6 * min((ratio - 1.1) / 1.4, 1)
        return Color(nsColor: PlatformColor.warning.blended(withFraction: f, of: .alertRed) ?? .alertRed)
    }

    /// "$0.55", "$61.6", "$616", "$5k".
    static func dollars(_ v: Double) -> String {
        if let k = Format.thousands(v) { return "$" + k }
        return v == 0 ? "$0" : v >= 100 ? String(format: "$%.0f", v) : v >= 10 ? String(format: "$%.1f", v) : String(format: "$%.2f", v)
    }
}

/// What a bar of the Spend chart opens: its time and dollars, Claude's, Codex's and the rest of them, and who started
/// them. The card showed these under the chart until 2026-12-27 (user: "be in a hover menu to keep it tight").
struct SpendMenu: View {
    struct Part {
        var color: Color
        var text: String
        var tip = ""
    }

    var title: String
    var total: String
    var parts: [Part]
    var startedBy: AnyView? = nil
    @Environment(\.popoverWiden) private var widen

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(title)
                    Spacer()
                    Text(total)
                }
                .fontWeight(.semibold)
                HStack(spacing: 12) {
                    ForEach(Array(parts.enumerated()), id: \.offset) { _, p in Legend(color: p.color, text: p.text).tip(p.tip) }
                }
                .font(.caption)
            }
            .monospacedDigit().lineLimit(1)
            startedBy
        }
        .frame(width: 290 * widen).padding(14)
    }
}

/// The white tick under the bar whose menu is open, below the plot. As a mark in the chart it stretched the scale and
/// moved every bar.
struct BarTick: View {
    var x: Double
    var width: Double
    var under: Double

    var body: some View {
        RoundedRectangle(cornerRadius: 1).fill(Color.primary)
            .frame(width: max(2, width), height: 3)
            .position(x: x + width / 2, y: under + 3.5)
            .allowsHitTesting(false)
    }
}

/// The clear layer over a chart that picks the bar under the pointer, or under a tap on the phone, by its x; nil when
/// the pointer leaves.
struct ChartPicker: View {
    var pick: (Double?) -> Void

    var body: some View {
        Rectangle().fill(.clear).contentShape(Rectangle())
            #if os(macOS)
            .point { phase in
                if case .active(let p) = phase { pick(p.x) } else { pick(nil) }
            }
            #else
            // A tap, never a hold: `point`'s hold took a button's taps here, and a swipe must still scroll.
            .onTapGesture { p in pick(p.x) }
            .accessibilityElement().accessibilityAddTraits(.isButton)
            #endif
    }
}
