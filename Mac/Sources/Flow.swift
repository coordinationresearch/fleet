import Charts
import SwiftUI

/// One reading of the bundled flow.py: every change landed in the last 90 days with its stage times, so the Flow
/// section can take medians over whatever range the popover's header picks.
struct FlowReading: Codable, Equatable {
    /// [landed epoch, waiting, building, landing, total, lead, reviewing], minutes, nil where a change lacks the stage.
    /// Rows from before Reviewing have six columns and read as having no Reviewing.
    var repos: [String: [[Double?]]]
    var missing: [String]

    /// A repo landing much slower than its usual: flow.py's slowdowns, the last day's median against the 14 days before.
    struct Slow: Codable, Equatable {
        var repo: String
        var now: Double
        var usual: Double
        var n: Int
    }
    /// Worst first; nil from a flow.py before 2026-12-28.
    var slow: [Slow]? = nil

    /// The projects projects.json gives "lands", which lead every other repo.
    static let repoOrder = PipelineProjects.current.map(\.name)
    /// Waiting: issue filed to work started. Building: started to the PR opened
    /// (for Fleet, its last commit). Reviewing: opened to ready to land (the
    /// PR's last `land-ready` label; only labeled PRs have it). Landing: ready to on main, from the PR opening when it has no
    /// label. Total: issue filed to closed.
    static let stages = [("waiting", "Waiting"), ("building", "Building"), ("reviewing", "Reviewing"), ("landing", "Landing"),
                         ("total", "Total")]
    static let column = ["waiting": 1, "building": 2, "landing": 3, "total": 4, "lead": 5, "reviewing": 6]

    struct Stats: Equatable {
        var median: Double
        var p90: Double
        var n: Int
    }

    var shownRepos: [String] { shown(order: Self.repoOrder) }

    /// The repos this reading has: `order`'s first, then the rest by how many changes they landed.
    func shown(order: [String]) -> [String] {
        let rest = repos.filter { !order.contains($0.key) && !$0.value.isEmpty }
        return order.filter { repos[$0] != nil } + rest.sorted { ($0.value.count, $1.key) > ($1.value.count, $0.key) }.map(\.key)
    }

    /// One repo's row in the hover table: its last day, its median and slowest 10% over the range, and its changes there.
    struct RepoRow: Equatable, Identifiable {
        var repo: String
        var day: Double?
        var median: Double?
        var p90: Double?
        var changes: Int
        /// What the last day's median usually is, for a repo flow.py calls slow.
        var usual: Double?
        var id: String { repo }
    }

    /// What Landing's ranges look back from: the reading, so its day is the one the slow repos were judged on and every
    /// number agrees as the reading ages (one comes every 10 minutes). Past half an hour the readings have stopped, and
    /// it's now, so an old reading's last changes never pass for the latest.
    static func end(read: Date?, now: Date = .now) -> Date {
        guard let read, read <= now, now.timeIntervalSince(read) < 1800 else { return now }
        return read
    }

    /// The repos that landed anything since `from`, a slow one first, then as shown.
    func rows(_ stage: String, from: Double, now: Double) -> [RepoRow] {
        let rows = shownRepos.compactMap { name -> RepoRow? in
            let all = changes(name, from: from)
            guard !all.isEmpty else { return nil }
            let s = Self.stats(Self.values(all, stage))
            // Slow is landing's; Lead has no usual to compare.
            let slow = stage == "landing" ? slow?.first { $0.repo == name } : nil
            return RepoRow(repo: name, day: slow?.now ?? stats(stage, repo: name, from: now - 86_400)?.median, median: s?.median, p90: s?.p90,
                           changes: all.count, usual: slow?.usual)
        }
        return rows.filter { $0.usual != nil } + rows.filter { $0.usual == nil }
    }

    /// Changes landed in [from, to), every repo's when `repo` is nil.
    func changes(_ repo: String? = nil, from: Double, to: Double = .infinity) -> [[Double?]] {
        (repo.map { [repos[$0] ?? []] } ?? Array(repos.values)).flatMap { rows in
            rows.filter { guard let t = $0.first ?? nil else { return false }; return t >= from && t < to }
        }
    }

