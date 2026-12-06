import Charts
import SwiftUI

/// The one sheet: fleet pace with the 30m to 7d windows, then spend and runway over the picked
/// window, spend by day, and every sub as a row at the bottom. Keys: j/k or up/down select, Return opens a sub's
/// curve, Esc closes it, +/- change the runway's extra subs, left/right pick
/// a spend day, ⌘R refreshes.
struct PopoverView: View {
    @Bindable var store: UsageStore
    /// Pipeline's live reading, for the spend-now card.
    var live: LiveStore?
    /// False for snapshots, which draw the whole sheet at full height.
    var scrolls = true
    @State private var selected: String?
    /// Sections clicked closed, by title's first word; each starts open.
    @State private var closed: Set<String> = []
    /// The sub whose curve pops out beside the sheet: the hovered row, or the one Return opened.
    @State private var expanded: String?
    @State private var hovered: String?
    private var shown: String? { hovered ?? expanded }
    @State private var extra: Int?
    @State private var day: String?
    @State private var contentHeight: CGFloat = 600

    init(store: UsageStore, live: LiveStore? = nil, scrolls: Bool = true, initialExpanded: String? = nil) {
        self.store = store
        self.live = live
        self.scrolls = scrolls
        _selected = State(initialValue: initialExpanded)
        _expanded = State(initialValue: initialExpanded)
    }
    @FocusState private var focused: Bool
    /// The runway card's rate window, so the header's "dry" agrees with the chart.
    @AppStorage("runwayMinutes") private var runwayMinutes = TimeRange.d1.minutes

