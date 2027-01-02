import SwiftUI

/// The Quotas history: every account's points since Fleet's first reading and the week ahead, on one time axis with the
/// pace, what the dollars went to, Codex and credits. A window on the Mac (QuotasHistoryWindow), a sheet on the phone.
struct QuotasHistoryPage: View {
    let store: QuotasStore
    /// What each day's dollars went to, which is Pipeline's reading; the app sets where it comes from.
    static var went: @MainActor () -> WentTo? = { nil }

    enum Range: String, CaseIterable {
        case week = "7d", month = "30d", all = "All"
        /// The hours before now that show; nil for every one.
        var past: Double? { switch self { case .week: 7 * 24; case .month: 30 * 24; case .all: nil } }
    }
    @State private var range: Range
    /// Hours scrolled back from the week ahead's end.
    @State private var back = 0.0
    /// The pointer's x, or the last tap's.
    @State private var x: Double?
    /// The hour VoiceOver stepped to, until a pointer or a tap picks another.
    @State private var stepped: Double?
    @Environment(\.dismiss) private var dismiss

    init(store: QuotasStore, range: Range = .all, back: Double = 0, x: Double? = nil) {
        self.store = store
        _range = State(initialValue: range)
        _back = State(initialValue: back)
        _x = State(initialValue: x)
    }

    private static let side = 16.0

    var body: some View {
        GeometryReader { g in
            if let history = store.hourly {
                page(HistoryModel(history: history, went: Self.went(), store: store), width: g.size.width)
            } else {
                Text("No readings kept yet").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        #if !os(macOS)
        // The sheet opens from a popover laid out at the Mac's text size; this is a screen of its own.
        .dynamicTypeSize(.medium)
        .environment(\.popoverWiden, 1).environment(\.popoverScale, 1)
        .presentationDragIndicator(.visible)
        #endif
    }

    private func page(_ m: HistoryModel, width: Double) -> some View {
        let plot = max(1, width - 2 * Self.side), compact = width < 560
        let hours = range.past.map { min($0, m.pastHours) } ?? m.pastHours
        let perHour = plot / (hours + HistoryModel.ahead)
        let most = max(0, m.pastHours - hours)
        let axis = HourAxis(end: HistoryModel.ahead - min(back, most), perHour: perHour, width: plot)
        let at = stepped ?? x.map { min(max(axis.hour($0), axis.start), axis.end) }
        return VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                hero(m, at, compact)
                if compact { picker }
            }
            .padding(.horizontal, Self.side)
            HistoryLanes(model: m, axis: axis, at: at, compact: compact) { way in
                let h = axis.stepped(from: at ?? 0, by: way * (range == .week ? 6 : 24), in: -m.pastHours...HistoryModel.ahead)
                stepped = h.at
                back = min(most, max(0, HistoryModel.ahead - h.end))
            }
                .overlay {
                    SidewaysScroll(back: Binding(get: { back * perHour }, set: { back = $0 / perHour }), most: most * perHour) { p in
                        x = p.map(Double.init)
                        if p != nil { stepped = nil }
                    }
                        // Another range is another width of page, so the phone's scroll starts over at its end.
                        .id(range)
                }
                .padding(.horizontal, Self.side)
                .accessibilityElement(children: .contain)
        }
        .padding(.top, 14).padding(.bottom, 10)
        .onChange(of: range) { back = 0; x = nil; stepped = nil }
    }

