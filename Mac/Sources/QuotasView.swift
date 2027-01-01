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
    /// The Spend card's split by who started it, for whether the Burn row picks the window.
    var startedBy: ((Bool, Date?, Double?) -> AnyView)? = nil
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
    @State private var revealed = false
    private var shown: String? { hovered ?? expanded }
    @State private var extra: Int?
    @State private var day: String?
    @State private var contentHeight: CGFloat = 600

    init(store: QuotasStore, live: LiveStore? = nil, spendALand: AnyView? = nil, startedBy: ((Bool, Date?, Double?) -> AnyView)? = nil, scrolls: Bool = true, initialExpanded: String? = nil,
         headerOnly: Bool = false) {
        self.store = store
        self.headerOnly = headerOnly
        self.live = live
        self.spendALand = spendALand
        self.startedBy = startedBy
        self.scrolls = scrolls
        _selected = State(initialValue: initialExpanded)
        _expanded = State(initialValue: initialExpanded)
    }
    @FocusState private var focused: Bool
    /// The runway card's rate window, so the header's "dry" agrees with the chart.
    @AppStorage("runwayMinutes") private var runwayMinutes = TimeRange.d1.minutes
    @Environment(\.popoverWiden) private var widen
    @Environment(\.popoverWidth) private var roomy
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
            // The closed card's total has today's live spend too, as the open chart's does.
            let days = today.map { QuotasStore.overlay(store.spendHistory, [Archive.dayName(.now): $0.soFar]) } ?? store.spendHistory
            // With no live ledger, a 30d or 90d pick still draws its days from the spend history.
            if live != nil || daily != nil { LiveSpend(live: live, days: days, burn: store.burn, band: store.band, daily: daily, startedBy: started, pick: picksWindow ? nil : TimeRange.d30.minutes).padding(.horizontal, 10) }
            // What that spend bought: dollars a land and its split by phase.
            if let spendALand { spendALand.padding(.horizontal, 10) }
            // Pace between spend now and the runway.
            // It reads the window picked in the Burn row, as the runway and the menu bar do.
            if let band = store.band, let rate = store.paceRate {
                let past = PaceChart.past(store.burnSteps, now: store.burn?.now ?? .now, since: store.burn?.since, dark: store.burn?.dark)
                PaceSection(band: band, now: rate.perHour, window: rate.minutes, past: past, edges: store.pastBand ?? [], unread: paceUnread, lost: store.expiring).padding(.horizontal, 10)
            }
            // Nothing read yet, or a Mac with no accounts, draws no section, rather than a forecast and $0 made from nothing.
            if !store.claude.isEmpty {
                insights(.runway, today).padding(.horizontal, 10)
                section("Claude accounts · \(store.claude.count)", store.claude)
            }
            if !store.others.isEmpty { section(store.claude.isEmpty ? "Accounts" : "Other accounts", store.others) }
            UpdateRow().padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 10)
            // The key's hint comes last, since it shows only while ⌘ is down and would push the version aside.
            HStack(alignment: .lastTextBaseline, spacing: 6) {
                HStack(alignment: .lastTextBaseline, spacing: 4) { Text(fetched).monospacedDigit(); FooterVersion(); PairPhoneButton() }
                KeyHint("Refresh", "r").foregroundStyle(.secondary)
            }
            .font(.caption2).foregroundStyle(.tertiary)
            .padding(.horizontal, 14).padding(.bottom, 8)
    }

    /// Who started a bar's dollars, given a time in it and, for a day, what it cost, over the Spend card's window.
    private var started: ((Date?, Double?) -> AnyView)? {
        let picks = picksWindow
        return startedBy.map { make in { make(picks, $0, $1) } }
    }

    private func insights(_ part: InsightsSections.Part, _ today: (soFar: Double, projected: Double)?) -> some View {
        InsightsSections(store: store, extra: extraBinding.wrappedValue, day: day, version: store.version,
                         setExtra: { extra = $0 }, setDay: { day = $0 }, startedBy: started, todaySoFar: today?.soFar, todayProjected: today?.projected, part: part)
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
        .frame(width: roomy ?? 420 * widen)
        .rollsNumbers()
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear {
            focused = true
            // Once, not each time the popover opens: a section he closed over an open curve stays closed.
            if !revealed, let expanded { reveal(expanded) }
            revealed = true
            if selected == nil { selected = store.all.first(where: \.active)?.id ?? store.all.first?.id }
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
        .onKeyPress(keys: [.downArrow, .upArrow, .leftArrow, .rightArrow, "j", "k", "h", "l", .return, .space, .escape], phases: .down) { press in
            handle(press)
        }
        .popoverKeys(phone: "r+=-") { keys }
    }

    /// The keys with something on screen to draw them on; `handle` has the arrows and the rest.
    private var keys: [PopoverKey] {
        [PopoverKey(key: "r", name: "Refresh", command: true) { Task { await store.refreshUsage(); await store.refreshSpend() } },
                PopoverKey(key: "+", name: "One more sub") { addSub(1) }, PopoverKey(key: "=", name: "One more sub") { addSub(1) },
                PopoverKey(key: "-", name: "One less sub") { addSub(-1) }]
    }

    private func addSub(_ n: Int) { extra = min(5, max(0, extraBinding.wrappedValue + n)) }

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

    /// A band zone's color for a signed number: red over, green at or under, so a minus reads green. Until then under the floor was amber, which the number, read against the ceiling, never showed;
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
        let usageRead: String = store.updatedAt.map {
            Self.usageRead($0, oldest: Sub.oldestRead(store.all.filter { !$0.needsLogin }, readAt: store.readAt))
        } ?? "Usage not read"
        let usage: String = store.refreshing ? "Usage updating…" : usageRead
        let spend: String = store.spendUpdatedAt.map { "spend \(Format.time($0))" } ?? (store.spendLoading ? "spend loading…" : "spend not read")
        // Said once: in the headline when there's no reading to lead with.
        let problem: String = headlinesProblem ? "" : store.problem.map { " · \($0)" } ?? ""
        return "\(usage) · \(spend)\(problem)"
    }

    /// A refresh keeps the last reading of an account it couldn't read, so an old one says so beside the refresh's time.
    static func usageRead(_ at: Date, oldest: Date?) -> String {
        let usage = "Usage \(Format.time(at))"
        guard let oldest, at.timeIntervalSince(oldest) > Sub.oldRead else { return usage }
        return usage + (oldest == .distantPast ? ", some not read" : ", some from \(LoginNotice.past(oldest, now: at))")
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
        let dead = subs.filter { $0.loginExpired }
        guard let one = dead.first else { return nil }
        return dead.count > 1 ? "\(dead.count) logins" : "\(one.label) login"
    }

    /// Each expired login and where: "Test A: here, Nova".
    static func loginWhere(_ subs: [Sub]) -> String {
        subs.filter { $0.loginExpired }
            .map { "\($0.label): " + (($0.needsLogin && $0.disabled != true ? ["here"] : []) + $0.loginExpiredOn).joined(separator: ", ") }
            .joined(separator: "; ")
    }

    private func section(_ title: String, _ subs: [Sub], openAI: Bool = false) -> some View {
        let key = String(title.prefix { $0 != " " }), open = isOpen(key)
        let openAIBar: [Sub] = [], room: [Double] = [], roomColors: [Color] = [], words: [String] = []
        let columns = widths
        // The band counts Claude only, and a Codex account can share a Claude one's name.
        let lost = key == "Claude" ? store.expiring?.now ?? [:] : [:]
        return VStack(alignment: .leading, spacing: 0) {
            Button { folds.click(key, from: open) } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    SectionTitle(title)
                    FoldChevron(open: open)
                    Spacer(minLength: 8)
                    // Open, the rows show each account, so the header shows only what their colors mean. Other's says it only
                    // while Claude's, right above, doesn't.
                    if open, key == "Claude" || (!(isOpen("Claude") && store.claude.contains { $0.used2h != nil }) && subs.contains { $0.used2h != nil }) {
                        RecentUse.Key(starts: subs.contains { $0.takesNew == true }, used: subs.contains { $0.used2h != nil },
                                      expires: subs.contains { Band.lost($0, in: lost) != nil })
                    }
                    if !open {
                        let dead = subs.contains { $0.loginExpired }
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
                SubRow(sub: sub, selected: sub.id == selected, widths: columns, expiring: Band.lost(sub, in: lost) ?? 0, unread: unread(sub)) {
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
                        SubDetail(sub: sub, curve: store.curves[sub.id] ?? [], expiring: Band.lost(sub, in: lost) ?? 0, unread: unread(sub))
                            .frame(width: 340 * widen).padding(16)
                    }
            }
            }.fadesIn() }
        }
        .padding(.bottom, 6)
    }


    /// Whether most of the window an account's current rate covers went unread: by cswap, or for Codex and Devin by Fleet.
    private func unread(_ sub: Sub) -> Bool {
        sub.kind == .claude ? store.burn?.darkens(Burn.current) ?? false
            : Self.unread(readAt: sub.readAt ?? store.readAt[sub.kind], updatedAt: store.updatedAt)
    }
    /// Against the store's last refresh, not the clock: a phone's copy is as old as its toast says.
    static func unread(readAt: Date?, updatedAt: Date?) -> Bool {
        guard let readAt, let updatedAt else { return false }
        return updatedAt.timeIntervalSince(readAt) > Double(Burn.current) * 30
    }
    /// The pace averages 4 hours, so a short gap leaves it standing. Once the chart's last hour is unread, it isn't known.
    private var paceUnread: Date? { store.burn?.paceUnread }

    /// The columns the Claude and Other folds share, so the bars take the rest. The name's holds the longest name,
    /// up to about 8 characters, then room for RecentUse's numbers whether or not any account has some:
    /// sized to what was there, every bar moved 53 points when the first numbers came in.
    /// Bills sizes its own (`costWidths`): the rented Macs' "$000.00, renews Jan 00" is 60 points wider than any
    /// sub's text, and shared columns took that from every Claude bar.
    private var widths: SubRow.Widths {
        let name = PlatformFont.systemFont(ofSize: Platform.bodySize, weight: .medium)
        let trail = PlatformFont.systemFont(ofSize: Platform.bodySize, weight: .semibold)
        func w(_ s: String, _ f: PlatformFont) -> CGFloat { ceil((s as NSString).size(withAttributes: [.font: f]).width) }
        let extraTrail: [CGFloat] = []
        let small = PlatformFont.monospacedDigitSystemFont(ofSize: PlatformFont.preferredFont(forTextStyle: .caption1).pointSize, weight: .regular)
        let used = (["8.8"] + store.all.compactMap { $0.used2h.map(RecentUse.points) }).map { w($0, small) }.max()! + 4
        let rate = (["8.8/h"] + store.all.compactMap { RecentUse.rate($0, unread: unread($0)) }).map { w($0, small) }.max()! + 7
        let longest = store.all.map { w($0.label, name) }.max() ?? 0
        return SubRow.Widths(
            name: min(max(longest, w("OpenAI", name)), w("00000000", name)) + 2 + used + rate
                // Room for the triangle beside a name while any login is out, on every row, so the bars still start together.
                + (store.all.contains(where: \.loginOut) ? LoginMark.gap + LoginMark.width : 0),
            // Measured a refresh ahead too: "2h" turning into "90m" is wider, and the columns are sized once per refresh.
            trailing: ((store.all.flatMap { s in [0, 360].map { w(SubRow.trailingText(s, now: .now.addingTimeInterval($0)), trail) } } + extraTrail).max() ?? 90) + 2,
            used: used, rate: rate)
    }


    // MARK: keys

    private func handle(_ press: KeyPress) -> KeyPress.Result {
        let ids = store.all.map(\.id)
        let i = selected.flatMap { ids.firstIndex(of: $0) }
        if press.modifiers.contains(.command) { return .ignored }
        switch press.key {
        case .downArrow, "j": move(to: i.map { min(ids.count - 1, $0 + 1) } ?? 0, ids)
        case .upArrow, "k": move(to: i.map { max(0, $0 - 1) } ?? 0, ids)
        case .leftArrow, "h", .rightArrow, "l":
            guard let n = dailyDays else { return .ignored }
            let keys = InsightsSections.dailyKeys(store, n)
            guard !keys.isEmpty else { return .ignored }
            // The first press opens today's menu, the next ones step from it.
            guard let at = day.flatMap({ keys.firstIndex(of: $0) }) else { day = keys.last; return .handled }
            let step = (press.key == .leftArrow || press.key == "h") ? -1 : 1
            day = keys[min(keys.count - 1, max(0, at + step))]
        case .return, .space:
            guard let selected else { return .ignored }
            reveal(selected)
            expanded = expanded == selected ? nil : selected
        case .escape:
            if day != nil { day = nil; return .handled }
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
/// Closed, one small meter: the last 4 hours, whatever window is picked (Burn.recent), against the band, and how many more
/// workspaces fit. Open, the last day's hours
/// run into the band (PaceChart), since a rate alone didn't say whether it was right; the accounts' rows show what expires, which was
/// a table of every reset here until 2026-12-25 (user: "do we really need to have all those individual account things").
struct PaceSection: View {
    var band: Band
    /// Points an hour lately.
    var now: Double
    /// Over how long, in minutes: Burn.recent, or longer while cswap's reads fail.
    var window: Int
    /// The last day's hours, oldest first (PaceChart.past).
    var past: [Double?]
    /// The range at each of them (Band.past); empty from a Mac that doesn't send it.
    var edges: [Band.Edges?] = []
    /// Since when cswap's reads fail, once that's long enough that the pace isn't known: it gets no verdict.
    var unread: Date? = nil
    /// What the last 24 hours' pace leaves to expire (QuotasStore.expiring).
    var lost: (now: [String: Double], later: Double)? = nil

    private func rate(_ v: Double) -> String { String(format: "%.1f", v) }

    var body: some View {
        // Closed by default: the menu bar's color already says where the pace sits.
        let lately = unread != nil && now <= 0 ? Text("") : Text(rate(now)).fontWeight(.semibold).foregroundStyle(color)
            + Text(" pts/h last \(TimeRange(rawValue: window)?.label ?? "\(window / 60)h") · ")
        let zone = Text(word).foregroundStyle(color)
        // Closed, what the floor is and when it ends, since it can halve within hours.
        let need = band.legs.first.flatMap { leg in
            unread != nil || band.zoneNow(now) == .over ? nil : Text("needs ") + Text(rate(leg.needed)).fontWeight(.semibold) + Text(" for \(Format.span(hours: leg.lasts))")
        }
        // Open, the chart has the band's numbers but not the rate, so that stays.
        Card(title: "Pace band", opens: false, summary: {
            if unread == nil { MiniMeter(value: now, floor: band.floor, ceiling: band.ceilingNow) }
            (lately + (need ?? zone)).foregroundStyle(.secondary).monospacedDigit()
        }, note: { (lately + zone).foregroundStyle(.secondary).monospacedDigit() }) {
            VStack(alignment: .leading, spacing: 8) {
                PaceChart(band: band, now: now, window: Double(window) / 60, past: past, edges: edges, color: color, unread: unread != nil)
                if let hours { hours }
                if unread == nil, let expires { Text(expires) }
                if let free { Text(free).lineLimit(2) }
            }
            .font(.callout).foregroundStyle(.secondary).monospacedDigit()
        }
    }

    /// How many of the last day's hours fell over, inside and under their own range.
    private var hours: Text? {
        let zones = PaceChart.zones(past, edges).compactMap { $0 }
        guard !zones.isEmpty else { return nil }
        let parts = [(Band.Zone.over, "over"), (.inside, "on pace"), (.under, "under")].compactMap { zone, word -> Text? in
            let n = zones.filter { $0 == zone }.count
            return n == 0 ? nil : Text("\(n)h").fontWeight(.semibold).foregroundStyle(PaceChart.color(zone)) + Text(" \(word)")
        }
        return parts.dropFirst().reduce(Text("Last \(past.count)h: ") + parts[0]) { $0 + Text(" · ") + $1 }
    }


    /// What the last day's pace loses, which the accounts' rows show in amber.
    private var expires: String? {
        guard let lost else { return nil }
        let here = lost.now.values.reduce(0, +)
        let later = lost.later > 0.5 ? "\(Format.short(lost.later)) of the points free resets give back" : nil
        guard here > 0.5 else { return later.map { "At the last 24 hours' pace \($0) expire." } }
        return "At the last 24 hours' pace \(Format.short(here)) pts expire: amber on the accounts below." + (later.map { " So do \($0)." } ?? "")
    }

    /// What the ceiling counts on while free resets are unused.
    private var free: String? {
        let resets = band.resets
        guard let last = resets.last else { return nil }
        let count = resets.count == 1 ? "the free reset being" : "all \(resets.count) free resets being"
        return "The top of the green counts on \(count) used by \(Format.when(last.reset))."
    }


    private var color: Color {
        if unread != nil { return .secondary }
        return switch band.zoneNow(now) { case .under: Theme.amber; case .inside: Theme.green; case .over: Theme.red }
    }
    var word: String {
        if let unread { return "unread since \(Format.when(unread))" }
        return switch band.zoneNow(now) { case .under: "\(rate(band.floor - now))/h too slow"; case .inside: "on pace"; case .over: "\(rate(now - band.ceilingNow))/h too fast" }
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

/// The left of every row in the accounts and Bills folds: its icon or dot, then its name in a column of a set width. A name
/// too long for the column fades out at its end, where an ellipsis would take a letter or two more.
struct RowName<Mark: View>: View {
    var name: String
    var width: CGFloat
    /// The account whose login is out, for the red triangle right after its name.
    var login: Sub?
    var mark: Mark

    init(_ name: String, width: CGFloat, login: Sub? = nil, @ViewBuilder mark: () -> Mark) {
        self.name = name
        self.width = width
        self.login = login
        self.mark = mark()
    }

    var body: some View {
        HStack(spacing: ServiceIcon.gap) {
            mark.frame(width: ServiceIcon.size)
            HStack(spacing: LoginMark.gap) {
                ViewThatFits(in: .horizontal) {
                    text
                    text.frame(width: width - (login == nil ? 0 : LoginMark.gap + LoginMark.width), alignment: .leading)
                        .mask(alignment: .leading) {
                            HStack(spacing: 0) {
                                Rectangle().fill(Theme.ink)
                                LinearGradient(colors: [Theme.ink, Theme.ink.opacity(0)], startPoint: .leading, endPoint: .trailing).frame(width: 16)
                            }
                        }
                }
                // Laid out first: offered half the width, ViewThatFits fades a name that fits.
                if let login { LoginMark(sub: login).layoutPriority(1) }
            }
            .frame(width: width, alignment: .leading)
        }
    }

    private var text: some View { Text(name).fontWeight(.medium).lineLimit(1).fixedSize() }
}

struct SubRow: View {
    /// `name` is everything between the icon and the bar. `used` and `rate`, RecentUse's two columns, come out of its end
    /// on a row that has them, so every bar in the folds starts at the same place whatever its row shows.
    struct Widths {
        var name: CGFloat, trailing: CGFloat, used: CGFloat = 0, rate: CGFloat = 0
    }
    var sub: Sub
    var selected: Bool
    var widths: Widths
    /// Points that expire at the last 24 hours' pace (QuotasStore.expiring).
    var expiring = 0.0
    /// cswap's reads are failing (RecentUse).
    var unread = false
    /// Selects the row and opens its usage page.
    var onTap: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 10) {
                HStack(spacing: 0) {
                    let recent = widths.used > 0 && (sub.used2h != nil || RecentUse.rate(sub, unread: unread) != nil)
                    RowName(sub.label, width: widths.name - (recent ? widths.used + widths.rate : 0), login: sub.loginOut ? sub : nil) {
                        ServiceIcon(sub.kind, tint: sub.takesNew == true ? Theme.claude : .secondary)
                    }
                    if recent { RecentUse(sub: sub, widths: widths, unread: unread) }
                }
                UsageBar(sub: sub, expiring: expiring)
                // At least the column's width, never cut: a countdown that outgrows it between refreshes takes the room from its bar.
                EachMinute { trailing.lineLimit(1).fixedSize() }.frame(minWidth: widths.trailing, alignment: .trailing)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)
            let lines = [Offer.rowLine(sub)].compactMap { $0 } + sub.extras
            if !lines.isEmpty {
                EachMinute { Text(([Offer.rowLine(sub)].compactMap { $0 } + sub.extras).joined(separator: " · ")) }
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onTap)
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
        if sub.needsLogin { return "no login" }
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
                .clipShape(BarShape())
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

/// An account's recent use beside its name: the points it used in the last 2 hours, the color of their part of the bar,
/// and its rate over the last 20 minutes. They replaced a dot on cswap's default login and a ring on an account used in
/// the last hour.
struct RecentUse: View {
    var sub: Sub
    var widths: SubRow.Widths
    /// Its reads are failing, so the rate isn't known.
    var unread = false
    var body: some View {
        HStack(spacing: 0) {
            Text(sub.used2h.map(Self.points) ?? "").foregroundStyle(Theme.used2h).frame(width: widths.used, alignment: .trailing)
            Text(Self.rate(sub, unread: unread) ?? "").foregroundStyle(.primary).frame(width: widths.rate, alignment: .trailing)
        }
        .font(.caption).monospacedDigit().lineLimit(1)
    }

    /// What the rows' colors mean, one word or two each. A narrow header drops the last whole.
    struct Key: View {
        var starts: Bool, used: Bool, expires: Bool
        var body: some View {
            let all = [starts ? Text("new sessions").foregroundStyle(Theme.claude) : nil,
                       used ? Text("used 2h").foregroundStyle(Theme.used2h) : nil,
                       used ? Text("now").foregroundStyle(.primary) : nil,
                       expires ? Text("expires").foregroundStyle(Theme.amber) : nil].compactMap { $0 }
            ViewThatFits(in: .horizontal) {
                ForEach(Array(Header.lines(all, keep: 1).enumerated()), id: \.offset) { _, line in line.fixedSize() }
            }
            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    static func points(_ p: Double) -> String { p < 10 && p.rounded() != p ? String(format: "%.1f", p) : "\(Int(p.rounded()))" }
    /// Nil for an account with no use lately. One used within 2 hours whose last 20 minutes went unread says so.
    static func rate(_ sub: Sub, unread: Bool) -> String? {
        if unread { return sub.used2h == nil ? nil : "?/h" }
        return sub.rateNow.map { points($0) + "/h" }
    }
}

/// An account's details, which hovering its row opens: what's left, a login that's out, the week's curve against even
/// pace, and its limits as bars.
struct SubDetail: View {
    var sub: Sub
    var curve: [UsagePoint]
    /// Points that expire at the last 24 hours' pace (QuotasStore.expiring).
    var expiring = 0.0
    /// cswap's reads are failing (RecentUse).
    var unread = false

    /// The curve as far as it was read: a login that's out has nothing after its last reading.
    static func known(_ sub: Sub, _ curve: [UsagePoint]) -> [UsagePoint] {
        guard sub.needsLogin, let at = sub.lastGood else { return curve }
        return curve.filter { $0.at <= at }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if sub.loginOut { LoginBox(sub: sub) }
            if let start = sub.windowStart, let reset = sub.weekReset, let last = Self.known(sub, curve).last { chart(Self.known(sub, curve), start, reset, last, unused: sub.needsLogin ? 0 : expiring) }
            let says = Self.verdict(sub, curve: curve)
            let expiring = sub.needsLogin ? 0 : expiring
            if says != nil || expiring > 0.5 {
                // Each line starts with the mark it explains on the chart.
                VStack(alignment: .leading, spacing: 6) {
                    if expiring > 0.5 {
                        line(Rectangle().fill(Theme.amber).frame(width: 4, height: 12), Text(Self.unused(expiring)).fontWeight(.semibold).foregroundStyle(Theme.amber)
                            + Text(" if all accounts together keep the last 24 hours' pace").foregroundStyle(.secondary))
                    }
                    if let says {
                        let text = Text(says.0).fontWeight(.semibold) + Text(says.1).foregroundStyle(.secondary)
                        if says.1.hasSuffix("even pace") { line(PaceDash(), text) } else { text.fixedSize(horizontal: false, vertical: true) }
                    }
                }
                .font(.callout)
            }
            if hasRows { Divider(); rows }
        }
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func line(_ mark: some View, _ text: Text) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(" ").frame(width: 14).overlay { mark }.accessibilityHidden(true)
            text.fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The chart's even-pace line, beside the words about it.
    private struct PaceDash: View {
        var body: some View {
            HStack(spacing: 3) { ForEach(0..<3, id: \.self) { _ in Rectangle().fill(.secondary).frame(width: 3, height: 1) } }
        }
    }

    /// What the week ends with, in the header's percent.
    static func unused(_ expiring: Double) -> String { "\(max(1, Int(expiring.rounded())))% will expire unused" }

    private var name: String {
        switch sub.kind {
        case .claude, .devin: sub.label
        case .codex: sub.label == "Codex" ? "Codex" : "Codex \(sub.label)"
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 9) {
            ServiceIcon(sub.kind, tint: sub.takesNew == true ? Theme.claude : .secondary).padding(.top, 2)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.headline)
                // The full address too: the short names stop saying which account is which once there are a dozen.
                if let email = sub.email { Text(email).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 1) {
                // With the login out here, the last reading is the line under the curve, with its time.
                Text(sub.needsLogin ? "unknown" : "\(Int(sub.left))% left").font(.headline)
                if let reset = sub.weekReset {
                    EachMinute { Text("resets \(Format.when(reset)) · \(Format.until(reset))") }.font(.caption).foregroundStyle(.secondary)
                }
            }
            .fixedSize()
        }
    }

    private func chart(_ curve: [UsagePoint], _ start: Date, _ reset: Date, _ last: UsagePoint, unused: Double) -> some View {
        let color = Theme.color(sub.status)
        // Percent left, counting down from 100; the dashed line is even pace.
        return Chart {
            ForEach(Array(curve.enumerated()), id: \.offset) { _, p in
                AreaMark(x: .value("t", p.at), yStart: .value("none", 0), yEnd: .value("left", 100 - p.used))
                    .foregroundStyle(color.opacity(0.13))
            }
            ForEach([(start, 100.0), (reset, 0.0)], id: \.1) { t, v in
                LineMark(x: .value("t", t), y: .value("left", v), series: .value("s", "pace"))
                    .foregroundStyle(Color.secondary).lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 4]))
            }
            ForEach(Array(curve.enumerated()), id: \.offset) { _, p in
                LineMark(x: .value("t", p.at), y: .value("left", 100 - p.used), series: .value("s", "left"))
                    .foregroundStyle(color)
                    .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
            }
            if unused > 0.5 {
                // What would still be there when it expires: at the week's end, or at an unused free reset's.
                RuleMark(x: .value("t", min(reset, Offer.deadline(sub, now: .now) ?? reset)), yStart: .value("none", 0), yEnd: .value("left", unused))
                    .foregroundStyle(Theme.amber).lineStyle(StrokeStyle(lineWidth: 4))
                    .offset(x: -2)  // Inside the plot: a line is drawn half on each side of its time.
            }
            PointMark(x: .value("t", last.at), y: .value("left", 100 - last.used)).foregroundStyle(color).symbolSize(55)
            if let at = Self.refill(curve) {
                // Primary ink: inside a chart, secondary is a flat gray that a bright window behind the glass drowns.
                // Before the climb, where the curve is low, unless the week's edge is there.
                let early = at.timeIntervalSince(start) < 0.2 * reset.timeIntervalSince(start)
                PointMark(x: .value("t", at), y: .value("left", 92)).symbolSize(0)
                    .annotation(position: early ? .trailing : .leading, spacing: 6) { Text("reset").font(.caption2).foregroundStyle(Color.primary.opacity(0.8)) }
            }
        }
        .chartXScale(domain: start...reset)
        .chartYScale(domain: 0...100)
        .chartYAxis {
            AxisMarks(position: .trailing, values: [0, 50, 100]) { v in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                AxisValueLabel { if let n = v.as(Int.self) { Text("\(n)%") } }
            }
        }
        .chartXAxis {
            AxisMarks(values: Self.midnights(start, reset)) { v in
                AxisValueLabel(anchor: .top) { if let d = v.as(Date.self) { Text(Format.weekday(d).prefix(2)) } }
            }
        }
        .frame(height: 120)
    }

    /// Each midnight inside the week.
    static func midnights(_ start: Date, _ end: Date, calendar: Calendar = .current) -> [Date] {
        var out: [Date] = [], day = calendar.startOfDay(for: start)
        while let next = calendar.date(byAdding: .day, value: 1, to: day), next < end {
            out.append(next)
            day = next
        }
        return out
    }

    /// When the week was last given back before its reset: the newest reading well under the one before it.
    static func refill(_ curve: [UsagePoint]) -> Date? {
        Array(zip(curve, curve.dropFirst())).last { $0.used - $1.used >= 10 }?.1.at
    }

    /// When the sub last filled up: after a reset inside the week, not the time it ran out before it.
    static func ranOut(_ curve: [UsagePoint]) -> Date? {
        let after = curve.lastIndex { $0.used < 98 }.map { $0 + 1 } ?? 0
        return after < curve.count ? curve[after].at : nil
    }

    /// The line under the curve: what it leads with, then the rest.
    static func verdict(_ sub: Sub, curve: [UsagePoint], now: Date = .now) -> (String, String)? {
        if sub.needsLogin {
            return sub.weekReset == nil ? nil : ("\(Int(sub.left))% left", " at the last reading" + (sub.lastGood.map { ", \(LoginNotice.past($0, now: now))" } ?? ""))
        }
        if sub.isFull { return ranOut(curve).map { ("Ran out", " \(LoginNotice.past($0, now: now))") } }
        if sub.unstarted { return ("Not started.", " The week begins with this account's first message.") }
        guard let pace = sub.pace, sub.weekReset != nil else { return nil }
        // Where the dashes are now, in the header's percent: a difference read as a share, and "6 pts under" sat beside a line
        // above the dashes.
        return ("\(Int((100 - min(100, max(0, pace))).rounded()))% left", " now would be even pace")
    }

    private var hasRows: Bool { !sub.needsLogin && (sub.used2h != nil || sub.sessionUsed != nil || sub.fableUsed != nil) }

    private var rows: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
            if let used = sub.used2h {
                GridRow {
                    Text("Recent").foregroundStyle(.secondary)
                    (Text("\(RecentUse.points(used))% used").fontWeight(.semibold).foregroundStyle(Theme.used2h) + Text(" in 2h").foregroundStyle(.secondary)
                        + (RecentUse.rate(sub, unread: unread).map { Text(" · ").foregroundStyle(.secondary) + Text($0.replacing("/h", with: "%/h")).fontWeight(.semibold) + Text(" now").foregroundStyle(.secondary) } ?? Text("")))
                        .frame(maxWidth: .infinity, alignment: .trailing).gridCellColumns(2)
                }
            }
            if let used = sub.sessionUsed {
                limit(sub.kind == .devin ? "Session" : "5 hours", used, Theme.session, reset: sub.sessionReset)
            }
            if let used = sub.fableUsed {
                // Fable's week nearly always ends with the account's, which the header says.
                limit("Fable", used, Theme.fable, reset: sub.fableReset.flatMap { r in abs(r.timeIntervalSince(sub.weekReset ?? .distantPast)) > 3600 ? r : nil })
            }
        }
        .font(.callout)
    }

    private func limit(_ name: String, _ used: Double, _ color: Color, reset: Date?) -> some View {
        GridRow {
            Text(name).foregroundStyle(.secondary)
            GeometryReader { g in
                Capsule().fill(Theme.track).overlay(alignment: .leading) {
                    Capsule().fill(color).frame(width: g.size.width * min(max(used, 0), 100) / 100)
                }
            }
            .frame(height: 5)
            // Used, since the bar fills with use: "100% left" beside an empty bar read as a contradiction.
            (Text("\(Int(min(100, max(0, used)).rounded(.up)))%").fontWeight(.semibold) + Text(" used" + (reset.flatMap { $0 > .now ? " · \(Format.when($0))" : nil } ?? "")).foregroundStyle(.secondary))
                .fixedSize().gridColumnAlignment(.trailing)
        }
    }
}
