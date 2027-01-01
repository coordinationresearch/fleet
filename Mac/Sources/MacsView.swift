import Charts
import SwiftUI

/// The Macs popover: All Macs, one list of every machine (the hosts.json Macs, the rented Macs, the land servers as one
/// row), then what's picked. It opens on All Macs, with its Sections (FleetUseView.swift). A Mac's controls come
/// first (fans, power mode, simulators), then a line of state chips (thermal, power, watchdog, locks), the
/// history graph, and collapsible sections: CPU and Memory open; GPU, Sensors, Disk, Network, heavy jobs,
/// heavy runs and the Apps list closed, each header keeping numbers and a small graphic. Heavy now opens
/// itself while something runs outside heavy. Stop sits behind a ••• menu so a stray click can't stop anything.
struct MacsView: View {
    var store: MacsStore
    var scrolls = true
    /// Every section open, for snapshots.
    var expandAll = false
    var folds = FoldState("Macs")
    @State private var tab = "CPU"
    /// The popover's one range in minutes (TimeRange): the Mac's charts and the land servers' history both draw it
    ///.
    @AppStorage("macsGraphMinutes") private var graphMinutes = TimeRange.h2.minutes
    @State private var contentHeight: CGFloat = 400
    @FocusState private var focused: Bool
    @Environment(\.popoverWiden) private var widen
    @Environment(\.popoverWidth) private var roomy
    @Environment(\.controlsOn) private var controlsOn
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
        .frame(width: roomy ?? 440 * widen)
        .rollsNumbers()
        .focusEffectDisabled()
        // Rows are buttons; without this the first one shows a focus ring when the popover opens.
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear {
            focused = true
        }
        // The arrows pick the machine above or below the picked one, and All Macs over the first.
        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow], phases: .down) { press in
            guard let rows = store.reading.map({ top + rows($0).compactMap { $0 } }), !rows.isEmpty else { return .ignored }
            let step = press.key == .downArrow || press.key == .rightArrow ? 1 : -1
            let next = rows.firstIndex(of: picked).map { min(max($0 + step, 0), rows.count - 1) } ?? (step > 0 ? 0 : rows.count - 1)
            pick(rows[next])
            return .handled
        }
        .popoverKeys(phone: "123456789") { keys }
    }

    /// The popover's keys, each only while a click on its button would do something: 1, 2, … pick the machine in that row,
    /// and the rest are the picked one's.
    var keys: [PopoverKey] {
        guard let m = store.reading else { return [] }
        var out = rows(m).enumerated().compactMap { i, row -> PopoverKey? in
            guard let row, let key = Self.number(i) else { return nil }
            return PopoverKey(key: key, name: "Pick \(key)") { pick(row) }
        }
        guard !picksLand, !picksAll, let mac = openMac else { return out }
        if let share = store.screenShareURL(mac) {
            out.append(PopoverKey(key: "\r", name: "Screen Share") { store.openShare(share) })
        }
        guard mac.reachable, controlsOn else { return out }
        if let power = PowerMode.of(mac) {
            out += PowerPicker.keys(power, picked: store.shownPower(mac.key, power), section: "Controls") { mode in
                Task { await store.setPowerMode(mac, mode, source: power.source) }
            }
        }
        if let f = mac.fans, f.installed == true, store.actionHost(mac) != nil {
            let next = Self.nextFans(store.shownFans(mac) ?? f.picked)
            out.append(PopoverKey(key: "f", name: "Fans", section: "Controls") { Task { await store.setFans(mac, next) } })
        }
        if canTest(mac), store.acting == nil, mac.readings?.network != nil {
            out.append(PopoverKey(key: "t", name: "Test", section: "Network") { Task { await store.speedTest(mac) } })
        }
        return out
    }

    /// The number key of the list's row `i`, for the first nine.
    static func number(_ i: Int) -> Character? { (0..<9).contains(i) ? Character("\(i + 1)") : nil }

    /// The fan mode after `mode`, in the picker's order and around.
    static func nextFans(_ mode: String) -> String {
        let order = ["follow", "pinned", "auto"]
        return order[((order.firstIndex(of: mode) ?? -1) + 1) % order.count]
    }

    private func canTest(_ mac: MacsReading.Mac) -> Bool {
        return !showsLast && !store.remote && store.actionHost(mac) != nil
    }

    /// What can be picked: All Macs, a Mac by its key, a rented Mac by its builders.json key, or the land servers.
    private enum Row: Equatable { case all, mac(String), rented(String), land }

    /// What's over the list's rows. The number keys count the list alone, so 1 stays its first machine.
    private var top: [Row] {
        []
    }

    private var picksAll: Bool {
        false
    }

    /// The list's rows in order, nil for one with nothing to pick.
    private func rows(_ m: MacsReading) -> [Row?] {
        var out: [Row?] = m.macs.map { .mac($0.key) }
        return out
    }

    private var picksLand: Bool {
        false
    }


    /// The picked rented Mac's key; the public build has no rented Macs.
    private var pickedRentedKey: String? {
        nil
    }

    private var picked: Row {
        if picksAll { return .all }
        return pickedRentedKey.map { .rented($0) } ?? (picksLand ? .land : .mac(store.selected ?? ""))
    }

    /// One click picks the row, so its numbers show below, and a double-click opens its screen. One handler, so the first click picks with no wait for a
    /// second. macOS counts a double-click by time and distance, not by row, so the second click opens only a row the
    /// first one picked. On the phone a tap only picks: a long press opens the peek there.
    private func click(_ row: Row, open: () -> Void) {
        let again = row == picked
        rolling { pick(row) }
        if again, Platform.doubleClick { open() }
    }

    private func pick(_ row: Row) {
        guard row != picked else { return }
        switch row {
        case .all:
            break   // the public build has no All Macs, and a case needs a statement
        case .mac(let key):
            // All Macs samples no Mac every 2 seconds, so the Mac under it needs a read too.
            let same = store.selected == key && !picksAll
            store.selected = key
            if !same { Task { await store.refreshSelected() } }
        case .rented(let key):
            break   // the public build has no rented Macs, and a case needs a statement
        case .land:
            break   // the public build has no land servers, and a case needs a statement
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let m = store.reading, let mac = store.selected.flatMap(m.mac) ?? m.macs.first {
                // The headline, then the list that picks what everything under it shows.
                VStack(alignment: .leading, spacing: SectionTitle.below) {
                    hero(mac, m)
                    machines(m)
                    if mac.reachable, picked == .mac(mac.key) { rangeRow(mac) }
                }
                .padding(.horizontal, 14).padding(.top, 12)
                Group {
                    detail(mac, m).padding(.top, SectionTitle.gap)
                }
                .padding(.horizontal, 14).padding(.bottom, 10)
            } else {
                Text(store.problem ?? store.reading?.error ?? "Reading the Macs…").foregroundStyle(.secondary).padding(14)
            }
            UpdateRow().padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 2)
            footer.padding(.horizontal, 14).padding(.vertical, 8)
        }
    }



    // MARK: headline and list

    /// Every machine in one list: your Macs, the rented Macs, the land servers as one row, then his iPhones.
    private func machines(_ m: MacsReading) -> some View {
        VStack(spacing: 0) {
            let alone = m.macs.contains { $0.alone == true }
            MachineHeader(span: alone ? .m10 : .h2).padding(.bottom, 1)
            ForEach(Array(m.macs.enumerated()), id: \.element.key) { macRow($1, m, number: Self.number($0)) }
            if alone { otherMacs }
        }
        .padding(.horizontal, -6)
    }

    /// Where the other Macs' rows would be, for someone with no clone (MacsCollector).
    private var otherMacs: some View {
        HStack(spacing: 7) {
            Image(systemName: "desktopcomputer").machineOutline().font(.system(size: 12 * widen)).foregroundStyle(.tertiary).frame(width: 18 * widen)
            Text("Other Macs " + Self.needsRepo).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .machineRow()
    }

    /// What an `alone` Mac's view says where something comes only with the clone.
    static let needsRepo = "need the Fleet repo"

    private func hero(_ mac: MacsReading.Mac, _ m: MacsReading) -> some View {
        let last = m.quiet?[mac.key]?.ts
        return HeroLine(value: mac.reachable ? MacsItem.loadText(mac.per_core) : last.map(Self.since) ?? "–",
                        valueColor: mac.reachable ? tint(mac.loadLevel) : .primary,
                        label: mac.reachable ? "load per core on \(mac.name)" + (mac.stale_s.map { " · \($0) s old" } ?? "")
                            : last == nil ? "\(mac.name) hasn't answered yet" : mac.alone == true ? "since the last reading" : "since \(mac.name) answered") {
        }
        .tip([[mac.host ?? mac.key].filter { $0 != mac.name }.first, mac.cores.map { "\($0) cores" }, mac.role,
              mac.readings?.cpu?.uptime_s.map { "up " + Self.ago($0) }]
            .compactMap { $0 }.joined(separator: " · "))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if let share = store.screenShareURL(mac) { store.openShare(share) } }
    }

    /// How long ago `ts` was.
    private static func since(_ ts: Double) -> String { ago(max(0, Date().timeIntervalSince1970 - ts)) }

    /// One Mac's row. A quiet Mac keeps its last numbers, in grey and with their age, over an empty meter.
    private func macRow(_ mac: MacsReading.Mac, _ m: MacsReading, number: Character?) -> some View {
        let on = picked == .mac(mac.key)
        let off = !mac.reachable
        let quiet = off ? m.quiet?[mac.key] : nil
        let shown = quiet?.entry ?? mac
        let use = quiet == nil ? m.usage(mac) : MacsReading(macs: [shown]).usage(shown)
        let stops = stopLines(mac, off: off)
        return MachineRow(symbol: mac.symbol ?? "desktopcomputer", name: mac.name,
                          perCore: shown.reachable ? shown.per_core : nil, history: store.twoHours(mac.key), historyAt: store.longAt[mac.key], span: mac.alone == true ? .m10 : .h2, bars: [.cpu(use.cpu), .memory(use.mem)],
                          stopped: HealthAlert.corner(mac, now: Date().timeIntervalSince1970), dim: off, picked: on, number: number) {
            if off {
                // A quiet Mac: how long since it answered, which its icons can't say.
                if let ts = quiet?.ts {
                    HStack(spacing: 2) { Image(systemName: "clock"); Text(Self.since(ts)) }
                } else {
                    Text("no reading")
                }
                if screenFails(mac) { StatusIcons(icons: [Self.screenIcon]) }
            } else {
                StatusIcons(icons: Self.icons(mac, screenFails: screenFails(mac)))
            }
        }
        .machineRow(picked: on)
        .onTapGesture { click(.mac(mac.key)) { if let share = store.screenShareURL(mac) { store.openShare(share) } } }
        .rowLabel(Self.rowTip(mac, use: use, quiet: quiet, stops: stops))
    }

    /// A Mac's status icons: why it takes no more builds or its room, a stale reading's clock, the builds waiting there,
    /// and a failed screen check, which the menu bar tile doesn't outline. The row's hover has each in words.
    static func icons(_ mac: MacsReading.Mac, screenFails: Bool) -> [StatusIcon] {
        // An `alone` Mac has no heavy, so no room to know or not know.
        var out = mac.builds?.icons ?? (mac.alone == true ? [] : [StatusIcon(symbol: "questionmark.circle")])
        if mac.stale_s != nil { out.append(StatusIcon(symbol: "clock")) }
        if let w = mac.waiting, w > 0 { out.append(StatusIcon(symbol: "hourglass", count: "\(w)")) }
        if screenFails { out.append(screenIcon) }
        return out
    }

    static let screenIcon = StatusIcon(symbol: "display.trianglebadge.exclamationmark", stays: true)

    private func screenFails(_ mac: MacsReading.Mac) -> Bool {
        false
    }

    /// The row's hover: its numbers, then in words what each icon shows, then what stops work there; a quiet Mac's says
    /// why it's quiet.
    static func rowTip(_ mac: MacsReading.Mac, use: (cpu: Double?, mem: Double?), quiet: MacsReading.Quiet?, stops: [String]) -> String {
        var out: [String] = []
        if mac.reachable {
            let pct = { (v: Double?, what: String) in v.map { String(format: "%.0f%% ", $0) + what } ?? "\(what) unknown" }
            out.append("\(mac.name): \(mac.per_core.map(MacsItem.loadText) ?? "–") per core, \(pct(use.cpu, "CPU")), \(pct(use.mem, "memory"))")
            if let words = mac.builds?.words ?? (mac.alone == true ? nil : "room unknown") {
                out.append(words.prefix(1).uppercased() + words.dropFirst())
            }
            if let w = mac.waiting, w > 0 { out.append("\(w) build\(w == 1 ? "" : "s") waiting") }
            if let age = mac.stale_s { out.append("\(age) s old: the last refresh missed (\(mac.stale_error ?? "no reading"))") }
        } else {
            let last = mac.alone == true ? "was last read" : "last answered"
            out.append(quiet?.ts.map { "\(mac.name) \(last) \(since($0)) ago" } ?? "\(mac.name) hasn't answered yet")
            if let why = quiet?.why, !why.isEmpty { out.append(why) }
        }
        return (out + stops).joined(separator: "\n")
    }

    /// One line for each thing that stops work on a Mac: a fresh health failure that stops some ("Disk stops builds"),
    /// and a failed screen check, which has its own probe and so still shows while the load read doesn't answer.
    private func stopLines(_ mac: MacsReading.Mac, off: Bool) -> [String] {
        let now = Date().timeIntervalSince1970
        var out = !off && HealthAlert.corner(mac, now: now)
            ? HealthAlert.failing(mac, now: now).filter(HealthAlert.stopping).map { "\($0.name) stops \(HealthAlert.work($0.stops ?? []))" } : []
        return out
    }




    // MARK: one Mac

    private func detail(_ mac: MacsReading.Mac, _ m: MacsReading) -> some View { shippedDetail(mac, m) }

    @ViewBuilder
    private func shippedDetail(_ mac: MacsReading.Mac, _ m: MacsReading) -> some View {
        if mac.reachable {
            VStack(alignment: .leading, spacing: SectionTitle.gap) {
                // Controls first, Away inside it: settings and moves in one place near the top.
                controlsSection(mac)
                if let r = mac.readings {
                    cpu(mac, r.cpu, m)
                    memory(mac, r.memory, m)
                    if mac.alone == true, r.gpu == nil { unread("GPU", mac.readings_error) } else { gpu(r.gpu, spark: m.series(mac.key, 2)) }
                    sensors(mac, r)
                    disk(r.disk, fallback: mac.disk, guard: mac.disk_guard)
                    network(mac, r.network)
                } else {
                    if let e = mac.readings_error { Text("macmon: \(e)").font(.caption).foregroundStyle(.secondary) }
                }
                health(mac, all: m.macs)
                jobs(mac)
                runs(mac, all: m.macs)
                using(mac)
            }
        } else {
            quietDetail(mac, m.quiet?[mac.key], m)
        }
    }

    /// A section with no reading: closed it says so, open it says why.
    private func unread(_ name: String, _ why: String?) -> some View {
        section(name, lines: [Text("unknown")]) { unit(why ?? "no reading") }
    }

    /// A Mac that doesn't answer: why, as far as Fleet can tell, its last 24 hours, and its last reading folded and
    /// faded.
    private func quietDetail(_ mac: MacsReading.Mac, _ quiet: MacsReading.Quiet?, _ m: MacsReading) -> some View {
        VStack(alignment: .leading, spacing: SectionTitle.gap) {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(quiet?.why ?? mac.error ?? "No reading.").font(.callout.weight(.semibold))
                    if let o = quiet?.overloaded { Text(o).font(.callout).foregroundStyle(.secondary) }
                }
                if let q = quiet, q.answered != nil { ReachStrip(quiet: q) }
                HStack(spacing: 8) {
                    if let share = store.screenShareURL(mac) {
                        Button { store.openShare(share) } label: { KeyLabel(Self.screenWord, "\r") }
                    }
                    #if os(macOS)
                    // Find My answers for a Mac that's asleep or off the tailnet. It and the ssh command are the Mac's alone (docs/plans/fleet-iphone.md,
                    // technical call 3).
                    if mac.alone != true {
                        Button("Find My") { Platform.open(URL(fileURLWithPath: "/System/Applications/FindMy.app")) }
                    }
                    if let ssh = mac.ssh {
                        Button("Copy ssh command") { Platform.copy("ssh \(ssh)") }
                    }
                    #endif
                    Spacer(minLength: 0)
                    ProgressView().controlSize(.mini)
                    Text("still trying").font(.caption).foregroundStyle(.secondary)
                }
                .controlSize(.small)
            }
            if let last = quiet?.entry, let ts = quiet?.ts {
                VStack(alignment: .leading, spacing: SectionTitle.below) {
                    Text("Last reading, \(MacsReading.Quiet.clock(ts))").font(.caption).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 12) {
                        if let r = last.readings {
                            cpu(last, r.cpu, m)
                            memory(last, r.memory, m)
                            disk(r.disk, fallback: last.disk, guard: last.disk_guard)
                        }
                        health(last, all: m.macs)
                        using(last)
                    }
                    .saturation(0.25).opacity(0.65)
                }
                .task(id: mac.key) { await store.readLong(mac) }
            }
        }
    }

    /// Whether the open Mac's sections show a reading from before it went quiet.
    private var showsLast: Bool { openMac.map { !$0.reachable } ?? false }

    private var openMac: MacsReading.Mac? { store.reading.flatMap { r in store.selected.flatMap(r.mac) ?? r.macs.first } }

    /// When the open Mac's sections were read: now, or when a quiet Mac last answered.
    private var asOf: Double {
        openMac.flatMap { $0.reachable ? nil : store.reading?.quiet?[$0.key]?.ts } ?? Date().timeIntervalSince1970
    }

    /// The range every section's chart draws, 10 minutes to 90 days, as range tiles: each the picked Mac's average CPU
    /// busy over that range, as the land servers' tiles give their utilization over the same pick.
    /// 10 minutes draws Fleet's own readings, every 2 seconds for the open Mac. Past 7 days the charts read mac-load's hourly rollup (`sample.py --hourly`), every 30 minutes.
    /// One week of records, read every 30 minutes and topped up every minute, fills every range.
    private func rangeRow(_ mac: MacsReading.Mac) -> some View {
        let tick = Int((store.updatedAt?.timeIntervalSince1970 ?? 0) / 60)
        let old = store.historyAge(mac.key, range: range)
        return VStack(alignment: .leading, spacing: 4) {
            // On the phone, history the feeding Mac stopped reading says how old it is (AGENTS.md, Item design).
            if let old {
                Label(Self.old(old.age), systemImage: "clock").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    .lineLimit(1).tip(old.why ?? "")
            }
            if mac.alone == true {
                // Fleet's own readings fill 10 minutes. The longer ranges come from the clone's sampler, so its words
                // take their tiles' room.
                HStack(spacing: 10) {
                    RangeTiles(tiles: [cpuTile(mac, .m10, old: false)], picked: TimeRange.m10.minutes) { _ in }.frame(width: 70 * widen)
                    unit("Longer ranges " + Self.needsRepo)
                    Spacer(minLength: 0)
                }
            } else {
                RangeTiles(tiles: TimeRange.live.map { cpuTile(mac, $0, old: store.historyAge(mac.key, range: $0) != nil) }, picked: graphMinutes) { graphMinutes = $0 }
            }
        }
        .task(id: "\(mac.key)/\(tick)") { await store.readLong(mac) }
    }

    /// One range's tile: `CPU 84%`, `20% · 2d` when the records reach back only 2 days (with `CPU` it cut off at 440 pt),
    /// `…` before the first read, `–` when it failed.
    private func cpuTile(_ mac: MacsReading.Mac, _ r: TimeRange, old: Bool) -> RangeTile {
        guard let avg = store.cpuBusy(mac.key, r) else {
            let failed = store.longProblems[mac.key]
            return RangeTile(range: r, value: failed == nil ? "…" : "–", fill: 0, color: .secondary, tip: failed ?? "")
        }
        let held = store.coveredDays[mac.key].flatMap { d in r.minutes > d * 1440 ? d : nil }
        let color = old ? Color.secondary : Self.cpuTileColor(avg)
        return RangeTile(range: r, value: Self.cpuTileText(avg, held: held), valueColor: color, fill: avg / 100, color: color,
                         tip: "\(mac.name)" + (held.map { ", \($0) days of records" } ?? ""))
    }

    /// The line the load per core chart is read against: the daily Mac's cap while its fresh reading says it's set
    /// (Normal or Call, lifted or not), else a target of 2 per core, hostload's busy mark.
    static func loadLimit(_ mac: MacsReading.Mac, extra: Double) -> TrendChart.Limit {
        return .init(value: 2, name: "target")
    }

    static func capExtra(_ mac: MacsReading.Mac, collected: Date?) -> Double {
        return 0
    }

    static func cpuTileText(_ avg: Double, held: Int?) -> String {
        held.map { "\(Int(avg.rounded()))% · \($0)d" } ?? "CPU \(Int(avg.rounded()))%"
    }

    private var range: TimeRange { openMac?.alone == true ? .m10 : TimeRange(rawValue: graphMinutes) ?? .h2 }

    /// The picked Mac's history over the picked range, as one section's chart.
    @ViewBuilder
    private func trend(_ lines: [TrendChart.Line], _ unit: TrendChart.Unit, height: CGFloat = 56, marks: [Double] = [],
                       limit: TrendChart.Limit? = nil) -> some View {
        let key = store.selected ?? store.reading?.macs.first?.key
        let buckets = key.flatMap { store.buckets($0, range) }
        // A quiet Mac's records can't be read now, so a chart Fleet hadn't read before it went quiet stays out.
        if buckets != nil || !showsLast {
            // History the phone's feed stopped refreshing fades and drops its colors, as a stale screen does.
            var chart = TrendChart(buckets: buckets, range: range, lines: lines, unit: unit, marks: marks, limit: limit, height: height)
            let _ = key.flatMap { store.longProblems[$0] }.map { chart.loadingText = $0 }
            if key.flatMap({ store.historyAge($0, range: range) }) != nil {
                chart.saturation(0).opacity(0.5)
            } else {
                chart
            }
        }
    }

    /// Whether the open Mac's records in the picked range have the metric: the signal and speed-test charts stay out
    /// for a Mac with no Wi-Fi, before its first test, and in ranges older than 2026-12-11.
    private func hasHistory(_ m: LoadHistory.Metric) -> Bool {
        let key = store.selected ?? store.reading?.macs.first?.key
        let start = Date.now.addingTimeInterval(-range.seconds)
        return (key.flatMap { store.buckets($0, range) } ?? []).contains { $0.t >= start && $0.values[m] != nil }
    }

    /// "40 s old", "12 min old", "3 h old", "2 d old", as the phone's stale cards say it.
    static func old(_ age: TimeInterval) -> String {
        let s = max(0, Int(age))
        if s < 60 { return "\(s) s old" }
        if s < 3600 { return "\(s / 60) min old" }
        if s < 48 * 3600 { return "\(s / 3600) h old" }
        return "\(s / 86400) d old"
    }

    /// The quiet Mac's button to its screen: Screen Sharing on the Mac, the screen app on the phone.
    static var screenWord: String {
        #if os(macOS)
        return "Screen Share"
        #else
        return "Screen"
        #endif
    }

    /// The Controls row's button to a Mac's screen: Screen Sharing on the Mac, the screen app on the phone.
    static func screenButton(_ name: String) -> String {
        #if os(macOS)
        return "Screen Share \(name)"
        #else
        return "Screen on \(name)"
        #endif
    }

    /// Green at 30% average busy and under, yellow at 50%, amber at 70%, red at 90%, blended between.
    static func cpuTileColor(_ busy: Double) -> Color { Theme.heat((busy - 30) / 60) }

    private static let gpuLine = MacsItem.gpuColor

    /// Times on the local clock's `every`-second boundaries between `start` and `end`.
    static func clockTicks(from start: Date, to end: Date, every: TimeInterval) -> [Date] {
        let offset = Double(TimeZone.current.secondsFromGMT(for: end))
        var t = ((start.timeIntervalSince1970 + offset) / every).rounded(.up) * every - offset
        var out: [Date] = []
        while t <= end.timeIntervalSince1970 { out.append(Date(timeIntervalSince1970: t)); t += every }
        return out
    }

    // MARK: controls and state chips

    /// Everything clickable about this Mac, together under its name: Screen Share, the fan picker, the power mode
    /// picker (each with its install command where its helper is missing), and Shut down for booted simulators.
    @ViewBuilder
    private func controls(_ mac: MacsReading.Mac) -> some View {
        let host = store.actionHost(mac)
        let rpm = (mac.readings?.sensors?.fans ?? []).map { "\($0.rpm)" }.joined(separator: " · ")
        VStack(alignment: .leading, spacing: 5) {
            if let share = store.screenShareURL(mac) {
                label("Screen") {
                    Button { store.openShare(share) } label: { KeyLabel(Self.screenButton(mac.name), "\r") }.controlSize(.small)
                    Spacer(minLength: 0)
                }
            }
            if mac.isRented, mac.fans?.installed != true, rpm.isEmpty {
                // A rented Mac is a virtual machine with no fans to read or set, so it gets no install command.
                label("Fans") {
                    unit("unknown")
                    Spacer(minLength: 0)
                }
            } else if let f = mac.fans, f.installed == true, host != nil {
                let mode = store.shownFans(mac) ?? f.picked
                label("Fans") {
                    Picker("", selection: Binding(get: { mode }, set: { new in
                        Task { await store.setFans(mac, new) }
                    })) {
                        Text("Follow load").tag("follow")
                        Text("Pin at max").tag("pinned")
                        Text("Automatic").tag("auto")
                    }
                    .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                    .shown(controlsOn)
                    Text(fanState(f, mode: mode)).font(.caption).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                        .tip(f.since.map { "Since " + Date(timeIntervalSince1970: $0).formatted(date: .omitted, time: .shortened) } ?? "")
                    Spacer(minLength: 0)
                }
                // Beside the word, in the label column's spare room.
                .overlay(alignment: .leading) { KeyCap("f").offset(x: 29) }
            } else {
                label("Fans") {
                    if !rpm.isEmpty { Text(rpm).font(.caption.weight(.semibold)).monospacedDigit(); unit("rpm") }
                    if controlsOn { unit("control not installed") } else if rpm.isEmpty { unit("unknown") }
                    Spacer(minLength: 0)
                    #if os(macOS)
                    if let cmd = mac.fan_install {
                        Button("Copy install command") { Platform.copy(cmd) }.controlSize(.small)
                    }
                    #endif
                }
            }
            if let power = PowerMode.of(mac) {
                label("Power") {
                    if !controlsOn { PowerReading(power: power) }
                    PowerPicker(power: power, picked: store.shownPower(mac.key, power)) { mode in Task { await store.setPowerMode(mac, mode, source: power.source) } }
                        .shown(controlsOn)
                }
            }
            ForEach(mac.sims ?? [], id: \.udid) { s in
                label("Sim") {
                    Text(s.name).font(.caption).lineLimit(1)
                    unit(s.runtime)
                    Spacer(minLength: 0)
                    if host != nil {
                        Button("Shut down") { Task { await store.shutDown(mac, s) } }
                            .controlSize(.small).shown(controlsOn)
                    }
                }
            }
        }
    }

    /// Fans, power mode and simulators, closed by default: settings change rarely, so the top keeps the
    /// readings.
    @ViewBuilder
    private func controlsSection(_ mac: MacsReading.Mac) -> some View {
        controlsFold(mac, now: .now)
    }

    private func controlsFold(_ mac: MacsReading.Mac, now: Date) -> some View {
        let fans = mac.fans.flatMap { f in f.installed == true ? "fans " + fanWord(store.shownFans(mac) ?? f.picked) : nil }
        let power = PowerMode.of(mac).flatMap { store.shownPower(mac.key, $0) }.map { PowerMode.word($0).lowercased() + " power" }
        let sims = (mac.sims ?? []).count
        var parts = [fans, power, sims > 0 ? "\(sims) sim\(sims == 1 ? "" : "s")" : nil]
        var opens = false
        return section("Controls", lines: Header.lines(parts.compactMap { $0 }.map { Text($0) }), opens: opens) {
            controls(mac)
        }
    }


    private func fanWord(_ mode: String) -> String {
        switch mode {
        case "pinned": "at max"
        case "follow": "follow load"
        default: "automatic"
        }
    }

    private func fanState(_ f: MacsReading.Fans, mode: String) -> String {
        let since = f.since.map { " " + Date(timeIntervalSince1970: $0).formatted(date: .omitted, time: .shortened) } ?? ""
        switch mode {
        case "pinned": return f.forced == true ? "at max" : "pinning…"
        case "follow":
            guard f.up == true else { return "auto\(since)" }
            let at = (f.level ?? 100) >= 100 ? "max" : "\(f.level ?? 100)%"
            return f.forced == true ? "\(at)\(since)" : "to \(at)\(since)"
        default: return "automatic"
        }
    }

    // MARK: sections

    /// A section opens by default when `opens` says so; his click holds from there, across Macs and
    /// relaunches.
    private func isOpen(_ name: String, _ opens: Bool) -> Bool { expandAll || folds.isOpen(name, opens) }

    private func section(_ name: String, summary: String = "", lines: [Text] = [], level: Int = 0, opens: Bool = false,
                         accessory: AnyView? = nil, @ViewBuilder _ body: @escaping () -> some View) -> some View {
        // A quiet Mac's last reading starts closed, whatever is open on the others.
        let id = showsLast ? "last " + name : name
        let open = isOpen(id, opens && !showsLast)
        return Fold(name: name, summary: summary, lines: lines, level: level, open: open, accessory: accessory, toggle: {
            folds.click(id, from: open)
        }, content: body)
    }

    private func spark(_ values: [Double], _ c: Color, heat: [TrendChart.Heat]? = nil) -> AnyView? {
        values.count > 1 ? AnyView(MiniSpark(values: values, color: c, heat: heat).frame(width: 40, height: 11)) : nil
    }

    /// A summary sparkline from the open Mac's last 30 minutes of mac-load records: the metrics summed per minute,
    /// scaled from `floor` to `top`, or to the series' own peak when there's no fixed top (disk and network rates).
    private func longSpark(_ metrics: [LoadHistory.Metric], _ c: Color, floor: Double = 0, top: Double? = nil,
                           heat: [TrendChart.Heat]? = nil) -> AnyView? {
        let key = store.selected ?? store.reading?.macs.first?.key
        let vs = (key.flatMap { store.long[$0]?[TimeRange.m30.rawValue] } ?? []).compactMap { b -> Double? in
            let xs = metrics.compactMap { b.values[$0] }
            return xs.isEmpty ? nil : xs.reduce(0, +)
        }
        let peak = top ?? vs.max() ?? 0
        // Heat comes in the metric's units, so it's scaled as the values are.
        let scaled = heat?.map { TrendChart.Heat(v: ($0.v - floor) / (peak - floor) * 100, color: $0.color) }
        return peak > floor ? spark(vs.map { ($0 - floor) / (peak - floor) * 100 }, c, heat: scaled) : nil
    }

    @ViewBuilder
    private func cpu(_ mac: MacsReading.Mac, _ c: MacsReading.Readings.CPU?, _ m: MacsReading) -> some View {
        let pc = mac.per_core ?? 0
        let cpuColor = Color(nsColor: MacsItem.cpuColor)
        let limit = Self.loadLimit(mac, extra: Self.capExtra(mac, collected: store.entryReadAt(mac.key)))
        // Load per core leads, in its warning color: the level reads it, and the item's own number is it.
        section("CPU", lines: Header.lines(([Header.num(String(format: "%.1f", pc), "per core", Header.ink(mac.loadLevel)),
                                             c?.usage.map { Header.num("\(Int($0.rounded()))%", "busy") }, mac.trend.map { Text($0) }] as [Text?])
                    .compactMap { $0 }),
                level: mac.loadLevel, accessory: spark(m.series(mac.key, 1), cpuColor, heat: TrendChart.busyHeat)) {
            trend([.init(metric: .cpu, name: "Busy", color: cpuColor, fill: true, heat: TrendChart.busyHeat)], .percent)
            trend([.init(metric: .perCore, name: "Load per core", color: Theme.amber, fill: true, heat: TrendChart.loadHeat(limit.value))],
                  .perCore, height: 40, limit: limit)
            if let c {
                label("Time") {
                    Stacked(parts: [(c.user ?? 0, cpuColor), (c.system ?? 0, Theme.red.opacity(0.8))], total: 100)
                    trail {
                        key(cpuColor, String(format: "%.0f", c.user ?? 0), "user")
                        key(Theme.red.opacity(0.8), String(format: "%.0f", c.system ?? 0), "sys")
                        key(Theme.track, String(format: "%.0f", c.idle ?? 0), "idle")
                    }
                }
                ForEach(c.clusters ?? [], id: \.label) { k in
                    label("\(k.label)\(k.cores.map { " ×\($0)" } ?? "")") {
                        Bar(value: k.active ?? 0, color: k.label == "P" ? cpuColor : Theme.session)
                        trail {
                            num(String(format: "%.0f%%", k.active ?? 0), width: 36)
                            if let f = k.freq_mhz { unit(String(format: "%.2f GHz", f / 1000)) }
                        }
                    }
                }
                if let cores = c.cores, !cores.isEmpty {
                    label("Cores") {
                        HStack(alignment: .bottom, spacing: 1.5) {
                            ForEach(Array(cores.enumerated()), id: \.offset) { _, core in
                                ZStack(alignment: .bottom) {
                                    Rectangle().fill(Theme.track)
                                    Rectangle().fill(core.tier == "P" ? cpuColor : Theme.session)
                                        .frame(height: 16 * min(max(core.active ?? 0, 0), 100) / 100)
                                }
                                .frame(height: 16)
                                .clipShape(BarShape())
                            }
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
            label("Load") {
                LoadMeter(perCore: pc)
                trail {
                    num(String(format: "%.1f", pc), level: mac.loadLevel, width: 36)
                    unit("/core")
                    Spacer(minLength: 2)
                    if let l = c?.load ?? mac.load {
                        Text(l.map { String(format: "%.0f", $0) }.joined(separator: " ")).font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
            }
            // The renice watchdog, only once it has acted or load is over its line.
            if let wd = mac.watchdog, (wd.last_hour ?? 0) > 0 || wd.per_core > wd.threshold {
                let above = wd.per_core > wd.threshold
                label("Renice") {
                    num("\(wd.last_hour ?? 0)", level: above ? 1 : 0)
                    unit(String(format: "in the last hour · above %.1f/core", wd.threshold))
                    Spacer(minLength: 0)
                }
            }
        }
    }

    @ViewBuilder
    private func memory(_ mac: MacsReading.Mac, _ mem: MacsReading.Readings.Memory?, _ m: MacsReading) -> some View {
        let swapUsed = mem?.swap_used ?? mac.swap?.used, swapTotal = mem?.swap_total ?? mac.swap?.total
        let pressure = mem?.pressure ?? mac.pressure.map { $0 >= 4 ? "critical" : $0 >= 2 ? "warning" : "normal" }
        let pLevel = pressure == "critical" ? 2 : pressure == "warning" ? 1 : 0
        let kills = mac.memguard?.recentKills(now: Date.now.timeIntervalSince1970).count ?? 0
        // Pressure only once it isn't normal, swap only once there is some: each says nothing until then.
        let memHeat = (mem?.total).flatMap { TrendChart.memHeat(totalGB: $0 / gib) }
        let swapGB = (swapUsed ?? 0) / gib, memWarnings = (pLevel > 0 ? 1 : 0) + (kills > 0 ? 1 : 0)
        section("Memory", lines: Header.lines(([
            mac.free_gb.map { Header.num(String(format: "%.1f GB", $0), "available", Header.ink(mac.freeLevel)) },
            pLevel > 0 ? Text("pressure ") + Header.num(pressure ?? "", Header.ink(pLevel)) : nil,
            kills > 0 ? Header.num("\(kills)", kills == 1 ? "kill" : "kills", Theme.amber) : nil,
            swapGB >= 0.1 ? Header.num(String(format: "%.1f GB", swapGB), "swap") : nil] as [Text?]).compactMap { $0 }, keep: 1 + memWarnings),
                level: max(mac.freeLevel, pLevel),
                accessory: spark(m.series(mac.key, 3), TrendChart.memTeal, heat: memHeat)) {
            trend([.init(metric: .mem, name: "Used", color: TrendChart.memTeal, fill: true, heat: memHeat)], .percent)
            // Swap stays one color: macOS grows the swap file as it needs, so there's no fixed size to near.
            trend([.init(metric: .swap, name: "Swap", color: Theme.red)], .gb, height: 40)
            if let mem, let total = mem.total {
                // What isn't used splits into cached files, which macOS drops on demand, and pages that are empty now.
                let cache = min(mem.cached ?? 0, mem.free ?? 0)
                let empty = mem.free.map { max(0, $0 - cache) }
                let parts: [(Double, Color)] = [(mem.app ?? 0, Theme.claude), (mem.wired ?? 0, Theme.codex), (mem.compressed ?? 0, Theme.amber),
                                                (cache, Color.secondary.opacity(0.45))]
                label("Used") {
                    Stacked(parts: parts, total: total)
                    trail {
                        num(String(format: "%.1f", ((mem.app ?? 0) + (mem.wired ?? 0) + (mem.compressed ?? 0)) / gib), width: 36)
                        unit(String(format: "of %.0f GB", total / gib))
                    }
                }
                HStack(spacing: 7) {
                    Spacer().frame(width: 48 * widen)
                    legend("app", mem.app, Theme.claude)
                    legend("wired", mem.wired, Theme.codex)
                    legend("compr.", mem.compressed, Theme.amber)
                    if mem.cached != nil { legend("cache", cache, Color.secondary.opacity(0.45)) }
                    legend("free", empty, Theme.track)
                }
            }
            if let swapUsed, let swapTotal, swapTotal > 0 {
                let share = swapUsed / swapTotal
                let lvl = share >= 0.9 ? 2 : share >= 0.75 ? 1 : 0
                label("Swap") {
                    Bar(value: share * 100, color: lvl > 0 ? color(lvl) : Theme.session)
                    trail {
                        num(String(format: "%.1f", swapUsed / gib), level: lvl, width: 36)
                        unit(String(format: "of %.1f GB", swapTotal / gib))
                        if let g = mem?.swap_15m, abs(g) >= 0.1 * gib {
                            Text(String(format: "%+.1f in 15m", g / gib)).font(.caption2.weight(.semibold)).monospacedDigit().lineLimit(1)
                                .foregroundStyle(g >= 0.5 * gib ? color(1) : .secondary)
                        }
                    }
                }
            }
            label("Available") {
                num(mac.free_gb.map { String(format: "%.1f GB", $0) } ?? "–", level: mac.freeLevel)
                Spacer()
                if let pressure, pLevel > 0 {
                    Text("pressure \(pressure)").font(.caption.weight(.semibold)).foregroundStyle(color(pLevel))
                }
            }
        }
    }


    @ViewBuilder
    private func gpu(_ g: MacsReading.Readings.GPU?, spark values: [Double]) -> some View {
        if let g {
            let gpuColor = Color(nsColor: MacsItem.gpuColor)
            section("GPU", lines: Header.lines(([g.util.map { Header.num("\(Int($0.rounded()))%", "active") },
                                                 g.watts.map { Header.num(String(format: "%.1f W", $0)) }] as [Text?]).compactMap { $0 }),
                    accessory: spark(values, gpuColor, heat: TrendChart.gpuHeat)) {
                trend([.init(metric: .gpu, name: "Active", color: gpuColor, fill: true, heat: TrendChart.gpuHeat)], .percent)
                label("Active") {
                    Bar(value: g.util ?? 0, color: gpuColor)
                    trail {
                        num(String(format: "%.0f%%", g.util ?? 0), width: 36)
                        if let f = g.freq_mhz { unit(String(format: "%.2f GHz", f / 1000)) }
                        if let w = g.watts { unit(String(format: "%.1f W", w)) }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func sensors(_ mac: MacsReading.Mac, _ r: MacsReading.Readings) -> some View {
        let s = r.sensors, p = r.power
        let cpuHot = MacsReading.level(s?.cpu_temp ?? 0, 85, 95), gpuHot = MacsReading.level(s?.gpu_temp ?? 0, 85, 95)
        let thermal = s?.thermal ?? "nominal"
        let tLevel = MacsReading.thermalLevel(thermal)
        let over = mac.badge == "over adapter"
        let batt = MacsReading.batteryNote(p)
        // Warnings lead and stay however narrow the header, hot temperatures first: with every warning at once the
        // line can still overflow, and then the cut takes the battery or the adapter, not a temperature. The GPU's
        // temperature shows only when it's hot. Otherwise the fastest fan leads; the Battery popover has the power draw.
        let fan = s?.fans?.max { $0.rpm < $1.rpm }
        let cpuTemp = s?.cpu_temp.map { Header.num(String(format: "%.0f°", $0), "CPU", Header.ink(cpuHot)) }
        let battText = batt.map { b in
            b.level > 0 ? Header.num("\(Int(p?.battery_pct ?? 0))%", "battery", Header.ink(b.level)) : Text(b.text).foregroundStyle(.secondary)
        }
        let warnings = ([cpuHot > 0 ? cpuTemp : nil,
                         gpuHot > 0 ? s?.gpu_temp.map { Header.num(String(format: "%.0f°", $0), "GPU", Header.ink(gpuHot)) } : nil,
                         tLevel > 0 ? Text("throttling").foregroundStyle(Header.ink(tLevel)) : nil,
                         over ? Text("over adapter").foregroundStyle(Theme.amber) : nil,
                         (batt?.level ?? 0) > 0 ? battText : nil] as [Text?]).compactMap { $0 }
        // A rented Mac that reads no temperature, or a downloaded Fleet with no macmon, says so, never an empty header (AGENTS.md, Item design).
        let noTemp = (mac.isRented || mac.alone == true) && s?.cpu_temp == nil && s?.gpu_temp == nil
        let routine = ([fan.map { Header.num("\($0.rpm)", "rpm") }, cpuHot > 0 ? nil : cpuTemp,
                        noTemp ? Text("temp unknown").foregroundStyle(.secondary) : nil,
                        (batt?.level ?? 0) > 0 ? nil : battText] as [Text?]).compactMap { $0 }
        // The sparkline draws the fans as the number does, or the CPU's temperature on a Mac with no fans.
        // Its top is the highest any fan goes, so the scale holds when the fans swap the lead.
        let fanTop = s?.fans?.compactMap(\.max_rpm).max().map(Double.init)
        let graph = fan.map { _ in longSpark([.fanRpm], Theme.session, top: fanTop) }
            ?? longSpark([.cpuTemp], TrendChart.cpuBlue, floor: 40, top: 105, heat: TrendChart.tempHeat(TrendChart.cpuBlue))
        // With a fan graph, the warnings sit before it, as Network's signal does, so the graph stays beside its own number. Three
        // or more need the room, so the graph goes and they lead the line, which drops the routine parts first. A temperature graph keeps
        // them after it, the CPU's first.
        let crowded = warnings.count > 2
        let lead = fan != nil && graph != nil && !warnings.isEmpty && !crowded && !routine.isEmpty
        let accessory = crowded ? nil : !lead ? graph : AnyView(HStack(spacing: 6) {
            Header.joined(warnings).font(.caption).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
            graph
        })
        section("Sensors", lines: lead ? Header.lines(routine) : Header.lines(warnings + routine, keep: max(1, warnings.count)),
                level: max(cpuHot, gpuHot, tLevel, over ? 1 : 0, batt?.level ?? 0),
                accessory: accessory) {
            // Each temperature in its own color until it nears Sensors' marks, then amber and red as the header's.
            trend([.init(metric: .cpuTemp, name: "CPU", color: TrendChart.cpuBlue, heat: TrendChart.tempHeat(TrendChart.cpuBlue)),
                   .init(metric: .gpuTemp, name: "GPU", color: TrendChart.gpuGreen, heat: TrendChart.tempHeat(TrendChart.gpuGreen))], .celsius)
            trend([.init(metric: .fanRpm, name: "Fans", color: Theme.session)], .rpm, height: 40)
            trend([.init(metric: .sysW, name: "System", color: .primary.opacity(0.75),
                         heat: p?.adapter_w.map { TrendChart.drawHeat(adapterW: $0, base: .primary.opacity(0.75)) }), .init(metric: .cpuW, name: "CPU", color: Color(nsColor: MacsItem.cpuColor)),
                   .init(metric: .gpuW, name: "GPU", color: Color(nsColor: MacsItem.gpuColor)), .init(metric: .inW, name: "Adapter in", color: Theme.adapter)], .watts)
            if noTemp {
                label("Temp") {
                    unit(mac.alone == true ? mac.readings_error ?? "unknown" : "unknown")
                    Spacer(minLength: 0)
                }
            }
            if s?.cpu_temp != nil || s?.gpu_temp != nil {
                label("Temp") {
                    if let t = s?.cpu_temp { gauge("CPU", t, of: 105, String(format: "%.0f°", t), level: cpuHot) }
                    if let t = s?.gpu_temp { gauge("GPU", t, of: 105, String(format: "%.0f°", t), level: gpuHot) }
                    Spacer(minLength: 0)
                    if tLevel > 0 {
                        Text("throttling").font(.caption.weight(.semibold)).foregroundStyle(color(tLevel))
                    }
                }
            }
            if let fans = s?.fans, !fans.isEmpty {
                label("Fans") {
                    ForEach(Array(fans.enumerated()), id: \.offset) { i, f in
                        if let top = f.max_rpm, top > 0 {
                            gauge("\(i + 1)", Double(f.rpm), of: Double(top), "\(f.rpm)", level: 0)
                        } else {
                            num("\(f.rpm)")
                        }
                    }
                    unit("rpm")
                    Spacer(minLength: 0)
                }
            }
            if let p {
                // Without macmon there are no watts, and zeros would read as an idle Mac.
                if mac.alone != true || p.cpu_w != nil {
                    label("Power") {
                        Stacked(parts: [(p.cpu_w ?? 0, Color(nsColor: MacsItem.cpuColor)), (p.gpu_w ?? 0, Color(nsColor: MacsItem.gpuColor)),
                                        (p.ane_w ?? 0, Theme.session)], total: max(p.sys_w ?? 0, (p.cpu_w ?? 0) + (p.gpu_w ?? 0) + (p.ane_w ?? 0), 1))
                        trail {
                            key(Color(nsColor: MacsItem.cpuColor), Self.watts(p.cpu_w ?? 0), "CPU")
                            key(Color(nsColor: MacsItem.gpuColor), Self.watts(p.gpu_w ?? 0), "GPU")
                            key(Theme.session, String(format: "%.1f", p.ane_w ?? 0), "ANE")
                            if let w = p.sys_w { Spacer(minLength: 2); num(String(format: "%.0f W", w)) }
                        }
                    }
                }
                if let a = p.adapter_w {
                    label("Adapter") {
                        Bar(value: (p.sys_in_w ?? 0) / max(a, 1) * 100, color: over ? Theme.amber : Theme.green)
                        trail {
                            num(String(format: "%.0f", p.sys_in_w ?? 0), level: over ? 1 : 0, width: 36)
                            unit(String(format: "of %.0f W", a))
                            if over { num(String(format: "+%.0f", p.adapter_deficit ?? 0), level: 1) }
                        }
                    }
                }
                if p.has_battery == true, let pct = p.battery_pct {
                    let on = p.on_battery == true
                    let lvl = on && pct < 20 ? 2 : on ? 1 : 0
                    label("Battery") {
                        Bar(value: pct, color: lvl > 0 ? color(lvl) : Theme.green)
                        trail {
                            num("\(Int(pct))%", level: lvl, width: 36)
                            Image(systemName: on ? "battery.50percent" : p.charging == true ? "bolt.fill" : "powerplug.fill")
                                .font(.caption2).foregroundStyle(lvl > 0 ? color(lvl) : Theme.green)
                            unit(on ? "on battery" : p.charging == true ? "charging" : "plugged in")
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func disk(_ d: MacsReading.Readings.Disk?, fallback: MacsReading.Disk?, guard g: MacsReading.DiskGuard?) -> some View {
        if let free = d?.free ?? fallback?.free, let total = d?.total ?? fallback?.total {
            let gb = free / 1e9
            // Disk guard's marks: red under 40 GiB, amber under its floor (100 GiB).
            let gib = free / 1_073_741_824, floor = g?.floor_gib ?? 100
            let lvl = gib < 40 ? 2 : gib < floor ? 1 : 0
            let mbps = { (v: Double) in String(format: v >= 10 ? "%.0f MB/s" : "%.1f MB/s", v) }
            section("Disk", lines: Header.lines(([Header.num(String(format: "%.0f GB", gb), "free", Header.ink(lvl)),
                                                  d?.read_mbps.map { Text("read ") + Header.num(mbps($0)) },
                                                  d?.write_mbps.map { Text("write ") + Header.num(mbps($0)) }] as [Text?]).compactMap { $0 }),
                    level: lvl,
                    accessory: longSpark([.diskRead, .diskWrite], Theme.claude)) {
                trend([.init(metric: .diskRead, name: "Read", color: Theme.session), .init(metric: .diskWrite, name: "Write", color: Theme.claude)], .rate)
                trend([.init(metric: .diskFree, name: "Free", color: Theme.session, heat: TrendChart.diskHeat(floorGiB: floor))], .gb, height: 40)
                label("Used") {
                    Bar(value: (1 - free / max(total, 1)) * 100, color: lvl > 0 ? color(lvl) : Theme.session)
                    trail {
                        num(String(format: "%.0f", gb), level: lvl, width: 36)
                        unit(String(format: "GB free of %.0f", total / 1e9))
                    }
                }
                if let g {
                    label("Guard") {
                        Text(Self.guardLine(g, now: asOf))
                            .font(.caption2).foregroundStyle((g.problems ?? []).isEmpty ? Color.secondary : Theme.amber)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    }
                }
                if d?.read_mbps != nil || d?.write_mbps != nil {
                    label("I/O") {
                        arrow("arrow.down", String(format: "%.1f", d?.read_mbps ?? 0), "read")
                        arrow("arrow.up", String(format: "%.1f", d?.write_mbps ?? 0), "write")
                        unit("MB/s")
                        Spacer(minLength: 0)
                    }
                }
            }
        }
    }

    /// Wide enough for a check's name on one line or two ("SSH to other Macs"), which the other sections' column cuts.
    private static let healthNames: CGFloat = 84

    /// The health check's failures, what each stops, the worker's own repairs, and tools behind the other Macs.
    @ViewBuilder
    private func health(_ mac: MacsReading.Mac, all: [MacsReading.Mac]) -> some View {
        if let h = mac.health {
            let now = asOf
            let failing = HealthAlert.failing(mac, now: now)
            let behind = HealthAlert.behind(mac, among: all)
            let lvl = HealthAlert.corner(mac, now: now) ? 2 : failing.isEmpty ? 0 : 1
            // Failing names each check, dropping the last names whole when they don't fit.
            let parts: [Text] = failing.isEmpty
                ? [Header.num("\(HealthAlert.passing(h))", "checks pass")] + (behind.isEmpty ? [] : [Header.num("\(behind.count)", "behind")])
                : [Header.num("\(failing.count)", "failing", Header.ink(lvl))] + failing.map { Text($0.name) }
            section("Health", lines: Header.lines(parts), level: lvl) {
                ForEach(failing, id: \.name) { c in
                    label(c.name, width: Self.healthNames) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text([c.detail, (c.stops ?? []).isEmpty ? nil : "stops " + HealthAlert.work(c.stops ?? [])]
                                .compactMap { ($0 ?? "").isEmpty ? nil : $0 }.joined(separator: " · "))
                                .foregroundStyle(HealthAlert.stopping(c) ? Theme.red : Theme.amber).lineLimit(2)
                            if let line = HealthAlert.medic(c, now: now) {
                                if let url = HealthAlert.session(c) {
                                    Button { Platform.open(url) } label: {
                                        Text(line + " ↗").foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    .buttonStyle(.plain)
                                } else {
                                    Text(line).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                        .font(.caption2)
                        Spacer(minLength: 0)
                    }
                }
                if let r = h.repairs, !r.isEmpty {
                    label("Repaired", width: Self.healthNames) { Text(r.joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary).lineLimit(2); Spacer(minLength: 0) }
                }
                if !behind.isEmpty {
                    label("Behind", width: Self.healthNames) { Text(behind.joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary).lineLimit(3); Spacer(minLength: 0) }
                }
                if let t = h.time {
                    label("Checked", width: Self.healthNames) { Text(Format.time(Date(timeIntervalSince1970: t))).font(.caption2).foregroundStyle(.tertiary); Spacer(minLength: 0) }
                }
            }
        }
    }

    /// Disk guard's last run in one line: when, what it removed, and its problems.
    static func guardLine(_ g: MacsReading.DiskGuard, now: Double) -> String {
        guard let ts = g.ts else { return "waiting for its next run" }
        let when = DiskAlert.fresh(g, now: now) ? "ran " + Format.time(Date(timeIntervalSince1970: ts))
            : "hasn't run since " + Format.time(Date(timeIntervalSince1970: ts))
        var parts = [when]
        if let n = g.worktrees_removed, n > 0 { parts.append("removed \(n) worktree\(n == 1 ? "" : "s")") }
        if let n = g.offloaded, n > 0 { parts.append("offloaded \(n)") }
        parts += g.problems ?? []
        return parts.joined(separator: " · ")
    }

    /// Traffic in the closed header, with the Wi-Fi signal beside the sparkline, so a weak link shows before the
    /// section opens. Open, a Wi-Fi row (band, channel, width and link rate) and the last speed test with its Test.
    @ViewBuilder
    private func network(_ mac: MacsReading.Mac, _ n: MacsReading.Readings.Network?) -> some View {
        if let n {
            let spark = longSpark([.netIn, .netOut], Theme.session)
            section("Network", lines: Header.lines([Text("↓ ") + Header.num(Self.rate(n.down_bps ?? 0)), Text("↑ ") + Header.num(Self.rate(n.up_bps ?? 0))]),
                    accessory: n.wifi?.joined == true ? AnyView(HStack(spacing: 6) { signal(n.wifi!); spark }) : spark) {
                trend([.init(metric: .netIn, name: "Down", color: Theme.session), .init(metric: .netOut, name: "Up", color: Theme.claude)], .rate)
                if hasHistory(.wifiRssi) {
                    trend([.init(metric: .wifiRssi, name: "Signal", color: Theme.session)], .dbm, height: 40,
                          marks: MacsReading.Readings.Wifi.bands)
                }
                if hasHistory(.speedDown) {
                    trend([.init(metric: .speedDown, name: "Test down", color: Theme.session),
                           .init(metric: .speedUp, name: "Test up", color: Theme.claude)], .bits, height: 40)
                }
                label("Now") {
                    arrow("arrow.down", Self.rate(n.down_bps ?? 0), "down")
                    arrow("arrow.up", Self.rate(n.up_bps ?? 0), "up")
                    Spacer(minLength: 0)
                }
                if let w = n.wifi {
                    label("Wi-Fi") {
                        if w.error != nil {
                            Text("unknown").font(.caption).foregroundStyle(Theme.amber).tip(w.error ?? "")
                        } else if w.joined == true {
                            signal(w)
                            unit(Self.wifiLink(w))
                        } else {
                            unit(w.on == false ? "off" : "not joined")
                        }
                        Spacer(minLength: 0)
                    }
                }
                label("Speed") { speed(mac, n.speedtest) }
            }
        }
    }

    /// The Wi-Fi glyph filled to the signal and its dBm, both in the signal's color.
    private func signal(_ w: MacsReading.Readings.Wifi) -> some View {
        let rssi = Double(w.rssi ?? -100)
        return HStack(spacing: 2) {
            Image(systemName: "wifi", variableValue: min(max((rssi + 90) / 40, 0), 1)).font(.system(size: 9, weight: .semibold))
                .foregroundStyle(w.level > 0 ? color(w.level) : .secondary)
            num("\(w.rssi ?? 0) dBm", level: w.level)
        }
        .fixedSize()
    }

    /// The last speed test and its age, then Test on the Mac (the phone's control service has no speed test).
    private func speed(_ mac: MacsReading.Mac, _ t: MacsReading.Readings.Speedtest?) -> some View {
        let testing = store.acting == "\(mac.name) speed test"
        return HStack(spacing: 6) {
            if testing {
                unit("testing, about 20 s")
            } else if let t, t.error == nil, let down = t.down_bps, let up = t.up_bps {
                arrow("arrow.down", Self.mbps(down), "down")
                arrow("arrow.up", Self.mbps(up), "up")
                unit(Self.ago(Date.now.timeIntervalSince1970 - t.t) + " ago")
            } else if let t {
                Text("failed").font(.caption).foregroundStyle(Theme.amber).tip(t.error ?? "")
                unit(Self.ago(Date.now.timeIntervalSince1970 - t.t) + " ago")
            } else {
                unit("not run")
            }
            Spacer(minLength: 0)
            if canTest(mac) {
                Button { Task { await store.speedTest(mac) } } label: { KeyLabel("Test", "t") }
                    .controlSize(.small).disabled(!controlsOn || store.acting != nil)
            }
        }
    }

    /// "6 GHz · ch 69 · 160 MHz · 288 Mbps", and "Ethernet in use" when the default route goes another way.
    static func wifiLink(_ w: MacsReading.Readings.Wifi) -> String {
        var parts = [w.band.map { "\($0) GHz" }, w.channel.map { "ch \($0)" }, w.width_mhz.map { "\($0) MHz" },
                     w.tx_mbps.map { "\($0) Mbps" }].compactMap { $0 }
        if w.default_route == false { parts.append("Ethernet in use") }
        return parts.joined(separator: " · ")
    }

    static func mbps(_ bps: Double) -> String { String(format: bps >= 1e7 ? "%.0f Mbps" : "%.1f Mbps", bps / 1e6) }

    // MARK: heavy jobs and runs

    /// heavy's jobs on this Mac, one line each with its slot, then anything heavy didn't start in amber.
    /// Collapsed unless something is running outside heavy.
    @ViewBuilder
    private func jobs(_ mac: MacsReading.Mac) -> some View {
        let heavy = mac.heavy ?? [], other = mac.untracked ?? []
        // The command goes last and goes first when space runs out: its first two words name it.
        let top = (heavy.first?.cmd ?? other.first?.cmd).map { $0.split(separator: " ").prefix(2).map { $0.split(separator: "/").last.map(String.init) ?? "" }.joined(separator: " ") }
        let longest = heavy.compactMap(\.secs).max()
        let none = mac.alone == true ? "needs the Fleet repo" : "none"
        section("Heavy now", lines: heavy.isEmpty && other.isEmpty ? [Text(none)] : Header.lines(([
            other.isEmpty ? nil : Header.num("\(other.count)", "untracked", Theme.amber),
            heavy.isEmpty ? nil : Header.num("\(heavy.count)", "running"),
            longest.map { Text("longest ") + Header.num(Self.ago($0)) }, top.map { Text($0) }] as [Text?]).compactMap { $0 }),
                level: other.isEmpty ? 0 : 1, opens: !other.isEmpty,
                accessory: heavy.isEmpty && other.isEmpty ? nil : AnyView(Pips(on: heavy.count, amber: other.count))) {
            ForEach(heavy, id: \.pid) { j in
                jobRow(badge: "\(j.slot)", tone: Theme.claude, cmd: j.cmd, detail: j.where.flatMap { $0.isEmpty ? nil : $0 },
                       value: j.secs.map { Self.ago($0) } ?? "", help: "pid \(j.pid)")
            }
            ForEach(other, id: \.pid) { j in
                jobRow(badge: "!", tone: Theme.amber, cmd: j.cmd, detail: nil,
                       value: "\(Int(j.cpu))%" + (j.secs.map { " · " + Self.ago($0) } ?? ""), help: "Not started by heavy, pid \(j.pid)")
            }
            // A held or stale lock; free ones say nothing.
            ForEach(mac.locks ?? [], id: \.label) { lk in
                if let h = lk.holder {
                    let age = h.since.map { Self.ago(Date.now.timeIntervalSince1970 - $0) } ?? ""
                    HStack(spacing: 6) {
                        Image(systemName: h.alive ? "lock.fill" : "lock.trianglebadge.exclamationmark").font(.caption)
                            .foregroundStyle(h.alive ? Theme.claude : Theme.amber).frame(width: 12 * widen)
                        ProjectIcon(project: lk.project)
                        Text("\(ProjectName.title(lk.project)) \(lk.label)").font(.caption)
                        Text(h.alive ? h.phase : "stale, pid \(h.pid) gone").font(.caption2).foregroundStyle(h.alive ? Color.secondary : Theme.amber)
                        Spacer(minLength: 4)
                        Text(age).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .tip("pid \(h.pid)" + (lk.waiting.map { ", \($0) waiting" } ?? ""))
                }
            }
            if heavy.isEmpty && other.isEmpty && !(mac.locks ?? []).contains(where: { $0.holder != nil }) {
                unit(mac.alone == true ? "Needs the Fleet repo" : "Nothing running")
            }
        }
    }

    /// heavy's last hour from this Mac: where its runs went, then any of the cloud lane's Linux checks that ran
    /// here. Runs other Macs sent here count as here, so "from others" adds up what they sent away.
    @ViewBuilder
    private func runs(_ mac: MacsReading.Mac, all: [MacsReading.Mac]) -> some View {
        if let p = mac.placements {
            let others = all.filter { $0.key != mac.key }
            let came = others.compactMap { $0.placements?.there }.reduce(0, +)
            let total = p.here + p.there + p.cloud
            let otherName = others.count == 1 ? others[0].name : "others"
            let thereColor = others.count == 1 ? hostColor(others[0]) : Theme.codex
            let parts: [(Double, Color)] = [(Double(p.here), hostColor(mac)), (Double(p.there), thereColor), (Double(p.cloud), Theme.cloud)]
            // Amber only while memory is tight, when the cloud lane should have taken them.
            let tight = (MemoryAlert.swapShare(mac) ?? 0) >= 0.75 || (mac.pressure ?? 1) >= 2
            let linuxLevel = p.here_linux > 0 && tight ? 1 : 0
            // Each count in its bar's color; Linux runs here lead while memory is tight, when they're the warning.
            let linux = p.here_linux > 0 ? Header.num("\(p.here_linux)", "Linux here", linuxLevel > 0 ? Theme.amber : .primary) : nil
            let counts = [Header.num("\(p.here)", "here", hostColor(mac)), Header.num("\(p.there)", otherName, thereColor),
                          Header.num("\(p.cloud)", "cloud", Theme.cloud)]
            section("Heavy, last hour", lines: total == 0 ? [Text("none")] : Header.lines(
                        linuxLevel > 0 ? [linux!] + counts : counts + [linux].compactMap { $0 }),
                    level: linuxLevel,
                    accessory: total == 0 ? nil : AnyView(Stacked(parts: parts, total: Double(total)).frame(width: 40))) {
                if total > 0 {
                    label("Went") {
                        Stacked(parts: parts, total: Double(total))
                        trail {
                            key(hostColor(mac), "\(p.here)", "here")
                            key(thereColor, "\(p.there)", otherName)
                            key(Theme.cloud, "\(p.cloud)", "cloud")
                        }
                    }
                }
                if came > 0 && others.count == 1 {
                    label("Came") {
                        num("\(came)", width: 36)
                        unit("from \(others[0].name), counted as here")
                        Spacer(minLength: 0)
                    }
                }
                if p.here_linux > 0 {
                    let shown = Array((p.linux_here ?? []).prefix(3))
                    let peak = Double(shown.compactMap(\.peak_mb).max() ?? 1)
                    label("Linux") {
                        num("\(p.here_linux)", level: linuxLevel, width: 36)
                        unit("check\(p.here_linux == 1 ? "" : "s") ran on \(mac.name)")
                        Spacer(minLength: 0)
                    }
                    ForEach(Array(shown.enumerated()), id: \.offset) { _, r in
                        HStack(spacing: 6) {
                            Bar(value: Double(r.peak_mb ?? 0) / max(peak, 1) * 100, color: Theme.codex).frame(width: 40)
                            num(r.peak_mb.map { String(format: "%.1f G", Double($0) / 1024) } ?? "–", width: 40)
                            Text(r.cmd).font(.system(.caption, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 4)
                            if let proj = r.project { ProjectIcon(project: proj, size: 12); unit(ProjectName.title(proj)) }
                            Text(Self.ago(Date().timeIntervalSince1970 - r.t)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func jobRow(badge: String, tone: Color, cmd: String, detail: String?, value: String, help: String) -> some View {
        HStack(spacing: 6) {
            Text(badge).font(.caption.weight(.bold)).monospacedDigit().foregroundStyle(tone).frame(width: 12 * widen)
            Text(cmd).font(.system(.caption, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(tone == Theme.amber ? Theme.amber : .primary).frame(maxWidth: 190, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            if let detail { Text(detail).font(.caption2).foregroundStyle(.tertiary).lineLimit(1) }
            Spacer(minLength: 4)
            Text(value).font(.caption).monospacedDigit().foregroundStyle(.secondary).lineLimit(1).fixedSize()
        }
        .tip(help)
    }

    // MARK: using

    struct UseRow: Identifiable { var id: String; var label: String; var value: Double; var text: String; var detail: String; var stop: [MacsReading.Stop] }

    /// One tab's rows: CPU from the groups, Memory from the footprint groups, Energy from the energy groups,
    /// each with the Stop entries of the group it names.
    static func useRows(_ mac: MacsReading.Mac, tab: String) -> [UseRow] {
        let groups = mac.groups ?? []
        func stops(_ label: String) -> [MacsReading.Stop] {
            groups.filter { $0.label == label || $0.label.hasPrefix(label + ":") }.flatMap { $0.stop ?? [] }
        }
        switch tab {
        case "Memory":
            return (mac.mem_groups ?? []).map { g in
                UseRow(id: g.label, label: ProjectName.row(g.label), value: Double(g.mb), text: String(format: "%.1f G", Double(g.mb) / 1024),
                       detail: "\(g.procs) process\(g.procs == 1 ? "" : "es")", stop: stops(g.label))
            }
        case "Energy":
            let rows = mac.energy_groups ?? groups.compactMap { g in g.energy.map { MacsReading.EnergyGroup(label: g.label, watts: $0, procs: g.procs) } }
            return rows.sorted { $0.watts > $1.watts }.map { g in
                UseRow(id: g.label, label: ProjectName.row(g.label), value: g.watts, text: String(format: "%.1f W", g.watts),
                       detail: "\(g.procs) process\(g.procs == 1 ? "" : "es")", stop: stops(g.label))
            }
        default:
            return groups.map { g in
                UseRow(id: g.label, label: ProjectName.row(g.label), value: g.cpu, text: "\(Int(g.cpu.rounded()))%",
                       detail: "\(g.procs) busy process\(g.procs == 1 ? "" : "es"), \(g.rss_mb) MB", stop: g.stop ?? [])
            }
        }
    }

    /// What's using this Mac, by the picked tab. Collapsed by default; its header names the top group.
    @ViewBuilder
    private func using(_ mac: MacsReading.Mac) -> some View {
        let rows = Self.useRows(mac, tab: tab)
        let top = max(rows.map(\.value).max() ?? 1, tab == "CPU" ? 100 : 0.0001)
        let host = showsLast ? nil : store.actionHost(mac)
        section("Apps", lines: rows.isEmpty ? [Text("nothing read")] : Header.lines(rows.prefix(3).map { Header.num($0.text, $0.label) }),
                accessory: nil) {
            HStack {
                Spacer()
                Picker("", selection: $tab) {
                    Text("CPU").tag("CPU")
                    Text("Memory").tag("Memory")
                    Text("Energy").tag("Energy")
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.mini).fixedSize()
            }
            if rows.isEmpty { Text("Nothing read").font(.caption).foregroundStyle(.tertiary) }
            ForEach(rows) { g in
                HStack(spacing: 8) {
                    Text(g.text).font(.caption.weight(.semibold)).monospacedDigit().frame(width: 46 * widen, alignment: .trailing)
                    ZStack(alignment: .leading) {
                        GeometryReader { geo in
                            BarShape().fill(Theme.claude.opacity(0.22))
                                .frame(width: max(2, geo.size.width * g.value / top))
                        }
                        Text(g.label).font(.caption).lineLimit(1).truncationMode(.middle).padding(.horizontal, 5)
                    }
                    .frame(height: 17)
                    .tip(g.detail)
                    if host != nil, !g.stop.isEmpty {
                        Menu {
                            ForEach(g.stop, id: \.pid) { s in
                                Button(String(format: "Stop %@ (pid %d, %d processes, %.0f%%)", ProjectName.row(s.desc), s.pid, s.procs, s.cpu)) {
                                    Task { await store.stop(mac, s) }
                                }
                            }
                        } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .shown(controlsOn)
                    } else {
                        Color.clear.frame(width: 16, height: 1)
                    }
                }
            }
        }
    }

    // MARK: footer

    private var footer: some View {
        HStack(alignment: .lastTextBaseline, spacing: 4) {
            Spacer()
            // Both lines, however short of room the popover is.
            footerWords.fixedSize(horizontal: false, vertical: true)
            FooterVersion(follows: !footerText.isEmpty)
            PairPhoneButton()
        }
    }

    private var footerWords: some View {
        Text(footerText).font(.caption2).foregroundStyle(.tertiary).monospacedDigit().lineLimit(2).multilineTextAlignment(.trailing)
    }

    private var footerText: String {
        if let a = store.acting { return "\(a)…" }
        var parts: [String] = []
        if let t = store.updatedAt { parts.append("Updated \(t.formatted(date: .omitted, time: .standard))") }
        if let e = store.reading?.elapsed { parts.append(String(format: "read in %.1f s", e)) }
        // With no reading the popover's body already says it.
        if store.reading != nil, let p = store.problem { parts.append(p) }
        if let a = store.lastAction { parts.append(a) }
        return parts.joined(separator: " · ")
    }

    // MARK: pieces

    private let gib = 1_073_741_824.0

    private func color(_ level: Int) -> Color { level >= 2 ? Theme.red : Theme.amber }
    private func tint(_ level: Int) -> Color { level > 0 ? color(level) : .primary }
    private func hostColor(_ mac: MacsReading.Mac) -> Color { Color(nsColor: MacsItem.hostColor(mac.color)) }

    /// A row: its name on the left, then a bar and its numbers, or controls.
    private func label(_ name: String, width: CGFloat = 48, @ViewBuilder _ content: () -> some View) -> some View {
        HStack(alignment: width > 48 ? .firstTextBaseline : .center, spacing: 8) {
            Text(name).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: width > 48)
                .frame(width: width * widen, alignment: .leading)
            content()
        }
    }

    /// The numbers to the right of a row's bar, the same width on every row so the bars line up. A width that holds
    /// text grows with `widen`, as the phone's text does.
    private func trail(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 5) { content() }.frame(width: 160 * widen, alignment: .leading)
    }

    /// A number in the row's main weight, right-aligned when given a width so a column of them lines up.
    private func num(_ text: String, level: Int = 0, width: CGFloat? = nil) -> some View {
        Text(text).font(.caption.weight(.semibold)).monospacedDigit().foregroundStyle(tint(level)).lineLimit(1)
            .frame(width: width.map { $0 * widen }, alignment: .trailing)
    }

    private func unit(_ text: String) -> some View {
        Text(text).font(.caption2).monospacedDigit().foregroundStyle(.tertiary).lineLimit(1)
    }

    /// A colored square for the part of a bar it names, its number, and its name.
    private func key(_ c: Color, _ value: String, _ name: String) -> some View {
        HStack(spacing: 3) {
            RoundedRectangle(cornerRadius: 1).fill(c).frame(width: 6, height: 6)
            Text(value).font(.caption.weight(.semibold)).monospacedDigit()
            Text(name).font(.caption2).foregroundStyle(.tertiary)
        }
        .fixedSize()
    }

    private func arrow(_ icon: String, _ value: String, _ name: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
            Text(value).font(.caption.weight(.semibold)).monospacedDigit()
        }
        .tip(name)
        .padding(.trailing, 6)
    }

    /// A short bar with its label and number, two or three to a row (temperatures, fans).
    private func gauge(_ name: String, _ value: Double, of top: Double, _ text: String, level: Int) -> some View {
        HStack(spacing: 4) {
            Text(name).font(.caption2).foregroundStyle(.tertiary)
            Bar(value: value / max(top, 1) * 100, color: level > 0 ? color(level) : Theme.green).frame(width: 44)
            num(text, level: level)
        }
        .padding(.trailing, 6)
    }

    private func legend(_ name: String, _ bytes: Double?, _ c: Color) -> some View {
        HStack(spacing: 3) {
            RoundedRectangle(cornerRadius: 1).fill(c).frame(width: 6, height: 6)
            Text(String(format: "%@ %.1f", name, (bytes ?? 0) / gib)).font(.caption2).monospacedDigit().foregroundStyle(.secondary)
        }
    }

    static func ago(_ secs: Double) -> String {
        let s = Int(secs)
        if s >= 86400 { return "\(s / 86400)d\(s % 86400 / 3600)h" }
        return s < 60 ? "\(s)s" : s < 3600 ? "\(s / 60)m" : Format.hours(Double(s / 60))
    }

    /// One decimal under 10 W, so a small draw doesn't read as 0.
    static func watts(_ w: Double) -> String { String(format: w < 10 ? "%.1f" : "%.0f", w) }

    static func rate(_ bps: Double) -> String {
        bps >= 1e6 ? String(format: "%.1f MB/s", bps / 1e6) : bps >= 1e3 ? String(format: "%.0f KB/s", bps / 1e3) : String(format: "%.0f B/s", bps)
    }
}

private struct Bar: View {
    var value: Double
    var color: Color
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.track)
                Capsule().fill(color).frame(width: g.size.width * min(max(value, 0), 100) / 100)
            }
        }
        .frame(height: 6)
    }
}

/// Parts of one whole, left to right, over the track.
private struct Stacked: View {
    var parts: [(Double, Color)]
    var total: Double
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.track)
                HStack(spacing: 0) {
                    ForEach(Array(parts.enumerated()), id: \.offset) { _, p in
                        Rectangle().fill(p.1).frame(width: g.size.width * min(max(p.0 / max(total, 1), 0), 1))
                    }
                }
                .clipShape(Capsule())
            }
        }
        .frame(height: 6)
    }
}

/// The menu bar graph again, small: CPU as a fill, memory as a line.
/// Load per core on a 0–6 scale with marks at busy (2) and overloaded (4), for a Mac's CPU section. The list's rows
/// use `PlainMeter`.
struct LoadMeter: View {
    var perCore: Double
    var body: some View {
        let c = perCore >= 4 ? Theme.red : perCore >= 2 ? Theme.amber : Theme.green
        GeometryReader { g in
            let w = g.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.track).frame(width: w)
                Capsule().fill(c).frame(width: w * min(perCore / 6, 1))
                ForEach([2.0, 4.0], id: \.self) { mark in
                    Rectangle().fill(Color.primary.opacity(0.45)).frame(width: 1, height: 10).offset(x: w * mark / 6)
                }
            }
            // The marks stand 2 pt past the bar each way; without this the bar hung 2 pt low.
            .frame(height: g.size.height)
        }
        .frame(height: 6)
    }
}

/// One series of the history, small, for a section's header: a filled line on 0 to 100, colored by height when it has
/// `heat` (on the same 0 to 100).
private struct MiniSpark: View {
    var values: [Double]
    var color: Color
    var heat: [TrendChart.Heat]? = nil
    var body: some View {
        Canvas { ctx, size in
            let vs = Array(values.suffix(MacsItem.samples))
            guard vs.count > 1 else { return }
            let step = size.width / CGFloat(vs.count - 1)
            let pts = vs.enumerated().map { i, v in CGPoint(x: CGFloat(i) * step, y: size.height * (1 - CGFloat(min(max(v, 0), 100)) / 100)) }
            var line = Path()
            line.move(to: pts[0])
            pts.dropFirst().forEach { line.addLine(to: $0) }
            var area = line
            area.addLine(to: CGPoint(x: size.width, y: size.height))
            area.addLine(to: CGPoint(x: 0, y: size.height))
            area.closeSubpath()
            if let heat, heat.count > 1 {
                let g = TrendChart.gradient(heat) { $0 / 100 }
                let from = CGPoint(x: 0, y: size.height * (1 - g.from)), to = CGPoint(x: 0, y: size.height * (1 - g.to))
                let fill = Gradient(stops: g.stops.map { .init(color: $0.color.opacity(0.3), location: $0.location) })
                ctx.fill(area, with: .linearGradient(fill, startPoint: from, endPoint: to))
                ctx.stroke(line, with: .linearGradient(Gradient(stops: g.stops), startPoint: from, endPoint: to), lineWidth: 1)
            } else {
                ctx.fill(area, with: .color(color.opacity(0.25)))
                ctx.stroke(line, with: .color(color), lineWidth: 1)
            }
        }
    }
}

/// One small square per item, amber ones after: a count you can read at a glance in a header.
private struct Pips: View {
    var on: Int
    var amber: Int
    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<on, id: \.self) { _ in RoundedRectangle(cornerRadius: 1).fill(Theme.claude).frame(width: 5, height: 8) }
            ForEach(0..<amber, id: \.self) { _ in RoundedRectangle(cornerRadius: 1).fill(Theme.amber).frame(width: 5, height: 8) }
        }
    }
}

/// One section's history: each line's name and latest value over a chart of the picked range, its gaps left open
/// where the Mac was asleep or off. Percent charts run 0 to 100; the rest scale to what's in the range.
struct TrendChart: View {
    /// `heat` colors the line, and its fill, by height in place of `color`.
    struct Line { var metric: LoadHistory.Metric; var name: String; var color: Color; var fill = false; var heat: [Heat]? = nil }
    /// One stop of a line's color by height: the color at value `v`, blended toward the next stop above.
    struct Heat { var v: Double; var color: Color }
    /// A dashed line at `value`, named "cap" or "target": the legend gives the first line's share of the range at or over it.
    struct Limit: Equatable { var value: Double; var name: String }
    /// A line with its own points, for a chart whose history isn't a Mac's buckets.
    /// A point with no value is a known hole, where the line stops however short it is.
    struct Series { var name: String; var color: Color; var fill = false; var heat: [Heat]? = nil; var points: [(t: Date, v: Double?)] }
    /// `count` is a plain number with no unit.
    enum Unit { case percent, perCore, gb, celsius, rpm, rate, watts, dbm, bits, count }

    var buckets: [LoadHistory.Bucket]?
    var range: TimeRange
    var lines: [Line]
    var unit: Unit
    var marks: [Double] = []
    var limit: Limit? = nil
    var height: CGFloat = 56
    /// The second way in (`init(series:…)`): ready-made lines drawn in place of `buckets` and `lines`, nil while they
    /// are being read.
    var series: [Series]? = nil
    var usesSeries = false
    /// Bucket starts to mark with a band along the chart's top, each a bucket of the range wide.
    var flags: [Date] = []
    var flagColor: Color = Theme.red
    /// Stretches of time to mark with the same band, over a faint tint the chart's height.
    var spans: [ClosedRange<Date>] = []
    /// The y axis's ticks, in place of round numbers that cover the values.
    var yTicks: [Double]? = nil
    /// Where the range ends, when that isn't now: a summary read a while ago ends at its own time.
    var end: Date? = nil
    var loadingText = "Reading mac-load's records…"
    var emptyText = "No records for this range"
    /// Each line's name and latest value over the chart. Off for one line whose caption names it.
    var legend = true
    @Environment(\.popoverWiden) private var widen

    /// The stretch of time the chart draws.
    var span: ClosedRange<Date> {
        let to = end ?? Date()
        return to.addingTimeInterval(-range.seconds)...to
    }

    private struct P: Identifiable { var t: Date; var v: Double; var line: Int; var run: Int; var id: String { "\(line)/\(run)/\(t.timeIntervalSince1970)" } }

    var body: some View {
        let span = span, start = span.lowerBound, now = span.upperBound
        let rows = (buckets ?? []).filter { $0.t >= start }
        let size = LoadHistory.bucketSize(range)
        var run = 0
        var pts: [P] = []
        // A gap of a few missed minutes (an overloaded Mac's late sample) keeps the line; a longer one breaks it.
        // At 10 minutes, where 5 would hide half the chart, two.
        let gap = range == .m10 ? 120 : max(size * 1.5, 300)
        if usesSeries {
            for (j, s) in (series ?? []).enumerated() {
                for (run, points) in Self.runs(s.points.filter { $0.t >= start }, gap: gap).enumerated() {
                    for p in points { pts.append(P(t: p.t, v: p.v, line: j, run: run)) }
                }
            }
        } else {
            for (i, b) in rows.enumerated() {
                if i > 0, b.t.timeIntervalSince(rows[i - 1].t) > gap { run += 1 }
                for (j, l) in lines.enumerated() { if let v = b.values[l.metric] { pts.append(P(t: b.t, v: v, line: j, run: run)) } }
            }
        }
        let lines = keys
        let top = pts.map(\.v).max() ?? 0
        let (div, suffix) = scale(top)
        let latest = lines.indices.map { j in pts.last { $0.line == j }?.v }
        // The limit's line stays inside the chart, however light the load under a high cap. On a short chart whose
        // spike runs the log scale past 4, only 0 and the top are labeled: 1 and 4 crowd the cap's own label there.
        let covering = ticks(pts.map { $0.v / div } + (limit.map { [$0.value / div] } ?? []))
        let yTicks = self.yTicks ?? (limit != nil && short && covering.count > 3 ? [covering[0], covering[covering.count - 1]] : covering)
        let runSize = Dictionary(grouping: pts, by: { "\($0.line)/\($0.run)" }).mapValues(\.count)
        let loading = usesSeries ? series == nil : buckets == nil
        return VStack(alignment: .leading, spacing: 3) {
            if legend { HStack(spacing: 10) {
                ForEach(Array(lines.enumerated()), id: \.offset) { j, l in
                    HStack(spacing: 3) {
                        if let heat = l.heat {
                            RoundedRectangle(cornerRadius: 1).fill(LinearGradient(colors: heat.map(\.color), startPoint: .leading, endPoint: .trailing))
                                .frame(width: 8, height: 3)
                        } else {
                            RoundedRectangle(cornerRadius: 1).fill(l.color).frame(width: 8, height: 3)
                        }
                        Text(l.name).foregroundStyle(.secondary)
                        if let v = latest[j] { Text(text(v / div) + suffix).monospacedDigit() }
                    }
                }
                if let limit, let share = Self.overShare(pts.filter { $0.line == 0 }.map { ($0.t, $0.v) }, limit: limit.value, end: now) {
                    Spacer(minLength: 4)
                    HStack(spacing: 0) {
                        Text("over \(limit.name) ").foregroundStyle(.secondary)
                        Text("\(Int((share * 100).rounded()))%").monospacedDigit().foregroundStyle(Self.overColor(share))
                        Text(" of \(range.label)").foregroundStyle(.secondary)
                    }
                }
            }
            // A count's top tick is often a line's own peak, so its label needs room under the legend.
            .font(.caption2).lineLimit(1).padding(.bottom, unit == .count ? 5 : 0) }
            Chart {
                ForEach(pts.filter { lines[$0.line].fill && lines[$0.line].heat == nil }) { p in
                    AreaMark(x: .value("t", p.t), y: .value("v", p.v / div), series: .value("s", "\(p.line)/\(p.run)"))
                        .foregroundStyle(.linearGradient(colors: [lines[p.line].color.opacity(0.32), lines[p.line].color.opacity(0.04)],
                                                         startPoint: .top, endPoint: .bottom))
                }
                ForEach(pts) { p in
                    // A line colored by height is drawn over the chart (`heatLines`), where its gradient can follow the y scale.
                    LineMark(x: .value("t", p.t), y: .value("v", p.v / div), series: .value("s", "\(p.line)/\(p.run)"))
                        .foregroundStyle(lines[p.line].heat == nil ? lines[p.line].color : .clear)
                        .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                }
                // A reading with none beside it (the first after a gap) has no line to sit on, so it shows as a dot.
                ForEach(pts.filter { runSize["\($0.line)/\($0.run)"] == 1 && lines[$0.line].heat == nil }) { p in
                    PointMark(x: .value("t", p.t), y: .value("v", p.v / div)).foregroundStyle(lines[p.line].color).symbolSize(12)
                }
                ForEach(marks + (limit.map { [$0.value * 2] }?.filter { $0 <= (yTicks.last ?? 0) } ?? []), id: \.self) { m in
                    RuleMark(y: .value("mark", m)).foregroundStyle(Color.primary.opacity(0.25)).lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
                }
                if let limit {
                    RuleMark(y: .value("limit", limit.value / div))
                        .foregroundStyle(Color.primary.opacity(0.55)).lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 2]))
                }
            }
            .chartXScale(domain: start...now)
            .chartYScale(domain: (unit == .percent ? 0 : yTicks.first ?? 0)...(unit == .percent ? 106 : yTicks.last ?? 1),
                         type: unit == .perCore ? .symmetricLog : .linear)
            .chartYAxis {
                AxisMarks(position: .leading, values: yTicks) { v in
                    AxisGridLine()
                    AxisValueLabel { if let d = v.as(Double.self) { Text(text(d)).lineLimit(1).fixedSize().frame(width: 30 * widen, alignment: .trailing) } }
                }
            }
            .chartXAxis {
                AxisMarks(values: ticks(start: start, now: now)) { v in
                    AxisGridLine()
                    // A section's second, shorter chart shares the first one's times, so only the first names them.
                    if !short {
                        if range == .d30 { AxisValueLabel(format: .dateTime.month(.abbreviated).day()) }
                        else if range > .d30 { AxisValueLabel(format: .dateTime.month(.abbreviated)) }
                        else if range == .d7 { AxisValueLabel(format: .dateTime.weekday(.abbreviated), centered: true) }
                        else { CenteredDateLabel.mark(v, range <= .h2 ? .dateTime.hour().minute() : .dateTime.hour()) }
                    }
                }
            }
            .chartLegend(.hidden)
            .chartOverlay { proxy in
                if !flags.isEmpty || !spans.isEmpty || limit != nil || lines.contains(where: { $0.heat != nil }) {
                    GeometryReader { g in
                        if let plot = proxy.plotFrame {
                            let f = g[plot]
                            heatLines(pts, proxy: proxy, plot: f, div: div)
                            // The limit's label goes over the heat lines, on a plate, so a line running past it doesn't
                            // cross the text. It sits above the rule, or below it when the rule runs along the plot's top.
                            if let limit, let rule = proxy.position(forY: limit.value / div) {
                                let y = rule < 12 ? rule + 6 : rule - 6
                                Text("\(limit.name) \(text(limit.value / div))").font(.system(size: 8)).foregroundStyle(.secondary)
                                    .padding(.horizontal, 2).background(.background.opacity(0.85), in: RoundedRectangle(cornerRadius: 2))
                                    .fixedSize().frame(width: f.width, alignment: .trailing)
                                    .position(x: f.midX, y: f.minY + y)
                            }
                            ForEach(spans.filter { $0.upperBound > start && $0.lowerBound < now }, id: \.lowerBound) { s in
                                if let a = proxy.position(forX: max(s.lowerBound, start)), let b = proxy.position(forX: min(s.upperBound, now)) {
                                    let w = max(2, b - a)
                                    Rectangle().fill(flagColor.opacity(0.1)).frame(width: w, height: f.height).position(x: f.minX + a + w / 2, y: f.midY)
                                    Rectangle().fill(flagColor).frame(width: w, height: 3).position(x: f.minX + a + w / 2, y: f.minY + 1.5)
                                }
                            }
                            ForEach(Self.bands(flags.filter { $0.addingTimeInterval(size) > start }, size: size), id: \.lowerBound) { s in
                                if let a = proxy.position(forX: max(s.lowerBound, start)), let b = proxy.position(forX: min(s.upperBound, now)) {
                                    Rectangle().fill(flagColor).frame(width: max(1, b - a), height: 3)
                                        .position(x: f.minX + (a + b) / 2, y: f.minY + 1.5)
                                }
                            }
                        }
                    }
                }
            }
            .frame(height: height)
            .overlay {
                if loading { Text(loadingText).font(.caption2).foregroundStyle(.secondary) }
                else if pts.isEmpty { Text(emptyText).font(.caption2).foregroundStyle(.secondary) }
            }
        }
    }

    /// The lines colored by height, each run a stroke and its fill under it, in one gradient whose stops sit where their
    /// values fall on the chart's y scale, so a color changes at its value on the log scale as on the linear one.
    private func heatLines(_ pts: [P], proxy: ChartProxy, plot f: CGRect, div: Double) -> some View {
        let lines = keys
        return Canvas { ctx, _ in
            ctx.clip(to: Path(f))
            for (j, l) in lines.enumerated() {
                guard let heat = l.heat, heat.count > 1 else { continue }
                let g = Self.gradient(heat) { v in proxy.position(forY: v / div).map { Double((f.height - $0) / f.height) } ?? 0 }
                let from = CGPoint(x: f.minX, y: f.maxY - g.from * f.height), to = CGPoint(x: f.minX, y: f.maxY - g.to * f.height)
                let stroke = Gradient(stops: g.stops)
                let fill = Gradient(stops: g.stops.map { .init(color: $0.color.opacity(0.3), location: $0.location) })
                for run in Dictionary(grouping: pts.filter { $0.line == j }, by: \.run).values {
                    let xy = run.sorted { $0.t < $1.t }.compactMap { p -> CGPoint? in
                        guard let x = proxy.position(forX: p.t), let y = proxy.position(forY: p.v / div) else { return nil }
                        return CGPoint(x: f.minX + x, y: f.minY + y)
                    }
                    guard let first = xy.first, let last = xy.last else { continue }
                    if xy.count == 1 {
                        ctx.fill(Path(ellipseIn: CGRect(x: first.x - 2, y: first.y - 2, width: 4, height: 4)),
                                 with: .linearGradient(stroke, startPoint: from, endPoint: to))
                        continue
                    }
                    var line = Path()
                    line.addLines(xy)
                    if l.fill {
                        var area = line
                        area.addLine(to: CGPoint(x: last.x, y: f.maxY))
                        area.addLine(to: CGPoint(x: first.x, y: f.maxY))
                        area.closeSubpath()
                        ctx.fill(area, with: .linearGradient(fill, startPoint: from, endPoint: to))
                    }
                    ctx.stroke(line, with: .linearGradient(stroke, startPoint: from, endPoint: to),
                               style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                }
            }
        }
        .allowsHitTesting(false)
    }

    /// A height gradient as fractions of the plot's height from its bottom: `from` and `to` are where its lowest and
    /// highest stops sit, which may be past the plot's top, and each stop's location runs 0 to 1 between them.
    nonisolated static func gradient(_ heat: [Heat], at fraction: (Double) -> Double) -> (stops: [Gradient.Stop], from: Double, to: Double) {
        let from = fraction(heat.first?.v ?? 0), to = fraction(heat.last?.v ?? 1)
        let span = to - from == 0 ? 1 : to - from
        return (heat.map { Gradient.Stop(color: $0.color, location: min(max((fraction($0.v) - from) / span, 0), 1)) }, from, to)
    }

    /// Load per core's colors: the CPU's blue to three quarters of the limit, amber at it, red past it, deep red at twice it.
    static func loadHeat(_ limit: Double) -> [Heat] {
        [.init(v: 0, color: cpuBlue), .init(v: limit * 0.75, color: cpuBlue), .init(v: limit, color: Theme.amber),
         .init(v: limit * 1.4, color: Theme.red), .init(v: limit * 2, color: deepRed)]
    }

    /// CPU busy's colors on 0 to 100: blue to half, amber at 75, red at 90, deep red at 100.
    static let busyHeat: [Heat] = [.init(v: 0, color: cpuBlue), .init(v: 50, color: cpuBlue), .init(v: MacsItem.cpuAmber, color: Theme.amber),
                                               .init(v: MacsItem.cpuRed, color: Theme.red), .init(v: 100, color: deepRed)]

    /// GPU active's colors on 0 to 100, as CPU busy's: green to half, amber at 75, red at 90.
    static let gpuHeat: [Heat] = [.init(v: 0, color: gpuGreen), .init(v: 50, color: gpuGreen), .init(v: 75, color: Theme.amber),
                                  .init(v: 90, color: Theme.red), .init(v: 100, color: deepRed)]

    /// A temperature's colors in °C, from Sensors' own marks: `base` to 75, amber at 85, red at 95, deep red at 105.
    static func tempHeat(_ base: Color) -> [Heat] {
        [.init(v: 0, color: base), .init(v: 75, color: base), .init(v: 85, color: Theme.amber), .init(v: 95, color: Theme.red),
         .init(v: 105, color: deepRed)]
    }

    /// Memory used's colors in percent, from the free-memory marks the header and item use (amber under 16 GB free,
    /// red under 8): used turns amber where free drops under 16 GB of `totalGB`.
    static func memHeat(totalGB: Double) -> [Heat]? {
        guard totalGB > 24 else { return nil }
        let amber = (1 - 16 / totalGB) * 100, red = (1 - 8 / totalGB) * 100
        return [.init(v: 0, color: memTeal), .init(v: amber - 5, color: memTeal), .init(v: amber, color: Theme.amber),
                .init(v: red, color: Theme.red), .init(v: 100, color: deepRed)]
    }

    /// The system's draw in watts against the adapter's rating: plain to 85%, amber at the rating, red past it by 15%.
    static func drawHeat(adapterW: Double, base: Color) -> [Heat] {
        [.init(v: 0, color: base), .init(v: adapterW * 0.85, color: base), .init(v: adapterW, color: Theme.amber),
         .init(v: adapterW * 1.15, color: Theme.red)]
    }

    /// Free disk's colors in GB, low being the trouble: deep red at empty, red at disk guard's 40 GiB, amber at its
    /// floor, blue a third past the floor.
    static func diskHeat(floorGiB: Double) -> [Heat] {
        let gib = 1_073_741_824 / 1e9
        return [.init(v: 0, color: deepRed), .init(v: 40 * gib, color: Theme.red), .init(v: floorGiB * gib, color: Theme.amber),
                .init(v: floorGiB * gib * 1.33, color: Theme.session)]
    }

    static let cpuBlue = Color(nsColor: MacsItem.cpuColor)
    static let gpuGreen = Color(nsColor: MacsItem.gpuColor)
    static let memTeal = Color(nsColor: MacsItem.memColor)
    static let deepRed = Theme.deepRed

    /// The share of the recorded time at or over `limit`, each point weighed by the time it covers (`TimeRange.timeMean`),
    /// so the 10-minute range's 10-second readings count no more than the minute records beside them; nil with none.
    nonisolated static func overShare(_ points: [(t: Date, v: Double)], limit: Double, end: Date) -> Double? {
        TimeRange.timeMean(points.map { ($0.t.timeIntervalSince1970, $0.v >= limit ? 1 : 0) }, end: end.timeIntervalSince1970)
    }

    /// Under 10% reads secondary, up to half amber, past half red, judged on the whole percent the legend shows, so a
    /// share of 50.2% that reads "50%" stays amber.
    static func overColor(_ share: Double) -> Color {
        let shown = (share * 100).rounded()
        return shown > 50 ? Theme.red : shown >= 10 ? Theme.amber : .secondary
    }

    /// A series' points as the stretches its line is drawn in, oldest first: a new one after more than `gap` seconds with
    /// no point, and after a point with no value.
    nonisolated static func runs(_ points: [(t: Date, v: Double?)], gap: TimeInterval) -> [[(t: Date, v: Double)]] {
        var out: [[(t: Date, v: Double)]] = [], last: Date?
        for p in points.sorted(by: { $0.t < $1.t }) {
            guard let v = p.v else { last = nil; continue }
            if let last, p.t.timeIntervalSince(last) <= gap { out[out.count - 1].append((p.t, v)) } else { out.append([(p.t, v)]) }
            last = p.t
        }
        return out
    }

    /// Each line's name, color, fill and heat, from whichever way in.
    private var keys: [(name: String, color: Color, fill: Bool, heat: [Heat]?)] {
        usesSeries ? (series ?? []).map { ($0.name, $0.color, $0.fill, $0.heat) } : lines.map { ($0.name, $0.color, $0.fill, $0.heat) }
    }

    /// The divisor and unit the legend and axis show values in.
    private func scale(_ top: Double) -> (Double, String) {
        switch unit {
        case .percent: (1, "%")
        case .perCore: (1, "")
        case .gb: (1, " GB")
        case .celsius: (1, "°")
        case .rpm: (1, " rpm")
        case .watts: (1, " W")
        case .rate: top >= 1e6 ? (1e6, " MB/s") : top >= 1e3 ? (1e3, " KB/s") : (1, " B/s")
        case .dbm: (1, " dBm")
        case .bits: (1e6, " Mbps")
        case .count: (1, "")
        }
    }

    private var short: Bool { height < 50 }

    /// Round-number ticks covering the values, two on a short chart and three otherwise; the chart's y range runs
    /// from the first to the last. Temperatures and free disk start near their values, the rest at 0.
    private func ticks(_ vs: [Double]) -> [Double] {
        if unit == .percent { return [0, 50, 100] }
        // Signal always spans −80 to −40 dBm, so the amber and red marks (−67, −75) sit inside it.
        if unit == .dbm { return (vs.min() ?? 0) < -80 ? [-100, -70, -40] : [-80, -60, -40] }
        // Load per core runs on a log scale, so the busy (2) and overloaded (4) marks keep their room under a spike to 15.
        if unit == .perCore {
            var out: [Double] = [0, 1, 4]
            while out.last! < (vs.max() ?? 0) { out.append(out.last! * 4) }
            return out
        }
        var lo = vs.min() ?? 0, hi = max(vs.max() ?? 1, unit == .perCore ? 4 : 0)
        if !(unit == .celsius || (unit == .gb && lines.first?.metric == .diskFree)) { lo = 0 }
        if unit == .celsius { lo -= 2; hi += 2 }
        if hi - lo < 1e-9 { hi = lo + 1 }
        let most = short ? 2 : 3
        let raw = (hi - lo) / Double(most - 1)
        let mag = pow(10, floor(log10(raw)))
        for step in [1, 1.5, 2, 2.5, 3, 4, 5, 6, 8, 10, 15, 20].map({ $0 * mag }) where step >= raw {
            var out = [floor(lo / step) * step]
            while out.last! < hi - 1e-9 { out.append(out.last! + step) }
            if out.count <= most { return out }
        }
        return [lo, hi]
    }

    private func text(_ v: Double) -> String {
        let a = abs(v)
        if unit == .count, v == v.rounded() { return String(format: "%.0f", v) }
        return a >= 9.95 || a == 0 ? String(format: "%.0f", v) : String(format: "%.1f", v)
    }

    private func ticks(start: Date, now: Date) -> [Date] { Self.dateTicks(range, start: start, now: now) }

    /// The flagged buckets as stretches of time, neighbors joined: drawn one by one, the phone's scaling left a seam
    /// between each.
    static func bands(_ flags: [Date], size: TimeInterval) -> [ClosedRange<Date>] {
        flags.sorted().reduce(into: []) { out, t in
            let end = t.addingTimeInterval(size)
            if let last = out.last, t <= last.upperBound {
                out[out.count - 1] = last.lowerBound...max(last.upperBound, end)
            } else {
                out.append(t...end)
            }
        }
    }

    /// The x axis's times, oldest first: Swift Charts centers a label between its tick and the next one in the list, so
    /// newest first put each weekday under the day before it (until 2026-12-23).
    static func dateTicks(_ range: TimeRange, start: Date, now: Date) -> [Date] {
        let cal = Calendar.current
        if range > .d7 {
            // A tick every week for 30 days, every month past that.
            let back = range == .d30 ? (0...4).compactMap { cal.date(byAdding: .day, value: -7 * $0, to: cal.startOfDay(for: now)) }
                : (0...6).compactMap { cal.date(byAdding: .month, value: -$0, to: cal.date(from: cal.dateComponents([.year, .month], from: now))!) }
            return back.filter { $0 >= start }.reversed()
        }
        return range == .d7
            ? (0...7).reversed().compactMap { cal.date(byAdding: .day, value: -$0, to: cal.startOfDay(for: now)) }.filter { $0 >= start }
            : MacsView.clockTicks(from: start, to: now, every: range == .m10 ? 120 : range == .m30 ? 600 : range == .h2 ? 1800 : range == .h12 ? 7200 : 21600)
    }
}

extension TrendChart {
    /// The second way in: lines that come with their own points. `series` nil shows `loading`, none in the range
    /// `empty`. The gap rule's bucket still comes from the range.
    init(series: [Series]?, range: TimeRange, unit: Unit, marks: [Double] = [], height: CGFloat = 56, flags: [Date] = [],
         flagColor: Color = Theme.red, spans: [ClosedRange<Date>] = [], yTicks: [Double]? = nil, end: Date? = nil, loading: String = "Reading the history…",
         empty: String = "No history for this range", legend: Bool = true) {
        self.init(buckets: nil, range: range, lines: [], unit: unit, marks: marks, height: height, series: series, usesSeries: true,
                  flags: flags, flagColor: flagColor, spans: spans, yTicks: yTicks, end: end, loadingText: loading, emptyText: empty, legend: legend)
    }
}

/// A quiet Mac's last 24 hours, one bar per 10 minutes: green when it answered every read, amber when it missed some,
/// red when it missed all of them, and empty when nothing asked.
struct ReachStrip: View {
    var quiet: MacsReading.Quiet
    var now: Date = .now
    private static let size = 600.0, count = 144

    var body: some View {
        let first = (now.timeIntervalSince1970 / Self.size).rounded(.down) * Self.size - Double(Self.count - 1) * Self.size
        let rows = Dictionary((quiet.reach ?? []).filter { $0.count == 3 }.map { (Int(($0[0] - first) / Self.size), $0) }) { $1 }
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 1) {
                ForEach(0..<Self.count, id: \.self) { i in
                    BarShape().fill(Self.color(rows[i])).frame(height: 18)
                }
            }
            HStack {
                Text("24 hours ago")
                Spacer()
                if let a = quiet.answered {
                    // Counting started when this menu.py was installed, so name when the share starts until it has a day.
                    let since = (quiet.reach ?? []).first?.first.flatMap { $0 > first ? " since " + MacsReading.Quiet.clock($0, now: now) : nil } ?? ""
                    Text("answered \(Int((a * 100).rounded()))%\(since)").monospacedDigit()
                }
                Spacer()
                Text("now")
            }
            .font(.caption2).foregroundStyle(.tertiary)
        }
    }

    static func color(_ row: [Double]?) -> Color {
        guard let row, row[2] > 0 else { return Theme.track }
        return row[1] >= row[2] ? Theme.green : row[1] > 0 ? Theme.amber : Theme.red
    }
}