    private var picker: some View {
        Picker("Range", selection: $range) { ForEach(Range.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
            .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
    }

    private func hero(_ m: HistoryModel, _ at: Double?, _ compact: Bool) -> some View {
        let r = m.reading(at)
        return VStack(alignment: .leading, spacing: 2) {
            HeroLine(value: r.percent.map { "\($0)%" } ?? "–", label: r.label) {
                if compact {
                    #if !os(macOS)
                    Button("Done") { dismiss() }
                    #endif
                } else {
                    picker
                }
            }
            // Always two lines on the phone, so moving a finger along the chart never moves the chart.
            Text(r.line).font(.callout).foregroundStyle(.secondary).monospacedDigit().lineLimit(compact ? 2 : 1, reservesSpace: true)
        }
    }
}

/// What the page draws, in hours from now.
struct HistoryModel {
    static let ahead = Double(Runway.hours)

    var history: QuotasHistory
    var went: WentTo?
    var now: Date
    var left: Double
    var subs: Int
    var forecast: [Runway.Point]
    var usesCredits: Bool

    @MainActor
    init(history: QuotasHistory, went: WentTo?, store: QuotasStore) {
        self.history = history
        self.went = went
        now = store.updatedAt ?? .now
        subs = store.fleet.subs.count
        left = store.fleet.subs.reduce(0) { $0 + $1.left }
        let minutes = UserDefaults.standard.object(forKey: "runwayMinutes") as? Int ?? TimeRange.d1.minutes
        forecast = subs == 0 ? [] : Runway.project(subs: store.fleet.subs, rates: store.runwayRates(minutes: minutes, now: now), extraSubs: 0, now: now).points
        usesCredits = !history.balance.isEmpty || history.api?.isEmpty == false
    }

    var pastHours: Double { max(24, now.timeIntervalSince(history.from) / 3600) }
    func hour(_ t: Date) -> Double { t.timeIntervalSince(now) / 3600 }
    func date(_ h: Double) -> Date { now.addingTimeInterval(h * 3600) }
    func cost(_ h: Double) -> Double { Offer.cost(date(h)) }

    struct Reading: Equatable { var percent: Int?; var label: String; var line: String }

    /// The page's header for the hour `at`, or for now.
    func reading(_ at: Double?) -> Reading {
        let h = at ?? 0, t = date(h)
        var points: Double?, n = subs, label = "left now"
        if let at, at > 0.5 {
            points = forecast.first { $0.hour == Int(at.rounded()) }?.left
            label = "forecast \(Self.when(t))"
        } else if let at, at < -0.5 {
            let i = history.column(t)
            if history.left.indices.contains(i) { points = history.left[i]; n = history.accounts[i] ?? 0 }
            label = "left \(Self.when(t))"
        } else {
            points = subs > 0 ? left : nil
        }
        guard let points, n > 0 else { return Reading(percent: nil, label: Self.when(t), line: "No reading then") }
        var line = "\(Self.number(points)) of \((n * 100).formatted()) points · \(n) account\(n == 1 ? "" : "s")"
        if cost(h) != 1 { line += " · worth \(Self.number(points / cost(h))) at 1×" }
        return Reading(percent: Int((points / Double(n)).rounded()), label: label, line: line)
    }

    private static func number(_ v: Double) -> String { Int(v.rounded()).formatted() }
    static func when(_ t: Date) -> String { "\(Format.weekday(t)) \(Format.day(t)), \(Format.time(t))" }

    /// The local days from the history's first to today's, each with where it starts, in hours from now.
    var days: [(key: String, from: Double, to: Double)] {
        let cal = Calendar.current
        var d = cal.startOfDay(for: history.from), out: [(String, Double, Double)] = []
        while d <= now, let next = cal.date(byAdding: .day, value: 1, to: d) {
            out.append((Archive.dayName(d), hour(d), hour(next)))
            d = next
        }
        return out
    }
}

/// The lanes, one under another on one axis. The picture is one Canvas; the words over it are views.
struct HistoryLanes: View {
    var model: HistoryModel
    var axis: HourAxis
    /// The hour under the pointer.
    var at: Double?
    var compact: Bool
    /// Moves the hour under the pointer a step later (1) or earlier (-1), for VoiceOver.
    var step: (Double) -> Void

    enum Lane: CaseIterable { case left, pace, went, codex, credits }

    /// Who gets how much of the height.
    private static func share(_ l: Lane) -> Double { switch l { case .left: 3.2; case .pace: 1.1; case .went: 2; case .codex, .credits: 1 } }
    private static let title = 18.0, gap = 12.0, foot = 16.0

    private var lanes: [Lane] {
        Lane.allCases.filter { l in
            switch l {
            case .left, .pace: true
            case .went: model.went?.days?.isEmpty == false || model.went?.error != nil
            case .codex: !model.history.codex.isEmpty
            case .credits: model.usesCredits
            }
        }
    }
    /// The colors under a lane's title take a row, or two on the phone.
    private func head(_ l: Lane) -> Double { l == .went ? Self.title + (compact ? 48 : 18) : Self.title }

    /// Each lane's plot, below its words.
    private func frames(_ size: CGSize) -> [(Lane, CGRect)] {
        let lanes = lanes, words = lanes.reduce(0) { $0 + head($1) } + Double(lanes.count - 1) * Self.gap + Self.foot
        let unit = max(8, (size.height - words) / lanes.reduce(0) { $0 + Self.share($1) })
        var y = 0.0
        return lanes.map { l in
            let r = CGRect(x: 0, y: y + head(l), width: size.width, height: unit * Self.share(l))
            y = r.maxY + Self.gap
            return (l, r)
        }
    }

    var body: some View {
        GeometryReader { g in
            let frames = frames(g.size)
            ZStack(alignment: .topLeading) {
                Canvas { c, size in
                    background(c, size, frames)
                    for (l, r) in frames { draw(l, c, r) }
                    if let at {
                        let x = axis.x(at)
                        for (_, r) in frames {
                            c.stroke(Path { $0.move(to: CGPoint(x: x, y: r.minY)); $0.addLine(to: CGPoint(x: x, y: r.maxY)) }, with: .color(.primary.opacity(0.7)), lineWidth: 1)
                        }
                    }
                }
                .accessibilityElement()
                .accessibilityLabel("Quota history")
                .accessibilityValue(said)
                .accessibilityAdjustableAction { way in step(way == .increment ? 1 : -1) }
                ForEach(frames, id: \.0) { l, r in
                    words(l).frame(width: r.width, height: head(l) - 2, alignment: .topLeading).offset(y: r.minY - head(l))
                }
            }
        }
        .clipped()
    }

    // MARK: words

    @ViewBuilder
    private func words(_ l: Lane) -> some View {
        switch l {
        case .left: row("Claude points left", compact ? "" : "line on top: every account full", nil)
        case .pace: row("Pace", compact ? "" : "dashed: what the accounts sustain", paceWords)
        case .went:
            VStack(alignment: .leading, spacing: 3) {
                row("What it went to", compact ? "" : "API-price dollars a day", wentTotal)
                WentLegend(sums: wentShown, compact: compact)
            }
        case .codex: row("Codex left", compact ? "" : "dot: reset early", codexWords)
        case .credits: row("Credits", compact ? "" : "Codex balance, Claude API a day", creditWords)
        }
    }

    private func row(_ title: String, _ note: String, _ value: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).fontWeight(.semibold)
            Text(note).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            if let value { Text(value).monospacedDigit() }
        }
        .font(.caption).lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    /// Everything the lanes read at the hour, or now. The dollars' split is the legend's, which reads itself.
    private var said: String {
        let r = model.reading(at)
        let lanes = [paceWords.map { "Pace \($0)" }, codexWords.map { "Codex \($0)" }, wentTotal.map { "Spent \($0)" }, creditWords]
        return ([r.percent.map { "\($0)% \(r.label)" } ?? r.label, r.line] + lanes.compactMap(\.self)).joined(separator: ", ")
    }

    private var paceWords: String? {
        guard let at else { return nil }
        guard at < 0, let bar = bars.first(where: { at >= $0.from && at < $0.to }) else { return nil }
        return Format.vsPace(bar.pace)
    }

    private var codexWords: String? {
        guard let c = model.history.codex.first else { return nil }
        guard let at else { return c.left.last.flatMap { $0 }.map { "\(Int($0.rounded()))% now" } }
        let i = model.history.column(model.date(at))
        return c.left.indices.contains(i) ? c.left[i].map { "\(Int($0.rounded()))%" } ?? "no reading" : nil
    }

    private var creditWords: String? {
        var out: [String] = []
        let t = model.date(min(at ?? 0, 0))
        if at.map({ $0 <= 0 }) ?? true, let b = model.history.balance.last(where: { $0.at <= t }) { out.append("\(Format.short(b.left)) Codex credits") }
        if let at, at <= 0, let usd = model.history.api?[Archive.dayName(t)] { out.append("\(Format.money(usd)) Claude API") }
        return out.isEmpty ? nil : out.joined(separator: " · ")
    }

    // MARK: went

    /// The day under the pointer, or nil.
    private var day: String? { at.flatMap { $0 <= 0 ? Archive.dayName(model.date($0)) : nil } }

    /// The hovered day's dollars, or the sum of the days showing.
    private var wentShown: [String: Double]? {
        guard let went = model.went else { return nil }
        if let day { return went.day(day) }
        var sum: [String: Double] = [:]
        for d in model.days where d.to > axis.start && d.from < axis.end {
            for (k, v) in went.day(d.key) ?? [:] { sum[k, default: 0] += v }
        }
        return sum
    }

    private var wentTotal: String? {
        if model.went?.days == nil, model.went?.error != nil { return "not read" }
        guard let shown = wentShown else { return day.map { "\(RangeText.day($0)) · not known" } }
        let total = WentPart.all.reduce(0) { $0 + (shown[$1.key] ?? 0) }
        guard total > 0 else { return nil }
        // Some of Codex isn't read for these days, so their dollars are at least this much.
        let short = day.map { model.went?.short?.contains($0) == true } ?? false
        return [day.map(RangeText.day), (short ? "≥" : "") + Format.money(total)].compactMap(\.self).joined(separator: " · ")
    }

    // MARK: picture

    private func shows(_ h: Double, _ to: Double? = nil) -> Bool { (to ?? h) >= axis.start - 1 && h <= axis.end + 1 }

    private static func offerText(_ s: Offer.Span) -> String { "\(Int((1 / s.cost).rounded()))× usage" }

    private func background(_ c: GraphicsContext, _ size: CGSize, _ frames: [(Lane, CGRect)]) {
        guard !frames.isEmpty else { return }
        // Lane by lane, so the band never runs behind the words between them.
        for s in Offer.spans {
            for (l, r) in frames {
                OfferBand.draw(c, axis: axis, from: model.hour(s.start), to: model.hour(s.end), top: r.minY, bottom: r.maxY,
                               text: l == .left ? Self.offerText(s) : "")
            }
        }
        // A line each local midnight, as many labels as fit.
        let cal = Calendar.current, dayWidth = axis.perHour * 24
        let every = [1, 2, 4, 7, 14, 28].first { Double($0) * dayWidth >= 44 } ?? 56
        guard var d = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: model.date(axis.start))) else { return }
        while model.hour(d) < axis.end {
            let x = axis.x(model.hour(d)), n = Int((d.timeIntervalSince1970 + Double(cal.timeZone.secondsFromGMT(for: d))) / 86_400)
            let labeled = n.isMultiple(of: every)
            if labeled || dayWidth >= 12 {
                for (_, r) in frames {
                    c.stroke(Path { $0.move(to: CGPoint(x: x, y: r.minY)); $0.addLine(to: CGPoint(x: x, y: r.maxY)) },
                             with: .color(.secondary.opacity(0.18)), lineWidth: 0.5)
                }
            }
            if labeled, x < size.width - 36 {
                c.draw(Text(Format.day(d)).font(.caption2).foregroundStyle(.secondary), at: CGPoint(x: x + 3, y: size.height), anchor: .bottomLeading)
            }
            d = cal.date(byAdding: .day, value: 1, to: d) ?? .distantFuture
        }
        let x = axis.x(0)
        for (_, r) in frames {
            c.stroke(Path { $0.move(to: CGPoint(x: 0, y: r.maxY)); $0.addLine(to: CGPoint(x: r.width, y: r.maxY)) }, with: .color(.secondary.opacity(0.4)), lineWidth: 0.5)
            c.stroke(Path { $0.move(to: CGPoint(x: x, y: r.minY)); $0.addLine(to: CGPoint(x: x, y: r.maxY)) }, with: .color(.secondary.opacity(0.6)), lineWidth: 1)
        }
    }

    private func draw(_ l: Lane, _ c: GraphicsContext, _ r: CGRect) {
        switch l {
        case .left: drawLeft(c, r)
        case .pace: drawPace(c, r)
        case .went: drawWent(c, r)
        case .codex: drawCodex(c, r)
        case .credits: drawCredits(c, r)
        }
    }

    private func scale(_ r: CGRect, _ top: Double) -> (Double) -> Double { { v in r.maxY - max(0, min(v / max(top, 0.001), 1)) * r.height } }

    /// Runs of neighboring columns with a value, so a gap stays open.
    private func runs(_ value: (Int) -> Double?) -> [[WorthLine.Point]] {
        var out: [[WorthLine.Point]] = [], last = -2
        for i in model.history.left.indices {
            let h = min(0, model.hour(model.history.date(i)))
            guard shows(h), let v = value(i) else { continue }
            if i == last + 1 { out[out.count - 1].append(.init(h: h, points: v)) } else { out.append([.init(h: h, points: v)]) }
            last = i
        }
        return out
    }

    private func area(_ line: Path, _ points: [WorthLine.Point], _ r: CGRect) -> Path {
        guard let a = points.first, let b = points.last else { return Path() }
        var p = line
        p.addLine(to: CGPoint(x: axis.x(b.h), y: r.maxY)); p.addLine(to: CGPoint(x: axis.x(a.h), y: r.maxY)); p.closeSubpath()
        return p
    }

    /// The most every account ever held, at its worth, so the scale is the same at every range and place.
    private var leftTop: Double {
        let h = model.history
        let past = h.accounts.indices.map { i in QuotasHistory.worth(Double((h.accounts[i] ?? 0) * 100), at: h.date(i)) }.max() ?? 0
        return max(past, Double(model.subs * 100) / model.cost(0), 100) * 1.1
    }

    private func drawLeft(_ c: GraphicsContext, _ r: CGRect) {
        let h = model.history, y = scale(r, leftTop)
        func small(_ s: String, _ color: Color = .secondary, _ p: CGPoint, _ anchor: UnitPoint = .bottomLeading) {
            c.draw(Text(s).font(.caption2.weight(.semibold)).foregroundStyle(color), at: p, anchor: anchor)
        }
        for points in runs({ h.left[$0] }) {
            let p = WorthLine.at(points, zero: model.now), line = WorthLine.path(p, axis: axis, y: y)
            c.fill(area(line, p, r), with: .color(Theme.claude.opacity(0.25)))
            c.stroke(line, with: .color(Theme.claude), style: StrokeStyle(lineWidth: 2, lineJoin: .round))
        }
        // Every account full: a step up with each new account, twice as high while a point costs half.
        for points in runs({ h.accounts[$0].map { Double($0 * 100) } }) { capacity(c, points, y) }
        let next = [WorthLine.Point(h: 0, points: Double(model.subs * 100)), .init(h: HistoryModel.ahead, points: Double(model.subs * 100))]
        capacity(c, next, y)
        let ahead = WorthLine.at(model.forecast.map { .init(h: Double($0.hour), points: $0.left) }, zero: model.now)
        c.stroke(WorthLine.path(ahead, axis: axis, y: y), with: .color(.primary), style: StrokeStyle(lineWidth: 2, lineJoin: .round, dash: [5, 4]))
        func width(_ s: String) -> Double { c.resolve(Text(s).font(.caption2.weight(.semibold))).measure(in: CGSize(width: 400, height: 40)).width }
        // What the accounts held, at the left edge and from now on.
        var taken = axis.left
        func reading(from x: Double) -> Int? { h.accounts.indices.first { axis.x(model.hour(h.date($0))) >= x && h.accounts[$0] != nil } }
        if let first = reading(from: axis.left), axis.x(0) > 160 {
            var x = max(2, axis.x(model.hour(h.date(first))))
            // After the label of an offer already running there.
            for s in Offer.spans where axis.x(model.hour(s.start)) <= x && axis.x(model.hour(s.end)) > x {
                let from = max(axis.left, axis.x(model.hour(s.start))), text = width(Self.offerText(s))
                if OfferBand.fits(text, in: min(axis.left + axis.width, axis.x(model.hour(s.end))) - from) { x = max(x, from + 5 + text + 6) }
            }
            // What they held where the words stand.
            let i = reading(from: x) ?? first, v = QuotasHistory.worth(Double((h.accounts[i] ?? 0) * 100), at: h.date(i))
            // Above every step the words reach.
            let over = h.accounts.indices.filter { (x...x + 48).contains(axis.x(model.hour(h.date($0)))) }
                .map { QuotasHistory.worth(Double((h.accounts[$0] ?? 0) * 100), at: h.date($0)) }.max() ?? v
            // Where an offer doubles the line under the words, they'd name the wrong one.
            if over < v * 1.5 {
                let words = "\(Format.count(v)) pts"
                small(words, .primary, CGPoint(x: x, y: y(max(v, over)) - 3))
                taken = x + width(words) + 6
            }
        }
        if model.subs > 0, axis.end > 40 {
            let v = Double(model.subs * 100) / model.cost(1)
            // At the far end, clear of the offer's own label, before the drop where it runs out.
            let offer = Offer.spans.first { $0.start <= model.now && $0.end > model.now }
            let x = min(offer.map { axis.x(model.hour($0.end)) } ?? .infinity, axis.left + axis.width) - 4
            let words = "\(Format.count(v)) pts"
            // A band too narrow for both keeps its own; the header has the points.
            let clear = offer.map { s in
                let from = max(axis.left, axis.x(model.hour(s.start))), text = width(Self.offerText(s))
                return OfferBand.fits(text, in: x + 4 - from) ? from + 5 + text + 6 : from
            } ?? axis.left
            if x - width(words) >= max(clear, taken) { small(words, .primary, CGPoint(x: x, y: y(v) - 3), .bottomTrailing) }
        }
        // Points that expired at a weekly reset, those close together under one number.
        var lost: [(x: Double, end: Double, sum: Double)] = []
        for e in h.events where e.kind == .weekly && shows(model.hour(e.at)) {
            let x = axis.x(model.hour(e.at))
            c.stroke(Path { $0.move(to: CGPoint(x: x, y: r.maxY)); $0.addLine(to: CGPoint(x: x, y: r.maxY - 5)) }, with: .color(.secondary), lineWidth: 1)
            guard e.points >= 10 else { continue }
            let top = min(y(QuotasHistory.worth(e.points, at: e.at)), r.maxY - 7)
            c.fill(BarShape().path(in: CGRect(x: x - 2, y: top, width: 4, height: r.maxY - top)), with: .color(Theme.redMark))
            if let last = lost.last, x - last.end < 34 { lost[lost.count - 1].end = x; lost[lost.count - 1].sum += e.points } else { lost.append((x, x, e.points)) }
        }
        for l in lost { small("\u{2212}\(Format.count(l.sum))", Theme.red, CGPoint(x: l.end + 4, y: r.maxY - 1)) }
        for m in RunwayLines.marks(h.events.filter { $0.kind == .free }.map(\.at), apart: max(14, 26 / axis.perHour), now: model.now) where shows(m.h) {
            let i = min(h.count - 1, h.column(model.date(m.h)) + 1)
            guard h.left.indices.contains(i), let v = h.left[i] else { continue }
            FreeMark.draw(c, at: CGPoint(x: axis.x(m.h), y: y(QuotasHistory.worth(v, at: model.date(m.h)))), count: m.count, floor: r.minY + 8, axis: axis,
                          edges: Offer.spans.flatMap { [$0.start, $0.end] }.map { axis.x(model.hour($0)) })
        }
        for m in RunwayLines.marks(h.events.filter { $0.kind == .added }.map(\.at), apart: max(40, 22 / axis.perHour), now: model.now) where shows(m.h) {
            let i = min(h.count - 1, h.column(model.date(m.h)) + 2)
            guard h.accounts.indices.contains(i), let n = h.accounts[i] else { continue }
            let line = y(QuotasHistory.worth(Double(n * 100), at: model.date(m.h)))
            // Under the line where the offer's label is over it.
            let high = line < r.minY + 26
            small("+\(m.count)", .primary, CGPoint(x: axis.x(m.h) + (high ? 3 : -2), y: line + (high ? 3 : -3)), high ? .topLeading : .bottomTrailing)
        }
    }

    private func capacity(_ c: GraphicsContext, _ points: [WorthLine.Point], _ y: @escaping (Double) -> Double) {
        var steps: [WorthLine.Point] = []
        for p in points {
            if let last = steps.last, last.points != p.points { steps.append(.init(h: p.h, points: last.points)) }
            steps.append(p)
        }
        c.stroke(WorthLine.path(WorthLine.at(steps, zero: model.now), axis: axis, y: y), with: .color(.primary.opacity(0.6)), lineWidth: 1.2)
    }

    /// The pace in bars wide enough to see: 3 hours, 6 or a day, on the clock's own hours.
    private var bars: [(from: Double, to: Double, pace: Double)] {
        let step = [3, 6].first { Double($0) * axis.perHour >= 4.5 } ?? 24, h = model.history
        let zone = TimeZone.current.secondsFromGMT(for: model.now) / 3600
        var i = -(((h.start + zone) % step) + step) % step, out: [(Double, Double, Double)] = []
        while i < h.count {
            let r = (i..<i + step).clamped(to: 0..<h.count)
            let from = model.hour(h.date(i)) - 1, to = from + Double(step)
            if shows(from, to), r.filter({ h.accounts[$0] != nil }).count * 5 >= step * 2, let pace = h.pace(over: r) { out.append((from, min(to, 0), pace)) }
            i += step
        }
        return out
    }

    private func drawPace(_ c: GraphicsContext, _ r: CGRect) {
        let y = scale(r, 4)
        for b in bars {
            let x = axis.x(b.from), top = y(b.pace)
            c.fill(BarShape().path(in: CGRect(x: x + 0.5, y: top, width: max(1, axis.x(b.to) - x - 1), height: max(0.5, r.maxY - top))),
                   with: .color(BurnRow.heat(b.pace, mark: true)))
        }
        c.stroke(Path { $0.move(to: CGPoint(x: 0, y: y(1))); $0.addLine(to: CGPoint(x: axis.x(0), y: y(1))) }, with: .color(.primary.opacity(0.7)),
                 style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
    }

    private func drawWent(_ c: GraphicsContext, _ r: CGRect) {
        guard let went = model.went else { return }
        let days = model.days
        let y = scale(r, days.map { d in WentPart.all.reduce(0) { $0 + (went.day(d.key)?[$1.key] ?? 0) } }.max() ?? 1)
        for d in days where shows(d.from, d.to) {
            let x = axis.x(d.from), w = max(1, axis.x(min(d.to, 0)) - x - (axis.perHour * 24 > 6 ? 1.5 : 0.5))
            guard let parts = went.day(d.key) else {
                // A day the ledger doesn't hold whole: not a day at $0.
                if went.days?[d.key] != nil { c.draw(Text("?").font(.caption2).foregroundStyle(.secondary), at: CGPoint(x: x + w / 2, y: r.maxY - 1), anchor: .bottom) }
                continue
            }
            let spent = WentPart.all.compactMap { p in parts[p.key].flatMap { $0 > 0 ? (color: p.color, usd: $0) : nil } }
            let top = y(spent.reduce(0) { $0 + $1.usd })
            c.drawLayer { c in
                c.clip(to: BarShape().path(in: CGRect(x: x, y: top, width: w, height: y(0) - top)))
                var sum = 0.0
                for p in spent {
                    let from = y(sum), to = y(sum + p.usd)
                    c.fill(Path(CGRect(x: x, y: to, width: w, height: from - to)), with: .color(p.color.opacity(day == nil || day == d.key ? 1 : 0.35)))  // In a stack: the layer is cut
                    sum += p.usd
                }
            }
        }
    }

    private func drawCodex(_ c: GraphicsContext, _ r: CGRect) {
        let y = scale(r, 104)
        for (k, login) in model.history.codex.enumerated() {
            for points in runs({ login.left.indices.contains($0) ? login.left[$0] : nil }) {
                let line = WorthLine.path(points, axis: axis, y: y)
                if k == 0 { c.fill(area(line, points, r), with: .color(Theme.codexMark.opacity(0.2))) }
                c.stroke(line, with: .color(Theme.codexMark.opacity(k == 0 ? 1 : 0.6)), style: StrokeStyle(lineWidth: k == 0 ? 1.8 : 1.2, lineJoin: .round))
            }
            for t in login.early where shows(model.hour(t)) {
                c.fill(Path(ellipseIn: CGRect(x: axis.x(model.hour(t)) - 3, y: r.minY, width: 6, height: 6)), with: .color(Theme.greenMark))
            }
        }
    }

    private func drawCredits(_ c: GraphicsContext, _ r: CGRect) {
        let balance = model.history.balance
        if let first = balance.first, let last = balance.last {
            let y = scale(r, (balance.map(\.left).max() ?? 1) * 1.1)
            var steps: [WorthLine.Point] = [.init(h: model.hour(first.at), points: first.left)]
            for b in balance.dropFirst() { steps += [.init(h: model.hour(b.at), points: steps.last?.points ?? 0), .init(h: model.hour(b.at), points: b.left)] }
            steps.append(.init(h: 0, points: last.left))
            let line = WorthLine.path(steps, axis: axis, y: y)
            c.fill(area(line, steps, r), with: .color(Theme.codexMark.opacity(0.2)))
            c.stroke(line, with: .color(Theme.codexMark), lineWidth: 1.6)
        }
        guard let api = model.history.api, let most = api.values.max(), most > 0 else { return }
        let y = scale(r, most * 1.1)
        for d in model.days where shows(d.from, d.to) {
            guard let usd = api[d.key], usd > 0 else { continue }
            let x = axis.x(d.from), top = min(y(usd), r.maxY - 1)
            c.fill(BarShape().path(in: CGRect(x: x, y: top, width: max(1, axis.x(min(d.to, 0)) - x - 1.5), height: r.maxY - top)),
                   with: .color(Theme.claude.opacity(0.85)))
        }
    }
}

