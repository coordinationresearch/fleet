import Charts
import SwiftUI

/// A stacked chart's y scale, cut below a burst so one minute of 79 headless runs doesn't flatten the
/// other 119. The cap is 1.5 times the 95th percentile (at least `floor`), and only a total about twice
/// that gets cut; cut slots draw to the top with their real total printed over them.
struct StackClip: Equatable {
    var scale: YScale
    var clipped: Bool

    /// `line` is the highest point of a line over the bars, which the scale always reaches: only bars are cut.
    init(totals: [Double], floor: Double = 10, line: Double = 0) {
        let peak = totals.max() ?? 0
        let sorted = totals.sorted()
        let p95 = sorted.isEmpty ? 0 : sorted[Int(Double(sorted.count - 1) * 0.95)]
        let cap = max(floor, p95 * 1.5, line)
        clipped = peak > cap * 1.25
        scale = YScale(peak: max(clipped ? cap : peak, line))
    }

    var top: Double { scale.top }

    /// Each band's height once the stack is cut at the top.
    func cut(_ bands: [Double]) -> [Double] {
        var below = 0.0
        return bands.map { v in
            let next = min(below + v, top), h = max(0, next - min(below, top))
            below += v
            return h
        }
    }

    /// The slot holding the peak of each run of totals over the top.
    func labels(_ totals: [Double]) -> [Int] {
        guard clipped else { return [] }
        var out: [Int] = [], best: Int?
        for (i, v) in totals.enumerated() {
            if v > top {
                if best.map({ v > totals[$0] }) ?? true { best = i }
            } else if let b = best { out.append(b); best = nil }
        }
        if let b = best { out.append(b) }
        return out
    }
}

/// A band of the stacked charts: a session kind, or one Mac (By Mac), with the cloud on top.
struct SessionBand: Equatable {
    var label: String
    var color: Color

    #if os(macOS)
    /// The Macs in the order the Agents rows list them, the daily Mac first.
    static let macs = ordered(Host.all())
    static let byMac = bands(macs)

    /// The hosts.json name for a Mac's reported hostname or label, or Other.
    static func mac(_ reported: String) -> String { mac(reported, in: macs) }
    #else
    /// The phone has no hosts.json: the Macs the feed's glance names, which arrive after launch (PhoneHosts).
    @MainActor static var macs: [Host] { ordered(PhoneHosts.shared.hosts) }
    @MainActor static var byMac: [SessionBand] { bands(macs) }

    @MainActor static func mac(_ reported: String) -> String { mac(reported, in: macs) }
    #endif
    /// Sessions on a Mac hosts.json doesn't list, and archive minutes from before 2026-11-30 that don't say which Mac.
    static let other = SessionBand(label: "Other", color: Theme.neutral.opacity(0.55))
    /// Yellow, as the Agents rows draw cloud sessions: By Mac has no Yours band, and Atlas is blue.
    static let cloud = SessionBand(label: SessionKind.cloud.label, color: Theme.cloud)
    static let byKind = SessionKind.stack.map { SessionBand(label: $0.label, color: $0.color) }

    private static func ordered(_ hosts: [Host]) -> [Host] {
        hosts.sorted { ($0.role == "daily" ? 0 : 1, $0.name) < ($1.role == "daily" ? 0 : 1, $1.name) }
    }

    private static func bands(_ macs: [Host]) -> [SessionBand] {
        macs.map { SessionBand(label: $0.name, color: Color(nsColor: $0.nsColor)) } + [other, cloud]
    }

    private static func mac(_ reported: String, in macs: [Host]) -> String {
        if let known = macs.first(where: { $0.name == reported || $0.id == reported }) { return known.name }
        return Host.this(macs, names: [reported])?.name ?? other.label
    }
}

