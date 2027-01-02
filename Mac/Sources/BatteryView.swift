import Charts
import SwiftUI

/// The Battery popover: charge and time, draw against the adapter with 24 hours of power and
/// charge, then health, the battery's and adapter's electrics, today's totals, and the
/// processes using the most energy.
struct BatteryView: View {
    var store: BatteryStore
    /// This Mac's power mode comes from mac-load's reading, which the Macs item keeps fresh.
    var macs: MacsStore?
    /// Draws every section closed, for the snapshot of the headers.
    var closeAll = false

    /// Minutes of history in both graphs: 2 hours by default, down to 10 minutes live and up to 90 days on demand. The 7-day graphs
    /// are hourly and the longer ones daily, from the archive in Archive.history's battery/.
    @AppStorage("batteryGraphMinutes") private var minutes = 120
    private static let weekMinutes = TimeRange.d7.minutes
    private var isWeek: Bool { minutes >= Self.weekMinutes }
    private var range: TimeRange { TimeRange(rawValue: minutes) ?? .h2 }
    /// The long graphs' rows: hours for 7 days, days past that.
    private var longRows: [BatteryHour] { (minutes > Self.weekMinutes ? store.days : store.week).filter { $0.t >= weekDomain.lowerBound } }
    private var longUnit: Calendar.Component { minutes > Self.weekMinutes ? .day : .hour }

    var folds = FoldState("Battery")
    @Environment(\.popoverWiden) private var widen
    @Environment(\.popoverWidth) private var roomy
    @Environment(\.controlsOn) private var controlsOn

    var body: some View {
        VStack(alignment: .leading, spacing: SectionTitle.gap) {
            if let r = store.reading {
                header(r)
                power(r)
                charge
                powerMode
                details(r)
                users
            } else {
                Text("Reading the battery…").foregroundStyle(.secondary)
            }
            // With no reading too, so a version that can't read the battery can still be replaced.
            VStack(spacing: 10) { UpdateRow(); footer }
        }
        .padding(14)
        .frame(width: roomy ?? 360 * widen)
        .popoverKeys { keys }
        // The 7d tile's average needs the week, so it reads whenever the popover opens (at most every 5 minutes).
        .onAppear { store.readWeek(); store.readDays() }
        .rollsNumbers()
        .focusEffectDisabled()
    }

    // MARK: header

