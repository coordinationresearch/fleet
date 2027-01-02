import Charts
import SwiftUI

/// The Pipeline popover: the header's counts, then sections that fold to one line with their numbers and
/// a small graphic, as the Macs popover's do. Lands and Working start open.
struct PipelineView: View {
    var store: PipelineStore
    var scrolls = true
    /// Every section open, for snapshots.
    var expandAll = false
    /// Every section closed, for a snapshot of the headers.
    var closeAll = false
    /// The cloud row under the pointer, whose details show in a side popover.
    @State private var hovered: String?
    /// The cloud list shows its first few rows until this is on.
    @State private var allCloud = false
    /// The cloud rows under Agents' Cloud line, closed until clicked; closed, its squares and counts say what's inside.
    @AppStorage("pipelineCloudOpen") private var cloudOpen = false
    /// The range both charts show (a TimeRange in minutes), picked in the header's range row. Merges draw
    /// merge times by 5 minutes up to 2h, fleet.py's rolling hours up to 24h, the history by hour for 7d, and by
    /// day for 30d and longer (90 at most).
    @AppStorage("pipelineRange") private var rangeMinutes = TimeRange.h2.minutes
    private var range: TimeRange { TimeRange(rawValue: rangeMinutes) ?? .h2 }
    var folds = FoldState("Pipeline")
    /// The Merged bar under the pointer, as its offset from the newest slot (0), whose breakdown shows beside the popover.
    @State private var mergeHover: Int?
    @State private var contentHeight: CGFloat = 500
    /// The stage Flow's header and chart show, picked in its chart.
    @AppStorage("flowStage") private var flowStage = "landing"
    @Environment(\.popoverWiden) private var widen
    @Environment(\.popoverWidth) private var roomy
    @Environment(\.demoPanel) private var demoPanel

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
        .focusEffectDisabled()
        // Rows are links; without this the first one shows a focus ring when the popover opens.
        .focusEffectDisabled()
        .task {
            // The phone's -demoPanel blockers and landing open just that folded section.
            if demoPanel == "blockers" { folds.bring("Blockers"); return }
            if demoPanel == "landing" { folds.bring("Landing"); return }
            // A demo screenshot on the phone opens the newest Merged bar's breakdown or the first cloud session's detail
            // once the screen has read its parts.
            guard demoPanel == "merge" || demoPanel == "cloud" else { return }
            try? await Task.sleep(for: .seconds(2))
            if demoPanel == "merge" { mergeHover = 0 }
        }
    }


    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            notices
            if let r = store.reading {
                header(r).padding(14)
                if let note = Self.absentNote(r) {
                    Text(note).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 14)
                }
                // Lands first, right under the tiles that count them, so the chart sits by the sparklines it shares. Its timings under it, then what's live, then the rest closed, so
                // every popover opens at about the same height.
                VStack(alignment: .leading, spacing: SectionTitle.gap) {
                    merges(r)
                    // How long those lands took and what waits to land, under the lands.
                    landingSection(r)
                    agents(r)
                    // Every workspace by stage, under the sessions at work. ParaDev lists them.
                    if r.has("ParaDev") { workspacesSection }
                    // What held the sessions up, with what waits on him. The stage log it reads names ParaDev workspaces.
                    if r.has("ParaDev") { blockersSection }
                    sessions
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
            } else {
                Text(store.refreshing ? "Reading fleet.py…" : (store.problem ?? "No reading yet"))
                    .foregroundStyle(.secondary).padding(14)
            }
            LauncherRow().padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 2)
            UpdateRow().padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 2)
            HStack(alignment: .lastTextBaseline, spacing: 4) {
                Text(footer).font(.caption2).foregroundStyle(.tertiary).monospacedDigit()
                FooterVersion(follows: !footer.isEmpty)
                PairPhoneButton()
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
        }
    }

    /// The tools this Mac lacks, said once and in no state's color: without gh the bars count main's lands alone, and
    /// without ParaDev the waits and workspaces it would list are left out. Nil with both.
    nonisolated static func absentNote(_ r: PipelineReading) -> String? {
        let parts = [r.has("gh") ? nil : "gh isn't installed, so the bars count main's lands alone",
                     r.has("ParaDev") ? nil : "ParaDev isn't installed, so waits and workspaces aren't shown"].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ". ") + "."
    }

    /// What sends no banner but still needs seeing, each line only while it has something to say: a Mac whose default
    /// model live.py couldn't put back on Opus, which also draws the menu bar item's amber line. A default it put back
    /// shows nothing: nothing is left to do.
    @ViewBuilder private var notices: some View {
        let drift = store.live.series?.modelDrift ?? []
        let shows = !drift.isEmpty
        if shows {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(drift, id: \.host) { d in
                    HStack(spacing: 6) {
                        Circle().fill(Theme.amber).frame(width: 6, height: 6)
                        Text(Self.driftLine(d)).font(.caption).fixedSize()
                        Text(d.error).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 14).padding(.top, 12)
        }
    }

    /// "Atlas's default model is sonnet", or "Atlas's default model: unknown" when settings.json didn't read.
    static func driftLine(_ d: LiveSeries.ModelDrift) -> String {
        d.model.map { "\(d.host)'s default model is \($0)" } ?? "\(d.host)'s default model: unknown"
    }


    /// Each section's number key, by its place in the popover. Notifications came later and took the next free one, so
    /// the keys he knows kept their sections.
    static let numbers: [String: Character] = ["Lands": "1", "Landing": "2", "Working": "3", "Workspaces": "4", "Blockers": "5",
                                               "Sessions": "6", "Leverage": "7", "Notifications": "8"]

    private func isOpen(_ name: String, _ opens: Bool) -> Bool { !closeAll && (expandAll || folds.isOpen(name, opens)) }

    private func section(_ name: String, summary: String = "", lines: [Text] = [], level: Int = 0, opens: Bool, accessory: AnyView? = nil,
                         note: String = "", key: TrendKey? = nil, @ViewBuilder _ body: @escaping () -> some View) -> some View {
        Fold(name: name, summary: summary, lines: lines, level: level, open: isOpen(name, opens), accessory: accessory, note: note, key: key, number: Self.numbers[name], toggle: {
            folds.click(name, from: isOpen(name, opens))
        }, content: body)
    }

    /// Land time, Queue time and Land queue in one section. Closed: what's wrong first, then the
    /// range's median time to land with bars of it, the lands waiting and the longest of those waits. It follows the picked
    /// range and the stage picked in the open chart (Landing or Lead).
    @ViewBuilder private func landingSection(_ r: PipelineReading) -> some View {
        let flow = store.flow.map { f in (reading: f, head: FlowHead(f, stage: flowStage, range: range, now: FlowReading.end(read: store.flowAt))) }
        let unreadLands = Self.unreadRepos(store.flow?.missing ?? [])
            + Self.oldRead("land times", at: store.flowAt, failed: store.flowFailed)
        let slower = Self.slowRepos(store.flow?.slow ?? []).map { [Text($0).foregroundStyle(Theme.amber)] } ?? []
        if let flow {
            section("Landing", lines: Header.lines(slower + unreadLands.map { Text($0).foregroundStyle(Theme.amber) } + flow.head.parts, keep: 1 + slower.count + unreadLands.count),
                    level: slower.isEmpty && unreadLands.isEmpty ? 0 : 1, opens: false, accessory: flow.head.bars, note: unreadLands.joined(separator: " · ")) {
                timeToLand(flow.reading)
            }
        }
    }


    /// The open section's times: what each stage took, then the picked stage over the range.
    private func timeToLand(_ f: FlowReading) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            let end = FlowReading.end(read: store.flowAt)
            let n = f.changes(from: end.timeIntervalSince1970 - min(range.seconds, TimeRange.d90.seconds)).count
            Text("Time to land, \(Format.short(n)) changes").font(.caption2).foregroundStyle(.secondary)
            FlowPanel(flow: f, range: range, colors: Dictionary(uniqueKeysWithValues: zip(f.shownRepos, Self.colors(f.shownRepos))), now: end)
        }
    }

    /// Landing's closed header from flow.py: the picked stage across every repo as its median, how it runs now and its
    /// slowest 10%, over bars of the median.
    private struct FlowHead {
        var parts: [Text]
        var bars: AnyView

        init(_ f: FlowReading, stage: String, range: TimeRange, now: Date = .now) {
            let to = now.timeIntervalSince1970, span = min(range.seconds, TimeRange.d90.seconds)
            let picked = FlowReading.charted.first { $0.0 == stage } ?? FlowReading.charted[0]
            let usual = f.stats(picked.0, from: to - span)
            // The last twelfth of the range against the whole, as the open chart's trailing window: green when it's
            // more than a tenth faster, amber when more than a tenth slower.
            let latest = f.stats(picked.0, from: to - span / 12).flatMap { $0.n >= 5 ? $0 : nil }
            let tone: Color = {
                guard let l = latest, let u = usual else { return .secondary }
                return l.median < u.median * 0.9 ? Theme.green : l.median > u.median * 1.1 ? Theme.amber : .secondary
            }()
            // The section's own name says the usual stage; only Lead needs naming.
            parts = usual.map { u in
                [Header.num(FlowReading.duration(u.median), picked.0 == "landing" ? "median" : "median \(picked.1.lowercased())")]
                    + (latest.map { [Text("now ") + Header.num(FlowReading.duration($0.median), tone == .secondary ? .primary : tone)] } ?? [])
                    + [Text("p90 \(FlowReading.duration(u.p90))")]
            } ?? [Text("no lands")]
            // Log scale, so one slow stretch doesn't flatten the rest; the newest bar takes the trend's color.
            let mini = f.binned(picked.0, from: to - span, to: to, count: range == .h2 ? 12 : range == .d1 ? 24 : range == .d7 ? 14 : 30)
                .map { log10(1 + $0) }
            bars = AnyView(MiniBars(values: mini, colors: mini.indices.map { $0 == mini.count - 1 ? tone : .secondary }))
        }
    }

    /// The repos landing much slower than usual, as one header part: the worst by name with both times, more as a count.
    static func slowRepos(_ slow: [FlowReading.Slow]) -> String? {
        slow.first.map { s in
            "\(ProjectName.title(s.repo)) lands in \(FlowReading.duration(s.now)), usually \(FlowReading.duration(s.usual))"
                + (slow.count > 1 ? ", \(slow.count - 1) more slow" : "")
        }
    }

    /// The repos whose lands didn't read, as one header part: a lone repo by name, more as a count, since two names ran
    /// past the header and were cut mid-word.
    static func unreadRepos(_ missing: [String]) -> [String] {
        missing.isEmpty ? [] : [missing.count == 1 ? "\(ProjectName.title(missing[0])) unread" : "\(missing.count) repos unread"]
    }

    /// "land times read 3h ago", once reads have failed for half an hour, when FlowReading.end stops dating by the last one.
    static func oldRead(_ what: String, at: Date?, failed: Bool, now: Date = .now) -> [String] {
        guard failed, let at, now.timeIntervalSince(at) >= 1800 else { return [] }
        return ["\(what) read \(MacsView.ago(now.timeIntervalSince(at))) ago"]
    }

    /// Macs whose session starts didn't read: a lone one by name, more as a count, as `unreadRepos`.
    static func unreadMacs(_ hosts: [String], answered: [String]) -> [String] {
        let missing = hosts.filter { !answered.contains($0) }
        return missing.isEmpty ? [] : [missing.count == 1 ? "\(missing[0]) unread" : "\(missing.count) Macs unread"]
    }


    /// Blockers' closed lines: the sessions on him, when the next batch is ready, the oldest wait, a stale read, and
    /// his share of the range. A late wait and a stale read are warnings and the batch is what he opens it for, so a
    /// narrow header drops only what comes after them.
    static func waitingLines(_ b: BlockersReading, waiting: WaitingNow.Read?, range: TimeRange, stale: String, now: Date = .now) -> [Text] {
        let you = Theme.attention
        let known = waiting?.known
        let held = waiting?.warnings(now: now, short: true) ?? []
        let oldest = known?.oldest.map { now.timeIntervalSince1970 - $0 }
        let late = (oldest ?? 0) >= WaitingNow.lateAfter
        let batch = known?.batch.flatMap { w in w.short(now: now).map { w.ready ? Header.num($0, Theme.green) : Text($0) } }
        // The menu bar's count when there is one, so the two agree; the phone, which reads none, shows the reading's.
        let count: Int? = waiting.map { $0.known?.count } ?? b.now?.owner
        let first: Text = count.map { Header.num("\($0)", you) + Text(batch == nil && held.isEmpty && stale.isEmpty ? " waiting on you" : " on you") } ?? Text("waiting: unknown")
        let warn: [Text] = held.map { Text($0).foregroundStyle(Theme.amber) }
        let age: [Text] = oldest.map { [Text("oldest ") + Header.num(MacsView.ago($0), late ? Theme.amber : .primary)] } ?? []
        let parts: [Text] = [first] + warn + (batch.map { [$0] } ?? []) + age + (stale.isEmpty ? [] : [Text(stale).foregroundStyle(Theme.amber)])
        let share = b.ownerShare(over: range).map { [Header.num(BlockersReading.percent($0), you) + Text(" of \(range.label) on you")] } ?? []
        // The count, a Mac it couldn't read and the batch stay; a late wait and the hours' unread log drop whole first,
        // since the item's dot already shows a late wait and the open section names the log. Keeping all of them cut
        // the line mid-word.
        return Header.lines(parts + share, keep: 1 + warn.count + (batch == nil ? 0 : 1))
    }

    /// Closed: the picked range as one bar of working, compute, his, systems' and tokens' hours, and the sessions waiting on
    /// him now. A failed read keeps the last reading and says how old it is.
    @ViewBuilder private var blockersSection: some View {
        if let b = store.blockers {
            let old = store.blockersFailed ? store.blockersAt.map { " · read \(MacsView.ago(Date.now.timeIntervalSince($0))) ago" } ?? " · old" : ""
            // A Mac the count's own warning names already says it didn't read; the hours' log of it would repeat that.
            let named = store.waitingRead?.macs() ?? []
            let logs = b.missing.filter { m in !named.contains { m == "\($0) stage log" } }.map { $0.replacingOccurrences(of: " stage log", with: " log") }
            let unread = logs.isEmpty ? "" : " · \(logs.joined(separator: ", ")) unread"
            let lines = Self.waitingLines(b, waiting: store.waitingRead, range: range, stale: String((unread + old).dropFirst(3)))
            Fold(name: "Blockers", lines: lines,
                 level: store.blockersFailed || !b.missing.isEmpty ? 1 : 0, open: isOpen("Blockers", false),
                 accessory: AnyView(PartsBar(parts: BlockersReading.parts.map { (b.total($0.1, over: range) ?? 0, $0.2) })),
                 note: old.isEmpty ? "" : String(old.dropFirst(3)), number: Self.numbers["Blockers"], toggle: {
                     folds.click("Blockers", from: isOpen("Blockers", false))
                 }) {
                BlockersPanel(reading: b, range: range, waiting: store.waitingRead)
            }
        }
    }


    private var footer: String {
        let when = store.refreshing ? "Updating…" : store.updatedAt.map { "Updated \(Format.time($0))" } ?? "Not read yet"
        return when + (store.problem.map { " · \($0)" } ?? "")
    }

    // MARK: header

    /// The hour's merges and the range tiles. The session counts sit in the Sessions legend and the Agents rows,
    /// and the queue in its own section, so the header doesn't repeat them.
    private func header(_ r: PipelineReading) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HeroLine(value: r.lastHour.map { "\($0)" } ?? "–", label: "landed in the last hour") {
            }
            rangeRow(r).padding(.top, 4)
        }
    }

    /// One tile per range, 2 hours to 90 days: the PRs merged and lands in it and a bar for its rate an hour against
    /// the fastest range's, split into each project's share in its color: the Lands chart's projects, then Other.
    /// Lands counted from 2026-12-07 (user: the chart had them and the tiles didn't). Clicking one picks the range
    /// the Merged and Sessions charts show.
    private func rangeRow(_ r: PipelineReading) -> some View {
        let h = store.history
        let prs = r.merges.keys.filter { $0 != "Other" }.sorted()
        let o = r.merges["Other"]
        // Each other project's lands within `seconds`, by name when the reading names them, else Other as one.
        let lands = { (seconds: TimeInterval) -> [String: Int]? in
            if let by = o?.by_repo {
                let since = Date.now.timeIntervalSince1970 - seconds
                return by.mapValues { $0.filter { $0 > since }.count }
            }
            guard let o else { return [:] }
            if let n = r.merged("Other", within: seconds) { return ["Other": n] }
            return seconds >= 3600 ? ["Other": o.hours.suffix(Int(seconds / 3600)).reduce(0, +)] : nil
        }
        // Merge history goes back 90 days, the longest pick.
        let tiles: [(range: TimeRange, byRepo: [String: Int]?, hours: Double)] = TimeRange.picks.map { s in
            switch s {
            case .d182: return (s, nil, s.hours)
            case .m10, .m30, .h2, .h12, .d1:
                // From merge times, else whole hours, and no number under an hour without merge times.
                let n = prs.map { r.merged($0, within: s.seconds) ?? (s.hours >= 1 ? r.hours($0).suffix(Int(s.hours)).reduce(0, +) : nil) }
                guard n.allSatisfy({ $0 != nil }), let l = lands(s.seconds) else { return (s, nil, s.hours) }
                return (s, Dictionary(zip(prs, n.compactMap { $0 }), uniquingKeysWith: +).merging(l, uniquingKeysWith: +), s.hours)
            default:
                let d = min(90, s.days)
                return (s, h.map { h in
                    let names = prs + (h.projects.map { Array($0.keys) } ?? ["Other"])
                    return Dictionary(names.map { ($0, h.total($0, last: d)) }, uniquingKeysWith: +)
                }, Double(d * 24))
            }
        }
        // The projects the Lands chart under it names, in its colors, so its legend reads these bars too, and every other
        // project in Other. They were the menu bar's until 2026-12-29: a project the legend named was in Other's teal here.
        let order = MergeHistory.topThree(landed(r).series).map(\.name).filter { $0 != "Other" } + ["Other"]
        let colors = Self.colors(order)
        let split = { (by: [String: Int]) -> [(Double, Color)] in
            let grouped = Dictionary(by.map { (order.contains($0.key) ? $0.key : "Other", $0.value) }, uniquingKeysWith: +)
            return order.enumerated().compactMap { i, n in grouped[n].map { (Double($0), colors[i]) } }
        }
        let merged = { (t: (range: TimeRange, byRepo: [String: Int]?, hours: Double)) in t.byRepo.map { $0.values.reduce(0, +) } }
        let peak = tiles.compactMap { t in merged(t).map { Double($0) / t.hours } }.max() ?? 0
        return RangeTiles(tiles: tiles.map { t in
            let total = merged(t)
            let rate = total.map { Double($0) / t.hours } ?? 0
            let none = t.range == .d182
            let parts = t.byRepo.map(split) ?? []
            return RangeTile(range: t.range, value: none ? "–" : total.map { Format.short($0) } ?? "…",
                             fill: peak > 0 ? rate / peak : 0, color: Color.primary.opacity(0.3), parts: parts)
        }, picked: rangeMinutes) { rangeMinutes = $0 }
    }

    #if os(macOS)
    /// The Macs in hosts.json, the daily Mac first, and the entry for this one.
    static let hosts = SessionBand.macs
    static let here = Host.this(hosts)
    #else
    /// The Macs the feed's glance names, the daily Mac first.
    static var hosts: [Host] { SessionBand.macs }
    #endif

    // MARK: live

    /// Sessions at work (30m to 24h) and started (7d to 6 months) in one chart with a range picker; the Sessions
    /// section with its heat map and hour grid sat under Agents until 2026-11-25.
    private var sessions: some View {
        let l = store.live.series
        // Each count named, in its kind's color as the chart draws it, and what the last 24 hours started: "today"
        // read 0 just after midnight. Agents splits the same sessions by Mac, so this header counts them by kind.
        let oldStarts = Self.oldRead("starts", at: store.sessionsAt, failed: store.sessionsFailed)
            + (store.sessionsAt == nil ? [] : Self.unreadMacs(Self.hosts.map(\.name), answered: store.sessionMacs))
        let started = store.starts.isEmpty || !oldStarts.isEmpty ? nil : store.starts.filter { $0.kind == .yours && $0.at > Date.now.addingTimeInterval(-86400) }.count
        // What's running now and the last hour's peak come first and never drop; the kinds, which the bars color, follow while they fit.
        let lines = l.map { l in
            Header.lines([Header.num("\(l.now.total)", "agents now"), Header.num("\(l.peak())", "peak 1h")]
                       + oldStarts.map { Text($0).foregroundStyle(Theme.amber) } + [
                        Header.num("\(l.now.sessions)", SessionKind.yours.color) + Text(" yours"),
                        Header.num("\(l.now.local - l.now.sessions)", SessionKind.subagent.color) + Text(" spawned"),
                        Header.num("\(l.now.total - l.now.local)", SessionKind.cloud.color) + Text(" cloud")]
                       + (started.map { [Text("\($0) started in 24h")] } ?? []), keep: 2 + oldStarts.count)
        } ?? []
        // The last two hours in 5-minute averages, stacked by kind in the line's colors, so the header shows the shape and not a flat run.
        let shape: [[(Double, Color)]] = l.map { l in
            let kinds: [(KeyPath<LiveSeries, [Int]>, Color)] = [(\.sessions, SessionKind.yours.color), (\.spawned, SessionKind.subagent.color),
                                                                 (\.cloud, SessionKind.cloud.color)]
            let n = l.sessions.count
            return stride(from: n % 5, to: n, by: 5).map { i in
                kinds.map { k, c in
                    let row = l[keyPath: k]
                    let part = row[max(0, i)..<min(i + 5, row.count)]
                    return (part.isEmpty ? 0 : Double(part.reduce(0, +)) / Double(part.count), c)
                }
            }
        } ?? []
        // Open, the chart draws neither number, so the header keeps both.
        return section("Sessions", summary: "reading…", lines: lines, opens: false,
                       accessory: l.map { _ in AnyView(StackedMiniBars(bars: shape)) },
                       note: l.map { "\($0.now.total) agents now · \($0.peak()) peak 1h" } ?? "") {
            SessionsPanel(live: l, day: store.live.day, hours: store.sessions, days: store.sessionDays, starts: store.starts,
                          codexStarts: store.sessionsCodex, readAt: store.sessionsAt)
        }
    }

    // MARK: merges

    private struct Bar: Identifiable {
        var hour: Int, repo: String, n: Int
        var id: String { "\(hour)\(repo)" }
    }

    /// One color per legend entry: each project's own (ProjectColor), and the spares for one without.
    static func colors(_ names: [String]) -> [Color] { ProjectColor.each(names).map { Color(nsColor: $0) } }

    /// What the Lands chart counts over the picked range: every project's slots by name, and how the slots are cut.
    private struct Landed {
        var prs: [String], names: [String], series: [String: [Int]]
        var fine: Bool, recent: Bool, days: Int, byDay: Bool
    }

    /// Every name once, the "prs" projects' first. A repo nobody checks out can share one's name, and so can a project that
    /// was moved to "prs" since the history began, and a dictionary made from a name twice stops the app.
    nonisolated static func each(_ prs: [String], _ others: [String]) -> [String] { prs + others.filter { !prs.contains($0) } }

    private func landed(_ r: PipelineReading) -> Landed {
        let prs = r.merges.keys.filter { $0 != "Other" }.sorted()
        let o = r.merges["Other"]
        let h = store.history
        // Bars of 5 minutes up to 2 hours (from merge times), of an hour up to 24 hours (fleet.py's recent day,
        // also when the history isn't read yet) and over 7 days, and of a day beyond (90 days at most).
        let fine = range <= .h2 && r.merges.values.allSatisfy { $0.merged_at != nil }
        let recent = range <= .d1 || h == nil
        let days = recent ? 1 : min(90, range.days)
        let byDay = days > 7
        let slots = fine ? range.minutes / 5 : recent ? (range <= .d1 ? max(1, Int(range.hours)) : 24) : 0
        // Each other project by name when the reading names them, else Other as one series.
        let projects: [String]? = recent ? o?.by_repo.map { Array($0.keys) } : h?.projects.map { Array($0.keys) }
        let names = Self.each(prs, projects ?? (o != nil ? ["Other"] : []))
        let series: [String: [Int]] = Dictionary(uniqueKeysWithValues: names.map { name in
            let stamps = prs.contains(name) || name == "Other" ? r.merges[name]?.merged_at : o?.by_repo?[name]
            if fine { return (name, stamps.map { PipelineReading.slots($0, size: 300, count: slots) } ?? []) }
            if recent {
                return (name, prs.contains(name) || name == "Other" ? Array(r.hours(name).suffix(slots))
                    : PipelineReading.slots(stamps ?? [], size: 3600, count: slots))
            }
            return (name, byDay ? h!.days(name, last: days) : h!.hours(name, last: days * 24))
        })
        return Landed(prs: prs, names: names, series: series, fine: fine, recent: recent, days: days, byDay: byDay)
    }

    /// Merged PRs in each "prs" project and lands in every other project, by name. The
    /// three busiest over the shown range get their own color; Other adds up the rest.
    private func merges(_ r: PipelineReading) -> some View {
        let l = landed(r)
        let (prs, names, series) = (l.prs, l.names, l.series)
        let (fine, recent, days, byDay) = (l.fine, l.recent, l.days, l.byDay)
        let stale = r.merges.values.contains { $0.stale == true }
        let h = store.history
        let shown = MergeHistory.topThree(series)
        let colors = Self.colors(shown.map(\.name))
        let folded = series.filter { s in s.key != "Other" && !shown.contains { $0.name == s.key } }
            .map { ($0.key, $0.value.reduce(0, +)) }.filter { $0.1 > 0 }.sorted { $0.1 > $1.1 }
        let bars = shown.flatMap { s in
            s.counts.enumerated().map { Bar(hour: $0.offset - s.counts.count + 1, repo: s.name, n: $0.element) }
        }
        let count = series.values.map(\.count).max() ?? 24
        let ticks = recent ? Self.ticks(slot: fine ? 300 : 3600, count: count) : Self.ticks(days: days, count: count)
        let width: CGFloat = recent ? min(30, max(3, 260 / CGFloat(count))) : days == 7 ? 1.6 : days == 30 ? 9 : 3
        let over = recent && range > .d1 ? "24h" : range == .d182 && !recent ? "90d" : range.label
        // The average over every project, from as far back as the history goes. None up to 24h, which has too few bars.
        let average: [RollingAverage.Point] = {
            guard !recent, let h else { return [] }
            let window = byDay ? RollingAverage.days : RollingAverage.hours
            let have = byDay ? h.days : h.slot(.now) + 1
            let n = min(count + window, have)
            let totals = names.map { byDay ? h.days($0, last: n) : h.hours($0, last: n) }
                .reduce(Array(repeating: 0, count: n)) { zip($0, $1).map(+) }
            return RollingAverage.points(totals.map(Double.init), window: window, shown: count)
        }()
        let tallest = Double(Dictionary(grouping: bars, by: \.hour).values.map { $0.reduce(0) { $0 + $1.n } }.max() ?? 0)
        // Only a day's bar has a rest of the day to fill in.
        let soFar = Double(bars.reduce(0) { $0 + ($1.hour == 0 ? $1.n : 0) })
        let projected = byDay && !recent ? h.flatMap { RestOfDay.lands($0, repos: names, read: store.historyAt) } : nil
        // Each slot's whole bar, today's to the end of its faint part.
        let tops = Dictionary(grouping: bars, by: \.hour).map { hour, parts in
            (hour: hour, n: max(Double(parts.reduce(0) { $0 + $1.n }), hour == 0 ? projected ?? 0 : 0))
        }.sorted { $0.hour < $1.hour }
        // The line can start above every bar, when busier days came before the chart.
        let y = YScale(peak: max(tallest, projected ?? 0, average.map(\.value).max() ?? 0))
        // Closed: the chart's bars stacked by the same projects in the same colors, the range's total and its rate.
        // The last hour is the popover's headline, so the header leaves it out.
        let stacks = MiniBars.binned(Dictionary(grouping: bars, by: \.hour).sorted { $0.key < $1.key }.map { slot in
            shown.map { s in Double(slot.value.first { $0.repo == s.name }?.n ?? 0) }
        })
        let total = bars.reduce(0) { $0 + $1.n }
        let spanHours = recent ? (range > .d1 ? 24 : range.hours) : Double(days * 24)
        let rate = spanHours > 24 * 7 ? "\(Format.short(Double(total) / spanHours * 24))/day" : "\(Format.short(Double(total) / spanHours))/h"
        let averageKey = average.last.map { TrendKey(label: byDay ? "7-day avg" : "24h avg", value: Format.short($0.value) + (byDay ? "/d" : "/h"),
                                                           today: projected.map(Format.short)) }
        let top = shown.map { ($0.name, $0.counts.reduce(0, +)) }.max { $0.1 < $1.1 }
        let lines = Header.lines([Header.num(Format.short(total)) + Text(" in \(over)"), Text(rate)]
                               + (stale ? [Text("old").foregroundStyle(Theme.amber)] : [])
                               + (top.map { t in total > 0 ? [Text("\(ProjectName.title(t.0)) \(Int((Double(t.1) / Double(total) * 100).rounded()))%")] : [] } ?? []),
                               keep: stale ? 3 : 1)
        // A legend with each total and "/d" (detail 0), totals alone (1), or names alone (2).
        let legend = { (detail: Int) in
            AnyView(HStack(spacing: 10) {
                ForEach(Array(shown.enumerated()), id: \.element.name) { i, s in
                    let total = s.counts.reduce(0, +)
                    let n = recent ? total : total / days
                    let kind = prs.contains(s.name) ? "Merged PRs" : s.name == "Other" ? "Lands in "
                        + (folded.isEmpty ? "every other project" : folded.map { "\(ProjectName.title($0.0)) \($0.1)" }.joined(separator: ", ")) : "Lands"
                    HStack(spacing: 4) {
                        Circle().fill(colors[i]).frame(width: 7, height: 7)
                        ProjectIcon(project: s.name)
                        Text(detail == 2 ? ProjectName.title(s.name) : "\(ProjectName.title(s.name)) \(Format.short(n))" + (detail == 0 && !recent ? "/d" : "")).fixedSize()
                        if r.merges[s.name]?.stale == true || (days > 1 && h?.missing.contains(s.name) == true) {
                            Text("old").foregroundStyle(Theme.amber).fixedSize()
                        }
                    }
                    .tip(recent ? "\(kind): \(total) over \(over)" : "\(kind): \(total) over \(days) days, \(total / days) a day")
                }
            })
        }
        return section("Lands", lines: lines, level: stale ? 1 : 0, opens: true,
                       accessory: AnyView(StackedMiniBars(bars: stacks.map { Array(zip($0, colors)) })), key: averageKey) {
            Chart {
                Plot {
                    ForEach(bars) { b in
                        BarMark(x: .value("slot", b.hour), y: .value("merged", b.n),
                                width: .fixed(width))
                            .foregroundStyle(by: .value("repo", b.repo))
                            .opacity(mergeHover == nil || mergeHover == b.hour ? 1 : 0.55)
                    }
                    if let projected {
                        RestOfDayBar(x: .value("slot", 0), from: soFar, to: projected, width: width)
                    }
                }
                .stackCorners {
                    ForEach(tops, id: \.hour) { t in
                        BarMark(x: .value("slot", t.hour), yStart: .value("merged", 0.0), yEnd: .value("merged", t.n), width: .fixed(width))
                            .barCorners()
                    }
                }
                TrendLine(points: average.map { (x: $0.offset, y: $0.value) })
            }
            .chartForegroundStyleScale(domain: shown.map(\.name), range: colors)
            .chartXAxis {
                // Centered on its bar, as CenteredDateLabel does for Sessions: a plain label started at the bar and
                // read two days late on 30d.
                AxisMarks(values: ticks.map(\.0)) { v in
                    AxisValueLabel(centered: false, horizontalSpacing: 0) {
                        Text(ticks.first { $0.0 == v.as(Int.self) }?.1 ?? "").fixedSize().frame(width: 60).offset(x: -30)
                    }
                }
            }
            .chartYScale(domain: y.domain)
            .chartYAxis { AxisMarks(position: .leading, values: y.ticks) { v in
                AxisGridLine(); AxisTick(); AxisValueLabel { Text(Format.short(v.as(Double.self) ?? 0)) }
            } }
            .chartLegend(.hidden)
            .chartXScale(domain: (Double(-count) + 0.4)...0.6)
            .chartOverlay { proxy in
                GeometryReader { geo in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .point { phase in
                            guard case .active(let p) = phase, let plot = proxy.plotFrame,
                                  let x = proxy.value(atX: p.x - geo[plot].origin.x, as: Double.self) else {
                                mergeHover = nil
                                return
                            }
                            let o = Int(x.rounded())
                            let i = (-count + 1...0).contains(o) ? o : nil
                            if i != mergeHover { mergeHover = i }
                        }
                }
            }
            .frame(height: 90)
            .panel(isPresented: Binding(get: { mergeHover != nil }, set: { if !$0 { mergeHover = nil } }),
                   arrowEdge: .leading) {
                if let o = mergeHover {
                    Self.mergeDetail(offset: o, series: series, shown: shown, colors: colors, history: h,
                                     slot: byDay ? nil : fine ? 300 : 3600, weekday: range > .d1 && !recent)
                        .frame(width: 260 * widen).padding(12)
                }
            }
            // The widest legend that fits on one line, never cut off with an ellipsis.
            ViewThatFits(in: .horizontal) { legend(0); legend(1); legend(2) }
            .frame(maxWidth: .infinity, alignment: .leading)
            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
    }

    /// The breakdown of the Merged bar `offset` slots before the newest: each series' count in it, the projects Other
    /// holds by name in its color, and for a day bar (`slot` nil) that day's hours stacked as the chart stacks them.
    static func mergeDetail(offset o: Int, series: [String: [Int]], shown: [(name: String, counts: [Int])], colors: [Color],
                            history h: MergeHistory?, slot: TimeInterval?, weekday: Bool, now: Date = .now) -> MergeSlotDetail {
        let at = { (name: String) in series[name].map { $0.indices.contains($0.count - 1 + o) ? $0[$0.count - 1 + o] : 0 } ?? 0 }
        let color = { (name: String) in shown.firstIndex { $0.name == name }.map { colors[$0] } ?? Color(nsColor: ProjectColor.of("Other")) }
        let rows = series.keys.map { MergeSlotDetail.Row(name: $0, n: at($0), color: color($0)) }
            .filter { $0.n > 0 }.sorted { ($0.n, $1.name) > ($1.n, $0.name) }
        let day = Calendar.current.date(byAdding: .day, value: o, to: now) ?? now
        let title: String
        if let slot {
            let t = now.addingTimeInterval(Double(o) * slot)
            title = t.formatted(slot < 3600 ? .dateTime.hour().minute() : weekday ? .dateTime.weekday(.wide).hour() : .dateTime.hour())
        } else {
            title = day.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
        }
        let hourly: [MergeSlotDetail.Row.Hours]? = slot == nil ? h.map { h in
            shown.map { s in
                let names = s.name == "Other" ? series.keys.filter { n in n == "Other" || !shown.contains { $0.name == n } } : [s.name]
                let counts = names.map { h.day($0, of: day) }.reduce(Array(repeating: 0, count: 24)) { zip($0, $1).map(+) }
                return MergeSlotDetail.Row.Hours(name: s.name, counts: counts)
            }
        } : nil
        return MergeSlotDetail(title: title, rows: rows, hourly: hourly, domain: shown.map(\.name), colors: colors)
    }

    /// Axis ticks for `count` slots of `slot` seconds ending now, about four of them, the last one "now".
    static func ticks(slot: TimeInterval, count: Int, now: Date = .now) -> [(Int, String)] {
        let step = max(1, count / 4)
        let format: Date.FormatStyle = slot < 3600 ? .dateTime.hour().minute() : .dateTime.hour()
        return stride(from: 0, to: -count, by: -step).reversed().map { o in
            (o, o == 0 ? "now" : now.addingTimeInterval(Double(o) * slot).formatted(format))
        }
    }

    /// Axis ticks for `count` slots ending now: every 6 hours over a day, each midnight over a week,
    /// each Monday over 30 days, each month's first over 90.
    static func ticks(days: Int, count: Int, now: Date = .now, calendar cal: Calendar = .current) -> [(Int, String)] {
        switch days {
        case 1:
            return [-18, -12, -6, 0].map { o in
                (o, o == 0 ? "now" : now.addingTimeInterval(Double(o) * 3600).formatted(.dateTime.hour()))
            }
        case 7:
            return (0..<count).compactMap { i in
                let o = i - count + 1, d = now.addingTimeInterval(Double(o) * 3600)
                return cal.component(.hour, from: d) == 0 ? (o, d.formatted(.dateTime.weekday(.abbreviated))) : nil
            }
        default:
            return (0..<count).compactMap { i in
                let o = i - count + 1, d = cal.date(byAdding: .day, value: o, to: now)!
                let mark = days > 30 ? cal.component(.day, from: d) == 1 : cal.component(.weekday, from: d) == 2
                return mark ? (o, d.formatted(.dateTime.month(.abbreviated).day())) : nil
            }
        }
    }

    // MARK: queue


    // MARK: agents

    /// Each Mac's hosts.json color, as in the menu bar and the Macs popover.
    private static func color(_ host: Host) -> Color { Color(nsColor: host.nsColor) }

    /// Each Mac's sessions and subagents from Live. It draws again every 30 seconds, so a Mac's reading turns unknown
    /// when it goes stale even with no new read.
    private func agents(_ r: PipelineReading) -> some View {
        TimelineView(.periodic(from: .now, by: 30)) { tl in agents(r, now: tl.date) }
    }

    private func agents(_ r: PipelineReading, now clock: Date) -> some View {
        let macs = store.live.series?.macs ?? []
        let now = Self.hosts.map { host in (host, macs.first { Host.this(Self.hosts, names: [$0.host])?.key == host.key }) }
        let rentedJobs = 0
        let parts: [(Double, Color)] = now.map { (Double($0.1?.sessions ?? 0), Self.color($0.0)) }
            + [(Double(rentedJobs), Self.rentedInk),
               (Double(r.building.count), Color(nsColor: PipelineItem.cloud)),
               (Double(r.toLand.count), Color(nsColor: PipelineItem.toLand)),
               (Double(r.stuck.count), Theme.red)]
        // Stuck first, in red; then each Mac's sessions in its color, as the bar splits them, then the cloud's.
        // In typed steps: as one expression, GitHub's macOS runner gives up type-checking it.
        var line: [Text] = []
        if !r.stuck.isEmpty { line.append(Header.num("\(r.stuck.count)", "stuck", Theme.red)) }
        // An idle Mac (no sessions or spawned agents, as its row reads) is left out; one that didn't answer shows a dash.
        let busy = now.filter { $0.1.map { $0.sessions + $0.spawned > 0 } ?? true }
        if busy.isEmpty { line.append(Text("Macs idle")) }
        for (host, m) in busy {
            let count: String = m.map { "\($0.sessions)" } ?? "–"
            line.append(Text("\(host.name) ") + Header.num(count, Self.color(host)))
        }
        let jobs: [(Int, String, Color)] = [(r.building.count, "building", Color(nsColor: PipelineItem.cloud)),
                                            (r.toLand.count, "to land", Color(nsColor: PipelineItem.toLand)),
                                            (rentedJobs, rentedJobs == 1 ? "rented job" : "rented jobs", Self.rentedInk)]
        for (count, words, ink) in jobs where count > 0 { line.append(Header.num("\(count)", words, ink)) }
        let lines: [Text] = Header.lines(line, keep: r.stuck.isEmpty ? 1 : 2)
        // Stuck reads red in its own number, so the rest of the line keeps its colors.
        return section("Working", lines: lines, level: 0, opens: true, accessory: AnyView(PartsBar(parts: parts))) {
          VStack(alignment: .leading, spacing: 7) {
            ForEach(now, id: \.0.key) { host, m in
                agentRow(name: Text(host.name), idle: m.map { $0.sessions + $0.spawned == 0 } ?? true) {
                    if let m {
                        Dots(colors: Array(repeating: Self.color(host), count: m.sessions)
                             + Array(repeating: Self.color(host).opacity(0.35), count: m.spawned))
                    } else {
                        Text(store.live.series == nil ? "reading…" : "didn't answer").font(.caption).foregroundStyle(.tertiary)
                    }
                } counts: {
                    if let m {
                        Self.tally([(m.sessions, Self.color(host)), (m.spawned, Self.color(host).opacity(0.6))])
                    }
                }
            }
          }
        }
    }

    // MARK: workspaces

    /// The stage hook's stages with their folder icons, in the order ParaDev Fleet's sidebar lists their folders
    ///: his three in the yellow of Blockers' "You", the working
    /// ones in its blue, Done green, then Parked and no stage gray.
    nonisolated static let stages: [(key: String?, icon: String, label: String, color: Color)] = {
        let you = Theme.attention, working = Theme.working
        return [("quick", "✋", "Quick", you), ("grill", "🔥", "Grill", you.opacity(0.72)), ("peek", "🔍", "Peek", working.opacity(0.6)),
                ("review", "👀", "Review", you.opacity(0.45)), ("done", "✅", "Done", Theme.green), ("running", "🏃", "Running", working),
                ("scheduled", "🕒", "Scheduled", working.opacity(0.35)), ("parked", "💤", "Parked", Theme.neutral),
                (nil, "", "No stage", Color.primary.opacity(0.22))]
    }()

    nonisolated static func stageRank(_ key: String?) -> Int { stages.firstIndex { $0.key == key } ?? stages.count }

    /// A Mac's workspaces in stage order, the longest in each stage first.
    nonisolated static func ordered(_ ws: [WaitingNow.Workspace]) -> [WaitingNow.Workspace] {
        ws.sorted { (stageRank($0.stage), $0.since ?? .infinity) < (stageRank($1.stage), $1.since ?? .infinity) }
    }

    /// Every workspace ParaDev lists on each Mac, a square each in its stage's color. It comes with the waiting count's read: a read without lists keeps the last ones
    /// and says how old they are, a Mac asleep keeps its own last list with its age, since nothing on it can move, and a
    /// Mac with no list says so, so the total never reads as the whole fleet's without it.
    @ViewBuilder private var workspacesSection: some View {
        if let macs = store.workspaces, !macs.isEmpty {
            let now = Date.now.timeIntervalSince1970
            let all = macs.flatMap { $0.workspaces ?? [] }
            let counts = Self.stages.map { st in (st, all.filter { $0.stage == st.key }.count) }
            let age = store.workspacesAt.map { now - $0.timeIntervalSince1970 } ?? .infinity
            let old = age < WaitingNow.ordinary ? "" : age.isFinite ? "read \(MacsView.ago(age)) ago" : "old"
            let unlisted = macs.filter { $0.workspaces == nil }.map(\.name)
            let warn = (unlisted.isEmpty ? [] : [Text("\(unlisted.joined(separator: ", ")) not listed").foregroundStyle(Theme.amber)])
                + (old.isEmpty ? [] : [Text(old).foregroundStyle(Theme.amber)])
            let lines = Header.lines(warn
                + counts.filter { $0.0.key != nil && $0.1 > 0 }.map { Text($0.0.icon + " ") + Header.num("\($0.1)", $0.0.color) }
                + [Header.num("\(all.count)", "workspaces")], keep: warn.count + 1)
            section("Workspaces", lines: lines, level: warn.isEmpty ? 0 : 1, opens: false,
                    accessory: AnyView(PartsBar(parts: counts.map { (Double($0.1), $0.0.color) }))) {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(Array(macs.enumerated()), id: \.offset) { _, mac in
                        // Its own read's age: a Mac asleep keeps its last list, and this says how old it is.
                        let held = mac.at.flatMap { now - $0 >= WaitingNow.ordinary ? MacsView.ago(now - $0) : nil }
                        agentRow(name: Text(mac.name), idle: mac.workspaces?.isEmpty ?? true) {
                            if let ws = mac.workspaces {
                                StageDots(items: Self.ordered(ws).map { w in
                                    let st = Self.stages[min(Self.stageRank(w.stage), Self.stages.count - 1)]
                                    return (st.color, "\(w.name) · \(st.label)" + (w.since.map { " " + MacsView.ago(now - $0) } ?? ""))
                                })
                            } else {
                                Text("not listed").font(.caption).foregroundStyle(.tertiary)
                            }
                        } counts: {
                            if let ws = mac.workspaces {
                                VStack(alignment: .leading, spacing: 1) {
                                    Self.tally([(ws.count, .primary), (ws.filter { $0.onYou(now: now) }.count, Theme.attention)], none: mac.none)
                                    if let held { Text("\(held) old").font(.caption2).foregroundStyle(Theme.amber).lineLimit(1) }
                                }
                            }
                        }
                    }
                    // The legend: each stage present, its color, icon and count, wrapping whole labels into rows (one
                    // HStack of nine broke each label a letter a line, 2026-12-18).
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 8, alignment: .leading)], alignment: .leading, spacing: 4) {
                        ForEach(counts.filter { $0.1 > 0 }, id: \.0.label) { st, n in
                            HStack(spacing: 3) {
                                RoundedRectangle(cornerRadius: 1.5).fill(st.color).frame(width: 7, height: 7)
                                Text((st.icon.isEmpty ? "" : st.icon + " ") + "\(n) \(st.label)").font(.caption2).foregroundStyle(.secondary)
                                    .monospacedDigit().lineLimit(1).fixedSize()
                            }
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
    }

    /// Gray, so a rented Mac's jobs never read as one of your Macs' sessions.
    private static let rentedInk = Color.secondary


    /// One Agents or Workspaces line: the name, its counts beside it, then its squares across the rest of the width
    ///. An idle line dims.
    static let agentName: CGFloat = 72

    private func agentRow(name: some View, idle: Bool, @ViewBuilder dots: () -> some View,
                          @ViewBuilder counts: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 8) {
            // As wide as "VForge", which broke across two lines at 62.
            name.font(.callout.weight(.semibold)).foregroundStyle(idle ? .secondary : .primary).frame(width: Self.agentName * widen, alignment: .leading)
            // A wider count (a stuck cloud, a rented Mac's "unknown · 2h") pushes its own squares over rather than clip.
            counts().fixedSize().frame(minWidth: 50 * widen, alignment: .leading).padding(.top, 1.5)
            dots().frame(maxWidth: .infinity, alignment: .leading).padding(.top, 1.5)
        }
        .frame(minHeight: 16)
    }

    /// "10 · 5": each count in the color of its squares, so the numbers read as the row's dots do. Trailing zeros drop,
    /// a zero before a count stays, and all zeros read `none`.
    private static func tally(_ parts: [(Int, Color)], none: String = "idle") -> some View {
        let shown = Array(parts.prefix((parts.lastIndex { $0.0 > 0 } ?? -1) + 1))
        return Group {
            if shown.isEmpty {
                Text(none).foregroundStyle(.tertiary)
            } else {
                shown.enumerated().reduce(Text("")) { t, e in
                    t + Text(e.offset == 0 ? "" : " · ").foregroundStyle(.tertiary)
                        + Text("\(e.element.0)").fontWeight(.semibold).foregroundStyle(e.element.0 == 0 ? Color.secondary : e.element.1)
                }
            }
        }
        .font(.caption).monospacedDigit().lineLimit(1)
    }


    static func age(_ minutes: Int) -> String {
        minutes >= 60 ? Format.hours(Double(minutes)) : "\(minutes)m"
    }

}

