import Charts
import SwiftUI

/// The one sheet: spend over the picked window (by day for 30d and 90d), fleet pace with the 2h to 90d windows,
/// the runway, and every sub as a row. Hovering a row shows its curve, and clicking it
/// opens the service's usage page. Keys: j/k or up/down select, Return opens a sub's
/// curve, Esc closes it, +/- change the runway's extra subs, left/right pick
/// a spend day, ⌘R refreshes.
struct QuotasView: View {
    @Bindable var store: QuotasStore
    /// Pipeline's live reading, for the spend-now card.
    var live: LiveStore?
    /// Spend a land, under spend now: the app passes it in, since its reading is Pipeline's.
    var spendALand: AnyView? = nil
    /// False for snapshots, which draw the whole sheet at full height.
    var scrolls = true
    /// Only the header, for a snapshot of it.
    var headerOnly = false
    @State private var selected: String?
    /// Sections by title's first word. Claude's accounts start closed, since its header's bars and summary already say
    /// what's in it; the rest start open.
    var folds = FoldState("Quotas")
    @Environment(\.cardsOpen) private var cardsOpen
    /// Claude's and Other's rows start closed, and Bills too; with no Claude,
    /// the one Accounts section starts open.
    private func isOpen(_ key: String) -> Bool { folds.isOpen(key, !["Claude", "Other", "Dev"].contains(key) || cardsOpen) }
    /// Opens the section holding `id`, so a row the keys select or a curve something asks for has a row to show from.
    private func reveal(_ id: String) {
        let key = store.claude.contains { $0.id == id } ? "Claude" : store.claude.isEmpty ? "Accounts" : "Other"
        if !isOpen(key) { folds.bring(key) }
    }
    /// The sub whose curve pops out beside the sheet: the hovered row, or the one Return opened.
    @State private var expanded: String?
    @State private var hovered: String?
    private var shown: String? { hovered ?? expanded }
    @State private var extra: Int?
    @State private var day: String?
    @State private var contentHeight: CGFloat = 600

    init(store: QuotasStore, live: LiveStore? = nil, spendALand: AnyView? = nil, scrolls: Bool = true, initialExpanded: String? = nil,
         headerOnly: Bool = false) {
        self.store = store
        self.headerOnly = headerOnly
        self.live = live
        self.spendALand = spendALand
        self.scrolls = scrolls
        _selected = State(initialValue: initialExpanded)
        _expanded = State(initialValue: initialExpanded)
    }
    @FocusState private var focused: Bool
    /// The runway card's rate window, so the header's "dry" agrees with the chart.
    @AppStorage("runwayMinutes") private var runwayMinutes = TimeRange.d1.minutes
    @Environment(\.popoverWiden) private var widen
    @Environment(\.demoPanel) private var demoPanel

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
            if !headerOnly { sheet }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Everything under the header.
    @ViewBuilder
    private var sheet: some View {
            let today = live?.series?.today()
            // A 30d or 90d pick draws spend by day in the Spend card, which was its own section at the bottom until
            // 2026-12-18 (user: the same 30 bars twice).
            let daily: AnyView? = dailyDays.flatMap { n in store.spendUpdatedAt == nil ? nil : AnyView(insights(.daily(n), today)) }
            // With no live ledger, a 30d or 90d pick still draws its days from the spend history.
            if live != nil || daily != nil { LiveSpend(live: live, days: store.spendHistory, burn: store.burn, band: store.band, daily: daily, pick: picksWindow ? nil : TimeRange.d30.minutes).padding(.horizontal, 10) }
            // What that spend bought: dollars a land and its split by phase.
            if let spendALand { spendALand.padding(.horizontal, 10) }
            // Pace between spend now and the runway.
            // It reads the window picked in the Burn row, as the runway and the menu bar do.
            if let band = store.band, let rate = store.recentRate {
                PaceSection(band: band, now: rate.perHour, window: rate.minutes).padding(.horizontal, 10)
            }
            // Nothing read yet, or a Mac with no accounts, draws no section, rather than a forecast and $0 made from nothing.
            if !store.claude.isEmpty {
                insights(.runway, today).padding(.horizontal, 10)
                section("Claude accounts · \(store.claude.count)", store.claude)
            }
            if !store.others.isEmpty { section(store.claude.isEmpty ? "Accounts" : "Other accounts", store.others) }
            Text(fetched).font(.caption2).foregroundStyle(.tertiary).monospacedDigit()
                .padding(.horizontal, 14).padding(.bottom, 8)
    }

    private func insights(_ part: InsightsSections.Part, _ today: (soFar: Double, projected: Double)?) -> some View {
        InsightsSections(store: store, extra: extraBinding.wrappedValue, day: day, version: store.version,
                         setExtra: { extra = $0 }, setDay: { day = $0 }, todaySoFar: today?.soFar, todayProjected: today?.projected, part: part)
            .equatable()
    }