    /// The runway's extra subs: what the last 24 hours say is missing until the user picks.
    private var extraBinding: Binding<Int> {
        Binding(get: { extra ?? suggestedExtra }, set: { extra = $0 })
    }
    private var suggestedExtra: Int {
        let f = store.fleet
        return min(5, max(0, Int(f.subsNeeded.rounded(.up)) - f.subs.count))
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(14)
            if let live { LiveSpend(live: live, days: store.spendHistory).padding(.horizontal, 10) }
            // Pace between spend now and the runway.
            if let band = store.band, let burn = store.burn {
                PaceSection(band: band, now: burn.perHour[Burn.menuBar] ?? 0).padding(.horizontal, 10)
            }
            let today = live?.series?.today()
            // Nothing read yet, or a Mac with no accounts, draws no section, rather than a forecast and $0 made from nothing.
            if !store.claude.isEmpty {
                insights(.runway, today)
                section("Claude · \(store.claude.count)", store.claude)
            }
            if !store.others.isEmpty { section(store.claude.isEmpty ? "Accounts" : "Other", store.others) }
            // Spend by day at the bottom.
            if store.spendUpdatedAt != nil { insights(.spend, today) }
            Text(fetched).font(.caption2).foregroundStyle(.tertiary).monospacedDigit()
                .padding(.horizontal, 14).padding(.bottom, 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func insights(_ part: InsightsSections.Part, _ today: (soFar: Double, projected: Double)?) -> some View {
        InsightsSections(store: store, extra: extraBinding.wrappedValue, day: day, version: store.version,
                         setExtra: { extra = $0 }, setDay: { day = $0 }, todaySoFar: today?.soFar, todayProjected: today?.projected, part: part)
            .equatable()
            .padding(.horizontal, 10)
    }

    private var maxHeight: CGFloat { (NSScreen.main?.visibleFrame.height ?? 900) - 40 }

    var body: some View {
        Group {
            if scrolls {
                ScrollView {
                    content.onGeometryChange(for: CGFloat.self, of: \.size.height) { contentHeight = $0 }
                }
                .scrollIndicators(.never)
                .frame(height: min(contentHeight, maxHeight))
            } else {
                content
            }
        }
        .frame(width: 420)
        .rollsNumbers()
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear {
            focused = true
            if selected == nil { selected = store.all.first(where: \.active)?.id ?? store.all.first?.id }
        }
        .onKeyPress(keys: [.downArrow, .upArrow, .leftArrow, .rightArrow, "j", "k", "h", "l", "+", "=", "-", .return, .space, .escape, "r"], phases: .down) { press in
            handle(press)
        }
    }

    // MARK: header

    private var header: some View {
        let fleet = store.fleet
        // Same rate as the runway chart. "Buy N now" and the notification stay on 24 hours.
        let runway = Runway.project(subs: fleet.subs, rates: store.runwayRates(minutes: runwayMinutes, now: .now), extraSubs: 0, now: .now)
        return VStack(alignment: .leading, spacing: 4) {
            if fleet.subs.isEmpty {
                // Claude in use but unread says so; with no Claude here, Codex or Devin leads.
                if let problem = store.problem, headlinesProblem {
                    Text(problem).foregroundStyle(.secondary)
                } else if let sub = store.others.first {
                    LeftLine(sub: sub)
                } else if store.refreshing {
                    Text("Reading usage…").foregroundStyle(.secondary)
                } else if Readers.hasCodexbar {
                    Text("No Claude, Codex or Devin account found. Turn on the ones you use in CodexBar's settings and sign in.").foregroundStyle(.secondary)
                } else {
                    Text("Install CodexBar to see what's left on Claude, Codex and Devin.").foregroundStyle(.secondary)
                    Link("Get CodexBar", destination: URL(string: "https://github.com/steipete/CodexBar")!)
                }
            } else if fleet.subs.count == 1 {
                // One account has no "how many subs" to answer, so the headline is what's left on it.
                LeftLine(sub: fleet.subs[0])
                if let burn = store.burn {
                    BurnRow(burn: burn, subs: 1, picked: runwayMinutes) { runwayMinutes = $0 }.padding(.top, 8)
                }
            } else {
                // The headline says what to do; each sub's room is in the rows at the bottom, so no per-sub bar here.
                NeedsLine(fleet: fleet, advice: store.weeks.isEmpty ? nil : store.advice)
                let left = Text("\(fleet.percentLeft)% left").fontWeight(.semibold).foregroundStyle(.primary) + needText(fleet) +
                    (store.burn == nil ? Text(" · \(Int(fleet.lastDay.rounded())) pts last 24h") : Text("")) +
                    (runway.dryHours.isEmpty ? Text("") : Text(" · dry \(Format.when(Date.now.addingTimeInterval(Double(runway.dryHours[0]) * 3600))) · \(runway.dryHours.count)h").foregroundStyle(Theme.red))
                AdviceLine(weeks: store.weeks, advice: store.advice, have: fleet.subs.count,
                           buy: Runway.buyNow(subs: fleet.subs, rates: store.runwayRates(minutes: TimeRange.d1.minutes, now: .now), now: .now), left: left)
                if let burn = store.burn {
                    BurnRow(burn: burn, subs: fleet.subs.count, picked: runwayMinutes) { runwayMinutes = $0 }.padding(.top, 8)
                }
            }
        }
    }

    /// One small line for when each source was last read.
    /// The headline is the problem when Claude is in use here but unread, or nothing at all was read.
    private var headlinesProblem: Bool {
        store.claude.isEmpty && (store.others.isEmpty || store.expected.claude > 0)
    }

    private var fetched: String {
        let usageRead: String = store.updatedAt.map { "Usage \(Format.time($0))" } ?? "Usage not read"
        let usage: String = store.refreshing ? "Usage updating…" : usageRead
        let spend: String = store.spendUpdatedAt.map { "spend \(Format.time($0))" } ?? (store.spendLoading ? "spend loading…" : "spend not read")
        // Said once: in the headline when there's no reading to lead with.
        let problem: String = headlinesProblem ? "" : store.problem.map { " · \($0)" } ?? ""
        return "\(usage) · \(spend)\(problem)"
    }

    private func needText(_ fleet: Fleet) -> Text {
        let need = Int(fleet.subsNeeded.rounded(.up)), have = fleet.subs.count
        return need > have ? Text(" · +\(need - have) over \(have)").fontWeight(.semibold).foregroundStyle(Theme.amber) : Text("")
    }

    // MARK: rows

    private func section(_ title: String, _ subs: [Sub]) -> some View {
        let key = String(title.prefix { $0 != " " }), open = !closed.contains(key)
        return VStack(alignment: .leading, spacing: 0) {
            Button { if open { closed.insert(key) } else { closed.remove(key) } } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    SectionTitle(title)
                    FoldChevron(open: open)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, open ? SectionTitle.below - 4 : 2)
            if open { VStack(alignment: .leading, spacing: 0) { ForEach(subs) { sub in
                SubRow(sub: sub, selected: sub.id == selected, widths: widths) {
                    selected = sub.id
                    expanded = expanded == sub.id ? nil : sub.id
                }
                    .onHover { inside in
                        if inside { hovered = sub.id } else if hovered == sub.id { hovered = nil }
                    }
                    .popover(isPresented: Binding(
                        get: { shown == sub.id },
                        set: { if !$0 && shown == sub.id { hovered = nil; expanded = nil } }
                    ), arrowEdge: .leading) {
                        SubDetail(sub: sub, curve: store.curves[sub.id] ?? [])
                            .frame(width: 340).padding(8)
                    }
            } }.fadesIn() }
        }
        .padding(.bottom, 6)
    }

    /// Name and trailing columns sized to the widest entry, so the bars take the rest.
    private var widths: SubRow.Widths {
        let name = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        let trail = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        func w(_ s: String, _ f: NSFont) -> CGFloat { ceil((s as NSString).size(withAttributes: [.font: f]).width) }
        return SubRow.Widths(
            name: (store.all.map { w($0.label, name) + ($0.active ? 10 : 0) }.max() ?? 80) + 4,
            trailing: (store.all.map { w(SubRow.trailingText($0), trail) }.max() ?? 90) + 2)
    }

    // MARK: keys

    private func handle(_ press: KeyPress) -> KeyPress.Result {
        let ids = store.all.map(\.id)
        let i = selected.flatMap { ids.firstIndex(of: $0) } ?? 0
        if press.modifiers.contains(.command) {
            if press.key == "r" { Task { await store.refreshUsage(); await store.refreshSpend() }; return .handled }
            return .ignored
        }
        switch press.key {
        case .downArrow, "j": move(to: min(ids.count - 1, i + 1), ids)
        case .upArrow, "k": move(to: max(0, i - 1), ids)
        case "+", "=": extra = min(5, extraBinding.wrappedValue + 1)
        case "-": extra = max(0, extraBinding.wrappedValue - 1)
        case .leftArrow, "h", .rightArrow, "l":
            let keys = store.days.map(\.date)
            guard !keys.isEmpty else { return .ignored }
            let at = day.flatMap { keys.firstIndex(of: $0) } ?? keys.count - 1
            let step = (press.key == .leftArrow || press.key == "h") ? -1 : 1
            day = keys[min(keys.count - 1, max(0, at + step))]
        case .return, .space: expanded = expanded == selected ? nil : selected
        case .escape:
            if expanded == nil { return .ignored }
            expanded = nil
        default: return .ignored
        }
        return .handled
    }

    private func move(to i: Int, _ ids: [String]) {
        guard ids.indices.contains(i) else { return }
        let wasOpen = expanded != nil
        selected = ids[i]
        if wasOpen { expanded = ids[i] }
    }
}

/// The headline: how many subs the last 24 hours would take every day, against how many there are.
struct NeedsLine: View {
    var fleet: Fleet
    /// The last 4 weeks' call, at the line's right end in its color.
    var advice: Advice?
    var body: some View {
        let need = Int(fleet.subsNeeded.rounded(.up))
        let have = fleet.subs.count
        let color = need > have ? Theme.amber : Theme.green
        // need against have says over or under pace; the 24h tile below has the ratio, so no pace capsule.
        HeroLine(value: "\(need)", valueColor: color, label: "of \(have) subs needed") {
            if let advice {
                let (word, tint): (String, Color) = switch advice {
                case .add(let n): ("Add \(n)", Theme.amber)
                case .drop(let n): ("Drop \(n)", Theme.green)
                case .keep: ("Keep \(have)", Color.primary)
                }
                Text(word).font(Theme.heroLabel.weight(.semibold)).foregroundStyle(tint)
            }
        }
        .help("Last 24h used \(Int(fleet.lastDay.rounded())) points. One sub gives 100 a week, about 14 a day, so this needs \(String(format: "%.1f", fleet.subsNeeded)) subs.")
    }
}

/// The headline for one account: what's left on it this week, in its status color, and when it resets.
struct LeftLine: View {
    var sub: Sub
    var body: some View {
        let name: String = sub.kind == .claude ? "Claude" : sub.label
        HeroLine(value: "\(Int(sub.left.rounded()))%", valueColor: Theme.color(sub.status), label: "of \(name) left this week") {
            if let reset = sub.weekReset { Text("resets \(Format.when(reset))").foregroundStyle(.secondary) }
        }
    }
}

/// Five gauges: use over the last 2h to 90d (TimeRange.picks) against what the
/// subs sustain, filled from 0 to 200% with a tick at 100%. Clicking one picks the window
/// the spend and runway cards below show.
struct BurnRow: View {
    var burn: Burn
    var subs: Int
    var picked: Int? = nil
    var pick: (Int) -> Void = { _ in }