/// The Sessions section: one chart over the range the Pipeline header's range row picks (TimeRange, 30m to
/// 6mo), with Yours or All, stacked by kind or, with By Mac, by the Mac each session runs on.
/// Hovering a slot opens its detail beside the popover, as hovering a Claude account opens its curve.
struct SessionsPanel: View {
    var live: LiveSeries?
    var day: [LiveMinute]
    var hours: SessionHours?
    var days: SessionDays?
    var starts: [SessionStart]
    /// What `hours`, `days` and `starts` leave out of Codex's sessions.
    var codexStarts: CodexStarts? = nil
    /// When the starts were read.
    var readAt: Date? = nil

    @AppStorage("pipelineRange") private var rangeMinutes = TimeRange.h2.minutes
    @AppStorage("pipelineSessionsAll") private var all = true
    /// Stacks the chart by Mac instead of by kind.
    @AppStorage("pipelineSessionsByMac") private var byMac = false
    @State private var hover: Int?
    @Environment(\.popoverWiden) private var widen
    @Environment(\.demoPanel) private var demoPanel

    private var range: TimeRange { TimeRange(rawValue: rangeMinutes) ?? .h2 }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            chart
            if let missed { Text(missed.text).font(.caption).foregroundStyle(.secondary).tip(missed.why) }
            // The legend and the switches share one line; a legend too wide for it (By Mac's 30d counts) takes its own,
            // the switches under it at the right. The range is the picked tile above.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    legendText.fixedSize()
                    Spacer(minLength: 8)
                    switches
                }
                VStack(alignment: .trailing, spacing: 4) {
                    legendText.frame(maxWidth: .infinity, alignment: .leading)
                    switches
                }
            }
        }
        .task {
            // A demo screenshot on the phone opens the 2-hour chart's slot of 10 minutes ago once the screen has read
            // its parts.
            guard demoPanel == "sessions" else { return }
            try? await Task.sleep(for: .seconds(2))
            hover = LiveSeries.minutes - 10
        }
    }

    private var missed: (text: String, why: String)? { Self.missed(minutes: range.minutes, live: live?.codex, starts: codexStarts) }

    /// What the chart of a range leaves out of its Codex counts, and why: nil when it has them all. 12h and 24h draw the
    /// archive, which doesn't say.
    static func missed(minutes: Int, live: CodexSpend?, starts: CodexStarts?) -> (text: String, why: String)? {
        if minutes <= LiveSeries.minutes { return live.flatMap { missed(CodexStarts(unread: $0.unread, unsorted: $0.unsorted, errors: $0.errors)) } }
        return minutes > TimeRange.d1.minutes ? starts.flatMap { missed($0) } : nil
    }

    private static func missed(_ c: CodexStarts) -> (text: String, why: String)? {
        let name = { (host: String) in Host.this(SessionBand.macs, names: [host])?.name ?? host }
        var text: [String] = []
        if !c.unread.isEmpty { text.append("Codex not read on \(c.unread.map(name).sorted().joined(separator: ", "))") }
        if c.unsorted > 0 { text.append("\(c.unsorted) Codex session\(c.unsorted == 1 ? "" : "s") not counted") }
        guard !text.isEmpty else { return nil }
        return (text.joined(separator: " · "), c.errors.sorted { $0.key < $1.key }.map { "\(name($0.key)): \($0.value)" }.joined(separator: "\n"))
    }

    private var legendText: some View { legend.font(.caption).foregroundStyle(.secondary).monospacedDigit() }

    private var switches: some View {
        HStack(spacing: 0) {
            toggle("By Mac", on: byMac, tint: Theme.claude) { byMac.toggle() }
            Text("·").font(.caption).foregroundStyle(.tertiary).padding(.horizontal, 6)
            HStack(spacing: 8) {
                toggle("Yours", on: !all, tint: Theme.claude) { all = false }
                toggle("All", on: all, tint: Theme.claude) { all = true }
            }
        }
        .fixedSize()
    }

    @ViewBuilder private var chart: some View {
        switch range {
        case .m10, .m30, .h2:
            if let live { liveChart(live, minutes: range.minutes) } else { placeholder("Reading every Mac…") }
        case .h12, .d1:
            if day.isEmpty { placeholder("No archive yet: the installed Fleet writes one line a minute.") } else { dayChart(hours: range.hours) }
        case .d7:
            if let hours {
                SessionHourGrid(hours: hours, all: all, starts: starts)
            } else { placeholder("Reading starts…") }
        case .d30, .d90:
            if let days { dayBars(days, count: range.days) } else { placeholder("Reading starts…") }
        case .d182:
            if let days { SessionHeatMap(days: days, all: all, starts: starts) } else { placeholder("Reading starts…") }
        }
    }

    private func placeholder(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.tertiary).frame(maxWidth: .infinity, minHeight: 90)
    }

    // MARK: 30m to 24h

    private struct Slot: Identifiable {
        var x: Date, band: String, n: Double
        var id: String { "\(x.timeIntervalSince1970)\(band)" }
    }

    /// Each kind's label to its color, for the hover details' foreground scale.
    static let labels = SessionKind.stack.map(\.label)
    static let palette = SessionKind.stack.map(\.color)

    /// The chart's bands, for its foreground scale.
    private var scale: [SessionBand] { byMac ? SessionBand.byMac : SessionBand.byKind }

    /// The bands of one slot, bottom up: each kind Yours or All shows, or with By Mac each Mac's sessions of
    /// those kinds (`mac`, by hosts.json name or Other), then the cloud's.
    private func bands(_ value: (SessionKind) -> Double, mac: (String) -> Double) -> [(String, Double)] {
        guard byMac else { return SessionKind.shown(all: all).map { ($0.label, value($0)) } }
        return SessionBand.byMac.map { b in (b.label, b == SessionBand.cloud ? value(.cloud) : mac(b.label)) }
    }

    /// Starts of the kinds shown, by day index and Mac (cloud starts under Cloud), for By Mac's 30d and 90d.
    private func startsByDay(_ d: SessionDays) -> [Int: [String: Int]] {
        let kinds = SessionKind.shown(all: all), cal = d.calendar
        var out: [Int: [String: Int]] = [:]
        for s in starts where kinds.contains(s.kind) {
            let i = cal.days(from: d.first, to: s.at)
            out[i, default: [:]][s.kind == .cloud ? SessionBand.cloud.label : SessionBand.mac(s.mac), default: 0] += 1
        }
        return out
    }

    /// A stacked area over `xs`, cut by StackClip, with a rule and a popover at the hovered slot.
    private func stacked(xs: [Date], step: TimeInterval, values: [[(String, Double)]], axis: [Date], format: Date.FormatStyle,
                         height: CGFloat = 80, detail: @escaping (Int) -> AnyView) -> some View {
        let totals = values.map { $0.reduce(0) { $0 + $1.1 } }
        let clip = StackClip(totals: totals)
        let slots = xs.indices.flatMap { i -> [Slot] in
            let cut = clip.cut(values[i].map(\.1))
            return values[i].indices.map { Slot(x: xs[i], band: values[i][$0].0, n: cut[$0]) }
        }
        let labels = clip.labels(totals)
        let domain = (xs.first ?? .now)...((xs.last ?? .now).addingTimeInterval(step))
        return Chart {
            ForEach(slots) { s in
                AreaMark(x: .value("time", s.x), y: .value("agents", s.n), stacking: .standard)
                    .foregroundStyle(by: .value("band", s.band))
                    .interpolationMethod(.stepEnd)
            }
            ForEach(labels, id: \.self) { i in
                PointMark(x: .value("time", xs[i].addingTimeInterval(step / 2)), y: .value("agents", clip.top))
                    .opacity(0)
                    .annotation(position: .top, spacing: 0) {
                        Text(Format.short(totals[i])).font(.system(size: 9, weight: .semibold)).monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
            }
            if let h = hover, xs.indices.contains(h) {
                RuleMark(x: .value("time", xs[h].addingTimeInterval(step / 2)))
                    .foregroundStyle(Color.primary.opacity(0.35)).lineStyle(StrokeStyle(lineWidth: 1))
            }
        }
        .chartForegroundStyleScale(domain: scale.map(\.label), range: scale.map(\.color))
        .chartXScale(domain: domain)
        .chartXAxis { AxisMarks(values: axis) { v in AxisGridLine(); CenteredDateLabel.mark(v, format) } }
        .chartYScale(domain: clip.scale.domain)
        .chartYAxis { AxisMarks(position: .leading, values: clip.scale.ticks) { v in
            AxisGridLine(); AxisTick(); AxisValueLabel { Text(Format.short(v.as(Double.self) ?? 0)) }
        } }
        .chartLegend(.hidden)
        .chartOverlay { proxy in hoverLayer(proxy) { d in
            guard let first = xs.first else { return nil }
            let i = Int(d.timeIntervalSince(first) / step)
            return xs.indices.contains(i) ? i : nil
        } }
        .frame(height: height)
        .panel(isPresented: Binding(get: { hover.map { xs.indices.contains($0) } ?? false },
                                    set: { if !$0 { hover = nil } }), arrowEdge: .leading) {
            if let h = hover, xs.indices.contains(h) { detail(h).frame(width: 300 * widen).padding(12) }
        }
    }

    /// Tracks the pointer over a chart's plot and sets `hover` to the slot `index` finds for its date.
    private func hoverLayer(_ proxy: ChartProxy, index: @escaping (Date) -> Int?) -> some View {
        GeometryReader { geo in
            Rectangle().fill(.clear).contentShape(Rectangle())
                .point { phase in
                    switch phase {
                    case .active(let p):
                        guard let plot = proxy.plotFrame else { return }
                        let x = p.x - geo[plot].origin.x
                        let i = proxy.value(atX: x, as: Date.self).flatMap(index)
                        if i != hover { hover = i }
                    case .ended:
                        hover = nil
                    }
                }
        }
    }

    /// Live's last `minutes` (120 at most), a slot a minute.
    private func liveChart(_ l: LiveSeries, minutes: Int) -> some View {
        let first = max(0, l.sessions.count - minutes)
        let idx = Array(l.sessions.indices.suffix(from: first))
        let xs = idx.map { l.start.addingTimeInterval(Double($0) * 60) }
        let values = idx.map { i in
            bands({ Double(l.count($0, at: i)) }, mac: { name in
                Double(l.perMac.filter { SessionBand.mac($0.host) == name }.reduce(0) { $0 + $1.sessions[i] + (all ? $1.spawned[i] : 0) })
            })
        }
        let end = xs.last ?? .now
        let axis = (minutes <= 30 ? [20, 10] : [90, 60, 30]).map { end.addingTimeInterval(-Double($0) * 60) }
        return stacked(xs: xs, step: 60, values: values, axis: axis, format: .dateTime.hour().minute()) { i in
            AnyView(LiveMinuteDetail(series: l, index: idx[i], all: all))
        }
    }

    /// The archive's last `hours` (24 at most) in 10-minute averages.
    private func dayBuckets(hours: Double) -> [(t: Date, minutes: [LiveMinute])] {
        let size: TimeInterval = 600
        let now = Date.now
        let first = Date(timeIntervalSince1970: ((now.timeIntervalSince1970 - hours * 3600) / size).rounded(.down) * size)
        var groups = Array(repeating: [LiveMinute](), count: Int(now.timeIntervalSince(first) / size) + 1)
        for m in day {
            let i = Int(m.t.timeIntervalSince(first) / size)
            if groups.indices.contains(i) { groups[i].append(m) }
        }
        return groups.enumerated().map { i, g in (first.addingTimeInterval(Double(i) * size), g) }
    }

    private func dayChart(hours: Double) -> some View {
        let b = dayBuckets(hours: hours)
        let xs = b.map(\.t)
        let values = b.map { g in
            let n = Double(max(g.minutes.count, 1))
            return bands({ k in Double(g.minutes.reduce(0) { $0 + $1.count(k) }) / n },
                         mac: { name in Double(g.minutes.reduce(0) { $0 + $1.mac(name, all: all) }) / n })
        }
        let cal = Calendar.current
        let every = hours > 12 ? 6 : 3
        let axis = xs.filter { cal.component(.minute, from: $0) == 0 && cal.component(.hour, from: $0) % every == 0 }
        return stacked(xs: xs, step: 600, values: values, axis: axis, format: .dateTime.hour()) { i in
            AnyView(DayBucketDetail(minutes: b[i].minutes, start: b[i].t, all: all))
        }
    }

    // MARK: 30d and 90d

    private func dayBars(_ d: SessionDays, count: Int) -> some View {
        let last = d.today, firstIndex = max(0, last - count + 1)
        let idx = Array(firstIndex...last)
        let xs = idx.map { d.shown($0) }
        let perMac = byMac ? startsByDay(d) : [:]
        let values: [[(String, Double)]] = idx.map { i in bands({ Double(d.counts[$0]?[i] ?? 0) }, mac: { Double(perMac[i]?[$0] ?? 0) }) }
        let totals = values.map { $0.reduce(0) { $0 + $1.1 } }
        let average = d.average(SessionKind.shown(all: all), shown: idx.count)
        let projected = d.projected(SessionKind.shown(all: all), starts: starts, read: readAt)
        // Today as high as its faint bar, so a cut one says its number as the others do.
        let tops: [Double] = totals.dropLast() + [max(totals.last ?? 0, projected ?? 0)]
        let clip = StackClip(totals: tops, line: average.map(\.value).max() ?? 0)
        let labels = clip.labels(tops)
        let cal = Calendar.current
        let axis = xs.filter { count > 30 ? cal.component(.day, from: $0) == 1 : cal.component(.weekday, from: $0) == 2 }
        let width: CGFloat = count > 30 ? 3 : 9
        return VStack(alignment: .trailing, spacing: 4) {
            // Its own line: the section's header keeps the agents now and their peak.
            if let now = average.last { TrendKey(label: "7-day avg", value: Format.short(now.value) + "/d", today: projected.map(Format.short)) }
            dayBarsChart(d, xs: xs, values: values, totals: totals, clip: clip, labels: labels, axis: axis, width: width, average: average, projected: projected)
        }
    }

    /// The number over today's bar when it's cut: "~" when only the projection reaches past the top.
    private func cutToday(_ soFar: Double, _ projected: Double?, top: Double) -> String {
        guard let projected, projected > soFar, soFar <= top else { return Format.short(soFar) }
        return "~" + Format.short(projected)
    }

    private func dayBarsChart(_ d: SessionDays, xs: [Date], values: [[(String, Double)]], totals: [Double], clip: StackClip, labels: [Int], axis: [Date],
                              width: CGFloat, average: [RollingAverage.Point], projected: Double?) -> some View {
        let cal = Calendar.current
        let soFar = totals.last ?? 0, rest = projected.map { min($0, clip.top) } ?? 0
        // Today's bar reaches to the end of its faint part.
        let tops: [Double] = xs.indices.map { j in max(min(totals[j], clip.top), j == xs.count - 1 ? rest : 0) }
        return Chart {
            Plot {
                ForEach(xs.indices, id: \.self) { j in
                    let cut = clip.cut(values[j].map(\.1))
                    ForEach(values[j].indices, id: \.self) { k in
                        BarMark(x: .value("day", xs[j], unit: .day), y: .value("started", cut[k]), width: .fixed(width))
                            .foregroundStyle(by: .value("band", values[j][k].0))
                            .opacity(hover == nil || hover == j ? 1 : 0.55)
                    }
                }
                if let day = xs.last, rest > 0 {
                    RestOfDayBar(x: .value("day", day, unit: .day), from: soFar, to: rest, width: width)
                }
            }
            .stackCorners {
                ForEach(xs.indices, id: \.self) { j in
                    BarMark(x: .value("day", xs[j], unit: .day), yStart: .value("started", 0.0), yEnd: .value("started", tops[j]), width: .fixed(width))
                        .barCorners()
                }
            }
            ForEach(labels, id: \.self) { j in
                PointMark(x: .value("day", xs[j], unit: .day), y: .value("started", clip.top)).opacity(0)
                    .annotation(position: .top, spacing: 0) {
                        Text(j == xs.count - 1 ? cutToday(totals[j], projected, top: clip.top) : Format.short(totals[j])).font(.system(size: 9, weight: .semibold)).monospacedDigit().foregroundStyle(.secondary)
                    }
            }
            TrendLine(points: average.map { (x: RollingAverage.midday(xs[xs.count - 1 + $0.offset]), y: $0.value) })
        }
        .chartForegroundStyleScale(domain: scale.map(\.label), range: scale.map(\.color))
        .chartXAxis { AxisMarks(values: axis) { v in CenteredDateLabel.mark(v, .dateTime.month(.abbreviated).day()) } }
        .chartYScale(domain: clip.scale.domain)
        .chartYAxis { AxisMarks(position: .leading, values: clip.scale.ticks) { v in
            AxisGridLine(); AxisTick(); AxisValueLabel { Text(Format.short(v.as(Double.self) ?? 0)) }
        } }
        .chartLegend(.hidden)
        .chartOverlay { proxy in hoverLayer(proxy) { date in
            let i = cal.dateComponents([.day], from: xs.first ?? .now, to: cal.startOfDay(for: date)).day ?? -1
            return xs.indices.contains(i) ? i : nil
        } }
        .frame(height: 90)
        .panel(isPresented: Binding(get: { hover.map { xs.indices.contains($0) } ?? false },
                                    set: { if !$0 { hover = nil } }), arrowEdge: .leading) {
            if let h = hover, xs.indices.contains(h) {
                SessionDayDetail(day: d.date(d.today - xs.count + 1 + h), starts: starts, all: all, calendar: d.calendar).frame(width: 300 * widen).padding(12)
            }
        }
    }

    // MARK: legend

    /// Each kind Yours or All shows, with its count: at work now for 30m to 24h, started over the range beyond.
    @ViewBuilder private var legend: some View {
        if byMac { macLegend } else { kindLegend }
    }

    /// Each Mac's count and the cloud's, as By Mac stacks them; Other only when it has any.
    private var macLegend: some View {
        let short = range <= .d1
        let since = Calendar.current.date(byAdding: .day, value: 1 - range.days, to: Calendar.current.startOfDay(for: .now)) ?? .now
        let kinds = SessionKind.shown(all: all)
        let recent = short ? [] : starts.filter { $0.at >= since && kinds.contains($0.kind) }
        let n = { (b: SessionBand) -> Int in
            if short {
                guard let l = live else { return 0 }
                if b == SessionBand.cloud { return l.cloud.last ?? 0 }
                return l.macs.filter { SessionBand.mac($0.host) == b.label }.reduce(0) { $0 + $1.sessions + (all ? $1.spawned : 0) }
            }
            return recent.filter { b == SessionBand.cloud ? $0.kind == .cloud : $0.kind != .cloud && SessionBand.mac($0.mac) == b.label }.count
        }
        return HStack(spacing: 10) {
            // Other shows when it has any, or while 12h and 24h draw archive minutes from before By Mac.
            let unsplit = (range == .h12 || range == .d1) && day.contains { $0.macs.isEmpty }
            ForEach(SessionBand.byMac.filter { $0 != SessionBand.other || n($0) > 0 || unsplit }, id: \.label) { b in
                dot("\(b.label) \(Self.count(n(b)))", b.color)
            }
        }
        .lineLimit(1)
    }

    private var kindLegend: some View {
        let kinds = SessionKind.shown(all: all)
        let short = range <= .d1
        return HStack(spacing: 10) {
            ForEach(kinds, id: \.self) { k in
                let n = short ? live.map { $0.count(k, at: $0.sessions.count - 1) } ?? 0 : days?.total(k, days: range.days) ?? 0
                dot("\(k.label) \(Self.count(n))", k.color)
            }
        }
    }

    static func count(_ n: Int) -> String { Format.short(n) }

    private func dot(_ text: String, _ color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text)
        }
    }

    private func toggle(_ label: String, on: Bool, tint: Color, action: @escaping () -> Void) -> some View {
        Button { rolling { action() } } label: {
            Text(label).font(.caption.weight(on ? .semibold : .regular))
                .foregroundStyle(on ? tint : Color.secondary.opacity(0.6))
        }
        .buttonStyle(.plain)
    }
}