    /// The days the Spend card charts one by one: the picked window's for 30d and 90d, nil for the live ledger's picks.
    /// With no Burn row (no Claude accounts read), nothing picks a window, so the card shows the last 30 days.
    private var dailyDays: Int? {
        guard picksWindow else { return TimeRange.d30.days }
        return runwayMinutes > TimeRange.d7.minutes ? (TimeRange(rawValue: runwayMinutes) ?? .d30).days : nil
    }
    /// Whether the popover draws the Burn row, whose tiles pick the window.
    private var picksWindow: Bool { store.band != nil && store.pickedRate != nil }

    private var maxHeight: CGFloat { Platform.popoverMaxHeight }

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
        .frame(width: 420 * widen)
        .rollsNumbers()
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear {
            focused = true
            if selected == nil { selected = store.all.first(where: \.active)?.id ?? store.all.first?.id }
            if let expanded { reveal(expanded) }
        }
        .task {
            // A demo screenshot on the phone opens the active account's curve once the screen has read its parts.
            guard demoPanel == "sub" else { return }
            try? await Task.sleep(for: .seconds(2))
            hovered = store.all.first(where: \.active)?.id ?? store.all.first?.id
            if let hovered { reveal(hovered) }
        }
        // Claude's accounts arriving rename Accounts to Other, which starts closed: a curve open on Codex or Devin keeps its row.
        .onChange(of: store.claude.isEmpty) { if let shown { reveal(shown) } }
        .onKeyPress(keys: [.downArrow, .upArrow, .leftArrow, .rightArrow, "j", "k", "h", "l", "+", "=", "-", .return, .space, .escape, "r"], phases: .down) { press in
            handle(press)
        }
    }

    // MARK: header

    /// The header redraws when the pool's reading turns unknown, so it says so on time with no new data.
    private var header: some View {
        headerBody
    }

    private var headerBody: some View {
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
                } else if phoneUnread {
                    Text("No reading yet").foregroundStyle(.secondary)
                } else if Readers.hasCodexbar {
                    Text("No Claude, Codex or Devin account found. Turn on the ones you use in CodexBar's settings and sign in.").foregroundStyle(.secondary)
                } else {
                    Text("Install CodexBar to see what's left on Claude, Codex and Devin.").foregroundStyle(.secondary)
                    Link("Get CodexBar", destination: URL(string: "https://github.com/steipete/CodexBar")!)
                }
            } else if fleet.subs.count == 1 && !poolLeads {
                // One account has no "how many subs" to answer, so the headline is what's left on it.
                LeftLine(sub: fleet.subs[0])
                if Offer.running(.now) != nil { EachMinute { OfferLine(subs: fleet.subs) } }
                if let burn = store.burn {
                    BurnRow(burn: burn, band: store.band, picked: runwayMinutes) { runwayMinutes = $0 }.padding(.top, 8)
                }
            } else {
                // This week first; the sub count sits on the quiet line under it. Each sub's room is in the rows.
                // How far past even pace, then what's left: "+22% over pace · 24% left".
                paceHero(fleet, runway)
                adviceLine(fleet)
                if Offer.running(.now) != nil { EachMinute { OfferLine(subs: fleet.subs) } }
                if let burn = store.burn {
                    BurnRow(burn: burn, band: store.band, picked: runwayMinutes) { runwayMinutes = $0 }.padding(.top, 8)
                }
            }
        }
    }

    /// Whether the pool's header shows: whenever the pool reads, with one Claude account too, as the menu bar does.
    private var poolLeads: Bool {
        false
    }

    /// The header before the pool: how far past even pace, then what's left.
    @ViewBuilder
    private func paceHero(_ fleet: Fleet, _ runway: Runway) -> some View {
        if let over = fleet.overPace {
            HeroLine(value: Format.signed(over), valueColor: Self.color(Fleet.zone(overPace: over)),
                     label: "\(over > 0 ? "over pace" : over < 0 ? "under pace" : "on pace") · \(fleet.percentLeft)% left") { dryChip(runway) }
        } else {
            HeroLine(value: "\(fleet.percentLeft)%", label: "left this week") { dryChip(runway) }
        }
    }

    private func adviceLine(_ fleet: Fleet) -> some View {
        AdviceLine(weeks: store.weeks, advice: store.advice, have: fleet.subs.count,
                   buy: Runway.buyNow(subs: fleet.subs, rates: store.runwayRates(minutes: TimeRange.d1.minutes, now: .now), now: .now),
                   lastDay: store.burn == nil ? fleet.lastDay : nil)
    }

    private func dryChip(_ runway: Runway) -> some View {
        Text(Self.dry(runway.dryHours.first)).font(Theme.heroLabel.weight(.semibold))
            .foregroundStyle(runway.dryHours.isEmpty ? Theme.green : Theme.red).lineLimit(1)
    }

    /// A band zone's color for a signed number: red over, green at or under, so a minus reads green (user,
    /// 2026-12-14). Until then under the floor was amber, which the number, read against the ceiling, never showed;
    /// the Pace section still marks the floor, and spend-down fills the gap under it.
    static func color(_ zone: Band.Zone) -> Color {
        zone == .over ? Theme.red : Theme.green
    }

    /// When the runway first runs dry, `hour` hours from now: within 48 hours how long until, further off when
    ///. In whole hours however close, since the runway is worked out by the hour.
    static func dry(_ hour: Int?, now: Date = .now) -> String {
        guard let hour else { return "lasts the week" }
        let at = now.addingTimeInterval(Double(hour) * 3600)
        return hour < 48 ? "dry in \(hour)h" : "dry " + Format.when(at, now: now)
    }

    /// The phone's copy before its first quotas part: it reads no accounts itself, and the line over the screen says
    /// why its copy is missing.
    private var phoneUnread: Bool {
        #if os(macOS)
        return false
        #else
        return store.updatedAt == nil
        #endif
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

    // MARK: rows

    /// An account section's header summary. For Claude, the two things the headline doesn't say: how many
    /// accounts cswap can still switch to, and when the next one comes back, then any expired login, on this Mac or another.
    static func summary(_ subs: [Sub], now: Date = .now, login: Bool = true) -> String {
        // Codex and Devin each say their own week: an average across different limits means nothing. Accounts of one
        // kind share its kind's name, their weeks joined in row order ("Codex 78% + 100%"), so a second Codex account doesn't
        // push OpenAI's and the billed words out of the header.
        if !subs.contains(where: { $0.kind == .claude }) {
            func week(_ s: Sub) -> String { s.needsLogin ? "login" : "\(Int((100 - s.weekUsed).rounded()))%" }
            var kinds: [Sub.Kind] = []
            for s in subs where !kinds.contains(s.kind) { kinds.append(s.kind) }
            return kinds.map { kind in
                let same = subs.filter { $0.kind == kind }
                let name = kind.rawValue.prefix(1).uppercased() + kind.rawValue.dropFirst()
                return "\(name) " + same.map(week).joined(separator: " + ")
            }.joined(separator: " · ")
        }
        let readable = subs.filter { !$0.needsLogin }
        // Room is under cswap's 97% switch line: past it, cswap moves new sessions off the account.
        let full = readable.filter { $0.weekUsed >= Self.switchLine }
        // The next reset that adds room: a full account's, or with none full, any account's.
        let resets = (full.isEmpty ? readable : full).compactMap(\.weekReset).filter { $0 > now }
        let next = resets.min().map { "next reset \(Format.until($0, now: now))" }
        return ["\(readable.count - full.count) with room", next, login ? loginNote(subs) : nil].compactMap { $0 }.joined(separator: " · ")
    }

    static let switchLine = 97.0

    /// A closed account header's lines, longest first, so a narrow one drops its last parts whole. Claude's drops the word "next"
    /// before the countdown, which many accounts' bars left no room for ("next reset…").
    static func headerLines(_ subs: [Sub], words: [String], login: Bool, now: Date = .now) -> [String] {
        let first = subs.isEmpty ? [] : [summary(subs, now: now, login: login)]
        let parts = first + words
        var lines = stride(from: parts.count, through: min(1, parts.count), by: -1).map { parts.prefix($0).joined(separator: " · ") }
        if let whole = first.first, let cut = whole.range(of: " · next reset ") {
            let short = whole.replacingCharacters(in: cut, with: " · reset ")
            lines += [short, String(whole[..<cut.lowerBound])]
        }
        return lines
    }


    /// The account whose login expired, here or on another Mac: "Test A login", or "2 logins". Short, so the header keeps it
    /// whole; `loginWhere` names the Macs for its tooltip.
    static func loginNote(_ subs: [Sub]) -> String? {
        let dead = subs.filter { $0.needsLogin || !$0.loginExpiredOn.isEmpty }
        guard let one = dead.first else { return nil }
        return dead.count > 1 ? "\(dead.count) logins" : "\(one.label) login"
    }

    /// Each expired login and where: "Test A: here, Nova".
    static func loginWhere(_ subs: [Sub]) -> String {
        subs.filter { $0.needsLogin || !$0.loginExpiredOn.isEmpty }
            .map { "\($0.label): " + (($0.needsLogin ? ["here"] : []) + $0.loginExpiredOn).joined(separator: ", ") }
            .joined(separator: "; ")
    }

    private func section(_ title: String, _ subs: [Sub], openAI: Bool = false) -> some View {
        let key = String(title.prefix { $0 != " " }), open = isOpen(key)
        let openAIBar: [Sub] = [], room: [Double] = [], roomColors: [Color] = [], words: [String] = []
        return VStack(alignment: .leading, spacing: 0) {
            Button { folds.click(key, from: open) } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    SectionTitle(title)
                    FoldChevron(open: open)
                    Spacer(minLength: 8)
                    // Open, the rows show each account, so the header shows nothing more.
                    if !open {
                        let dead = subs.contains { $0.needsLogin || !$0.loginExpiredOn.isEmpty }
                        if key == "Claude" || key == "Other" {
                            // Drawn as the menu bar item draws them: red used over green left. Claude's sort
                            // by room; Other's keep the rows' order, as the menu bar keeps Codex and Devin.
                            AccountBars(subs: subs + openAIBar, sorted: key == "Claude")
                        } else {
                            // One bar per account, its height the room left, colored as the row's dot.
                            MiniBars(values: subs.map { $0.needsLogin ? 0 : max(0, 100 - $0.weekUsed) } + room,
                                     colors: subs.map { $0.needsLogin ? Theme.amber : Theme.color($0.status) } + roomColors, peak: 100)
                        }
                        // The login note sits apart and keeps its width, so a narrow header cuts the counts before it.
                        // Only the note is amber: the counts stay grey beside it.
                        let note = key == "Claude" ? Self.loginNote(subs) : nil
                        HStack(spacing: 0) {
                            // Longest first, so a narrow header drops its last parts whole rather than ending in an ellipsis.
                            EachMinute {
                                let lines = Self.headerLines(subs, words: words, login: note == nil)
                                ViewThatFits(in: .horizontal) {
                                    ForEach(lines.indices, id: \.self) { i in
                                        // The shortest keeps the old truncation, so a header too narrow for even its first part still fits.
                                        Text(lines[i]).lineLimit(1).fixedSize(horizontal: i < lines.count - 1, vertical: false)
                                    }
                                }
                            }
                            .font(.caption).monospacedDigit()
                            .foregroundStyle(dead && note == nil ? Theme.amber : .secondary)
                            if let note {
                                Text(" · " + note).font(.caption).lineLimit(1).fixedSize().layoutPriority(1)
                                    .foregroundStyle(Theme.amber).tip(Self.loginWhere(subs))
                            }
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, open ? SectionTitle.below - 4 : 2)
            if open { VStack(alignment: .leading, spacing: 0) { ForEach(subs) { sub in
                SubRow(sub: sub, selected: sub.id == selected, widths: widths) {
                    #if os(iOS)
                    // The tap that ends the long press opening its curve opens nothing.
                    if shown == sub.id { return }
                    #endif
                    selected = sub.id
                    Platform.open(sub.dashboard)
                }
                    .linger { inside in
                        if inside { hovered = sub.id } else if hovered == sub.id { hovered = nil }
                    }
                    .panel(isPresented: Binding(
                        get: { shown == sub.id },
                        set: { if !$0 && shown == sub.id { hovered = nil; expanded = nil } }
                    ), arrowEdge: .leading) {
                        SubDetail(sub: sub, curve: store.curves[sub.id] ?? [])
                            .frame(width: 340 * widen).padding(8)
                    }
            }
            }.fadesIn() }
        }
        .padding(.bottom, 6)
    }


    /// Name and trailing columns sized to the widest entry in the Claude and Other folds, so the bars take the rest.
    /// Bills sizes its own (`costWidths`): the rented Macs' "$000.00, renews Jan 00" is 60 points wider than any
    /// sub's text, and shared columns took that from every Claude bar.
    private var widths: SubRow.Widths {
        let name = PlatformFont.systemFont(ofSize: Platform.bodySize, weight: .medium)
        let trail = PlatformFont.systemFont(ofSize: Platform.bodySize, weight: .semibold)
        func w(_ s: String, _ f: PlatformFont) -> CGFloat { ceil((s as NSString).size(withAttributes: [.font: f]).width) }
        let extraName: [CGFloat] = [], extraTrail: [CGFloat] = []
        return SubRow.Widths(
            name: ((store.all.map { w($0.label, name) + ($0.active || $0.lastHour != nil ? 10 : 0) } + extraName).max() ?? 80) + 4,
            // Measured a refresh ahead too: "2h" turning into "90m" is wider, and the columns are sized once per refresh.
            trailing: ((store.all.flatMap { s in [0, 360].map { w(SubRow.trailingText(s, now: .now.addingTimeInterval($0)), trail) } } + extraTrail).max() ?? 90) + 2)
    }


    // MARK: keys

    private func handle(_ press: KeyPress) -> KeyPress.Result {
        let ids = store.all.map(\.id)
        let i = selected.flatMap { ids.firstIndex(of: $0) }
        if press.modifiers.contains(.command) {
            if press.key == "r" { Task { await store.refreshUsage(); await store.refreshSpend() }; return .handled }
            return .ignored
        }
        switch press.key {
        case .downArrow, "j": move(to: i.map { min(ids.count - 1, $0 + 1) } ?? 0, ids)
        case .upArrow, "k": move(to: i.map { max(0, $0 - 1) } ?? 0, ids)
        case "+", "=": extra = min(5, extraBinding.wrappedValue + 1)
        case "-": extra = max(0, extraBinding.wrappedValue - 1)
        case .leftArrow, "h", .rightArrow, "l":
            guard let n = dailyDays else { return .ignored }
            let keys = InsightsSections.dailyKeys(store, n)
            guard !keys.isEmpty else { return .ignored }
            let at = day.flatMap { keys.firstIndex(of: $0) } ?? keys.count - 1
            let step = (press.key == .leftArrow || press.key == "h") ? -1 : 1
            day = keys[min(keys.count - 1, max(0, at + step))]
        case .return, .space:
            guard let selected else { return .ignored }
            reveal(selected)
            expanded = expanded == selected ? nil : selected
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
        reveal(ids[i])
        if wasOpen { expanded = ids[i] }
    }
}

/// The headline for one account: what's left on it this week, in its status color, and when it resets.
struct LeftLine: View {
    var sub: Sub
    var body: some View {
        // A Codex row's label is its login's short name ("Personal"), so the headline puts the service before it.
        let name: String = switch sub.kind {
        case .claude: "Claude"
        case .codex: sub.label == "Codex" ? "Codex" : "Codex \(sub.label)"
        case .devin: sub.label
        }
        HeroLine(value: "\(Int(sub.left.rounded()))%", valueColor: Theme.color(sub.status), label: "of \(name) left this week") {
            if let reset = sub.weekReset { Text("resets \(Format.when(reset))").foregroundStyle(.secondary) }
        }
    }
}

/// Five gauges: use over the last 2h to 90d (TimeRange.picks) against what the
/// subs sustain, as × like the menu bar and the Spend card, filled from 0 to 2× with a tick at 1×. Clicking one picks the window
/// the spend and runway cards below show.
struct BurnRow: View {
    var burn: Burn
    /// With a band, each tile reads its window against the ceiling in the band's colors, so the picked tile says what
    /// the menu bar says. Without one, against what the subs sustain.
    var band: Band? = nil
    var picked: Int? = nil
    var pick: (Int) -> Void = { _ in }

    static func color(_ r: Double) -> Color { r > 1.1 ? Theme.red : r >= 0.9 ? Theme.amber : Theme.green }
    /// The tiles' blended color: green at 70% of what the subs sustain, yellow at 90%, amber at 110%, red at 130%.
    static func heat(_ r: Double) -> Color { Theme.heat((r - 0.7) / 0.6) }

    var body: some View {
        RangeTiles(tiles: Burn.windows.compactMap { m in
            guard let range = TimeRange(rawValue: m) else { return nil }
            let r = burn.ratio(m)
            // A window cswap's log doesn't reach back over shows a dash until it fills in, as every window does once the log stops.
            guard burn.covers(m) else {
                return RangeTile(range: range, value: "–", fill: 0, color: Theme.unused, mark: 0.5)
            }
            // The menu bar's own test (QuotasItem.pace), so the tiles fall back only when it shows no number.
            if let band, band.floor > 0.05 {
                let perHour = burn.perHour[m] ?? 0, r = band.ratio(perHour), c = QuotasView.color(band.zone(perHour))
                return RangeTile(range: range, value: Format.vsTarget(r), valueColor: c, fill: min(r, 2) / 2, color: c, mark: 0.5)
            }
            return RangeTile(range: range, value: Format.vsTarget(r), valueColor: Self.heat(r), fill: min(r, 2) / 2, color: Self.heat(r), mark: 0.5)
        }, picked: picked, pick: pick)
        .tip(burn.stopped.map { "cswap's log stopped \(Format.day($0)) \(Format.time($0))" }
              ?? burn.dark.map { "cswap's usage reads failing since \(Format.time($0))" } ?? "")
    }
}

/// The Pace section.
/// One meter in points an hour: amber under the floor, where points expire; the band hatched green, which wastes
/// nothing and doesn't run dry; red over the ceiling; the marker is the last 4 hours, whatever window is picked (Burn.recent). Under
/// it, each reset as a deadline.
struct PaceSection: View {
    var band: Band
    /// Points an hour lately.
    var now: Double
    /// Over how long, in minutes: Burn.recent, or longer while cswap's reads fail.
    var window: Int

    private func rate(_ v: Double) -> String { String(format: "%.1f", v) }

    var body: some View {
        // Closed by default: the menu bar's color already says where the pace sits.
        let lately = Text(rate(now)).fontWeight(.semibold).foregroundStyle(color)
            + Text(" pts/h last \(TimeRange(rawValue: window)?.label ?? "\(window / 60)h") · ")
        let zone = Text(word).foregroundStyle(color)
        // Closed, what the floor is and when it ends, since it can halve within hours.
        let need = band.legs.first.flatMap { leg in
            band.zoneNow(now) == .over ? nil : Text("needs ") + Text(rate(leg.needed)).fontWeight(.semibold) + Text(" for \(Format.span(hours: leg.lasts))")
        }
        // Open, the big meter replaces the small one and has the floor, but not the rate, so that stays.
        Card(title: "Pace band", opens: false, summary: {
            MiniMeter(value: now, floor: band.floor, ceiling: band.ceilingNow)
            (lately + (need ?? zone)).foregroundStyle(.secondary).monospacedDigit()
        }, note: { (lately + zone).foregroundStyle(.secondary).monospacedDigit() }) {
            VStack(alignment: .leading, spacing: 8) {
                meter.frame(height: 32)
                if let later { Text(later) }
                if let free { Text(free).lineLimit(2) }
                deadlines
                if let d = band.shortest(at: now) ?? (now < band.floor ? band.shortest : nil) {
                    Text("The forecast leaves \(leaves(d)).").foregroundStyle(Theme.amber).lineLimit(2)
                } else if let d = band.shortest {
                    Text("\(rate(now))/h spends everything in time. The usual pace leaves \(leaves(d)).").lineLimit(2)
                }
            }
            .font(.callout).foregroundStyle(.secondary).monospacedDigit()
        }
    }

    /// The paces after the floor's: "Needs 12/h for 2h, then 8/h for 3h, then 4/h."
    private var later: String? {
        let legs = band.legs
        guard legs.count > 1 else { return nil }
        // The third stands for the rest, each slower than it.
        let shown = legs.prefix(3)
        return "Needs " + shown.enumerated().map { i, leg in
            "\(rate(leg.needed))/h" + (i < shown.count - 1 ? " for \(Format.span(hours: leg.lasts))" : "")
        }.joined(separator: ", then ") + "."
    }

    /// What the ceiling counts on while free resets are unused.
    private var free: String? {
        let resets = band.resets
        guard let last = resets.last else { return nil }
        let count = resets.count == 1 ? "the free reset is" : "all \(resets.count) free resets are"
        return "Up to \(rate(band.ceilingNow))/h won't run dry if \(count) used by \(Format.when(last.reset))."
    }

    private func leaves(_ d: Band.Deadline) -> String {
        "\(Format.short(d.short)) pts " + (d.week == nil ? "to expire by \(d.name)'s reset \(Format.when(d.reset))"
                                            : "unspent when \(d.name)'s free reset ends \(Format.when(d.reset))")
    }

    /// One row per reset, soonest first: points due by then (this account and every one before it), the pace
    /// that spends them, and whether the forecast does, or the pace of the last few hours. The row that sets the floor is bold.
    private var deadlines: some View {
        let rows = band.rows, binding = band.binding
        return Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
            GridRow {
                Text("Resets"); Text("When"); Text("Due").gridColumnAlignment(.trailing); Text("Needs").gridColumnAlignment(.trailing); Text("Forecast")
            }
            .font(.caption).foregroundStyle(.secondary)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, d in
                let bold = d == binding, back = band.returned?.contains(d) == true
                GridRow {
                    Text(d.name).foregroundStyle(.primary).lineLimit(1)
                    Text(Format.when(d.reset) + (back ? " · after free reset" : d.week == nil ? "" : " · free reset ends")).lineLimit(1)
                    Text("\(Format.short(d.cumulative)) pts")
                    Text("\(rate(d.needed))/h").foregroundStyle(bold ? .primary : .secondary)
                    let short = d.short > 0.5 && now < d.needed
                    Text(short ? "short \(Format.short(d.short))" : d.short > 0.5 ? "at this pace" : "covers it")
                        .foregroundStyle(short ? Theme.amber : Theme.green)
                }
                .fontWeight(bold ? .semibold : .regular)
            }
        }
        .font(.caption)
    }


    private var meter: some View {
        let top = max(band.ceilingNow * 1.25, now * 1.1, 1)
        return Canvas { ctx, size in
            let w = size.width, x = { (v: Double) in w * min(v, top) / top }
            let y: CGFloat = 3, h: CGFloat = 10
            // Rounded ends, as the other bars are drawn; the marker and labels stay unclipped.
            let bar = Path(roundedRect: CGRect(x: 0, y: y, width: w, height: h), cornerRadius: h / 2)
            ctx.drawLayer { ctx in
                ctx.clip(to: bar)
                ctx.fill(Path(CGRect(x: 0, y: y, width: x(band.floor), height: h)), with: .color(Theme.amber.opacity(0.35)))
                ctx.fill(Path(CGRect(x: x(band.ceilingNow), y: y, width: w - x(band.ceilingNow), height: h)), with: .color(Theme.red.opacity(0.35)))
                let zone = CGRect(x: x(band.floor), y: y, width: x(band.ceilingNow) - x(band.floor), height: h)
                ctx.fill(Path(zone), with: .color(Theme.green.opacity(0.18)))
                var hatch = Path(), hx = zone.minX - h
                while hx < zone.maxX { hatch.move(to: CGPoint(x: hx, y: zone.maxY)); hatch.addLine(to: CGPoint(x: hx + h, y: zone.minY)); hx += 4 }
                ctx.clip(to: Path(zone))
                ctx.stroke(hatch, with: .color(Theme.green.opacity(0.9)), lineWidth: 1.2)
            }
            ctx.fill(Path(roundedRect: CGRect(x: x(now) - 1.5, y: 0, width: 3, height: 16), cornerRadius: 1.5), with: .color(.primary))
            let labels = [("expires", Color.secondary), (rate(band.floor), .secondary), ("no waste", Theme.green), (rate(band.ceilingNow), .secondary), ("runs dry", .secondary)]
                .map { ctx.resolve(Text($0.0).font(.caption2).foregroundStyle($0.1).monospacedDigit()) }
            let centers = Self.centers(floor: x(band.floor), ceiling: x(band.ceilingNow), width: w, labels: labels.map { $0.measure(in: size).width })
            for (label, at) in zip(labels, centers) { if let at { ctx.draw(label, at: CGPoint(x: at, y: 26)) } }
        }
    }

    /// Where the meter's five labels sit: each under its own part of the bar while they fit. A narrow band pushes its two
    /// numbers out to either side of "no waste", and a word left without room is dropped whole.
    static func centers(floor: CGFloat, ceiling: CGFloat, width: CGFloat, labels l: [CGFloat], gap: CGFloat = 5) -> [CGFloat?] {
        let left = l[1] / 2 + gap + l[2] / 2, right = l[2] / 2 + gap + l[3] / 2
        var mid = (floor + ceiling) / 2
        var low = max(l[1] / 2, min(floor, mid - left)), high = min(width - l[3] / 2, max(ceiling, mid + right))
        // Against an end of the bar, what's beside it moves in too.
        if mid < low + left { mid = low + left; high = max(high, mid + right) }
        if mid > high - right { mid = high - right; low = min(low, mid - left) }
        let before = min(floor / 2, low - l[1] / 2 - gap - l[0] / 2), after = max((ceiling + width) / 2, high + l[3] / 2 + gap + l[4] / 2)
        return [before >= l[0] / 2 ? before : nil, low, mid, high, after + l[4] / 2 <= width ? after : nil]
    }

    private var color: Color {
        switch band.zoneNow(now) { case .under: Theme.amber; case .inside: Theme.green; case .over: Theme.red }
    }
    private var word: String {
        switch band.zoneNow(now) { case .under: "under the floor"; case .inside: "in the band"; case .over: "over the ceiling" }
    }
}