    static func values(_ rows: [[Double?]], _ stage: String) -> [Double] {
        let i = column[stage]!
        return rows.compactMap { $0.count > i ? $0[i] : nil }
    }

    static func stats(_ values: [Double]) -> Stats? {
        let v = values.sorted()
        guard !v.isEmpty else { return nil }
        let pick = { (q: Double) in v[min(v.count - 1, Int(q * Double(v.count - 1) + 0.5))] }
        return Stats(median: pick(0.5), p90: pick(0.9), n: v.count)
    }

    func stats(_ stage: String, repo: String? = nil, from: Double, to: Double = .infinity) -> Stats? {
        Self.stats(Self.values(changes(repo, from: from, to: to), stage))
    }

    /// The median of `stage` in each of `count` equal bins from `from` to `to`, 0 for a bin with fewer than `least`
    /// changes: a week with one change drew a 10-hour spike at 90d.
    func binned(_ stage: String, repo: String? = nil, from: Double, to: Double, count: Int, least: Int = 1) -> [Double] {
        let size = (to - from) / Double(count)
        return (0..<count).map { i in
            let s = stats(stage, repo: repo, from: from + Double(i) * size, to: from + Double(i + 1) * size)
            return s.map { $0.n >= least ? $0.median : 0 } ?? 0
        }
    }

    /// Every repo's median and slowest 10% of `stage` over the `window` seconds before each of `count` times evenly
    /// spaced from `from` to `to`, `to` last; nil where the window holds fewer than `least` changes, or under a twentieth of
    /// the usual window's: at 90d, October windows of 6 changes drew days-long spikes over November's 500 in minutes.
    func trend(_ stage: String, from: Double, to: Double, window: Double, count: Int, least: Int = 5) -> [(at: Double, stats: Stats?)] {
        let step = (to - from) / Double(max(count - 1, 1))
        let points = (0..<count).map { i in
            let at = from + Double(i) * step
            return (at: at, stats: stats(stage, from: at - window, to: at + 0.001))
        }
        guard !points.isEmpty else { return [] }
        let usual = points.map { $0.stats?.n ?? 0 }.sorted()[count / 2]
        return points.map { p in (p.at, p.stats.flatMap { $0.n >= least && $0.n * 20 >= usual ? $0 : nil }) }
    }

    /// The shortest time a log scale draws, 6 seconds: it has no zero, so a quicker one sits here.
    static let floor = 0.1

    private static let roundTimes: [Double] = [5.0 / 60, 10.0 / 60, 0.25, 0.5, 0.75, 1, 2, 3, 4, 5, 6, 8, 10, 12, 15, 20, 25, 30, 40, 50]
        + [1, 1.5, 2, 3, 4, 5, 6, 8, 12, 18, 24, 36].map { $0 * 60 } + [2, 3, 4, 5, 7, 10, 14, 20, 30, 45, 60, 90, 120, 240, 480].map { $0 * 1440 }

    /// A log scale fitted to `values` with a little room at each end, so a line fills its chart and one bad day doesn't
    /// flatten the rest. At least a factor of 2.1 from end to end, so a steady stretch looks steady and always has a label.
    /// The labels are the lowest and highest round times it holds, so a peak has one near it, and up to two evenly between.
    static func fitted(_ values: [Double]) -> (range: ClosedRange<Double>, ticks: [Double]) {
        let low = max(values.min() ?? 1, floor), high = max(values.max() ?? 2, low)
        let room = max((2.1 * low / high).squareRoot(), pow(high / low, 0.06))
        let range = (low / room)...(high * room)
        let span = log(range.upperBound / range.lowerBound)
        let inside = roundTimes.filter(range.contains)
        var ticks: [Double] = []
        if let first = inside.first, let last = inside.last {
            let gaps = max(1, min(3, Int(log(last / first) / span / 0.25)))
            for i in 0...gaps {
                let even = log(first) + log(last / first) * Double(i) / Double(gaps)
                let v = i == gaps ? last : inside.min { abs(log($0) - even) < abs(log($1) - even) }!
                // Two labels need a sixth of the chart between them. The top one stays.
                while let under = ticks.last, log(v / under) / span < 0.17 { ticks.removeLast() }
                ticks.append(v)
            }
        }
        // Past the last round time.
        if ticks.isEmpty { ticks = [(range.lowerBound * range.upperBound).squareRoot()] }
        return (range, ticks)
    }