// MARK: hover details

/// One Live minute: its bands, then each Mac's share.
struct LiveMinuteDetail: View {
    var series: LiveSeries
    var index: Int
    var all: Bool

    var body: some View {
        let t = series.start.addingTimeInterval(Double(index) * 60)
        VStack(alignment: .leading, spacing: 8) {
            Text(t.formatted(date: .omitted, time: .shortened)).font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                ForEach(SessionKind.shown(all: all), id: \.self) { k in row(k.label, series.count(k, at: index), k.color) }
            }
            .font(.callout)
            let macs = series.perMac.filter { $0.sessions[index] + (all ? $0.spawned[index] : 0) > 0 }
            if !macs.isEmpty {
                Divider()
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                    ForEach(macs, id: \.host) { m in
                        GridRow {
                            Text(Host.this(SessionBand.macs, names: [m.host])?.name ?? m.host).foregroundStyle(.secondary)
                            Text(all ? "\(m.sessions[index]) yours · \(m.spawned[index]) subagents and headless" : "\(m.sessions[index])").monospacedDigit()
                        }
                    }
                }
                .font(.callout)
            }
            Text("A session counts for 2 minutes after it writes to its transcript.").font(.caption).foregroundStyle(.tertiary)
        }
    }

    private func row(_ label: String, _ n: Int, _ color: Color) -> some View {
        GridRow {
            HStack(spacing: 5) { Circle().fill(color).frame(width: 7, height: 7); Text(label) }
            Text(Format.short(n)).monospacedDigit().fontWeight(.semibold)
        }
    }
}