/// The quiet line under the headline, or beside the runway's summary once the pool leads the header: the subs, what each
/// of the last 4 weeks needed, and the call to add or drop. Each line stays one line: a narrow one drops its last parts
/// whole (AGENTS.md, Item design), keeping the call and "Buy N now".
struct AdviceLine: View {
    var weeks: [WeekNeed]
    var advice: Advice
    var have: Int
    /// Subs to buy now so this week never runs dry at the last 24 hours' rate.
    var buy = 0
    /// Fleet's own last 24 hours, said only before cswap's log loads and the Burn row can.
    var lastDay: Double? = nil
    var body: some View {
        if buy > 0 {
            let lead = Text("Buy \(buy > 5 ? "5+" : "\(buy)") now").fontWeight(.semibold).foregroundStyle(Theme.red)
            ViewThatFits(in: .horizontal) {
                (lead + Text(" · today's pace runs dry; a new sub gives ≤\(Int(Runway.capPerHour))/h for ~\(Runway.capDays) days")).fixedSize()
                (lead + Text(" · today's pace runs dry")).fixedSize()
                lead.fixedSize()
            }
            .font(.callout).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
        }
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            ViewThatFits(in: .horizontal) {
                ForEach(Array(Header.lines(parts, keep: 1).enumerated()), id: \.offset) { _, line in line.fixedSize() }
            }
            .lineLimit(1)
            Spacer(minLength: 8)
            if !weeks.isEmpty {
                let (word, tint): (String, Color) = switch advice {
                case .add(let n): ("Add \(n)", Theme.amber)
                case .drop(let n): ("Drop \(n)", Theme.green)
                case .keep: ("Keep \(have)", Color.primary)
                }
                Text(word).fontWeight(.semibold).foregroundStyle(tint).fixedSize()
            }
        }
        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
    }

    /// The subs line's parts in the order a narrow line keeps them.
    private var parts: [Text] {
        var out = [Text("\(have) subs")]
        if let lastDay { out.append(Text("\(Format.short(lastDay)) pts last 24h")) }
        if !weeks.isEmpty {
            out.append(Text("past \(weeks.count) weeks needed ") +
                       Text(weeks.map { String(format: "%.1f", $0.subs) }.joined(separator: "  ")).fontWeight(.semibold).foregroundStyle(.primary))
        }
        return out
    }
}