    static func color(_ r: Double) -> Color { r > 1.1 ? Theme.red : r >= 0.9 ? Theme.amber : Theme.green }
    /// The tiles' blended color: green at 70% of what the subs sustain, yellow at 90%, amber at 110%, red at 130%.
    static func heat(_ r: Double) -> Color { Theme.heat((r - 0.7) / 0.6) }

    var body: some View {
        RangeTiles(tiles: Burn.windows.compactMap { m in
            guard let range = TimeRange(rawValue: m) else { return nil }
            let r = burn.ratio(m), perHour = burn.perHour[m] ?? 0
            // A window cswap's log doesn't reach back over shows a dash until it fills in.
            guard burn.covers(m) else {
                let start = burn.since.map { Format.day($0) } ?? "recently"
                return RangeTile(range: range, value: "–", fill: 0, color: Theme.unused, mark: 0.5,
                                 help: "cswap's log starts \(start), short of \(range.label). Its \(Int((r * 100).rounded()))% so far averages the days it holds; the dash goes once the log covers the range.")
            }
            return RangeTile(range: range, value: "\(Int((r * 100).rounded()))%", valueColor: Self.heat(r), fill: min(r, 2) / 2, color: Self.heat(r), mark: 0.5,
                             help: "Last \(range.label): \(String(format: "%.1f", perHour)) points an hour, \(Int((r * 100).rounded()))% of the \(String(format: "%.2f", burn.capacity)) an hour \(subs) subs sustain. "
                                + "Kept up for a week, that's \(String(format: "%.1f", perHour * 168 / 100)) subs' worth. A point is one percentage point of one sub's weekly limit.")
        }, picked: picked, pick: pick)
    }
}

/// The Pace section.
/// One meter in points an hour: amber under the floor, where points expire; the band hatched green, which wastes
/// nothing and doesn't run dry; red over the ceiling; the marker is the last 4 hours, as the menu bar shows. Under
/// it, each reset as a deadline.
struct PaceSection: View {
    var band: Band
    /// The last 4 hours' points an hour.
    var now: Double