/// One 24h bucket: its 10 minutes as a small chart, with the average and peak of each band.
struct DayBucketDetail: View {
    var minutes: [LiveMinute]
    var start: Date
    var all: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(start.formatted(date: .omitted, time: .shortened) + " – " + start.addingTimeInterval(600).formatted(date: .omitted, time: .shortened))
                .font(.headline)
            if minutes.isEmpty {
                Text("No archive for these minutes: Fleet wasn't running.").font(.callout).foregroundStyle(.secondary)
            } else {
                Chart {
                    ForEach(minutes, id: \.t) { m in
                        ForEach(SessionKind.shown(all: all), id: \.self) { k in
                            BarMark(x: .value("minute", m.t, unit: .minute), y: .value("n", m.count(k)))
                                .foregroundStyle(by: .value("band", k.label))
                        }
                    }
                    .stackCorners {
                        ForEach(minutes, id: \.t) { m in
                            let sum = SessionKind.shown(all: all).reduce(0) { $0 + m.count($1) }
                            BarMark(x: .value("minute", m.t, unit: .minute), yStart: .value("n", 0), yEnd: .value("n", sum))
                                .barCorners()
                        }
                    }
                }
                .chartForegroundStyleScale(domain: SessionsPanel.labels, range: SessionsPanel.palette)
                .chartLegend(.hidden)
                .chartXAxis { AxisMarks(values: .stride(by: .minute, count: 5)) { _ in AxisValueLabel(format: .dateTime.hour().minute()) } }
                .frame(height: 70)
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
                    GridRow { Text(""); Text("avg").foregroundStyle(.secondary); Text("peak").foregroundStyle(.secondary) }
                    ForEach(SessionKind.shown(all: all), id: \.self) { k in row(k.label, minutes.map { $0.count(k) }) }
                }
                .font(.callout).monospacedDigit()
            }
        }
    }

    private func row(_ label: String, _ v: [Int]) -> some View {
        GridRow {
            Text(label)
            Text(String(format: "%.1f", Double(v.reduce(0, +)) / Double(max(1, v.count))))
            Text("\(v.max() ?? 0)").fontWeight(.semibold)
        }
    }
}