    /// How many times the usual is far slower, where a line turns red.
    static let farSlower = 2.5

    /// How many times the usual a time is, both as the chart draws them, so two zeros are equal.
    static func ratio(_ now: Double, _ usual: Double) -> Double { max(now, floor) / max(usual, floor) }

    /// Whether most of a trend's windows had too few changes for a point, so its lines can't show the range.
    static func sparse(_ trend: [(at: Double, stats: Stats?)]) -> Bool {
        trend.filter { $0.stats != nil }.count * 2 < trend.count
    }

    static var script: String? { Bundle.main.path(forResource: "flow", ofType: "py") }

    /// About two minutes the first time on a Mac, about 15 seconds after: finished days come from the archive.
    static func read() async -> FlowReading? {
        guard let script else { return nil }
        return await Readers.run("/usr/bin/python3", [script, "90"] + (Archive.live ? ["--keep"] : []), timeout: 400)
            .flatMap { try? JSONDecoder().decode(FlowReading.self, from: $0) }
    }

    /// Minutes as "40s", "21m", "3.8h", "1h", "4.3d" or "2d".
    /// The stages the chart and header can show: Landing first, the one every change has.
    static let charted = [("landing", "Landing"), ("lead", "Lead")]

    static func duration(_ minutes: Double) -> String {
        if minutes < 1 { return "\(Int((minutes * 60).rounded()))s" }
        if minutes < 60 { return "\(Int(minutes.rounded()))m" }
        let one = { (v: Double, unit: String) in
            v < 10 && (v * 10).rounded() != (v.rounded() * 10) ? String(format: "%.1f\(unit)", v) : "\(Int(v.rounded()))\(unit)"
        }
        let h = minutes / 60
        return h < 48 ? one(h, "h") : one(h / 24, "d")
    }
}

/// The open Flow section over the picked range: a median and slowest-10% time per repo and stage, then the picked
/// stage (Landing or Lead) over the range in two charts, each on its own log scale fitted to its line: every repo's slowest
/// 10%, over its median. Both look back over a trailing window a
/// twelfth of the range. A rule marks the range's own time, and the line is green under it, amber over it and red far over
/// it.
struct FlowPanel: View {
    var flow: FlowReading
    var range: TimeRange
    var colors: [String: Color]
    var now: Date = .now
    @AppStorage("flowStage") private var stage = "landing"
    private var stageName: String { FlowReading.charted.first { $0.0 == stage }?.1 ?? "Landing" }