    private func header(_ r: BatteryReading) -> some View {
        let left = store.minutesLeft
        let limit = store.limitState
        let lvl = BatteryItem.level(r, minutes: left?.minutes, limit: limit)
        // The time is the headline's label; where the estimate comes from is in its tooltip.
        let time: (String, String)? = switch r.state {
        case _ where limit.stops: nil  // coming down to the limit stops there, so no time to empty
        case .charging: store.chargeEstimate.map { (r.toppingOff ? "done in " + BatteryMath.words($0.minutes) : $0.time, $0.source) }
        case .battery: left.map { ("\(BatteryMath.words($0.minutes)) left", $0.averaged ? "5-min avg" : "macOS") }
        case .draining: left.map { ("\(BatteryMath.words($0.minutes)) left", $0.averaged ? "5-min avg" : "now") }
        case .ac: nil
        }
        // The battery drawing says plugged in or charging; words show only for what it can't.
        let (word, wordColor): (String?, Color) = switch (limit, r.state) {
        case (.holding, _): ("held at limit", Theme.green)
        case (.settling(let l), _): ("down to \(l)%", Theme.green)
        case (.notHolding, _): ("limit not holding", Theme.amber)
        // Load past the adapter drains it mid-recalibration, which "draining" below says (Nova, 07:45 to 08:05 on 2026-12-10).
        case (.calibrating, let s) where s != .draining: ("recalibrating", .primary)  // the Charge chart and the item give the time to full
        case (_, .draining): (time.map { "draining · " + $0.0 } ?? "draining", Theme.amber)
        default: (time?.0, lvl > 0 ? color(lvl) : .primary)
        }
        let draining = r.state == .draining && !limit.stops
        let fill = lvl > 0 ? color(lvl) : draining ? Theme.amber : r.state == .battery ? Color.primary.opacity(0.75) : Theme.green
        let mark: String? = switch r.state {
        case .charging: "bolt.fill"
        case .ac, .draining: "powerplug.fill"
        case .battery: nil
        }
        let state = if let l = limit.keeping { "Kept to the \(l)% charge limit on the charger" } else {
            switch r.state {
            case .ac: r.full ? "Full, on the charger" : "On the charger, not charging"
            case .charging: r.toppingOff ? "Topping off" : "Charging"
            case .battery: "On battery"
            case .draining: "Draining on the charger"
            }
        }
        // The range tiles sit under the headline, outside any fold, as Pipeline's and Quotas' do.
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                HeroLine(value: "\(r.pct)%", valueColor: lvl > 0 ? color(lvl) : .primary, label: word, labelColor: wordColor) { EmptyView() }
                    .tip(time.map { "Estimate from \($0.1)" } ?? "")
                BatteryMeter(pct: Double(r.pct), color: fill, mark: mark, markColor: draining ? Theme.amber : Theme.green)
                    .frame(width: 92, height: 34)
                    .tip(state)
            }
            if store.saver?.mode == "out" {
                OutBanner(saver: store.saver, ending: store.saverRunning != nil, failed: store.saverTrouble,
                          power: switchesPower ? { switchPower() } : nil) { endOut() }
                    .disabled(!controlsOn)
            }
            rangeTiles(r.adapter?.watts)
        }
    }

    // MARK: presses

    /// Whether the Out banner has Full power or Low power.
    private var switchesPower: Bool { store.canSetLowPower && store.saver?.low_power != nil }

    private func switchPower() {
        let low = store.saver?.low_power != true
        Task {
            guard let macs else { await store.setLowPower(low); return }
            await macs.withLowPower(low) { await store.setLowPower(low) }
        }
    }

    private func endOut() {
        Task {
            guard let macs else { await store.endCheckIn(); return }
            await macs.withOut(false) { await store.endCheckIn() }
        }
    }

    private func setPower(_ macs: MacsStore, _ mac: MacsReading.Mac, _ power: PowerMode, _ mode: String) {
        Task {
            // The Out banner says Low Power Mode too, so it changes with the picker.
            let press = store.expectLow(mode == "low")
            store.settleLow(press, ran: await macs.setPowerMode(mac, mode, source: power.source))
        }
    }

    /// The popover's keys, each only while a click on its button would do something. Go out, End out, Check in and End
    /// check-in take two presses.
    var keys: [PopoverKey] {
        guard controlsOn, store.reading != nil else { return [] }
        var out: [PopoverKey] = []
        if let macs, let mac = macs.own, let power = PowerMode.of(mac) {
            out += PowerPicker.keys(power, picked: macs.shownPower(mac.key, power), section: "Power mode") { setPower(macs, mac, power, $0) }
        }
        if store.saver?.mode == "out", store.saverRunning == nil {
            if switchesPower { out.append(PopoverKey(key: "p", name: "Out's power", action: switchPower)) }
            out.append(PopoverKey(key: "o", name: "End out", twice: true, action: endOut))
        }
        if let limit = store.limit, let r = store.reading {
            if store.toppingUp {
                out.append(PopoverKey(key: "t", name: "Cancel top-up", section: "Details") { store.endTopUp() })
            } else if limit < 100, r.external {
                out.append(PopoverKey(key: "t", name: "Top up", section: "Details") { store.startTopUp() })
            }
        }
        return out
    }


    // MARK: graphs

    private func power(_ r: BatteryReading) -> some View {
        let adapterW = r.adapter?.watts
        let draw = store.drawNow ?? r.drawW
        let over = adapterW.map { draw > $0 } ?? false
        // The draw now rides in the header; the chart's dashed line is the adapter, so no bar repeats it.
        let now = "\(Int(draw.rounded())) W" + (adapterW.map { " of \(Int($0)) W" + (over ? ", over" : "") } ?? " from the battery")
            + (r.unusedW.map { ", \(Int($0)) W unused" } ?? "")
        let lines = Header.lines(([Header.num("\(Int(draw.rounded())) W", over ? Theme.amber : .primary)
                                     + Text(adapterW.map { " of \(Int($0)) W" } ?? " from the battery"),
                                   over ? Text("over adapter").foregroundStyle(Theme.amber) : nil,
                                   r.unusedW.map { Header.num("\(Int($0)) W", "unused") }] as [Text?]).compactMap { $0 }, keep: over ? 2 : 1)
        return fold("Power", lines: lines, note: now, spacing: 10) {
            Group { if isWeek { weekPowerChart(adapterW) } else { powerChart(adapterW) } }.frame(height: 84)
        }
    }

    /// One tile per range with the average draw over it and a bar against the adapter's rating (or, on battery,
    /// against the highest range's average). Clicking one picks both graphs' range.
    private func rangeTiles(_ adapterW: Double?) -> some View {
        let cutoff = now.timeIntervalSince1970
        let samples = store.day + store.recent.suffix(1)
        let first = store.days.first?.t
        let avgs: [(TimeRange, Double?)] = TimeRange.live.map { r in
            if r >= .d7 {
                let start = now.addingTimeInterval(-r.seconds)
                // A range the archive doesn't reach back over, within a day, shows a dash until it fills in.
                if r > .d7, first.map({ $0 > start.addingTimeInterval(86400) }) ?? true { return (r, nil) }
                let h = (r == .d7 ? store.week : store.days).filter { $0.t >= start }
                return (r, h.isEmpty ? nil : h.map(\.draw).reduce(0, +) / Double(h.count))
            }
            if r == .m10 { return (r, TimeRange.timeMean(store.tenMinutes.map { ($0.t, $0.draw) }, end: cutoff)) }
            let d = samples.filter { $0.t >= cutoff - r.seconds }.map(\.draw)
            return (r, d.isEmpty ? nil : d.reduce(0, +) / Double(d.count))
        }
        let top = adapterW ?? avgs.compactMap(\.1).max() ?? 1
        return RangeTiles(tiles: avgs.map { r, w in
            // Green at 40% of the adapter (or of the busiest range on battery), yellow at 60%, amber at 80%, red at full.
            let share = (w ?? 0) / max(top, 1)
            let heat = (share - 0.4) / 0.6
            let short = r > .d7 && w == nil
            return RangeTile(range: r, value: w.map { "\(Int($0.rounded())) W" } ?? (short ? "–" : "…"), valueColor: w == nil ? .primary : Theme.heat(heat),
                             fill: share, color: Theme.heat(heat, mark: true))
        }, picked: minutes) { minutes = $0 }
    }

    // MARK: 7-day graphs, one mark per hour

    /// Ends at the close of the current hour or day, so the bar in progress sits inside the chart.
    private var weekDomain: ClosedRange<Date> {
        now.addingTimeInterval(-Double(max(minutes, Self.weekMinutes)) * 60)...(Calendar.current.dateInterval(of: longUnit, for: now)?.end ?? now)
    }

    /// Midnight of each day in the week, each week's for 30 days, each month's start past that, for the labels.
    private var weekDays: [Date] {
        let cal = Calendar.current
        let ticks: [Date] = switch range {
        case .d30: (0...4).compactMap { cal.date(byAdding: .day, value: -7 * $0, to: cal.startOfDay(for: now)) }
        case .d90, .d182: (0...6).compactMap { cal.date(byAdding: .month, value: -$0, to: cal.date(from: cal.dateComponents([.year, .month], from: now))!) }
        default: (0...7).compactMap { cal.date(byAdding: .day, value: -$0, to: cal.startOfDay(for: now)) }
        }
        // Oldest first, as TrendChart.dateTicks says.
        return ticks.filter { weekDomain.contains($0) }.sorted()
    }

    private var weekAxis: some AxisContent {
        AxisMarks(values: weekDays) { _ in
            AxisGridLine()
            switch range {
            case .d30: AxisValueLabel(format: .dateTime.month(.abbreviated).day())
            case .d90, .d182: AxisValueLabel(format: .dateTime.month(.abbreviated))
            default: AxisValueLabel(format: .dateTime.weekday(.abbreviated), centered: true)
            }
        }
    }

    /// Each hour's average draw as a bar, its peak as a tick above it.
    private func weekPowerChart(_ adapterW: Double?) -> some View {
        let hours = longRows
        let y = YScale(peak: Self.powerPeak(adapterW: adapterW, draws: hours.map(\.peak)), floor: 20)
        return Chart {
            ForEach(hours) { h in
                BarMark(x: .value("t", h.t, unit: longUnit), y: .value("W", h.draw)).foregroundStyle(Theme.claude.opacity(0.7)).barCorners()
                RectangleMark(x: .value("t", h.t, unit: longUnit), y: .value("peak", h.peak), height: 1).foregroundStyle(Theme.claude.opacity(0.5))
            }
            if let adapterW {
                RuleMark(y: .value("adapter", adapterW)).foregroundStyle(Theme.amberMark.opacity(0.7))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 2]))
            }
        }
        .chartXScale(domain: weekDomain)
        .chartYScale(domain: y.domain)
        .chartPlotStyle { $0.clipped() }
        .chartYAxis { AxisMarks(position: .leading, values: y.ticks) { v in
            AxisGridLine(); AxisValueLabel { Text("\(v.as(Int.self) ?? 0)").font(.caption2) }
        } }
        .chartXAxis { weekAxis }
        .overlay { if hours.isEmpty { Text("No battery history yet").font(.caption).foregroundStyle(.secondary) } }
    }

    /// Each hour's charge range as a band and its last reading as a line; amber marks hours spent off the charger.
    private var weekChargeChart: some View {
        let hours = longRows
        return Chart {
            ForEach(hours) { h in
                RectangleMark(x: .value("t", h.t, unit: longUnit), yStart: .value("%", h.low), yEnd: .value("%", max(h.high, h.low + 1)))
                    .foregroundStyle(Theme.greenMark.opacity(0.25)).barCorners()
                LineMark(x: .value("t", h.t.addingTimeInterval(longUnit == .day ? 43200 : 1800)), y: .value("%", h.last)).foregroundStyle(Theme.greenMark)
                    .lineStyle(StrokeStyle(lineWidth: 1))
                if h.onBattery > 0 {
                    RectangleMark(x: .value("t", h.t, unit: longUnit), yStart: .value("%", 0), yEnd: .value("%", 6 * h.onBattery + 1))
                        .foregroundStyle(Theme.amberMark).barCorners()
                } else if h.short > 0 {
                    RectangleMark(x: .value("t", h.t, unit: longUnit), yStart: .value("%", 0), yEnd: .value("%", 6 * h.short + 1))
                        .foregroundStyle(Theme.amberMark.opacity(Self.shortOpacity)).barCorners()
                }
            }
        }
        .chartXScale(domain: weekDomain)
        .chartYScale(domain: 0...100)
        .chartYAxis { AxisMarks(position: .leading, values: [0, 50, 100]) { v in
            AxisGridLine(); AxisValueLabel { Text("\(v.as(Int.self) ?? 0)").font(.caption2) }
        } }
        .chartXAxis { weekAxis }
    }

    private struct Point: Identifiable { var t: Date; var v: Double; var ac: Bool; var short = false; var id: Double { t.timeIntervalSince1970 } }

    /// What the graphs up to 24 hours draw.
    private var samples: [BatterySample] { range == .m10 ? store.tenMinutes : store.day + store.recent.suffix(1) }

    private var points: [Point] {
        samples.map { Point(t: Date(timeIntervalSince1970: $0.t), v: $0.draw, ac: $0.ac) }
    }

    private var now: Date { store.asOf }

    /// Where the charge is heading: to empty while discharging, to the charge target while charging.
    /// The dashed line runs at most a third of the window ahead, ending part way when the target is further.
    private var projection: (end: Date, pct: Double, destination: String?)? {
        guard let r = store.reading, !store.limitState.stops else { return nil }  // coming down to the limit stops there
        let target: Double, minutes: Double, destination: String
        switch r.state {
        case .battery, .draining:
            guard let m = store.minutesLeft?.minutes, m > 0 else { return nil }
            target = 0; minutes = m; destination = "empty"
        case .charging:
            guard let charge = store.chargeEstimate, charge.minutes > 0 else { return nil }
            target = Double(charge.target); minutes = charge.minutes; destination = charge.destination
        default: return nil
        }
        let ahead = min(minutes, Double(self.minutes) / 3)
        let pct = Double(r.pct) + (target - Double(r.pct)) * ahead / minutes
        return (now.addingTimeInterval(ahead * 60), pct, ahead == minutes ? destination : nil)
    }

    private var domain: ClosedRange<Date> {
        let end = projection?.end ?? now
        return now.addingTimeInterval(-Double(minutes) * 60)...max(end, now)
    }

    /// Time labels on round local times: every 2 minutes at 10m, every 10 at 30m, every hour at 2h, every 3 at 12h, every 6 at 24h.
    private var axisDates: [Date] {
        let step = Double(minutes <= 10 ? 120 : minutes <= 30 ? 600 : (minutes <= 120 ? 1 : minutes <= 720 ? 3 : 6) * 3600)
        let offset = Double(TimeZone.current.secondsFromGMT(for: now))
        let first = ((domain.lowerBound.timeIntervalSince1970 + offset) / step).rounded(.up) * step - offset
        return stride(from: first, through: domain.upperBound.timeIntervalSince1970, by: step).map { Date(timeIntervalSince1970: $0) }
    }
    private var axisFormat: Date.FormatStyle { minutes <= 30 ? .dateTime.hour().minute() : .dateTime.hour() }

    private var visiblePoints: [Point] { points.filter { $0.t >= domain.lowerBound } }

    /// The power graphs' peak: on the charger, the adapter's watts, at least BatteryReading.fullW, so 140 W tops out
    /// at 150; on battery, the 99th percentile of `draws`. Readings above it clip at the top: a single 217 W
    /// telemetry reading on 2026-12-10 (with the battery giving 41 W on a 140 W adapter) stretched the axis to 300
    /// (the user: "I probably don't need to have anything over 150").
    static func powerPeak(adapterW: Double?, draws: [Double]) -> Double {
        if let adapterW { return max(adapterW, BatteryReading.fullW) }
        let sorted = draws.sorted()
        return sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.99))]
    }

    private func powerScale(_ adapterW: Double?) -> YScale {
        YScale(peak: Self.powerPeak(adapterW: adapterW, draws: visiblePoints.map(\.v)), floor: 20)
    }

    /// A gradient up a mark's own height, `lo` to `hi` watts, that turns as the Macs popover's System draw does: plain
    /// to 85% of the adapter, amber at it, red 15% past it. Swift Charts spans a mark's gradient over that mark's bounds.
    /// The gradient runs from its first stop's wattage to its last, which may lie past the mark's edges, so each
    /// color stays at its own wattage rather than being squeezed into the mark.
    static func drawGradient(lo: Double, hi: Double, adapterW: Double, opacity: Double = 1) -> LinearGradient {
        let heat = TrendChart.drawHeat(adapterW: adapterW, base: Theme.claude).map { TrendChart.Heat(v: $0.v, color: Theme.mark($0.color).opacity(opacity)) }
        // A flat line has no height to spread a gradient over: it takes the color of the last mark it reached.
        let span = hi - lo
        guard span > 0 else {
            let c = heat.last { $0.v <= hi }?.color ?? heat[0].color
            return LinearGradient(colors: [c, c], startPoint: .bottom, endPoint: .top)
        }
        let g = TrendChart.gradient(heat) { ($0 - lo) / span }
        return LinearGradient(stops: g.stops, startPoint: UnitPoint(x: 0.5, y: 1 - g.from), endPoint: UnitPoint(x: 0.5, y: 1 - g.to))
    }

    private func powerChart(_ adapterW: Double?) -> some View {
        let vs = visiblePoints.map(\.v), top = vs.max() ?? 0
        let area: AnyShapeStyle = adapterW.map { AnyShapeStyle(Self.drawGradient(lo: 0, hi: top, adapterW: $0, opacity: 0.18)) }
            ?? AnyShapeStyle(Theme.claude.opacity(0.18))
        let line: AnyShapeStyle = adapterW.map { AnyShapeStyle(Self.drawGradient(lo: vs.min() ?? 0, hi: top, adapterW: $0)) }
            ?? AnyShapeStyle(Theme.claude)
        return Chart {
            ForEach(visiblePoints) { p in
                AreaMark(x: .value("t", p.t), y: .value("W", p.v)).foregroundStyle(area)
                LineMark(x: .value("t", p.t), y: .value("W", p.v)).foregroundStyle(line).lineStyle(StrokeStyle(lineWidth: 1))
            }
            if let adapterW {
                RuleMark(y: .value("adapter", adapterW)).foregroundStyle(Theme.amberMark.opacity(0.7))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 2]))
            }
        }
        .chartXScale(domain: domain)
        .chartYScale(domain: powerScale(adapterW).domain)
        .chartPlotStyle { $0.clipped() }
        .chartYAxis { AxisMarks(position: .leading, values: powerScale(adapterW).ticks) { v in
            AxisGridLine(); AxisValueLabel { Text("\(v.as(Int.self) ?? 0)").font(.caption2) }
        } }
        .chartXAxis { AxisMarks(values: axisDates) { v in AxisGridLine(); CenteredDateLabel.mark(v, axisFormat) } }
    }

    @ViewBuilder
    private var charge: some View {
        if isWeek {
            fold("Charge", lines: store.reading.map { [Header.num("\($0.pct)%")] } ?? [], spacing: 10) {
                weekChargeChart.frame(height: 84)
            }
        } else {
            dayCharge
        }
    }

    /// The Charge strip's faded amber: minutes on the charger at under 140 W, beside solid amber for minutes on battery
    ///.
    static let shortOpacity = 0.45

    /// Watts going into the battery on the charger, "+34 W", or out of it, "−8 W"; nil on battery, where the Power
    /// header's draw says it, and under 1 W.
    static func chargeRate(_ r: BatteryReading?) -> String? {
        guard let r, r.external, abs(r.batteryW) >= 1 else { return nil }
        let w = Int(r.batteryW.rounded())
        return (w > 0 ? "+" : "−") + "\(abs(w)) W"
    }

    private var dayCharge: some View {
        let pts = samples.map { Point(t: Date(timeIntervalSince1970: $0.t), v: Double($0.pct), ac: $0.ac, short: $0.short) }
            .filter { $0.t >= domain.lowerBound }
        let proj = projection
        let pct = store.reading.map { Double($0.pct) }
        let ends = proj.flatMap { p in p.destination.map { $0 + " " + Format.within(p.end) } }
        // At 10 minutes the samples sit about 5 pt apart, so each one's stretch of the strip is wider.
        let stripe: MarkDimension = range == .m10 ? 6 : 2
        let rate = Self.chargeRate(store.reading)
        let note = [rate, ends].compactMap { $0 }.joined(separator: " · ")
        return fold("Charge", lines: Header.lines(([pct.map { Header.num("\(Int($0))%") }, rate.map { Header.num($0) }, ends.map { Text($0) }] as [Text?])
                        .compactMap { $0 }),
                    note: note, spacing: 10) {
            Chart {
                ForEach(pts) { p in
                    AreaMark(x: .value("t", p.t), y: .value("%", p.v)).foregroundStyle(Theme.greenMark.opacity(0.12))
                    LineMark(x: .value("t", p.t), y: .value("%", p.v), series: .value("s", "charge")).foregroundStyle(Theme.greenMark).lineStyle(StrokeStyle(lineWidth: 1))
                }
                ForEach(pts.filter { !$0.ac }) { p in
                    RectangleMark(x: .value("t", p.t), yStart: .value("%", 0), yEnd: .value("%", 6), width: stripe)  // Not a bar: it joins the next one
                        .foregroundStyle(Theme.amberMark)
                }
                ForEach(pts.filter(\.short)) { p in
                    RectangleMark(x: .value("t", p.t), yStart: .value("%", 0), yEnd: .value("%", 6), width: stripe)  // Not a bar: it joins the next one
                        .foregroundStyle(Theme.amberMark.opacity(Self.shortOpacity))
                }
                if let proj, let pct {
                    LineMark(x: .value("t", now), y: .value("%", pct), series: .value("s", "projection"))
                        .foregroundStyle(proj.pct < pct ? Theme.amberMark : Theme.greenMark)
                        .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    LineMark(x: .value("t", proj.end), y: .value("%", proj.pct), series: .value("s", "projection"))
                        .foregroundStyle(proj.pct < pct ? Theme.amberMark : Theme.greenMark)
                        .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    RuleMark(x: .value("now", now)).foregroundStyle(.secondary.opacity(0.4)).lineStyle(StrokeStyle(lineWidth: 0.5))
                }
            }
            .chartXScale(domain: domain)
            .chartYScale(domain: 0...100)
            .chartYAxis { AxisMarks(position: .leading, values: [0, 50, 100]) { v in
                AxisGridLine(); AxisValueLabel { Text("\(v.as(Int.self) ?? 0)").font(.caption2) }
            } }
            .chartXAxis { AxisMarks(values: axisDates) { v in AxisGridLine(); CenteredDateLabel.mark(v, axisFormat) } }
            .frame(height: 84)
        }
    }

    // MARK: power mode

    /// The power picker, then on the daily Mac the battery saver's mode row and the Lid row. On the phone, which is
    /// none of the Macs, the daily Mac's.
    @ViewBuilder
    private var powerMode: some View {
        if let macs, let mac = macs.own {
            let power = PowerMode.of(mac)
            if power != nil || mac.role == "daily" {
                fold("Power mode", summary: macs.acting ?? (power.map { $0.installed ? $0.caption : "" } ?? ""), spacing: 10) {
                    if let power {
                        HStack(spacing: 8) {
                            if !controlsOn { PowerReading(power: power, caption: false) }
                            PowerPicker(power: power, caption: false, picked: macs.shownPower(mac.key, power)) { setPower(macs, mac, power, $0) }
                                .shown(controlsOn)
                        }
                    }
                    if mac.role == "daily" {
                    }
                }
            }
        }
    }


    // MARK: details

    private func details(_ r: BatteryReading) -> some View {
        let today = store.today
        let healthLvl = (r.health ?? 100) < 80 ? 1 : 0
        return fold("Details", lines: Header.lines(([r.health.map { Header.num(String(format: "%.0f%%", $0), "health", Header.ink(healthLvl)) },
                                                    r.cycles.map { Header.num("\($0)", "cycles") }] as [Text?]).compactMap { $0 }),
                    level: healthLvl, spacing: 10) {
            // Three numbers to read at a glance, then the electrics in aligned columns.
            HStack(alignment: .top, spacing: 0) {
                stat("Health", r.health.map { String(format: "%.0f%%", $0) } ?? "–", level: healthLvl,
                     r.cycles.map { "\($0) cycles" } ?? "")
                    .tip([r.maxMAh.map { mah in r.designMAh.map { "\(Int(mah)) of \(Int($0)) mAh" } ?? "\(Int(mah)) mAh" },
                           r.celsius.map { String(format: "%.1f °C", $0) }].compactMap { $0 }.joined(separator: " · "))
                stat("Today", String(format: "%.0f Wh", today.wh), BatteryMath.words(today.onBattery / 60) + " on battery")
                chargeLimit(r)
            }
            Grid(alignment: .trailing, horizontalSpacing: 14, verticalSpacing: 5) {
                electrics("Battery", volts: r.volts, amps: r.amps, watts: r.batteryW, signed: true)
                if let a = r.adapter {
                    electrics("Adapter", volts: a.volts, amps: a.amps, watts: a.watts, signed: false).tip(a.name)
                }
            }
            .padding(.top, 4)
            if let hold = chargingNote(r) {
                Text(hold).font(.caption).foregroundStyle(.secondary)
            }
        }
        .monospacedDigit()
    }

    /// A small label over a big number and a muted line, one of the Details section's three columns.
    private func stat(_ name: String, _ value: String, level: Int = 0, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.weight(.semibold)).foregroundStyle(level > 0 ? Theme.amber : .primary)
            Text(sub).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// One row of volts, amps and watts, each right-aligned in its column with its unit muted.
    private func electrics(_ name: String, volts: Double?, amps: Double?, watts: Double, signed: Bool) -> some View {
        GridRow {
            Text(name).foregroundStyle(.secondary).gridColumnAlignment(.leading)
            num(volts.map { String(format: "%.2f", $0) }, "V")
            num(amps.map { String(format: signed ? "%+.2f" : "%.2f", $0) }, "A")
            num(String(format: signed ? "%+.1f" : "%.0f", watts), "W")
        }
        .font(.caption)
    }

    private func num(_ value: String?, _ unit: String) -> some View {
        (Text(value ?? "–").fontWeight(.semibold) + Text(" " + unit).foregroundStyle(.tertiary))
    }

    /// macOS's Charge Limit, with Top up (charge to full until unplugged) while plugged in.
    @ViewBuilder
    private func chargeLimit(_ r: BatteryReading) -> some View {
        if let limit = store.limit {
            VStack(alignment: .leading, spacing: 2) {
                Text("Limit").font(.caption).foregroundStyle(.secondary)
                Text(store.toppingUp || limit >= 100 ? "none" : "\(limit)%").font(.title3.weight(.semibold))
                    .foregroundStyle(store.toppingUp || limit >= 100 ? .secondary : .primary)
                Group {
                    if store.toppingUp {
                        Button { store.endTopUp() } label: { KeyLabel("Cancel top-up", "t") }.buttonStyle(.link)
                    } else if limit < 100 {
                        if r.external { Button { store.startTopUp() } label: { KeyLabel("Top up to 100%", "t") }.buttonStyle(.link) }
                    } else {
                        Button("Limit to \(ChargeLimit.standard)%") { store.limitCharge() }.buttonStyle(.link)
                    }
                }
                .font(.caption)
                .shown(controlsOn)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// macOS doesn't say plainly when optimized charging holds the battery, so this reports only what
    /// IOKit shows: plugged in, not full, and not charging. At the charge limit, the Limit row says it.
    private func chargingNote(_ r: BatteryReading) -> String? {
        guard r.external, !r.charging, !r.full, r.state == .ac else { return nil }
        if store.limitState.stops { return nil }
        return "on hold at \(r.pct)% (optimized charging, a charge limit, or heat)"
    }

    // MARK: energy users

    /// On the phone, which can't run `top` on the Mac, the newest minute's top five as the battery log recorded them
    /// (BatterySample.top), and that minute's time. Nil on the Mac.
    private var recorded: (users: [EnergyUser], at: Date)? {
        guard store.remote, let s = (store.day + store.recent).last(where: { $0.top?.isEmpty == false }), let top = s.top else { return nil }
        return (top.enumerated().map { EnergyUser(pid: $0.offset, command: $0.element.n, power: $0.element.w) }, Date(timeIntervalSince1970: s.t))
    }

    private var users: some View {
        let recorded = recorded
        let users = recorded?.users ?? store.users
        let waiting = store.remote ? "none recorded" : "reading top…"
        let top = max(users.map(\.power).max() ?? 1, 1)
        // Energy impact has no unit, so the first names what the number is.
        let named = users.prefix(3).enumerated().map { i, u in Text(ProjectName.row(u.command) + " ") + Header.num("\(Int(u.power.rounded()))") + Text(i == 0 ? " energy" : "") }
        return fold("Energy", summary: waiting, lines: Header.lines(named),
                    note: users.isEmpty ? waiting : recorded.map { Format.ago($0.at) } ?? "", spacing: 6) {
            ForEach(users.prefix(6)) { u in
                HStack(spacing: 8) {
                    Text(String(format: "%.0f", u.power)).font(.caption.weight(.semibold)).monospacedDigit()
                        .frame(width: 34 * widen, alignment: .trailing)
                    ZStack(alignment: .leading) {
                        GeometryReader { g in
                            BarShape().fill(Theme.amberMark.opacity(0.22)).frame(width: max(2, g.size.width * u.power / top))
                        }
                        Text(ProjectName.row(u.command)).font(.caption).lineLimit(1).truncationMode(.middle).padding(.horizontal, 5)
                    }
                    .frame(height: 16)
                    // A recorded minute names groups, not processes, so it has no pid to show.
                    .tip(recorded == nil ? "pid \(u.pid)" : "")
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 4) {
            Spacer()
            EachMinute { Text(store.updatedAt.map { "Updated \(Format.ago($0))" } ?? "") }
                .font(.caption2).foregroundStyle(.tertiary).monospacedDigit()
            FooterVersion(follows: store.updatedAt != nil)
            PairPhoneButton()
        }
    }

    // MARK: pieces

    /// Each section's number key, by its place in the popover.
    static let numbers: [String: Character] = ["Power": "1", "Charge": "2", "Power mode": "3", "Details": "4", "Energy": "5"]

    private func color(_ level: Int) -> Color { level >= 2 ? Theme.red : Theme.amber }

    /// A section that folds to its title and a one-line summary, open until clicked closed.
    private func fold(_ name: String, summary: String = "", lines: [Text] = [], note: String = "", level: Int = 0, spacing: CGFloat,
                      @ViewBuilder _ content: @escaping () -> some View) -> some View {
        let open = !closeAll && folds.isOpen(name, true)
        return Fold(name: name, summary: summary, lines: lines, level: level, open: open, note: note, number: Self.numbers[name], toggle: {
            folds.click(name, from: open)
        }) {
            VStack(alignment: .leading, spacing: spacing) { content() }
        }
    }
}

private struct Bar: View {
    var value: Double
    var color: Color
    var height: CGFloat
    var track: Color = Theme.track
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(track)
                Capsule().fill(Theme.mark(color)).frame(width: g.size.width * min(max(value, 0), 100) / 100)
            }
        }
        .frame(height: height)
    }
}

/// Out mode's banner under the popover's headline, on the menu bar item's yellow (SaverFill), with End out: Out caps
/// the Mac, so it's the first thing the popover says.
struct OutBanner: View {
    var saver: SaverState?
    var ending: Bool
    /// Full power while Low Power Mode is on, Low power while it's off (`saver power`), so Out can run at full speed
    /// for a while; nil hides it.
    var failed: String? = nil
    var power: (() -> Void)? = nil
    var end: () -> Void
    @Environment(\.controlsOn) private var controlsOn

    static func title(_ s: SaverState?) -> String {
        switch s?.low_power {
        case true?: "Out at low power"
        case false?: "Out at full power"
        case nil: "Out mode"
        }
    }

    static func detail(_ s: SaverState?) -> String {
        if let left = s?.auto_end_in, s?.on_the_move == false {
            let w = s?.adapter_w.map { "\(Int($0.rounded())) W " } ?? ""
            let min = max(1, Int((left / 60).rounded(.up)))
            return "On a \(w)charger, so it ends in \(min) min."
        }
        return s?.outLines ?? "Builds and tests go to the worker until you end it."
    }

    var body: some View {
        let ink = Theme.ink.opacity(0.88)
        // The buttons leave the title about 130 points, so the detail takes the full width under them, and both wrap
        // rather than end in an ellipsis. A failed press gets a line for each thing it left undone.
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Image(systemName: failed == nil ? "leaf.fill" : "exclamationmark.triangle.fill").font(.system(size: 13, weight: .semibold))
                Text(Self.title(saver)).font(.callout.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if let power {
                    pill(saver?.low_power == true ? "Full power" : "Low power", "p", action: power)
                }
                pill("End out", "o", action: end)
            }
            Text(failed ?? Self.detail(saver)).font(.caption).opacity(failed == nil ? 0.8 : 1)
                .fixedSize(horizontal: false, vertical: true)
            // A failed press or the charger's countdown takes the line over, so the bar would have nothing beside it.
            if failed == nil, saver?.on_the_move != false, let progress = saver?.out_move?.progress {
                Bar(value: progress * 100, color: ink, height: 4, track: Theme.ink.opacity(0.15)).padding(.vertical, 2)
                    .accessibilityHidden(true)  // the line has its numbers
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(ink)
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.saverOut))
    }

    private func pill(_ label: String, _ key: Character, action: @escaping () -> Void) -> some View {
        #if os(macOS)
        // The banner is yellow already, so the pill waiting for its second press turns dark.
        let armed = PopoverKeys.shared.armed == label
        // Tighter with keys drawn, so the title beside the pills keeps its one line and nothing under it moves.
        let tight = PopoverKeys.shared.held || PopoverKeys.shared.armed != nil
        #else
        let armed = false, tight = false
        #endif
        // Not `.disabled` while a press runs: that fades both labels until saver answers, and the press reads as slow.
        return Button {
            #if os(macOS)
            PopoverKeys.shared.disarm()
            #endif
            if !ending { action() }
        } label: {
            Group { if armed { PressAgain(key: key) } else { KeyLabel(label, key, gap: 4) } }
                .font(.caption.weight(.semibold)).lineLimit(1).fixedSize()
                .foregroundStyle(armed ? Theme.saverOut : Theme.ink.opacity(0.88))
                .padding(.horizontal, tight ? 6 : 9).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5).fill(Theme.ink.opacity(armed ? 0.88 : 0.12)))
        }
        .buttonStyle(.plain)
        .shown(controlsOn)
    }
}