/// One square per agent, wrapping at 16 so the counts beside them keep their room.
private struct Dots: View {
    var colors: [Color]
    var body: some View {
        if colors.isEmpty {
            EmptyView()
        } else {
            StageDots(items: colors.map { ($0, nil) })
        }
    }
}

/// 7-point squares wrapping across the width they're given, each with its own tooltip when it has one: a workspace's
/// name, stage and how long it has been there.
private struct StageDots: View {
    var items: [(Color, String?)]
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 7, maximum: 7), spacing: 2)], alignment: .leading, spacing: 2) {
            ForEach(items.indices, id: \.self) { i in
                if let tip = items[i].1 {
                    RoundedRectangle(cornerRadius: 1.5).fill(items[i].0).frame(width: 7, height: 7).tip(tip)
                } else {
                    RoundedRectangle(cornerRadius: 1.5).fill(items[i].0).frame(width: 7, height: 7)
                }
            }
        }
        .padding(.top, 3)  // The first row sits on the name's line.
    }
}

/// The batch's steps in order, with the current one lit.
private struct StepBar: View {
    var step: String
    private let steps = ["setup", "tc", "merge", "typing"]
    var body: some View {
        // The iPhone tests hold the rest of a batch that has started merging.
        let at = steps.firstIndex(of: step == "iPhone tests" ? "merge" : step) ?? 0
        HStack(spacing: 3) {
            ForEach(steps.indices, id: \.self) { i in
                VStack(alignment: .leading, spacing: 2) {
                    Capsule().fill(i < at ? Theme.green : i == at ? Theme.claude : Theme.track).frame(height: 4)
                    Text(steps[i] == "tc" ? "typecheck" : steps[i]).font(.caption2)
                        .foregroundStyle(i == at ? .primary : .tertiary)
                }
            }
        }
    }
}