    private var to: Double { now.timeIntervalSince1970 }
    private var from: Double { to - min(range.seconds, TimeRange.d90.seconds) }
    /// Seconds each trend point looks back: 30 minutes at 2h, 2 hours at 24h, 14 hours at 7d, 7.5 days at 90d.
    private var window: Double { max((to - from) / 12, 1800) }
    @State private var tableOpen = false
    @Environment(\.popoverWiden) private var widen
    @Environment(\.demoPanel) private var demoPanel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            stageRow
            chart
        }
        .pictureGrays()
    }

    /// Every repo's median per stage in one row, over the slow repos by name; hovering either opens the table by repo beside
    /// the popover, so the chart gets the room.
    private var stageRow: some View {
        VStack(alignment: .leading, spacing: 3) {
            stageTimes
            if let slow = Self.slowLine(flow.slow ?? []) {
                Text(slow).font(.caption2).foregroundStyle(Theme.amber).monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .contentShape(Rectangle())
        .linger { tableOpen = $0 && !flow.changes(from: from).isEmpty }
        .panel(isPresented: $tableOpen, arrowEdge: .leading) { table.frame(width: tableWidth * widen).padding(14) }
        .task {
            // A demo screenshot on the phone opens the table once the screen has laid out.
            guard demoPanel == "flow" else { return }
            try? await Task.sleep(for: .seconds(2))
            tableOpen = true
        }
    }

    /// "Fleet 10m, usually 3m · Safari 41m, usually 17m", nil when no repo is slow.
    static func slowLine(_ slow: [FlowReading.Slow]) -> String? {
        slow.isEmpty ? nil : slow.map { "\(ProjectName.title($0.repo)) \(FlowReading.duration($0.now)), usually \(FlowReading.duration($0.usual))" }
            .joined(separator: " · ")
    }

    private var stageTimes: some View {
        let rows = flow.changes(from: from)
        let medians = FlowReading.stages.map { key, label in
            (label, FlowReading.stats(FlowReading.values(rows, key)).map { FlowReading.duration($0.median) } ?? "–")
        }
        return HStack(spacing: 0) {
            // Long times close the gaps up before a label would wrap.
            ViewThatFits(in: .horizontal) {
                ForEach([12.0, 7, 4], id: \.self) { gap in
                    HStack(spacing: gap) {
                        ForEach(medians, id: \.0) { label, time in
                            HStack(spacing: gap / 3) {
                                Text(label).foregroundStyle(.smallLabel)
                                Text(time).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            Image(systemName: "tablecells").foregroundStyle(.tertiary)
        }
        .font(.caption2).monospacedDigit()
    }

    /// The table by repo and stage, each cell a median over its slowest 10%: every repo that landed anything in the range
    ///, a slow one first with its usual under its name.
    var table: some View {
        VStack(alignment: .leading, spacing: 4) {
            grid
            HStack(spacing: 4) {
                Text("median").font(.caption2).foregroundStyle(.secondary)
                Text("over slowest 10%").font(.caption2).foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    /// The stages, with Lead before Landing while the chart shows it.
    private var tableStages: [(String, String)] {
        FlowReading.stages.flatMap { $0.0 == "landing" && stage == "lead" ? [("lead", "Lead"), $0] : [$0] }
    }

    /// Past a day, the picked stage's last day has its own column.
    private var showsDay: Bool { range > .d1 }
    var tableWidth: CGFloat { 416 + (stage == "lead" ? 46 : 0) + (showsDay ? 42 : 0) }

    private var grid: some View {
        Grid(alignment: .trailing, horizontalSpacing: 10, verticalSpacing: 6) {
            GridRow {
                Text(range == .d182 ? TimeRange.d90.label : range.label).gridColumnAlignment(.leading)
                ForEach(tableStages, id: \.0) { key, label in
                    Text(label)
                    if showsDay, key == stage { Text("24h") }
                }
                Text("Changes")
            }
            .font(.caption2).foregroundStyle(.tertiary)
            ForEach(flow.rows("landing", from: from, now: to)) { row in  // a slow repo is marked whichever stage the chart shows
                let rows = flow.changes(row.repo, from: from)
                GridRow {
                    HStack(spacing: 5) {
                        Circle().fill(colors[row.repo] ?? .secondary).frame(width: 6, height: 6)
                        ProjectIcon(project: row.repo, initial: true)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(ProjectName.title(row.repo)).font(.caption)
                            if let usual = row.usual {
                                // Named here when no column has the last day's Landing.
                                Text(range == .d1 || range > .d1 && stage == "landing" ? "usually \(FlowReading.duration(usual))" : "24h \(FlowReading.duration(row.day ?? 0)), usually \(FlowReading.duration(usual))")
                                    .font(.caption2).foregroundStyle(Theme.amber)
                            }
                        }
                        .lineLimit(1)
                    }
                    .gridColumnAlignment(.leading)
                    ForEach(tableStages, id: \.0) { key, _ in
                        cell(FlowReading.stats(FlowReading.values(rows, key)), slow: key == "landing" && range == .d1 && row.usual != nil)
                        if showsDay, key == stage {
                            let landing = stage == "landing"
                            let day = landing ? row.day : flow.stats(stage, repo: row.repo, from: to - 86_400)?.median
                            Text(day.map(FlowReading.duration) ?? "–").font(.caption)
                                .foregroundStyle(landing && row.usual != nil ? Theme.amber : .primary)
                        }
                    }
                    Text(Format.short(row.changes)).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func cell(_ s: FlowReading.Stats?, slow: Bool) -> some View {
        if let s {
            VStack(alignment: .trailing, spacing: 0) {
                Text(FlowReading.duration(s.median)).font(.caption).foregroundStyle(slow ? Theme.amber : .primary)
                Text(FlowReading.duration(s.p90)).font(.caption2).foregroundStyle(.tertiary)
            }
            .tip("\(s.n) changes")
        } else {
            Text("–").font(.caption).foregroundStyle(.tertiary)
        }
    }

    private struct Dot: Identifiable {
        var repo: String
        var at: Date
        var minutes: Double
        var id: String { "\(repo)-\(at.timeIntervalSince1970)-\(minutes)" }
    }

    private struct TrendPoint: Identifiable {
        var at: Date
        var minutes: Double
        /// A run of points with data: the line breaks where a window has too few changes, rather than drawing across it.
        var run: Int
        var id: Date { at }
    }

    /// Every change, every nth past 1,500 so 90 days of changes still draws quickly.
    private var dots: [Dot] {
        let i = FlowReading.column[stage] ?? 3
        let all = flow.shownRepos.flatMap { name in
            flow.changes(name, from: from).compactMap { row -> Dot? in
                guard let t = row[0], let m = row.count > i ? row[i] : nil, m > 0 else { return nil }
                return Dot(repo: name, at: Date(timeIntervalSince1970: t), minutes: m)
            }
        }
        let step = max(1, Int((Double(all.count) / 1500).rounded(.up)))
        return step == 1 ? all : all.enumerated().compactMap { $0.offset % step == 0 ? $0.element : nil }
    }

    private var trend: [(at: Double, stats: FlowReading.Stats?)] {
        flow.trend(stage, from: from, to: to, window: window, count: 48)
    }

    private func points(_ trend: [(at: Double, stats: FlowReading.Stats?)], _ value: (FlowReading.Stats) -> Double) -> [TrendPoint] {
        var run = 0
        let points = trend.compactMap { p -> TrendPoint? in
            guard let s = p.stats else { run += 1; return nil }
            return TrendPoint(at: Date(timeIntervalSince1970: p.at), minutes: max(value(s), FlowReading.floor), run: run)
        }
        // A run of one draws no line, so its time would only stretch the scale: one October window took 90d's to 36h.
        return Dictionary(grouping: points, by: \.run).values.filter { $0.count > 1 }.flatMap { $0 }.sorted { $0.at < $1.at }
    }

    private static let lineStroke = StrokeStyle(lineWidth: 1.75)
    private static let ruleStroke = StrokeStyle(lineWidth: 0.75, dash: [1, 2])

    /// The stroke each value in the caption is drawn with on the chart, as its key.
    private static func swatch(_ stroke: StrokeStyle, _ color: Color) -> some View {
        Path { p in p.move(to: CGPoint(x: 0, y: 3)); p.addLine(to: CGPoint(x: 10, y: 3)) }
            .stroke(color, style: stroke).frame(width: 10, height: 6)
    }

    /// The color of a line, and of its number in the caption, at `ratio` times the usual: green to 0.75, amber from 1.25, red from 2.5, blended between.
    /// The line takes the graph's colors (`mark`) and the number a word's.
    private static func shade(_ ratio: Double, mark: Bool = false) -> Color {
        func blend(_ a: Color, _ b: Color, _ from: Double, _ to: Double) -> Color {
            a.mix(with: b, by: min(1, max(0, log(ratio / from) / log(to / from))))
        }
        let green = mark ? Theme.greenMark : Theme.green, amber = mark ? Theme.amberMark : Theme.amber, red = mark ? Theme.redMark : Theme.red
        return ratio < 1.25 ? blend(green, amber, 0.75, 1.25) : blend(amber, red, 1.6, FlowReading.farSlower)
    }

    /// `shade` up a chart whose log scale is `range`.
    private static func speed(_ range: ClosedRange<Double>, usual: Double) -> LinearGradient {
        let span = log(range.upperBound / range.lowerBound)
        let turns = [0.75, 1.25, 1.6, FlowReading.farSlower].map { $0 * usual }.filter { range.contains($0) }
        return LinearGradient(stops: ([range.lowerBound] + turns + [range.upperBound]).map {
            .init(color: shade($0 / usual, mark: true), location: log($0 / range.lowerBound) / span)
        }, startPoint: .bottom, endPoint: .top)
    }

    private var chart: some View {
        let trend = self.trend
        let usual = flow.stats(stage, from: from)
        let latest = trend.last?.stats
        let slowest = points(trend, \.p90), median = points(trend, \.median)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    if usual != nil { Text("last \(FlowReading.duration(window / 60))").foregroundStyle(.smallLabel) }
                    if let latest {
                        Self.swatch(Self.lineStroke, usual.map { Self.shade(FlowReading.ratio(latest.median, $0.median), mark: true) } ?? .secondary)
                        Text(FlowReading.duration(latest.median)).fontWeight(.semibold)
                            .foregroundStyle(usual.map { Self.shade(FlowReading.ratio(latest.median, $0.median)) } ?? .secondary)
                        Self.swatch(Self.lineStroke, usual.map { Self.shade(FlowReading.ratio(latest.p90, $0.p90), mark: true) } ?? .secondary).padding(.leading, 3)
                        Text("p90 \(FlowReading.duration(latest.p90))")
                            .foregroundStyle(usual.map { Self.shade(FlowReading.ratio(latest.p90, $0.p90)) } ?? .secondary)
                    } else if usual != nil {
                        Text("too few changes").foregroundStyle(.smallLabel)
                    }
                    if let usual {
                        Self.swatch(Self.ruleStroke, .secondary).padding(.leading, 3)
                        Text("\(range == .d182 ? TimeRange.d90.label : range.label) \(FlowReading.duration(usual.median))")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption2).monospacedDigit()
                Spacer()
                ForEach(FlowReading.charted, id: \.0) { key, label in
                    Button { stage = key } label: {
                        Text(label).font(.caption.weight(stage == key ? .semibold : .regular))
                            .foregroundStyle(stage == key ? Color.primary : Theme.unpicked)
                    }
                    .buttonStyle(.plain)
                }
            }
            if usual == nil {
                // Changes can land with no lead time, so only an empty range says nothing did.
                title(flow.changes(from: from).isEmpty ? "Nothing landed" : "No \(stage) times recorded")
            } else if FlowReading.sparse(trend) || median.isEmpty {
                // Too few changes for the lines: one chart of every change, as tall as the two.
                changesChart(usual).padding(.top, 6).frame(height: 224)
            } else {
                title("Slowest 10%").padding(.top, 4)
                lineChart(slowest, usual?.p90).chartXAxis(.hidden).frame(height: 84)
                title("Median").padding(.top, 4)
                lineChart(median, usual?.median)
                    .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) { v in xMark(v) } }.frame(height: 98)
            }
        }
    }

    private func title(_ text: String) -> some View {
        Text(text).font(.caption2).foregroundStyle(.tertiary)
    }

    /// One line on a scale fitted to it, colored by how it compares with `usual`.
    private func lineChart(_ line: [TrendPoint], _ usual: Double?) -> some View {
        let usual = usual.map { max($0, FlowReading.floor) }
        let scale = FlowReading.fitted(line.map(\.minutes) + (usual.map { [$0] } ?? []))
        let speed = Self.speed(scale.range, usual: usual ?? scale.range.upperBound)
        return Chart {
            if let usual {
                RuleMark(y: .value("Usual", usual)).foregroundStyle(Color.secondary).lineStyle(Self.ruleStroke)
            }
            ForEach(line) { p in
                AreaMark(x: .value("Landed", p.at), yStart: .value("Low", scale.range.lowerBound), yEnd: .value("Minutes", p.minutes),
                         series: .value("Run", "area \(p.run)"))
                    .foregroundStyle(speed.opacity(0.22)).interpolationMethod(.monotone).alignsMarkStylesWithPlotArea()
                LineMark(x: .value("Landed", p.at), y: .value("Minutes", p.minutes), series: .value("Run", "line \(p.run)"))
                    .foregroundStyle(speed).interpolationMethod(.monotone).lineStyle(Self.lineStroke).alignsMarkStylesWithPlotArea()
            }
        }
        .chartLegend(.hidden)
        .modifier(scales(scale))
    }

    /// Every change as a dot in its repo's color, up to the slowest 10%. The quickest tenth and the slower ones sit on the edges.
    private func changesChart(_ usual: FlowReading.Stats?) -> some View {
        let dots = self.dots, times = dots.map(\.minutes).sorted()
        let scale = FlowReading.fitted((times.isEmpty ? [] : [times[times.count / 10]]) + (usual.map { [$0.median, $0.p90] } ?? []))
        return Chart {
            ForEach(dots) { d in
                PointMark(x: .value("Landed", d.at), y: .value("Minutes", min(max(d.minutes, scale.range.lowerBound), scale.range.upperBound)))
                    .foregroundStyle(by: .value("Repo", d.repo))
                    .opacity(dots.count > 200 ? 0.3 : 0.55)
                    .symbolSize(dots.count > 200 ? 5 : 9)
            }
            if let usual {
                RuleMark(y: .value("Usual", max(usual.median, FlowReading.floor))).foregroundStyle(Color.secondary).lineStyle(Self.ruleStroke)
            }
        }
        .chartForegroundStyleScale(domain: flow.shownRepos, range: flow.shownRepos.map { colors[$0] ?? .secondary })
        .chartLegend(.hidden)
        .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) { v in xMark(v) } }
        .modifier(scales(scale))
    }

    /// Both charts' time axis, and minutes on `scale`, so their plots line up.
    private func scales(_ scale: (range: ClosedRange<Double>, ticks: [Double])) -> Scales {
        Scales(from: Date(timeIntervalSince1970: from), to: now, range: scale.range, ticks: scale.ticks, end: range <= .d1 ? 30 : 18)
    }

    private struct Scales: ViewModifier {
        var from: Date
        var to: Date
        var range: ClosedRange<Double>
        var ticks: [Double]
        var end: CGFloat

        func body(content: Content) -> some View {
            content
                .chartXScale(domain: from...to, range: .plotDimension(startPadding: 4, endPadding: end))
                .chartYScale(domain: range, type: .log)
                .chartYAxis {
                    AxisMarks(position: .leading, values: ticks) { v in
                        AxisGridLine().foregroundStyle(Theme.track)
                        AxisValueLabel {
                            Text(FlowReading.duration(v.as(Double.self) ?? 0)).font(.caption2).frame(width: 26, alignment: .trailing)
                        }
                    }
                }
        }
    }

    @AxisMarkBuilder private func xMark(_ v: AxisValue) -> some AxisMark {
        AxisValueLabel {
            // A label this close to the right edge would run past it.
            if let d = v.as(Date.self), d.timeIntervalSince1970 <= to - (to - from) * 0.06 {
                Text(d, format: range <= .d1 ? .dateTime.hour().minute() : .dateTime.month(.abbreviated).day()).font(.caption2)
            }
        }
    }
}
