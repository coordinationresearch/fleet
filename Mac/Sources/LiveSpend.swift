import Charts
import SwiftUI

/// The Quotas popover's card for spend over the window picked in the burn row (TimeRange.picks, 2h to 90d):
/// API-price dollars per bucket on every Mac (per day from CodexBar's spend past 7 days), colored against the dashed line the subs sustain (the tallest
/// bar labeled with how many times the line it reaches), and the
/// window's pace: cswap's measured points an hour against what the subs sustain, the Burn row's number for the
/// same window. Until 2026-12-08 the pace was the dollars times the last 24 hours' points per dollar, which read
/// 2.2× beside a 1.3× tile, since points per dollar swings hour to hour. The runway card follows the same pick.
/// Three stats lead it, chosen by the pick: a shorter window beside the picked one, then Fable's part, or for 30d and
/// 90d the quota that went unused. For those two the popover hands in `daily`, the stacked chart
/// by day that was the Spend by day section.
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
    /// The window the burn row picked; the runway card reads the same key.
    @AppStorage("runwayMinutes") private var picked = TimeRange.d1.minutes
    /// The window to draw in place of the pick: the popover passes 30d when it draws no Burn row to pick with.
    var pick: Int? = nil
    private var minutes: Int { pick ?? picked }

    var body: some View {
        if let live, let l = live.series {
            card(l, pace: live.pace)
        } else if minutes > TimeRange.d7.minutes, let daily {
            let range = TimeRange(rawValue: minutes) ?? .d30
            let shown = Array(days.suffix(range.days))
            Card(title: "Spend · last \(range.label)", key: "Spend", summary: {
                MiniBars(values: MiniBars.binned(shown.map(\.total)), color: Theme.amber)
                Text("\(Self.dollars(shown.reduce(0) { $0 + $1.total })) last \(shown.count)d").foregroundStyle(.secondary).monospacedDigit()
            }) { daily }
        }
    }

    private func card(_ l: LiveSeries, pace: LivePace?) -> some View {
        let range = TimeRange(rawValue: minutes) ?? .d1
        // Past 7 days the live ledger runs out, so the bars are days from CodexBar's spend, Claude's part.
        let daily = minutes > TimeRange.d7.minutes
        let size = daily ? 1440 : LiveSeries.bucketMinutes[minutes] ?? 60
        let shown = daily ? Array(days.suffix(range.days)) : []
        // Claude and Codex both, as the daily chart's stats count them.
        let buckets = daily ? shown.map(\.total) : l.usdBuckets[minutes] ?? []
        let n = buckets.count
        let total = daily ? buckets.reduce(0, +) : l.usdMinutes[minutes] ?? buckets.reduce(0, +)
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
        let peak = buckets.indices.max { buckets[$0] < buckets[$1] }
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
        let shorterUSD: Double? = shorter.flatMap { l.usdMinutes[$0] }
        // The header's bars cover the card's whole span, in at most 24.
        let recent = MiniBars.binned(buckets)
        // Colored by Claude's part alone, as the open chart is: the line is what the Claude subs sustain.
        let claudeRecent = daily ? MiniBars.binned(shown.map(\.claude)) : recent
        let paceText = ratio.map { Text(Format.vsPace($0)).fontWeight(.semibold).foregroundStyle(paceColor($0)) }
        return Card(title: "Spend · last \(range.label)", key: "Spend", summary: {
            MiniBars(values: recent, color: Theme.amber,
                     colors: recent.count == buckets.count ? line.map { l in claudeRecent.map { Self.barColor($0 / max(l, 0.01)) } } : nil)
            // No pace read yet: the span's dollars, so the closed header still says something.
            paceText ?? Text("\(Self.dollars(total)) \(spanLabel)").foregroundStyle(.secondary).monospacedDigit()
        }, note: {
            // Open, the chart and its line below say the dollars; only the pace ratio adds to them.
            if let paceText { paceText }
        }) {
            if daily, let dailyView = self.daily {
                dailyView
            } else {
                // In thousands past $1k, as the daily stats are: five digits don't read at a glance.
                HStack(alignment: .top) {
                    if let shorter, let label = TimeRange(rawValue: shorter)?.label {
                        Stat(label: "Last \(label)", value: shorterUSD.map(Format.money) ?? "–",
                             sub: shorterUSD.map { "\(Self.dollars($0 * 60 / Double(shorter)))/h" } ?? "no reading yet")
                    }
                    Stat(label: daily ? "\(n) days" : "Last \(range.label)", value: Format.money(total), sub: rateLabel)
                    if !daily {
                        // In the bars' indigo, so it keys them too.
                        Stat(label: "Fable", value: fable.map(Format.money) ?? "–",
                             sub: fable.map { "\(Int((100 * $0 / max(total, 0.01)).rounded()))% of spend" } ?? "not split on every Mac",
                             color: Theme.fable)
                    }
                }
                bars(buckets, fableBuckets: fableBuckets, line: line, peak: peak, y: y, span: span, size: size, gap: gap, n: n, l: l)
            }
        }
    }

    /// The pick shown beside each picked window, a step shorter.
    static let shorter: [Int: Int] = [TimeRange.h2.minutes: TimeRange.m30.minutes, TimeRange.d1.minutes: TimeRange.h2.minutes,
                                      TimeRange.d7.minutes: TimeRange.d1.minutes]

    private func bars(_ buckets: [Double], fableBuckets: [Double], line: Double?, peak: Int?, y: YScale, span: Int, size: Int, gap: Double, n: Int, l: LiveSeries) -> some View {
            Chart {
                ForEach(Array(buckets.enumerated()), id: \.offset) { i, v in
                    // A span on x with one y value draws a floating pill at that value; bars need yStart at 0.
                    RectangleMark(xStart: .value("minute", Double((i - n) * size) + gap),
                                  xEnd: .value("minute", Double((i - n + 1) * size) - gap),
                                  yStart: .value("dollars", 0.0), yEnd: .value("dollars", v))
                        .foregroundStyle(line.map { Self.barColor(v / max($0, 0.01)) } ?? Theme.amber)
                        .cornerRadius(2)
                        .annotation(position: .top, spacing: 1) {
                            if i == peak, let line, v / max(line, 0.01) >= 1.1 {
                                Text(Format.vsTarget(v / max(line, 0.01)))
                                    .font(.caption2.weight(.bold)).monospacedDigit().foregroundStyle(Theme.red)
                            }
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
                AxisValueLabel { Text(Self.label(v.as(Int.self) ?? 0, minutes: minutes)) }
            } }
            .chartYScale(domain: y.domain)
            // Every other tick, so the dollar labels don't stack on a short chart.
            .chartYAxis { AxisMarks(position: .leading, values: y.ticks.enumerated().filter { $0.offset % 2 == 0 }.map(\.element)) { v in
                AxisGridLine(); AxisValueLabel { Text(Self.dollars(v.as(Double.self) ?? 0)) }
            } }
            .chartXScale(domain: -span...0)
            .frame(height: 84)
            // Swift Charts keeps an axis label while its value stays the same; the values here are offsets
            // from now, so without this the times froze at the first draw (40 minutes stale on 2026-11-25).
            .id(l.start)
    }



    /// A bucket edge `offset` minutes back: a time within 12 hours, a weekday and time beyond.
    static func label(_ offset: Int, minutes: Int) -> String {
        let d = Date.now.addingTimeInterval(Double(offset) * 60)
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

    static func dollars(_ v: Double) -> String {
        v == 0 ? "$0" : v >= 100 ? String(format: "$%.0f", v) : v >= 10 ? String(format: "$%.1f", v) : String(format: "$%.2f", v)
    }
}