/// One day's starts: totals, each Mac's share, and the day by hour, with `hour` marked when a 7d cell opened it.
struct SessionDayDetail: View {
    var day: Date
    var starts: [SessionStart]
    var all: Bool
    var hour: Int? = nil
    /// The calendar `day` is in.
    var calendar = Calendar.current

    var body: some View {
        let cal = calendar
        let kinds = SessionKind.shown(all: all)
        let today = starts.filter { cal.isDate($0.at, inSameDayAs: day) && kinds.contains($0.kind) }
        let byHour = (0..<24).map { h in today.filter { cal.component(.hour, from: $0.at) == h } }
        let tally = { (s: [SessionStart]) in
            kinds.compactMap { k in
                let n = s.filter { $0.kind == k }.count
                return n > 0 || k == .yours ? "\(Self.number(n)) \(k.label.lowercased())" : nil
            }.joined(separator: " · ")
        }
        VStack(alignment: .leading, spacing: 8) {
            Text(day.formatted(Date.FormatStyle(timeZone: cal.timeZone).weekday(.wide).month(.abbreviated).day())).font(.headline)
            Text(tally(today)).font(.callout).foregroundStyle(.secondary).monospacedDigit()
            if let hour {
                HStack(spacing: 10) {
                    Text("At \(Self.hourName(hour))").foregroundStyle(.secondary)
                    dots(byHour[hour], kinds)
                }
                .font(.callout)
            }
            Chart {
                ForEach(0..<24, id: \.self) { h in
                    ForEach(kinds, id: \.self) { k in
                        BarMark(x: .value("hour", h), y: .value("n", byHour[h].filter { $0.kind == k }.count), width: .fixed(8))
                            .foregroundStyle(by: .value("band", k.label))
                            .opacity(hour == nil || hour == h ? 1 : 0.45)
                    }
                }
                .stackCorners {
                    ForEach(0..<24, id: \.self) { h in
                        BarMark(x: .value("hour", h), yStart: .value("n", 0), yEnd: .value("n", byHour[h].filter { kinds.contains($0.kind) }.count), width: .fixed(8))
                            .barCorners()
                    }
                }
            }
            .chartForegroundStyleScale(domain: SessionsPanel.labels, range: SessionsPanel.palette)
            .chartLegend(.hidden)
            .chartXScale(domain: -0.6...23.6)
            .chartXAxis { AxisMarks(values: [0, 6, 12, 18]) { v in AxisValueLabel { Text(Self.hourName(v.as(Int.self) ?? 0)) } } }
            .frame(height: 80)
            let macs = Dictionary(grouping: today, by: \.mac).map { ($0.key, $0.value) }.sorted { $0.1.count > $1.1.count }
            if macs.count > 0 {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                    ForEach(macs, id: \.0) { mac, s in
                        GridRow {
                            Text(mac.isEmpty ? "Unknown" : mac).foregroundStyle(.secondary)
                            dots(s, kinds)
                        }
                    }
                }
                .font(.callout)
            }
        }
    }

    static func number(_ n: Int) -> String { SessionsPanel.count(n) }

    /// Each kind's count as a dot in its color and the number, for a line too narrow for the names.
    private func dots(_ s: [SessionStart], _ kinds: [SessionKind]) -> some View {
        HStack(spacing: 8) {
            ForEach(kinds, id: \.self) { k in
                let n = s.filter { $0.kind == k }.count
                if n > 0 || k == .yours {
                    HStack(spacing: 3) {
                        Circle().fill(k.color).frame(width: 6, height: 6)
                        Text(Self.number(n)).monospacedDigit()
                    }
                }
            }
        }
    }

    static func hourName(_ h: Int) -> String { h == 0 ? "12a" : h == 12 ? "12p" : h < 12 ? "\(h)a" : "\(h - 12)p" }
}