    private func rate(_ v: Double) -> String { String(format: "%.1f", v) }

    var body: some View {
        Card(title: "Pace", trailing: {
            (Text(rate(now)).fontWeight(.semibold).foregroundStyle(color) + Text(" pts/h last 4h · ") + Text(word).foregroundStyle(color))
                .foregroundStyle(.secondary).monospacedDigit()
        }) {
            VStack(alignment: .leading, spacing: 8) {
                meter.frame(height: 32)
                deadlines
                if let d = band.shortest {
                    Text("The forecast leaves \(Int(d.short.rounded())) pts to expire by \(d.name)'s reset \(Format.when(d.reset)).")
                        .foregroundStyle(Theme.amber).lineLimit(2)
                }
            }
            .font(.callout).foregroundStyle(.secondary).monospacedDigit()
        }
        .help("Floor \(rate(band.floor)): the steady pace that spends every account before it resets (cswap spends the soonest reset first). "
              + "Ceiling \(rate(band.ceiling)): the steady pace that just reaches the leanest reset with nothing left. The marker is the last 4 hours. "
              + "The forecast repeats the same hours of the last two weeks: \(rate(band.forecast15)) an hour over the next 15 hours.")
    }

    /// One row per reset, soonest first: points due by then (this account and every one before it), the pace
    /// that spends them, and whether the forecast does. The row that sets the floor is bold.
    private var deadlines: some View {
        let rows = band.deadlines.filter { $0.hours >= Band.soonest }
        let binding = rows.max { $0.needed < $1.needed }
        return Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
            GridRow {
                Text("Resets"); Text("When"); Text("Due").gridColumnAlignment(.trailing); Text("Needs").gridColumnAlignment(.trailing); Text("Forecast")
            }
            .font(.caption).foregroundStyle(.secondary)
            ForEach(rows, id: \.name) { d in
                let bold = d.name == binding?.name
                GridRow {
                    Text(d.name).foregroundStyle(.primary).lineLimit(1)
                    Text(Format.when(d.reset)).lineLimit(1)
                    Text("\(Int(d.cumulative.rounded())) pts")
                    Text("\(rate(d.needed))/h").foregroundStyle(bold ? .primary : .secondary)
                    Text(d.short > 0.5 ? "short \(Int(d.short.rounded()))" : "covers it")
                        .foregroundStyle(d.short > 0.5 ? Theme.amber : Theme.green)
                }
                .fontWeight(bold ? .semibold : .regular)
            }
        }
        .font(.caption)
    }