enum RangeText {
    /// "2026-12-24" as "Dec 24".
    static func day(_ key: String) -> String { Format.day(Archive.noon(key)) }

    /// How long ago a day was, in whole days: "today", "yesterday", "9d ago". A day has no hour, so "4h ago" would claim one.
    static func ago(_ key: String, now: Date = .now) -> String {
        let n = back(key, now: now)
        return n <= 0 ? "today" : n == 1 ? "yesterday" : "\(n)d ago"
    }

    /// Whole days from `key` to now.
    static func back(_ key: String, now: Date = .now) -> Int {
        let cal = Calendar.current
        return cal.dateComponents([.day], from: cal.startOfDay(for: Archive.noon(key)), to: cal.startOfDay(for: now)).day ?? 0
    }

    /// "Dec 21–28", or "Nov 28–Dec 5".
    static func days(_ a: Date, _ b: Date) -> String {
        let cal = Calendar.current, from = Format.day(a)
        if cal.isDate(a, inSameDayAs: b) { return from }
        return "\(from)\u{2013}" + (cal.isDate(a, equalTo: b, toGranularity: .month) ? "\(cal.component(.day, from: b))" : Format.day(b))
    }
}

/// The parts of a day's dollars, the most wanted at the bottom.
struct WentPart {
    var key: String
    var name: String
    var color: Color

