import Charts
import SwiftUI

/// The Quotas popover's card for spend over the window picked in the burn row (TimeRange.picks, 2h to 90d):
/// API-price dollars per bucket on every Mac (per day from CodexBar's spend past 7 days), colored against the dashed line the subs sustain (the tallest
/// bar labeled with how many times the line it reaches), and the
/// window's pace in weekly points an hour. The runway card above the daily spend follows the same pick.
struct LiveSpend: View {
    var live: LiveStore
    /// Every day's spend, oldest first, for the ranges past the live ledger's 7 days.
    var days: [Day] = []
    /// The window the burn row picked; the runway card reads the same key.
    @AppStorage("runwayMinutes") private var minutes = TimeRange.d1.minutes

    var body: some View {
        if let l = live.series {
            card(l, pace: live.pace)
        }
    }

    private func card(_ l: LiveSeries, pace: LivePace?) -> some View {
        let range = TimeRange(rawValue: minutes) ?? .d1
        // Past 7 days the live ledger runs out, so the bars are days from CodexBar's spend, Claude's part.
        let daily = minutes > TimeRange.d7.minutes
        let size = daily ? 1440 : LiveSeries.bucketMinutes[minutes] ?? 60
        let shown = daily ? Array(days.suffix(range.days)) : []
        let buckets = daily ? shown.map(\.claude) : l.usdBuckets[minutes] ?? []
        let n = buckets.count
        let total = daily ? buckets.reduce(0, +) : l.usdMinutes[minutes] ?? buckets.reduce(0, +)
        // Over the days there are, so 36 days of spend under a 90-day pick isn't read as a slow quarter.
        let spanMinutes = daily ? Double(max(1, n) * 1440) : Double(minutes)
        let ratio = pace.map { $0.pointsPerHour(total, minutes: spanMinutes) / max($0.capacity, 0.01) }
        let line = pace?.sustainable(minutes: Double(size))
        let peak = buckets.indices.max { buckets[$0] < buckets[$1] }
        // Headroom over the tallest bar for its "2.3×" label.
        let y = YScale(peak: max((buckets.max() ?? 0) * 1.2, line ?? 0), floor: 0.01, whole: false)
        let span = n * size, gap = Double(size) * 0.12
        // Built before the view, in typed steps: Xcode 26 can't type-check them inside one.
        let spanLabel: String = daily && n < range.days ? "last \(n)d" : "last \(range.label)"
        let rateLabel: String = daily ? "\(Self.dollars(total / Double(max(1, n))))/day" : "\(Self.dollars(total * 60 / spanMinutes))/h"
        let paceLabel: String = pace.map { String(format: " · %.1f pts/h", $0.pointsPerHour(total, minutes: spanMinutes)) } ?? ""
        let summary: String = "\(Self.dollars(total)) \(spanLabel) · \(rateLabel)\(paceLabel)"
        let help: String = daily ? dailyHelp(n: n, range: range) : barsHelp(l, pace: pace, size: size, range: range)
        return Card(title: "Spend · last \(range.label)", trailing: {
            if let ratio {
                Text(String(format: "%.1f× pace", ratio)).fontWeight(.semibold)
                    .foregroundStyle(Self.color(ratio))
            }
        }) {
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
                                Text(String(format: "%.1f×", v / max(line, 0.01)))
                                    .font(.caption2.weight(.bold)).monospacedDigit().foregroundStyle(Theme.red)
                            }
                        }
                }
                if let line {
                    // Color.white, not .primary: inside a chart .primary resolves to the accent blue, which barely showed.
                    RuleMark(y: .value("sustainable", line)).foregroundStyle(Color.white.opacity(0.9))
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
            HStack(spacing: 6) {
                Text(summary)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(Self.dollars(l.lastFive)) last 5 min").foregroundStyle(.tertiary)
            }
            .font(.caption).monospacedDigit()
            .help(help)
        }
    }

    private func dailyHelp(n: Int, range: TimeRange) -> String {
        let back: String = n < range.days ? ", which go back \(n) days so far" : ""
        return "Claude's spend a day at API prices, from CodexBar's 30 days and the readings kept in fleet-spend.jsonl\(back). The dashed line is what the subs sustain a day."
    }

    private func barsHelp(_ l: LiveSeries, pace: LivePace?, size: Int, range: TimeRange) -> String {
        let macs: String = l.hosts.count == 1 ? "1 Mac" : "\(l.hosts.count) Macs"
        let covered: String = l.coveredHours < range.hours ? "; the ledger covers \(Int(l.coveredHours))h so far" : ""
        let bars: String = "\(size)-minute bars across \(macs) at API prices\(covered). "
        guard let pace else { return bars + "The pace needs an hour of transcripts and cswap readings." }
        let points = String(format: "%.2f", pace.pointsPerDollar)
        let subs = Int((pace.capacity * 168 / 100).rounded())
        return bars + "A point is 1% of one sub's week. Over the last \(Int(pace.hours))h, $1 at API prices used \(points) points (cswap's log against transcripts). The dashed line is what \(subs) subs sustain per bar."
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
        return Color(nsColor: NSColor.systemOrange.blended(withFraction: f, of: .systemRed) ?? .systemRed)
    }

    static func dollars(_ v: Double) -> String {
        v == 0 ? "$0" : v >= 100 ? String(format: "$%.0f", v) : v >= 10 ? String(format: "$%.1f", v) : String(format: "$%.2f", v)
    }
}