    private var meter: some View {
        let top = max(band.ceiling * 1.25, now * 1.1, 1)
        return Canvas { ctx, size in
            let w = size.width, x = { (v: Double) in w * min(v, top) / top }
            let y: CGFloat = 3, h: CGFloat = 10
            // Rounded ends, as the other bars are drawn; the marker and labels stay unclipped.
            let bar = Path(roundedRect: CGRect(x: 0, y: y, width: w, height: h), cornerRadius: h / 2)
            ctx.drawLayer { ctx in
                ctx.clip(to: bar)
                ctx.fill(Path(CGRect(x: 0, y: y, width: x(band.floor), height: h)), with: .color(Theme.amber.opacity(0.35)))
                ctx.fill(Path(CGRect(x: x(band.ceiling), y: y, width: w - x(band.ceiling), height: h)), with: .color(Theme.red.opacity(0.35)))
                let zone = CGRect(x: x(band.floor), y: y, width: x(band.ceiling) - x(band.floor), height: h)
                ctx.fill(Path(zone), with: .color(Theme.green.opacity(0.18)))
                var hatch = Path(), hx = zone.minX - h
                while hx < zone.maxX { hatch.move(to: CGPoint(x: hx, y: zone.maxY)); hatch.addLine(to: CGPoint(x: hx + h, y: zone.minY)); hx += 4 }
                ctx.clip(to: Path(zone))
                ctx.stroke(hatch, with: .color(Theme.green.opacity(0.9)), lineWidth: 1.2)
            }
            ctx.fill(Path(roundedRect: CGRect(x: x(now) - 1.5, y: 0, width: 3, height: 16), cornerRadius: 1.5), with: .color(.primary))
            func label(_ t: String, _ at: CGFloat, _ c: Color = .secondary) {
                ctx.draw(Text(t).font(.caption2).foregroundStyle(c).monospacedDigit(), at: CGPoint(x: min(max(at, 22), w - 22), y: 26))
            }
            label("expires", x(band.floor) / 2)
            label(rate(band.floor), x(band.floor))
            label("no waste", (x(band.floor) + x(band.ceiling)) / 2, Theme.green)
            label(rate(band.ceiling), x(band.ceiling))
            label("runs dry", (x(band.ceiling) + w) / 2)
        }
    }

