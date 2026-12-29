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

    /// The top of a scale from 0 that holds `minutes`: a round time whose half, the middle label, is round too.
    static func top(_ minutes: Double) -> Double {
        let day = 1440.0
        return [2, 4, 10, 20, 30, 60, 120, 240, 480, 720, day, 2 * day, 4 * day, 10 * day, 20 * day, 40 * day, 100 * day].first { $0 >= minutes }
            ?? (minutes / (200 * day)).rounded(.up) * 200 * day
    }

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
/// stage (Landing or Lead) over the range in two charts, each on its own scale from 0 so a doubling is twice as high
///: every repo's slowest 10%, over its median with a faint dot per change, colored by repo. Both look
/// back over a trailing window a twelfth of the range, and a rule at the range's median says whether changes land faster or
/// slower now than usual.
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
                                Text(label).foregroundStyle(.tertiary)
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

    /// Each change up to `top`, every nth past 1,500 so 90 days of changes still draws quickly. `pinned` puts a slower one on
    /// the top edge.
    private func dots(under top: Double, pinned: Bool) -> [Dot] {
        let i = FlowReading.column[stage] ?? 3
        let all = flow.shownRepos.flatMap { name in
            flow.changes(name, from: from).compactMap { row -> Dot? in
                guard let t = row[0], let m = row.count > i ? row[i] : nil, m > 0, pinned || m <= top else { return nil }
                return Dot(repo: name, at: Date(timeIntervalSince1970: t), minutes: min(m, top))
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
        return trend.compactMap { p in
            guard let s = p.stats else { run += 1; return nil }
            return TrendPoint(at: Date(timeIntervalSince1970: p.at), minutes: value(s), run: run)
        }
    }

    private static let medianStroke = StrokeStyle(lineWidth: 1.75)
    private static let p90Stroke = StrokeStyle(lineWidth: 1.25)
    private static let ruleStroke = StrokeStyle(lineWidth: 0.75, dash: [1, 2])

    /// The stroke each value in the caption is drawn with on the chart, as its key.
    private static func swatch(_ stroke: StrokeStyle, _ color: Color) -> some View {
        Path { p in p.move(to: CGPoint(x: 0, y: 3)); p.addLine(to: CGPoint(x: 10, y: 3)) }
            .stroke(color, style: stroke).frame(width: 10, height: 6)
    }

    /// Green when the last window's median is under the range's by more than a tenth, amber when over.
    private func tone(_ now: Double, _ usual: Double) -> Color {
        now < usual * 0.9 ? Theme.green : now > usual * 1.1 ? Theme.amber : .secondary
    }

    private var chart: some View {
        let trend = self.trend
        let usual = flow.stats(stage, from: from)
        let latest = trend.last?.stats
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Text("last \(FlowReading.duration(window / 60))").foregroundStyle(.tertiary)
                    if let latest {
                        Self.swatch(Self.medianStroke, .primary)
                        Text(FlowReading.duration(latest.median)).fontWeight(.semibold)
                            .foregroundStyle(usual.map { tone(latest.median, $0.median) } ?? .secondary)
                        Self.swatch(Self.p90Stroke, .secondary).padding(.leading, 3)
                        Text("p90 \(FlowReading.duration(latest.p90))").foregroundStyle(.secondary)
                    } else {
                        Text("too few changes").foregroundStyle(.tertiary)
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
                            .foregroundStyle(stage == key ? Color.primary : Color.secondary.opacity(0.6))
                    }
                    .buttonStyle(.plain)
                }
            }
            if FlowReading.sparse(trend) {
                // Too few changes for the lines: one chart of every change, as tall as the two.
                medianChart(trend, usual, top: FlowReading.top(usual?.p90 ?? 0), pinned: true).frame(height: 198)
            } else {
                title("Slowest 10%")
                slowestChart(trend).frame(height: 52)
                title("Median")
                // The range's own median can be over every window's: a slow batch at its start counts here and in no early window's middle.
                let highest = trend.compactMap(\.stats?.median).max() ?? 0
                medianChart(trend, usual, top: FlowReading.top(max(highest * 1.4, usual?.median ?? 0))).frame(height: 112)
            }
        }
    }

    private func title(_ text: String) -> some View {
        Text(text).font(.caption2).foregroundStyle(.tertiary)
    }

    private func slowestChart(_ trend: [(at: Double, stats: FlowReading.Stats?)]) -> some View {
        let line = points(trend, \.p90)
        let top = FlowReading.top(line.map(\.minutes).max() ?? 0)
        return Chart(line) { p in
            AreaMark(x: .value("Landed", p.at), y: .value("Minutes", p.minutes), series: .value("Run", p.run))
                .foregroundStyle(Color.secondary.opacity(0.18))
                .interpolationMethod(.monotone)
            LineMark(x: .value("Landed", p.at), y: .value("Minutes", p.minutes), series: .value("Run", p.run))
                .foregroundStyle(Color.secondary)
                .interpolationMethod(.monotone)
                .lineStyle(Self.p90Stroke)
        }
        .chartXAxis(.hidden)
        .modifier(scales(top: top))
    }

    /// The median and the changes up to `top`, its scale's end. No slowest-10% chart stands over a `pinned` one, so it keeps
    /// the slower changes on its edge.
    private func medianChart(_ trend: [(at: Double, stats: FlowReading.Stats?)], _ usual: FlowReading.Stats?, top: Double, pinned: Bool = false) -> some View {
        let dots = self.dots(under: top, pinned: pinned)
        return Chart {
            ForEach(dots) { d in
                PointMark(x: .value("Landed", d.at), y: .value("Minutes", d.minutes))
                    .foregroundStyle(by: .value("Repo", d.repo))
                    .opacity(dots.count > 200 ? 0.3 : 0.55)
                    .symbolSize(dots.count > 200 ? 5 : 9)
            }
            if let usual {
                RuleMark(y: .value("Range median", min(usual.median, top)))
                    .foregroundStyle(Color.secondary)
                    .lineStyle(Self.ruleStroke)
            }
            ForEach(points(trend, \.median)) { p in
                LineMark(x: .value("Landed", p.at), y: .value("Minutes", min(p.minutes, top)), series: .value("Run", p.run))
                    .foregroundStyle(Color.primary)
                    .interpolationMethod(.monotone)
                    .lineStyle(Self.medianStroke)
            }
        }
        .chartForegroundStyleScale(domain: flow.shownRepos, range: flow.shownRepos.map { colors[$0] ?? .secondary })
        .chartLegend(.hidden)
        .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) { v in xMark(v) } }
        .modifier(scales(top: top))
    }

    /// Both charts' time axis, and minutes from 0 to `top`, so their plots line up.
    private func scales(top: Double) -> Scales { Scales(from: Date(timeIntervalSince1970: from), to: now, top: top, end: range <= .d1 ? 30 : 18) }

    private struct Scales: ViewModifier {
        var from: Date
        var to: Date
        var top: Double
        var end: CGFloat

        func body(content: Content) -> some View {
            content
                .chartXScale(domain: from...to, range: .plotDimension(startPadding: 4, endPadding: end))
                .chartYScale(domain: 0...top)
                .chartYAxis {
                    AxisMarks(position: .leading, values: [0, top / 2, top]) { v in
                        AxisGridLine().foregroundStyle(Theme.track)
                        AxisValueLabel {
                            let m = v.as(Double.self) ?? 0
                            Text(m == 0 ? "0" : FlowReading.duration(m)).font(.caption2).frame(width: 26, alignment: .trailing)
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
