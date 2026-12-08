import Charts
import SwiftUI

/// The Macs popover: one compact status row per hosts.json Mac, then the selected Mac. Its controls come
/// first (fans, power mode, simulators), then a line of state chips (thermal, power, watchdog, locks), the
/// history graph, and collapsible sections: CPU and Memory open; GPU, Sensors, Disk, Network, heavy jobs,
/// heavy runs and the "Using" list closed, each header keeping numbers and a small graphic. Heavy jobs opens
/// itself while something runs outside heavy. Stop sits behind a ••• menu so a stray click can't stop anything.
struct MacsView: View {
    var store: MacsStore
    var scrolls = true
    /// Every section open, for snapshots.
    var expandAll = false
    /// Sections clicked away from their default, by name.
    @State private var toggled: Set<String> = []
    @State private var tab = "CPU"
    /// The Mac whose screen peek is open (ScreenPeek), and the wait before it opens.
    @State private var peeking: String?
    @State private var peekWait: Task<Void, Never>?
    /// The history graph's range in minutes (TimeRange), read from mac-load's minute records and hourly rollup.
    @AppStorage("macsGraphMinutes") private var graphMinutes = TimeRange.h2.minutes
    @State private var contentHeight: CGFloat = 400
    @FocusState private var focused: Bool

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
        .frame(width: 440)
        .rollsNumbers()
        .focusEffectDisabled()
        // Rows are buttons; without this the first one shows a focus ring when the popover opens.
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        // 1, 2, … pick the Mac in that tile.
        .onKeyPress(characters: .decimalDigits, phases: .down) { press in
            guard let n = Int(press.characters), n >= 1, let macs = store.reading?.macs, n <= macs.count else { return .ignored }
            pick(macs[n - 1].key)
            return .handled
        }
        // The arrows pick the Mac before or after the picked one.
        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow], phases: .down) { press in
            guard let macs = store.reading?.macs, !macs.isEmpty else { return .ignored }
            let keys = macs.map(\.key)
            let step = press.key == .downArrow || press.key == .rightArrow ? 1 : -1
            let next = keys.firstIndex { $0 == store.selected }.map { min(max($0 + step, 0), keys.count - 1) }
                ?? (step > 0 ? 0 : keys.count - 1)
            guard keys[next] != store.selected else { return .handled }
            store.selected = keys[next]
            Task { await store.refreshSelected() }
            return .handled
        }
    }

    private func pick(_ key: String) {
        guard store.selected != key else { return }
        store.selected = key
        Task { await store.refreshSelected() }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let m = store.reading, let mac = store.selected.flatMap(m.mac) ?? m.macs.first {
                // The headline, tiles and folds every popover shares: the picked Mac's load, then one tile per Mac
                // that picks it, as range tiles pick a range.
                VStack(alignment: .leading, spacing: SectionTitle.below) {
                    hero(mac, m)
                    HStack(spacing: 0) { ForEach(m.macs, id: \.key) { tile($0, m) } }.padding(.horizontal, -4)
                    if mac.reachable { rangeRow(mac) }
                }
                .padding(.horizontal, 14).padding(.top, 12)
                detail(mac, m).padding(.horizontal, 14).padding(.top, SectionTitle.gap).padding(.bottom, 10)
            } else {
                Text(store.problem ?? store.reading?.error ?? "Reading the Macs…").foregroundStyle(.secondary).padding(14)
            }
            footer.padding(.horizontal, 14).padding(.vertical, 8)
        }
    }


    // MARK: headline and tiles

    private func hero(_ mac: MacsReading.Mac, _ m: MacsReading) -> some View {
        let last = m.quiet?[mac.key]?.ts
        return HeroLine(value: mac.reachable ? MacsItemController.loadText(mac.per_core) : last.map(Self.since) ?? "–",
                        valueColor: mac.reachable ? tint(mac.loadLevel) : .primary,
                        label: mac.reachable ? "per core on \(mac.name)" + (mac.stale_s.map { " · \($0) s old" } ?? "")
                            : last == nil ? "\(mac.name) hasn't answered yet" : "since \(mac.name) answered") {
            if let t = mac.readings?.cpu?.uptime_s { Text("up " + Self.ago(t)).font(.caption).monospacedDigit().foregroundStyle(.tertiary) }
        }
        .help([[mac.host ?? mac.key].filter { $0 != mac.name }.first, mac.cores.map { "\($0) cores" }, mac.role]
            .compactMap { $0 }.joined(separator: " · "))
    }

    /// How long ago `ts` was.
    private static func since(_ ts: Double) -> String { ago(max(0, Date().timeIntervalSince1970 - ts)) }

    /// One Mac's tile: its name over its load per core and free memory, and a load meter whose track is as long as
    /// the Mac's share of the biggest Mac's cores, so a glance shows how much each Mac can take.
    private func tile(_ mac: MacsReading.Mac, _ m: MacsReading) -> some View {
        let picked = store.selected == mac.key
        let off = !mac.reachable
        // A quiet Mac keeps its last numbers, in grey and with their age, over an empty meter.
        let quiet = off ? m.quiet?[mac.key] : nil
        let shown = quiet?.entry ?? mac
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: mac.symbol ?? "desktopcomputer").font(.system(size: 9)).foregroundStyle(hostColor(mac).opacity(off ? 0.4 : 1))
                Text(mac.name).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                if let b = mac.badge {
                    Image(systemName: b == "throttling" ? "thermometer.high" : "bolt.fill")
                        .font(.system(size: 9)).foregroundStyle(MacsReading.thermalLevel(mac.readings?.sensors?.thermal) >= 2 ? Theme.red : Theme.amber).help(b)
                }
                if let age = mac.stale_s {
                    Image(systemName: "clock").font(.system(size: 9)).foregroundStyle(.secondary)
                        .help("\(age) s old: the last refresh missed (\(mac.stale_error ?? "no reading"))")
                }
                if !off { healthMark(mac).fixedSize() }
                if let ts = quiet?.ts {
                    HStack(spacing: 3) {
                        Image(systemName: "clock").font(.system(size: 9))
                        Text(Self.since(ts)).font(.caption2).monospacedDigit()
                    }
                    .foregroundStyle(.secondary).fixedSize()
                }
            }
            if !shown.reachable {
                Text("no reading yet").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            } else {
                HStack(spacing: 0) {
                    Text(MacsItemController.loadText(shown.per_core)).foregroundStyle(off ? .secondary : tint(shown.loadLevel))
                    if let gb = shown.free_gb {
                        Text(" · ").foregroundStyle(.tertiary)
                        Text(String(format: "%.0f GB", gb)).foregroundStyle(off ? .secondary : shown.freeLevel > 0 ? color(shown.freeLevel) : .primary)
                    }
                }
                .font(.caption.weight(.semibold)).monospacedDigit().lineLimit(1)
            }
            LoadMeter(perCore: off ? 0 : mac.per_core ?? 0, share: MacsReading.coreShare(shown, m.macs))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4).padding(.vertical, 4)
        .background(picked ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onTapGesture { rolling { pick(mac.key) } }
        .help(quiet?.why ?? mac.status)
    }


    // MARK: one Mac

    @ViewBuilder
    private func detail(_ mac: MacsReading.Mac, _ m: MacsReading) -> some View {
        if mac.reachable {
            VStack(alignment: .leading, spacing: SectionTitle.gap) {
                // Controls first, Away inside it: settings and moves in one place near the top.
                controlsSection(mac)
                if let r = mac.readings {
                    cpu(mac, r.cpu, m)
                    memory(mac, r.memory, m)
                    gpu(r.gpu, spark: m.series(mac.key, 2))
                    sensors(mac, r)
                    disk(r.disk, fallback: mac.disk, guard: mac.disk_guard)
                    network(r.network)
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
                        Button("Screen Share") { NSWorkspace.shared.open(share) }
                    }
                    // Find My answers for a Mac that's asleep or off the tailnet (user, 2026-12-07: "other ways to
                    // check for sign of life").
                    Button("Find My") { NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/FindMy.app")) }
                    if let ssh = mac.ssh {
                        Button("Copy ssh command") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString("ssh \(ssh)", forType: .string)
                        }
                    }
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

    /// The range every section's chart draws, 2 hours to 90 days, and the picked Mac's average CPU busy over it.
    /// Past 7 days the charts read mac-load's hourly rollup (`sample.py --hourly`), every 30 minutes.
    /// One week of records, read every 30 minutes and topped up every minute, fills every range (user, 2026-11-27:
    /// a chart in every section, one picker for all of them).
    private func rangeRow(_ mac: MacsReading.Mac) -> some View {
        let tick = Int((store.updatedAt?.timeIntervalSince1970 ?? 0) / 60)
        let avg = store.cpuAverage[mac.key]?[graphMinutes]
        return HStack(alignment: .center) {
            if let avg {
                let held = store.coveredDays[mac.key].flatMap { d in range.minutes > d * 1440 ? d : nil }
                // Short beside eight ranges; the tooltip says it whole.
                let percent = Int(avg.rounded())
                let short: String = held.map { " · \($0)d" } ?? ""
                let over: String = held.map { "the \($0) days of records so far" } ?? "the last \(range.label)"
                Text("CPU \(percent)%\(short)").font(.caption).monospacedDigit()
                    .foregroundStyle(Self.cpuTileColor(avg)).lineLimit(1).fixedSize()
                    .help("CPU averaged \(percent)% over \(over).")
            }
            Spacer(minLength: 8)
            Picker("", selection: Binding(get: { graphMinutes }, set: { new in rolling { graphMinutes = new } })) {
                ForEach(TimeRange.picks) { Text($0.label).tag($0.minutes) }
            }
            .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
        }
        .task(id: "\(mac.key)/\(tick)") { await store.readLong(mac) }
    }

    private var range: TimeRange { TimeRange(rawValue: graphMinutes) ?? .h2 }

    /// The picked Mac's history over the picked range, as one section's chart.
    @ViewBuilder
    private func trend(_ lines: [TrendChart.Line], _ unit: TrendChart.Unit, height: CGFloat = 56, marks: [Double] = []) -> some View {
        let key = store.selected ?? store.reading?.macs.first?.key
        let buckets = key.flatMap { store.long[$0]?[graphMinutes] }
        // A quiet Mac's records can't be read now, so a chart Fleet hadn't read before it went quiet stays out.
        if buckets != nil || !showsLast {
            TrendChart(buckets: buckets, range: range, lines: lines, unit: unit, marks: marks, height: height)
        }
    }

    /// Green at 30% average busy and under, yellow at 50%, amber at 70%, red at 90%, blended between.
    static func cpuTileColor(_ busy: Double) -> Color { Theme.heat((busy - 30) / 60) }

    private static let gpuLine = MacsItemController.gpuColor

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
                    Button("Screen Share \(mac.name)") { NSWorkspace.shared.open(share) }.controlSize(.small)
                    Spacer(minLength: 0)
                }
            }
            if let f = mac.fans, f.installed == true, let host {
                let mode = f.mode ?? (f.pinned == true ? "pinned" : "auto")
                label("Fans") {
                    Picker("", selection: Binding(get: { mode }, set: { new in
                        Task { await store.act(host: host, ["fans", new], label: "Fans \(new)") }
                    })) {
                        Text("Follow load").tag("follow")
                        Text("Pin at max").tag("pinned")
                        Text("Automatic").tag("auto")
                    }
                    .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                    Text(fanState(f, mode: mode)).font(.caption).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                        .help(f.since.map { "Since " + Date(timeIntervalSince1970: $0).formatted(date: .omitted, time: .shortened) } ?? "")
                    Spacer(minLength: 0)
                }
            } else {
                label("Fans") {
                    if !rpm.isEmpty { Text(rpm).font(.caption.weight(.semibold)).monospacedDigit(); unit("rpm") }
                    unit("control not installed")
                    Spacer(minLength: 0)
                    if let cmd = mac.fan_install {
                        Button("Copy install command") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(cmd, forType: .string)
                        }.controlSize(.small)
                    }
                }
            }
            if let power = PowerMode.of(mac) {
                label("Power") {
                    PowerPicker(power: power) { mode in Task { await store.setPowerMode(mac, mode, source: power.source) } }
                }
            }
            ForEach(mac.sims ?? [], id: \.udid) { s in
                label("Sim") {
                    Text(s.name).font(.caption).lineLimit(1)
                    unit(s.runtime)
                    Spacer(minLength: 0)
                    if let host {
                        Button("Shut down") { Task { await store.act(host: host, ["sim-shutdown", s.udid], label: "Shut down \(s.name)") } }
                            .controlSize(.small)
                    }
                }
            }
        }
    }

    /// Fans, power mode and simulators, closed by default: settings change rarely, so the top keeps the
    /// readings.
    private func controlsSection(_ mac: MacsReading.Mac) -> some View {
        let fans = mac.fans.flatMap { f in f.installed == true ? "fans " + fanWord(f.mode ?? (f.pinned == true ? "pinned" : "auto")) : nil }
        let power = PowerMode.of(mac)?.current.map { PowerMode.word($0).lowercased() + " power" }
        let sims = (mac.sims ?? []).count
        var parts = [fans, power, sims > 0 ? "\(sims) sim\(sims == 1 ? "" : "s")" : nil]
        var opens = false
        let summary = parts.compactMap { $0 }.joined(separator: " · ")
        return section("Controls", summary: summary, opens: opens) {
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

    /// A section opens by default when `opens` says so; a click flips it from there, and the flip holds for
    /// as long as Fleet runs, across Macs and popover opens.
    private func isOpen(_ name: String, _ opens: Bool) -> Bool { Folds(toggled: toggled, expandAll: expandAll).isOpen(name, opens) }

    private func section(_ name: String, summary: String, level: Int = 0, opens: Bool = false, accessory: AnyView? = nil,
                         @ViewBuilder _ body: @escaping () -> some View) -> some View {
        // A quiet Mac's last reading starts closed, whatever is open on the others.
        let id = showsLast ? "last " + name : name
        return Fold(name: name, summary: summary, level: level, open: isOpen(id, opens && !showsLast), accessory: accessory, toggle: {
            if toggled.contains(id) { toggled.remove(id) } else { toggled.insert(id) }
        }, content: body)
    }

    private func spark(_ values: [Double], _ c: Color) -> AnyView? {
        values.count > 1 ? AnyView(MiniSpark(values: values, color: c).frame(width: 40, height: 11)) : nil
    }

    /// A summary sparkline from the open Mac's last 30 minutes of mac-load records: the metrics summed per minute,
    /// scaled from `floor` to `top`, or to the series' own peak when there's no fixed top (disk and network rates).
    private func longSpark(_ metrics: [LoadHistory.Metric], _ c: Color, floor: Double = 0, top: Double? = nil) -> AnyView? {
        let key = store.selected ?? store.reading?.macs.first?.key
        let vs = (key.flatMap { store.long[$0]?[TimeRange.m30.rawValue] } ?? []).compactMap { b -> Double? in
            let xs = metrics.compactMap { b.values[$0] }
            return xs.isEmpty ? nil : xs.reduce(0, +)
        }
        let peak = top ?? vs.max() ?? 0
        return peak > floor ? spark(vs.map { ($0 - floor) / (peak - floor) * 100 }, c) : nil
    }

    @ViewBuilder
    private func cpu(_ mac: MacsReading.Mac, _ c: MacsReading.Readings.CPU?, _ m: MacsReading) -> some View {
        let pc = mac.per_core ?? 0
        let cpuColor = Color(nsColor: MacsItemController.cpuColor)
        section("CPU", summary: [c?.usage.map { "\(Int($0.rounded()))%" }, String(format: "%.1f/core", pc), mac.trend].compactMap { $0 }.joined(separator: " · "),
                level: mac.loadLevel, accessory: spark(m.series(mac.key, 1), cpuColor)) {
            trend([.init(metric: .cpu, name: "Busy", color: cpuColor, fill: true)], .percent)
            trend([.init(metric: .perCore, name: "Load per core", color: Theme.amber)], .perCore, height: 40, marks: [2, 4])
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
        section("Memory", summary: [mac.free_gb.map { String(format: "%.1f GB available", $0) }, swapUsed.map { String(format: "swap %.1f", $0 / gib) }, pressure]
            .compactMap { $0 }.joined(separator: " · "), level: max(mac.freeLevel, pLevel),
                accessory: spark(m.series(mac.key, 3), Color(nsColor: MacsItemController.memColor))) {
            trend([.init(metric: .mem, name: "Used", color: Color(nsColor: MacsItemController.memColor), fill: true)], .percent)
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
                    Spacer().frame(width: 48)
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
            let gpuColor = Color(nsColor: MacsItemController.gpuColor)
            section("GPU", summary: [g.util.map { "\(Int($0.rounded()))%" }, g.watts.map { String(format: "%.1f W", $0) }].compactMap { $0 }.joined(separator: " · "),
                    accessory: spark(values, gpuColor)) {
                trend([.init(metric: .gpu, name: "Active", color: gpuColor, fill: true)], .percent)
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
        section("Sensors", summary: [batt?.text, s?.cpu_temp.map { String(format: "%.0f°", $0) }, p?.sys_w.map { String(format: "%.0f W", $0) }, tLevel > 0 ? "throttling" : nil]
            .compactMap { $0 }.joined(separator: " · "), level: max(cpuHot, gpuHot, tLevel, over ? 1 : 0, batt?.level ?? 0),
                accessory: longSpark([.cpuTemp], Theme.red, floor: 40, top: 105)) {
            trend([.init(metric: .cpuTemp, name: "CPU", color: Theme.red), .init(metric: .gpuTemp, name: "GPU", color: Theme.amber)], .celsius)
            trend([.init(metric: .fanRpm, name: "Fans", color: Theme.session)], .rpm, height: 40)
            trend([.init(metric: .sysW, name: "System", color: .primary.opacity(0.75)), .init(metric: .cpuW, name: "CPU", color: Color(nsColor: MacsItemController.cpuColor)),
                   .init(metric: .gpuW, name: "GPU", color: Color(nsColor: MacsItemController.gpuColor)), .init(metric: .inW, name: "Adapter in", color: Color(nsColor: .systemYellow))], .watts)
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
                label("Power") {
                    Stacked(parts: [(p.cpu_w ?? 0, Color(nsColor: MacsItemController.cpuColor)), (p.gpu_w ?? 0, Color(nsColor: MacsItemController.gpuColor)),
                                    (p.ane_w ?? 0, Theme.session)], total: max(p.sys_w ?? 0, (p.cpu_w ?? 0) + (p.gpu_w ?? 0) + (p.ane_w ?? 0), 1))
                    trail {
                        key(Color(nsColor: MacsItemController.cpuColor), Self.watts(p.cpu_w ?? 0), "CPU")
                        key(Color(nsColor: MacsItemController.gpuColor), Self.watts(p.gpu_w ?? 0), "GPU")
                        key(Theme.session, String(format: "%.1f", p.ane_w ?? 0), "ANE")
                        if let w = p.sys_w { Spacer(minLength: 2); num(String(format: "%.0f W", w)) }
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
            let io = [d?.read_mbps.map { String(format: "read %.1f", $0) }, d?.write_mbps.map { String(format: "write %.1f MB/s", $0) }].compactMap { $0 }.joined(separator: " · ")
            section("Disk", summary: String(format: "%.0f GB free", gb) + (io.isEmpty ? "" : " · " + io), level: lvl,
                    accessory: longSpark([.diskRead, .diskWrite], Theme.claude)) {
                trend([.init(metric: .diskRead, name: "Read", color: Theme.session), .init(metric: .diskWrite, name: "Write", color: Theme.claude)], .rate)
                trend([.init(metric: .diskFree, name: "Free", color: lvl > 0 ? color(lvl) : Theme.session)], .gb, height: 40)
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

    /// A green check when every health check passes, else the number failing: red when one stops work there.
    @ViewBuilder
    private func healthMark(_ mac: MacsReading.Mac) -> some View {
        if mac.health != nil {
            let now = Date().timeIntervalSince1970
            let failing = HealthAlert.failing(mac, now: now)
            if failing.isEmpty {
                Image(systemName: "checkmark").font(.caption2.weight(.bold)).foregroundStyle(Theme.green)
            } else {
                let lvl = HealthAlert.corner(mac, now: now) ? 2 : 1
                Text("\(failing.count)").font(.caption2.weight(.bold)).monospacedDigit()
                    .padding(.horizontal, 4).background(color(lvl).opacity(0.2), in: Capsule()).foregroundStyle(color(lvl))
                    .help("Failing: " + failing.map(\.name).joined(separator: ", "))
            }
        }
    }

    /// The health check's failures, what each stops, the worker's own repairs, and tools behind the other Macs.
    @ViewBuilder
    private func health(_ mac: MacsReading.Mac, all: [MacsReading.Mac]) -> some View {
        if let h = mac.health {
            let now = asOf
            let failing = HealthAlert.failing(mac, now: now)
            let behind = HealthAlert.behind(mac, among: all)
            let lvl = HealthAlert.corner(mac, now: now) ? 2 : failing.isEmpty ? 0 : 1
            let summary = failing.isEmpty ? "\(h.checks?.count ?? 0) checks pass" + (behind.isEmpty ? "" : " · \(behind.count) behind")
                : "\(failing.count) failing: " + failing.map(\.name).joined(separator: ", ")
            section("Health", summary: summary, level: lvl) {
                ForEach(failing, id: \.name) { c in
                    label(c.name) {
                        Text([c.detail, (c.stops ?? []).isEmpty ? nil : "stops " + HealthAlert.work(c.stops ?? [])]
                            .compactMap { ($0 ?? "").isEmpty ? nil : $0 }.joined(separator: " · "))
                            .font(.caption2).foregroundStyle(HealthAlert.stopping(c) ? Theme.red : Theme.amber).lineLimit(2)
                        Spacer(minLength: 0)
                    }
                }
                if let r = h.repairs, !r.isEmpty {
                    label("Repaired") { Text(r.joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary).lineLimit(2); Spacer(minLength: 0) }
                }
                if !behind.isEmpty {
                    label("Behind") { Text(behind.joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary).lineLimit(3); Spacer(minLength: 0) }
                }
                if let t = h.time {
                    label("Checked") { Text(Format.time(Date(timeIntervalSince1970: t))).font(.caption2).foregroundStyle(.tertiary); Spacer(minLength: 0) }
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

    @ViewBuilder
    private func network(_ n: MacsReading.Readings.Network?) -> some View {
        if let n {
            section("Network", summary: "↓ \(Self.rate(n.down_bps ?? 0)) · ↑ \(Self.rate(n.up_bps ?? 0))",
                    accessory: longSpark([.netIn, .netOut], Theme.session)) {
                trend([.init(metric: .netIn, name: "Down", color: Theme.session), .init(metric: .netOut, name: "Up", color: Theme.claude)], .rate)
                label("Now") {
                    arrow("arrow.down", Self.rate(n.down_bps ?? 0), "down")
                    arrow("arrow.up", Self.rate(n.up_bps ?? 0), "up")
                    Spacer(minLength: 0)
                }
            }
        }
    }

    // MARK: heavy jobs and runs

    /// heavy's jobs on this Mac, one line each with its slot, then anything heavy didn't start in amber.
    /// Collapsed unless something is running outside heavy.
    @ViewBuilder
    private func jobs(_ mac: MacsReading.Mac) -> some View {
        let heavy = mac.heavy ?? [], other = mac.untracked ?? []
        let top = heavy.first?.cmd ?? other.first?.cmd
        section("Heavy jobs", summary: heavy.isEmpty && other.isEmpty ? "none" :
                    ["\(heavy.count) running", other.isEmpty ? nil : "\(other.count) untracked", top].compactMap { $0 }.joined(separator: " · "),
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
                            .foregroundStyle(h.alive ? Theme.claude : Theme.amber).frame(width: 12)
                        Text("\(lk.project) \(lk.label)").font(.caption)
                        Text(h.alive ? h.phase : "stale, pid \(h.pid) gone").font(.caption2).foregroundStyle(h.alive ? Color.secondary : Theme.amber)
                        Spacer(minLength: 4)
                        Text(age).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .help("pid \(h.pid)" + (lk.waiting.map { ", \($0) waiting" } ?? ""))
                }
            }
            if heavy.isEmpty && other.isEmpty && !(mac.locks ?? []).contains(where: { $0.holder != nil }) { unit("Nothing running") }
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
            let parts: [(Double, Color)] = [(Double(p.here), hostColor(mac)), (Double(p.there), thereColor), (Double(p.cloud), Color(nsColor: .cloudYellow))]
            // Amber only while memory is tight, when the cloud lane should have taken them.
            let tight = (MemoryAlert.swapShare(mac) ?? 0) >= 0.75 || (mac.pressure ?? 1) >= 2
            let linuxLevel = p.here_linux > 0 && tight ? 1 : 0
            section("Heavy runs, last hour", summary: total == 0 ? "none" :
                        "\(p.here) here · \(p.there) \(otherName) · \(p.cloud) cloud" + (p.here_linux > 0 ? " · \(p.here_linux) Linux" : ""),
                    level: linuxLevel,
                    accessory: total == 0 ? nil : AnyView(Stacked(parts: parts, total: Double(total)).frame(width: 40))) {
                if total > 0 {
                    label("Went") {
                        Stacked(parts: parts, total: Double(total))
                        trail {
                            key(hostColor(mac), "\(p.here)", "here")
                            key(thereColor, "\(p.there)", otherName)
                            key(Color(nsColor: .cloudYellow), "\(p.cloud)", "cloud")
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
                            if let proj = r.project { unit(proj) }
                            Text(Self.ago(Date().timeIntervalSince1970 - r.t)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func jobRow(badge: String, tone: Color, cmd: String, detail: String?, value: String, help: String) -> some View {
        HStack(spacing: 6) {
            Text(badge).font(.caption.weight(.bold)).monospacedDigit().foregroundStyle(tone).frame(width: 12)
            Text(cmd).font(.system(.caption, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(tone == Theme.amber ? Theme.amber : .primary).frame(maxWidth: 190, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            if let detail { Text(detail).font(.caption2).foregroundStyle(.tertiary).lineLimit(1) }
            Spacer(minLength: 4)
            Text(value).font(.caption).monospacedDigit().foregroundStyle(.secondary).lineLimit(1).fixedSize()
        }
        .help(help)
    }

    // MARK: using

    struct UseRow: Identifiable { var label: String; var value: Double; var text: String; var detail: String; var stop: [MacsReading.Stop]; var id: String { label } }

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
                UseRow(label: g.label, value: Double(g.mb), text: String(format: "%.1f G", Double(g.mb) / 1024),
                       detail: "\(g.procs) process\(g.procs == 1 ? "" : "es")", stop: stops(g.label))
            }
        case "Energy":
            let rows = mac.energy_groups ?? groups.compactMap { g in g.energy.map { MacsReading.EnergyGroup(label: g.label, watts: $0, procs: g.procs) } }
            return rows.sorted { $0.watts > $1.watts }.map { g in
                UseRow(label: g.label, value: g.watts, text: String(format: "%.1f W", g.watts),
                       detail: "\(g.procs) process\(g.procs == 1 ? "" : "es")", stop: stops(g.label))
            }
        default:
            return groups.map { g in
                UseRow(label: g.label, value: g.cpu, text: "\(Int(g.cpu.rounded()))%",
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
        section("Using", summary: rows.first.map { "\($0.text) \($0.label)" } ?? "nothing read",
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
                    Text(g.text).font(.caption.weight(.semibold)).monospacedDigit().frame(width: 46, alignment: .trailing)
                    ZStack(alignment: .leading) {
                        GeometryReader { geo in
                            RoundedRectangle(cornerRadius: 3).fill(Theme.claude.opacity(0.22))
                                .frame(width: max(2, geo.size.width * g.value / top))
                        }
                        Text(g.label).font(.caption).lineLimit(1).truncationMode(.middle).padding(.horizontal, 5)
                    }
                    .frame(height: 17)
                    .help(g.detail)
                    if let host, !g.stop.isEmpty {
                        Menu {
                            ForEach(g.stop, id: \.pid) { s in
                                Button(String(format: "Stop %@ (pid %d, %d processes, %.0f%%)", s.desc, s.pid, s.procs, s.cpu)) {
                                    Task { await store.act(host: host, ["stop", "\(s.pid)", "\(Int(s.start))"], label: "Stop \(s.desc)") }
                                }
                            }
                        } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    } else {
                        Color.clear.frame(width: 16, height: 1)
                    }
                }
            }
        }
    }

    // MARK: footer

    private var footer: some View {
        HStack(spacing: 10) {
            Spacer()
            Text(footerText).font(.caption2).foregroundStyle(.tertiary).monospacedDigit().lineLimit(2).multilineTextAlignment(.trailing)
        }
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
    private func hostColor(_ mac: MacsReading.Mac) -> Color { Color(nsColor: MacsItemController.hostColor(mac.color)) }

    /// A row: its name on the left, then a bar and its numbers, or controls.
    private func label(_ name: String, @ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 8) {
            Text(name).font(.caption).foregroundStyle(.secondary).frame(width: 48, alignment: .leading)
            content()
        }
    }

    /// The numbers to the right of a row's bar, the same width on every row so the bars line up.
    private func trail(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 5) { content() }.frame(width: 160, alignment: .leading)
    }

    /// A number in the row's main weight, right-aligned when given a width so a column of them lines up.
    private func num(_ text: String, level: Int = 0, width: CGFloat? = nil) -> some View {
        Text(text).font(.caption.weight(.semibold)).monospacedDigit().foregroundStyle(tint(level)).lineLimit(1)
            .frame(width: width, alignment: .trailing)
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
        .help(name)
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
        return s < 60 ? "\(s)s" : s < 3600 ? "\(s / 60)m" : "\(s / 3600)h\(String(format: "%02d", s % 3600 / 60))"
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
/// Load per core on a 0–6 scale with marks at busy (2) and overloaded (4). In the status rows the track is as long as
/// the Mac's share of the biggest Mac's cores, so a glance shows how much each Mac can take.
private struct LoadMeter: View {
    var perCore: Double
    var share: Double = 1
    var body: some View {
        let c = perCore >= 4 ? Theme.red : perCore >= 2 ? Theme.amber : Theme.green
        GeometryReader { g in
            let w = g.size.width * share
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.track).frame(width: w)
                Capsule().fill(c).frame(width: w * min(perCore / 6, 1))
                ForEach([2.0, 4.0], id: \.self) { mark in
                    Rectangle().fill(Color.primary.opacity(0.45)).frame(width: 1, height: 10).offset(x: w * mark / 6)
                }
            }
        }
        .frame(height: 6)
    }
}

/// One series of the history, small, for a section's header: a filled line on 0 to 100.
private struct MiniSpark: View {
    var values: [Double]
    var color: Color
    var body: some View {
        Canvas { ctx, size in
            let vs = Array(values.suffix(MacsItemController.samples))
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
            ctx.fill(area, with: .color(color.opacity(0.25)))
            ctx.stroke(line, with: .color(color), lineWidth: 1)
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
    struct Line { var metric: LoadHistory.Metric; var name: String; var color: Color; var fill = false }
    enum Unit { case percent, perCore, gb, celsius, rpm, rate, watts }

    var buckets: [LoadHistory.Bucket]?
    var range: TimeRange
    var lines: [Line]
    var unit: Unit
    var marks: [Double] = []
    var height: CGFloat = 56

    private struct P: Identifiable { var t: Date; var v: Double; var line: Int; var run: Int; var id: String { "\(line)/\(run)/\(t.timeIntervalSince1970)" } }

    var body: some View {
        let now = Date()
        let start = now.addingTimeInterval(-range.seconds)
        let rows = (buckets ?? []).filter { $0.t >= start }
        let size = LoadHistory.bucketSize(range)
        var run = 0
        var pts: [P] = []
        for (i, b) in rows.enumerated() {
            // A gap of a few missed minutes (an overloaded Mac's late sample) keeps the line; a longer one breaks it.
            if i > 0, b.t.timeIntervalSince(rows[i - 1].t) > max(size * 1.5, 300) { run += 1 }
            for (j, l) in lines.enumerated() { if let v = b.values[l.metric] { pts.append(P(t: b.t, v: v, line: j, run: run)) } }
        }
        let top = pts.map(\.v).max() ?? 0
        let (div, suffix) = scale(top)
        let latest = lines.indices.map { j in pts.last { $0.line == j }?.v }
        let yTicks = ticks(pts.map { $0.v / div })
        let runSize = Dictionary(grouping: pts, by: { "\($0.line)/\($0.run)" }).mapValues(\.count)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                ForEach(Array(lines.enumerated()), id: \.offset) { j, l in
                    HStack(spacing: 3) {
                        RoundedRectangle(cornerRadius: 1).fill(l.color).frame(width: 8, height: 3)
                        Text(l.name).foregroundStyle(.secondary)
                        if let v = latest[j] { Text(text(v / div) + suffix).monospacedDigit() }
                    }
                }
            }
            .font(.caption2).lineLimit(1)
            Chart {
                ForEach(pts.filter { lines[$0.line].fill }) { p in
                    AreaMark(x: .value("t", p.t), y: .value("v", p.v / div), series: .value("s", "\(p.line)/\(p.run)"))
                        .foregroundStyle(.linearGradient(colors: [lines[p.line].color.opacity(0.32), lines[p.line].color.opacity(0.04)],
                                                         startPoint: .top, endPoint: .bottom))
                }
                ForEach(pts) { p in
                    LineMark(x: .value("t", p.t), y: .value("v", p.v / div), series: .value("s", "\(p.line)/\(p.run)"))
                        .foregroundStyle(lines[p.line].color)
                        .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                }
                // A reading with none beside it (the first after a gap) has no line to sit on, so it shows as a dot.
                ForEach(pts.filter { runSize["\($0.line)/\($0.run)"] == 1 }) { p in
                    PointMark(x: .value("t", p.t), y: .value("v", p.v / div)).foregroundStyle(lines[p.line].color).symbolSize(12)
                }
                ForEach(marks, id: \.self) { m in
                    RuleMark(y: .value("mark", m)).foregroundStyle(Color.primary.opacity(0.25)).lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
                }
            }
            .chartXScale(domain: start...now)
            .chartYScale(domain: (unit == .percent ? 0 : yTicks.first ?? 0)...(unit == .percent ? 106 : yTicks.last ?? 1))
            .chartYAxis {
                AxisMarks(position: .leading, values: yTicks) { v in
                    AxisGridLine()
                    AxisValueLabel { if let d = v.as(Double.self) { Text(text(d)).lineLimit(1).fixedSize().frame(width: 30, alignment: .trailing) } }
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
            .frame(height: height)
            .overlay {
                if buckets == nil { Text("Reading mac-load's records…").font(.caption2).foregroundStyle(.secondary) }
                else if pts.isEmpty { Text("No records for this range").font(.caption2).foregroundStyle(.secondary) }
            }
        }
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
        }
    }

    private var short: Bool { height < 50 }

    /// Round-number ticks covering the values, two on a short chart and three otherwise; the chart's y range runs
    /// from the first to the last. Temperatures and free disk start near their values, the rest at 0.
    private func ticks(_ vs: [Double]) -> [Double] {
        if unit == .percent { return [0, 50, 100] }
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
        return a >= 9.95 || a == 0 ? String(format: "%.0f", v) : String(format: "%.1f", v)
    }

    private func ticks(start: Date, now: Date) -> [Date] {
        let cal = Calendar.current
        if range > .d7 {
            // A tick every week for 30 days, every month past that.
            let back = range == .d30 ? (0...4).compactMap { cal.date(byAdding: .day, value: -7 * $0, to: cal.startOfDay(for: now)) }
                : (0...6).compactMap { cal.date(byAdding: .month, value: -$0, to: cal.date(from: cal.dateComponents([.year, .month], from: now))!) }
            return back.filter { $0 >= start }
        }
        return range == .d7
            ? (0...7).compactMap { cal.date(byAdding: .day, value: -$0, to: cal.startOfDay(for: now)) }.filter { $0 >= start }
            : MacsView.clockTicks(from: start, to: now, every: range == .m30 ? 600 : range == .h2 ? 1800 : range == .h12 ? 7200 : 21600)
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
                    RoundedRectangle(cornerRadius: 1).fill(Self.color(rows[i])).frame(height: 18)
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