struct SubRow: View {
    struct Widths { var name: CGFloat; var trailing: CGFloat }
    var sub: Sub
    var selected: Bool
    var widths: Widths
    /// Selects the row and opens its usage page. It sits on the row's parts, not around the whole row: a
    /// tap gesture around the Log in buttons took their clicks, so only a button's left edge worked.
    var onTap: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 10) {
                ServiceIcon(sub.kind, tint: sub.needsLogin || !sub.loginExpiredOn.isEmpty ? Theme.amber : .secondary)
                    .tip(sub.needsLogin ? "Login expired" : sub.loginExpiredOn.isEmpty ? "" : "Login expired on " + sub.loginExpiredOn.joined(separator: ", "))
                HStack(spacing: 4) {
                    Text(sub.label).fontWeight(.medium).lineLimit(1)
                    InUseMark(sub: sub)
                }
                .frame(width: widths.name, alignment: .leading)
                UsageBar(sub: sub)
                // At least the column's width, never cut: a countdown that outgrows it between refreshes takes the room from its bar.
                EachMinute { trailing.lineLimit(1).fixedSize() }.frame(minWidth: widths.trailing, alignment: .trailing)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)
            let lines = [Offer.rowLine(sub)].compactMap { $0 } + sub.extras
            if !lines.isEmpty {
                HStack(spacing: 8) {
                    EachMinute { Text(([Offer.rowLine(sub)].compactMap { $0 } + sub.extras).joined(separator: " · ")) }
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        .contentShape(Rectangle())
                        .onTapGesture(perform: onTap)
                }
                .padding(.leading, ServiceIcon.indent)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(selected ? Color.primary.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .padding(.horizontal, 6)
    }

    /// A full sub shows when it comes back and in how long; an open one shows what's left and when it resets.
    /// Under 24 hours the hours count says which day, so the time stands alone, never "tmrw".
    /// Past 24 hours the time rounds to the hour, as the count beside it does, after a two-letter weekday: "Su 11a · 51h",
    /// not "Sun 10:59am · 51h", which made this the widest row and took its width from every row's bar. The time ends
    /// in "a" or "p" at either distance.
    static func trailingText(_ sub: Sub, now: Date = .now) -> String {
        if sub.isFull, let reset = sub.weekReset {
            let hour = Date(timeIntervalSince1970: (reset.timeIntervalSince1970 / 3600).rounded() * 3600)
            let at = reset.timeIntervalSince(now) < 24 * 3600 ? Format.brief(reset) : Format.weekday(hour).prefix(2) + " " + Format.brief(hour)
            return at + " · " + Format.until(reset, now: now)
        }
        return "\(Int(sub.left))% left · \(resetText(sub, now: now))"
    }

    /// Time to the reset, or why there isn't one.
    static func resetText(_ sub: Sub, now: Date = .now) -> String {
        if let reset = sub.weekReset { return Format.until(reset, now: now) }
        if sub.needsLogin { return "log in" }
        return sub.unstarted ? "unstarted" : "—"
    }

    @ViewBuilder private var trailing: some View {
        if sub.isFull, sub.weekReset != nil {
            // Regular weight: only an open sub's percent is semibold.
            Text(Self.trailingText(sub)).foregroundStyle(.secondary)
        } else {
            (Text("\(Int(sub.left))%").fontWeight(.semibold) + Text(" left · \(Self.resetText(sub))").foregroundStyle(.secondary))
        }
    }
}