    static let all: [WentPart] = []
}

/// The colors, each with its share of the days showing or of the one under the pointer.
struct WentLegend: View {
    var sums: [String: Double]?
    var compact: Bool

    var body: some View {
        let total = WentPart.all.reduce(0) { $0 + (sums?[$1.key] ?? 0) }
        let items = ForEach(WentPart.all, id: \.key) { p in
            HStack(spacing: 4) {
                Legend(color: p.color, text: p.name)
                Text(total > 0 ? "\(Int(((sums?[p.key] ?? 0) / total * 100).rounded()))%" : "–").fontWeight(.semibold)
            }
            .monospacedDigit().fixedSize()
            .accessibilityElement(children: .combine)
        }
        Group {
            if compact {
                LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(minimum: 170), alignment: .leading)], alignment: .leading, spacing: 2) { items }
            } else {
                HStack(spacing: 12) { items }
            }
        }
        .font(.caption)
    }
}

#if os(macOS)
/// The history's own window, one of it, whose size and place come back.
@MainActor
final class QuotasHistoryWindow: NSObject, NSWindowDelegate {
    static let shared = QuotasHistoryWindow()
    private var window: NSWindow?
    /// Closes the popovers, so the one it opened from doesn't hand focus back to the app behind and leave this window
    /// under it.
    var beforeShow: (() -> Void)?

    func show(_ store: QuotasStore) {
        beforeShow?()
        let window = window ?? make()
        self.window = window
        // Built again at each open: it opens on everything, and a closed one watches nothing.
        if window.contentViewController == nil { window.contentViewController = NSHostingController(rootView: QuotasHistoryPage(store: store)) }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func make() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Quotas history"
        window.minSize = NSSize(width: 620, height: 520)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("QuotasHistory")
        return window
    }

    func windowWillClose(_ notification: Notification) { window?.contentViewController = nil }

    /// `fleet://history` opens it.
    nonisolated static func requested(by url: URL) -> Bool { url.host?.lowercased() == "history" }
}
#endif