/// The mode row's label: Out in yellow with a leaf, Check-in in blue with a moon, the menu bar fill's colors, as
/// colored words rather than a capsule. Nothing when off or unanswered: the detail says so.
struct SaverBadge: View {
    /// saver's mode, or nil when it didn't answer.
    var mode: String?

    var body: some View {
        if mode != nil && mode != "off" {
            let color = SaverMark.color(mode).map { Color(nsColor: $0) } ?? Color.secondary
            HStack(spacing: 3) {
                if let symbol = SaverMark.symbol(mode) { Image(systemName: symbol).font(.system(size: 10, weight: .semibold)) }
                Text(SaverMark.word(mode) ?? "Saver off").font(.caption.weight(.semibold))
            }
            .lineLimit(1).fixedSize()
            .foregroundStyle(color)
        }
    }
}

/// The popover's battery: an outline with a nub, filled to the charge, with a bolt while charging or a plug on the charger.
struct BatteryMeter: View {
    var pct: Double
    var color: Color
    var mark: String?
    var markColor: Color = Theme.green

    var body: some View {
        HStack(spacing: 2) {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 7).strokeBorder(Color.secondary.opacity(0.6), lineWidth: 2)
                GeometryReader { g in
                    RoundedRectangle(cornerRadius: 4).fill(Theme.mark(color))
                        .frame(width: max(0, (g.size.width - 8) * min(max(pct, 0), 100) / 100))
                        .padding(4)
                }
                if let mark {
                    Image(systemName: mark).font(.system(size: 15, weight: .bold))
                        .foregroundStyle(Theme.onFill)
                        .shadow(color: Theme.ink.opacity(0.5), radius: 1)
                        .frame(maxWidth: .infinity)
                }
            }
            RoundedRectangle(cornerRadius: 1.5).fill(Color.secondary.opacity(0.6)).frame(width: 3.5, height: 12)
        }
    }
}