    private var color: Color {
        switch band.zone(now) { case .under: Theme.amber; case .inside: Theme.green; case .over: Theme.red }
    }
    private var word: String {
        switch band.zone(now) { case .under: "under the floor"; case .inside: "in the band"; case .over: "over the ceiling" }
    }
}

/// Whether to add or drop a sub, from the last 4 weeks counted in subs.
struct AdviceLine: View {
    var weeks: [WeekNeed]
    var advice: Advice
    var have: Int
    /// Subs to buy now so this week never runs dry at the last 24 hours' rate.
    var buy = 0
    /// The fleet's percent left, at the line's right end.
    var left = Text("")
    var body: some View {
        if buy > 0 {
            (Text("Buy \(buy > 5 ? "5+" : "\(buy)") now").fontWeight(.semibold).foregroundStyle(Theme.red) +
             Text(" · today's pace runs dry; a new sub gives ≤\(Int(Runway.capPerHour))/h for ~\(Runway.capDays) days"))
                .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                .help("A new sub's first 9 to 12 days come with a 5-hour window worth about \(Int(Runway.capPoints)) weekly points, so it fills at most about \(Int(Runway.capPerHour)) points an hour. "
                      + "This counts the subs to buy now, each capped that way, so no hour this week is empty at the last 24 hours' rate.")
        }
        if !weeks.isEmpty {
            // The call itself sits in the headline; this line gives the weeks behind it and the room left.
            HStack(alignment: .firstTextBaseline) {
                left.lineLimit(1).help(Self.pointHelp)
                Spacer(minLength: 8)
                (Text("weeks needed ") +
                 Text(weeks.map { String(format: "%.1f", $0.subs) }.joined(separator: "  ")).fontWeight(.semibold).foregroundStyle(.primary))
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
                .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                .help("Newest week first. Each is the points used over the hours some account had room, stretched to a full week, in subs of 100 points.\n"
                      + weeks.map { "Week to \(Format.day($0.end)): \(Int($0.used.rounded())) pts, \($0.dryHours)h all full" }.joined(separator: "\n"))
        } else {
            left.font(.callout).foregroundStyle(.secondary).monospacedDigit().help(Self.pointHelp)
        }
    }

    static let pointHelp = "A point is one percentage point of one sub's weekly limit. One sub gives 100 a week, so 7 give 700, about 4.2 an hour."
}

struct SubRow: View {
    struct Widths { var name: CGFloat; var trailing: CGFloat }
    var sub: Sub
    var selected: Bool
    var widths: Widths
    /// Selects the row and toggles its detail. It sits on the row's parts, not around the whole row: a
    /// tap gesture around the Log in buttons took their clicks, so only a button's left edge worked.
    var onTap: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 10) {
                Circle().fill(sub.needsLogin || !sub.loginExpiredOn.isEmpty ? Theme.amber : Theme.color(sub.status)).frame(width: 8, height: 8)
                    .help(sub.needsLogin ? "Login expired" : sub.loginExpiredOn.isEmpty ? "" : "Login expired on " + sub.loginExpiredOn.joined(separator: ", "))
                HStack(spacing: 4) {
                    Text(sub.label).fontWeight(.medium).lineLimit(1)
                    if sub.active { Circle().fill(Theme.claude).frame(width: 6, height: 6).help("Active") }
                }
                .frame(width: widths.name, alignment: .leading)
                UsageBar(sub: sub)
                trailing.frame(width: widths.trailing, alignment: .trailing)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)
            if !sub.extras.isEmpty {
                HStack(spacing: 8) {
                    Text(sub.extras.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        .contentShape(Rectangle())
                        .onTapGesture(perform: onTap)
                }
                .padding(.leading, 18)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(selected ? Color.primary.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .padding(.horizontal, 6)
    }

    /// A full sub shows when it comes back; an open one shows what's left and when it resets.
    static func trailingText(_ sub: Sub) -> String {
        if sub.isFull, let reset = sub.weekReset { return Format.when(reset) }
        return "\(Int(sub.left))% left · \(resetText(sub))"
    }

    /// Time to the reset, or why there isn't one.
    static func resetText(_ sub: Sub) -> String {
        if let reset = sub.weekReset { return Format.until(reset) }
        if sub.needsLogin { return "log in" }
        return sub.unstarted ? "unstarted" : "—"
    }

    @ViewBuilder private var trailing: some View {
        if sub.isFull, sub.weekReset != nil {
            Text(Self.trailingText(sub)).fontWeight(.semibold).foregroundStyle(.secondary)
        } else {
            (Text("\(Int(sub.left))%").fontWeight(.semibold) + Text(" left · \(Self.resetText(sub))").foregroundStyle(.secondary))
        }
    }
}

/// A sub's weekly curve against the even-pace line, and what it means.
struct SubDetail: View {
    var sub: Sub
    var curve: [UsagePoint]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let start = sub.windowStart, let reset = sub.weekReset, let last = curve.last {
                // Percent left, counting down from 100 like CodexBar's chart; the dashed line is even pace.
                Chart {
                    ForEach([(start, 100.0), (reset, 0.0)], id: \.1) { t, v in
                        LineMark(x: .value("t", t), y: .value("left", v), series: .value("s", "pace"))
                            .foregroundStyle(Color.secondary).lineStyle(StrokeStyle(lineWidth: 1.2, dash: [4, 4]))
                    }
                    ForEach(Array(curve.enumerated()), id: \.offset) { _, p in
                        LineMark(x: .value("t", p.at), y: .value("left", 100 - p.used), series: .value("s", "left"))
                            .foregroundStyle(Theme.color(sub.status))
                            .lineStyle(StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                    }
                    PointMark(x: .value("t", last.at), y: .value("left", 100 - last.used))
                        .foregroundStyle(Theme.color(sub.status)).symbolSize(70)
                }
                .chartXScale(domain: start...reset)
                .chartYScale(domain: 0...100)
                .chartYAxis {
                    AxisMarks(position: .trailing, values: [0, 50, 100]) { _ in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                        AxisValueLabel()
                    }
                }
                .chartXAxis {
                    AxisMarks(values: [start, reset]) { v in
                        AxisValueLabel(anchor: v.index == 0 ? .topLeading : .topTrailing) {
                            if let d = v.as(Date.self) {
                                Text(d.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()) + "\n" + Format.time(d))
                                    .multilineTextAlignment(v.index == 0 ? .leading : .trailing)
                            }
                        }
                    }
                }
                .frame(height: 140)
            }
            ForEach(lines, id: \.self) { Text($0) }
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        .padding(10)
    }

    private var lines: [String] {
        var out: [String] = []
        if let s = sub.sessionUsed { out.append("Session \(Int(s))%" + (sub.sessionReset.map { " · resets \(Format.time($0))" } ?? "")) }
        if let reset = sub.weekReset {
            if sub.isFull {
                let ranOut = curve.first(where: { $0.used >= 98 })?.at
                out.append((ranOut.map { "Ran out \(Format.when($0)) · " } ?? "") + "resets \(Format.when(reset))")
            } else if let pace = sub.pace {
                let d = Int((sub.weekUsed - pace).rounded())
                out.append(d > 0 ? "\(d) pts ahead of pace · resets \(Format.when(reset))" : "\(-d) pts under pace · resets \(Format.when(reset))")
            }
        }
        if sub.needsLogin {
            out.append("Login expired, so cswap can't read this account. Log in fixes it: about 10 seconds in the browser.")
        } else if sub.unstarted {
            out.append("The week hasn't started. It starts with this account's first message and resets 7 days later.")
        } else if curve.count <= 2 {
            out.append("History fills in as Fleet runs.")
        }
        return out
    }
}