/// Lays children out left to right, wrapping to new lines.
private struct Flow: Layout {
    var spacing: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 400
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x + size.width > width, x > 0 { x = 0; y += line + spacing; line = 0 }
            x += size.width + spacing; line = max(line, size.height)
        }
        return CGSize(width: width, height: y + line)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, line: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX, x > bounds.minX { x = bounds.minX; y += line + spacing; line = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: .unspecified)
            x += size.width + spacing; line = max(line, size.height)
        }
    }
}

/// A Merged bar's breakdown, beside the popover as a Sessions bar's is: each project's merges or lands in the slot,
/// and for a day, its hours stacked by project.
struct MergeSlotDetail: View {
    struct Row: Identifiable {
        struct Hours { var name: String; var counts: [Int] }
        var name: String, n: Int, color: Color
        var id: String { name }
    }
    private struct Bar: Identifiable {
        var hour: Int, name: String, n: Int
        var id: String { "\(hour)\(name)" }
    }
    var title: String
    var rows: [Row]
    var hourly: [Row.Hours]?
    var domain: [String]
    var colors: [Color]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            Text("\(rows.reduce(0) { $0 + $1.n }) merged").font(.callout).foregroundStyle(.secondary).monospacedDigit()
            if let hourly {
                let bars = hourly.flatMap { s in s.counts.enumerated().map { Bar(hour: $0.offset, name: s.name, n: $0.element) } }
                let sums = Dictionary(grouping: bars, by: \.hour).map { (hour: $0.key, n: $0.value.reduce(0) { $0 + $1.n }) }.sorted { $0.hour < $1.hour }
                Chart {
                    ForEach(bars) { b in
                        BarMark(x: .value("hour", b.hour), y: .value("n", b.n), width: .fixed(7))
                            .foregroundStyle(by: .value("repo", b.name))
                    }
                    .stackCorners {
                        ForEach(sums, id: \.hour) { s in
                            BarMark(x: .value("hour", s.hour), yStart: .value("n", 0), yEnd: .value("n", s.n), width: .fixed(7))
                                .barCorners()
                        }
                    }
                }
                .chartForegroundStyleScale(domain: domain, range: colors)
                .chartLegend(.hidden)
                .chartXScale(domain: -0.6...23.6)
                .chartXAxis {
                    AxisMarks(values: [0, 6, 12, 18]) { v in
                        AxisValueLabel(centered: false, horizontalSpacing: 0) {
                            Text(SessionDayDetail.hourName(v.as(Int.self) ?? 0)).fixedSize().frame(width: 40).offset(x: -20)
                        }
                    }
                }
                .frame(height: 80)
            }
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                ForEach(rows) { r in
                    GridRow {
                        HStack(spacing: 4) {
                            Circle().fill(r.color).frame(width: 6, height: 6)
                            ProjectIcon(project: r.name)
                            Text(ProjectName.title(r.name)).foregroundStyle(.secondary)
                        }
                        Text(Format.short(r.n)).monospacedDigit().gridColumnAlignment(.trailing)
                    }
                }
            }
            .font(.callout)
        }
    }
}