/// Redraws what it holds each minute, for a countdown in minutes (`Format.until`): the store alone redraws every 5.
struct EachMinute<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View { TimelineView(.everyMinute) { _ in content() } }
}

/// The closed Claude header's bars, as the menu bar item draws its accounts: one per account, most room first, red for the
/// week used over green for what's left, and a tick at even pace. An account that needs a login has no reading, so it's an empty track.
struct AccountBars: View {
    var subs: [Sub]
    var sorted = true
    static let height: CGFloat = 13
    var body: some View {
        let h = Self.height
        HStack(alignment: .bottom, spacing: 1) {
            ForEach(sorted ? subs.sorted { ($0.needsLogin ? -1 : $0.left) > ($1.needsLogin ? -1 : $1.left) } : subs) { sub in
                ZStack(alignment: .bottom) {
                    Rectangle().fill(sub.needsLogin || sub.weekUsed < 0 ? Theme.track : Theme.red)
                    if !sub.needsLogin, sub.weekUsed >= 0, sub.left > 0.5 {
                        Rectangle().fill(Theme.green).frame(height: max(2, h * sub.left / 100))
                    }
                }
                .frame(width: 3, height: h)
                .clipShape(RoundedRectangle(cornerRadius: 1))
                .overlay(alignment: .top) {
                    if let pace = sub.pace, !sub.needsLogin, sub.weekUsed >= 0 {
                        Rectangle().fill(.primary).frame(width: 4, height: 1).offset(y: h * (100 - min(100, max(0, pace))) / 100 - 0.5)
                    }
                }
            }
        }
        .frame(height: h)
        .accessibilityHidden(true)
    }
}

/// Beside a Claude sub's name: a solid dot on the account cswap gives new sessions, and a ring on any other
/// account whose weekly use rose in the last hour. The hover gives the hour's points.
struct InUseMark: View {
    var sub: Sub
    var body: some View {
        if sub.active || sub.lastHour != nil {
            Group {
                if sub.active { Circle().fill(Theme.claude) } else { Circle().strokeBorder(Theme.claude, lineWidth: 1.5) }
            }
            .frame(width: 6, height: 6)
            .tip(sub.lastHour.map { "+\(Self.points($0)) pts last hour" } ?? "")
        }
    }

    static func points(_ p: Double) -> String { p < 10 && p.rounded() != p ? String(format: "%.1f", p) : "\(Int(p.rounded()))" }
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
        // The full email first: the short names stop saying which account is which once there are a dozen.
        var out: [String] = sub.email.map { [$0] } ?? []
        if let s = sub.sessionUsed { out.append("Session \(Int(s))%" + (sub.sessionReset.map { " · resets \(Format.time($0))" } ?? "")) }
        if let f = sub.fableUsed { out.append("Fable \(Int(f))%" + (sub.fableReset.map { " · resets \(Format.when($0))" } ?? "")) }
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
