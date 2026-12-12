import Foundation
import Observation

/// One reading of mac-load's `menu.py json`: one entry per hosts.json Mac in `macs`, the daily Mac first, and
/// each Mac's last minutes in `histories`. `json --only KEY` prints the same shape with one Mac. Nearly every
/// field is optional, since collect.py leaves out what it couldn't read and an unreachable Mac has only its
/// identity, status and error.
struct MacsReading: Codable, Equatable {
    struct Readings: Codable, Equatable {
        struct CPU: Codable, Equatable {
            struct Cluster: Codable, Equatable { var label: String; var cores: Int?; var freq_mhz: Double?; var active: Double?; var usage: Double? }
            struct Core: Codable, Equatable { var tier: String?; var active: Double?; var usage: Double?; var freq_mhz: Double? }
            var user: Double?, system: Double?, idle: Double?, usage: Double?
            var clusters: [Cluster]?
            var cores: [Core]?
            var load: [Double]?
            var uptime_s: Double?
        }
        struct Memory: Codable, Equatable {
            var total: Double?, app: Double?, wired: Double?, compressed: Double?, cached: Double?, free: Double?
            var swap_used: Double?, swap_total: Double?
            /// Swap growth over the last 5 and 15 minutes in bytes, from the Mac's minute log.
            var swap_5m: Double?, swap_15m: Double?
            var pressure: String?
            var free_gb: Double?
        }
        struct GPU: Codable, Equatable { var util: Double?; var usage: Double?; var freq_mhz: Double?; var watts: Double? }
        struct Sensors: Codable, Equatable {
            struct Fan: Codable, Equatable { var name: String; var rpm: Int; var max_rpm: Int? }
            var cpu_temp: Double?, gpu_temp: Double?
            var fans: [Fan]?
            var thermal: String?
        }
        struct Power: Codable, Equatable {
            var cpu_w: Double?, gpu_w: Double?, ane_w: Double?, sys_w: Double?
            var adapter_w: Double?, adapter_name: String?, sys_in_w: Double?
            var has_battery: Bool?, on_battery: Bool?, battery_pct: Double?, charging: Bool?
            var adapter_deficit: Double?
        }
        struct Disk: Codable, Equatable { var free: Double?; var total: Double?; var read_mbps: Double?; var write_mbps: Double? }
        struct Network: Codable, Equatable {
            var down_bps: Double?; var up_bps: Double?
            var wifi: Wifi?
            var speedtest: Speedtest?
        }
        /// The Wi-Fi link (collect.py's wifi_link): off, not joined, or joined with its signal; `error` when CoreWLAN
        /// didn't answer.
        struct Wifi: Codable, Equatable {
            var on: Bool?, joined: Bool?
            var rssi: Int?, noise: Int?, tx_mbps: Int?
            var band: String?, channel: Int?, width_mhz: Int?
            /// Whether the default route leaves through Wi-Fi: false on Ethernet, nil when it doesn't read.
            var default_route: Bool?
            var error: String?

            /// The signal chart's dashed marks, where the level turns amber and red.
            static let bands: [Double] = [-67, -75]

            /// The signal's level: amber under −67 dBm, red under −75, and 0 while the Mac's traffic goes another way.
            var level: Int {
                guard joined == true, let rssi, default_route != false else { return 0 }
                return rssi < -75 ? 2 : rssi < -67 ? 1 : 0
            }
        }
        /// The last speed test the Network section's Test ran on that Mac (collect.py's action_speedtest).
        struct Speedtest: Codable, Equatable {
            var t: Double
            var down_bps: Double?, up_bps: Double?
            var rpm: Int?
            var interface: String?
            var error: String?
        }
        var cpu: CPU?
        var memory: Memory?
        var gpu: GPU?
        var sensors: Sensors?
        var power: Power?
        var disk: Disk?
        var network: Network?
    }
    struct Disk: Codable, Equatable { var free: Double; var total: Double }
    struct Battery: Codable, Equatable { var pct: Int; var ac: Bool }
    struct Swap: Codable, Equatable { var total: Double; var used: Double }
    struct Fans: Codable, Equatable {
        var installed: Bool?
        var mode: String?
        var pinned: Bool?
        var up: Bool?
        var level: Int?  // percent of max while follow holds the fans
        var since: Double?
        var forced: Bool?
    }
    struct Heavy: Codable, Equatable { var slot: Int; var pid: Int; var cmd: String; var `where`: String?; var secs: Double? }
    struct Untracked: Codable, Equatable { var pid: Int; var cmd: String; var cpu: Double; var secs: Double? }
    struct Stop: Codable, Equatable { var desc: String; var pid: Int; var start: Double; var procs: Int; var cpu: Double }
    struct Group: Codable, Equatable {
        var label: String; var cpu: Double; var procs: Int; var rss_mb: Int
        var stop: [Stop]?
        /// Watts, from proc_pid_rusage's energy counter; other users' processes read 0.
        var energy: Double?
    }
    /// The groups holding the most memory by footprint (compressed and swapped pages included), largest first.
    struct MemGroup: Codable, Equatable { var label: String; var mb: Int; var procs: Int }
    struct EnergyGroup: Codable, Equatable { var label: String; var watts: Double; var procs: Int }
    /// heavy's last hour on this Mac (collect.py's `placements`): runs kept here, moved to another Mac,
    /// or refused to the cloud lane, with the cloud lane's Linux checks counted apart.
    struct Placements: Codable, Equatable {
        var here: Int, there: Int, cloud: Int, here_linux: Int, there_linux: Int
        var linux_here: [Run]?
        struct Run: Codable, Equatable { var cmd: String; var project: String?; var peak_mb: Int?; var t: Double }
    }
    struct Sim: Codable, Equatable { var name: String; var runtime: String; var udid: String }
    struct Lock: Codable, Equatable {
        var project: String; var label: String; var holder: Holder?; var waiting: Int?
        struct Holder: Codable, Equatable { var alive: Bool; var pid: Int; var phase: String; var since: Double? }
    }
    struct Watchdog: Codable, Equatable { var per_core: Double; var threshold: Double; var last_hour: Int?; var ts: Double? }

    struct PowerModes: Codable, Equatable { var battery: String?; var charger: String? }

    /// Disk guard's last run on that Mac (the repo's diskguard/, `~/.local/state/disk-guard/status.json`).
    /// `low` means still under `floor_gib` after cleanup and offload; `problems` is what the notification says.
    struct DiskGuard: Codable, Equatable {
        var t: String?
        var ts: Double?
        var free_gib: Double?
        var floor_gib: Double?
        var worktrees_removed: Int?
        var offloaded: Int?
        var mirror_stuck: Bool?
        var low: Bool?
        var problems: [String]?
    }

    /// The health check's last run on that Mac (the repo's scripts/fleet-health, `~/.local/state/fleet-health/status.json`).
    /// A failing check's `stops` names the work it stops there: "sessions", "builds" or "ui".
    struct Health: Codable, Equatable {
        struct Check: Codable, Equatable { var name: String; var ok: Bool?; var detail: String?; var stops: [String]? }
        var time: Double?
        var checks: [Check]?
        var stops: [String]?
        var repairs: [String]?
        var versions: [String: String?]?
    }

    /// One hosts.json Mac. `name` is its label (Atlas), `color` a named color from hosts.json.
    struct Mac: Codable, Equatable {
        var key: String
        var name: String
        var role: String?
        var color: String?
        var symbol: String?
        var here: Bool?
        var host: String?
        /// calm, busy, overloaded, or unreachable.
        var status: String
        var level: Int
        /// hostload's number: the higher of the 1- and 5-minute load, over cores. Nil when unreachable.
        var per_core: Double?
        var load_level: Int?
        var free_gb: Double?
        var free_level: Int?
        var trend: String?
        /// "throttling" or "over adapter", else nil.
        var badge: String?
        var error: String?
        /// Set when this refresh missed and the entry is the Mac's last good reading, this many seconds old
        /// (menu.py's hold_last); stale_error says why the refresh missed.
        var stale_s: Int?
        var stale_error: String?
        var cores: Int?
        var load: [Double]?
        var readings: Readings?
        var readings_error: String?
        var disk: Disk?
        var battery: Battery?
        var swap: Swap?
        var fans: Fans?
        var heavy: [Heavy]?
        var untracked: [Untracked]?
        var groups: [Group]?
        var mem_groups: [MemGroup]?
        var energy_groups: [EnergyGroup]?
        /// macOS's memory pressure level: 1 normal, 2 warning, 4 critical.
        var pressure: Int?
        var placements: Placements?
        var sims: [Sim]?
        var locks: [Lock]?
        var watchdog: Watchdog?
        /// The ssh alias from hosts.json; nil for this Mac.
        var ssh: String?
        /// The one-time root installs for this Mac, ready to paste: `sudo …` here, `ssh -t ALIAS 'sudo …'` elsewhere.
        var fan_install: String?
        var power_install: String?
        /// pmset's power mode for each source; battery is nil on a Mac without one.
        var powermode: PowerModes?
        /// The modes this Mac offers: low, auto and high, or low and auto on a Mac without High Power Mode.
        var power_modes: [String]?
        /// Whether fleet-powermode, the root helper the picker needs, is installed.
        var power_tool: Bool?
        var disk_guard: DiskGuard?
        var health: Health?

        var reachable: Bool { status != "unreachable" && per_core != nil }
        /// The top number's level: the entry's, or hostload's busy (2) and overloaded (4) marks.
        var loadLevel: Int { load_level ?? per_core.map { MacsReading.level($0, 2, 4) } ?? 0 }
        /// The bottom number's level: amber under 16 GB free, red under 8.
        var freeLevel: Int { free_level ?? free_gb.map(MacsReading.freeLevel) ?? 0 }
    }

    /// What's known about a Mac that doesn't answer (menu.py's quiet).
    struct Quiet: Codable, Equatable {
        /// When it last answered and what it said then; nil when it never has.
        var ts: Double?
        var entry: Mac?
        /// One sentence on why it's quiet: Tailscale's view of it and the SSH error.
        var why: String?
        /// Its last 24 hours, oldest first: [time, reads answered, reads tried], one per 10 minutes.
        var reach: [[Double]]?

        /// The share of reads it answered in the last 24 hours, 0 to 1.
        var answered: Double? {
            let rows = (reach ?? []).filter { $0.count == 3 }
            let asked = rows.reduce(0) { $0 + $1[2] }
            return asked > 0 ? rows.reduce(0) { $0 + $1[1] } / asked : nil
        }

        /// The load it was under when it went quiet, when that was enough to be the reason.
        var overloaded: String? {
            guard let entry, entry.loadLevel >= 2, let pc = entry.per_core else { return nil }
            return "It was overloaded when it went quiet: \(MacsItem.loadText(pc)) per core."
        }

        static func clock(_ ts: Double, now: Date = .now) -> String {
            let d = Date(timeIntervalSince1970: ts)
            return Calendar.current.isDate(d, inSameDayAs: now) ? d.formatted(date: .omitted, time: .shortened)
                : d.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        }
    }

    var macs: [Mac]
    /// By key, each Mac that doesn't answer.
    var quiet: [String: Quiet]?
    /// Per Mac key, [time, cpu %, gpu %, memory %] oldest first, one point per full read (10 s).
    var histories: [String: [[Double?]]]?
    var menu: String?
    var elapsed: Double?
    var error: String?

    func mac(_ key: String) -> Mac? { macs.first { $0.key == key } }

    /// This Mac first, then the rest in hosts.json order.
    func hereFirst() -> MacsReading {
        var out = self
        out.macs = macs.filter { $0.here == true } + macs.filter { $0.here != true }
        return out
    }

    /// A Mac's cores over the biggest Mac's: how much work it can take next to the others. 1 when a count is missing.
    static func coreShare(_ mac: Mac, _ macs: [Mac]) -> Double {
        guard let cores = mac.cores, let most = macs.compactMap(\.cores).max(), most > 0 else { return 1 }
        return Double(cores) / Double(most)
    }

    func series(_ key: String, _ i: Int) -> [Double] {
        (histories?[key] ?? []).compactMap { $0.indices.contains(i) ? $0[i] : nil }
    }

    /// 0 normal, 1 amber, 2 red.
    static func level(_ v: Double, _ warn: Double, _ crit: Double) -> Int { v >= crit ? 2 : v >= warn ? 1 : 0 }
    static func freeLevel(_ gb: Double) -> Int { gb < 8 ? 2 : gb < 16 ? 1 : 0 }
    /// macOS's thermal pressure, not a temperature: "serious" means macOS is slowing the CPU to cool it, which a
    /// busy Mac at 80 to 90 °C reaches often, so it's amber; "critical" is red. "fair" stays plain.
    static func thermalLevel(_ state: String?) -> Int { state == "critical" ? 2 : state == "serious" ? 1 : 0 }
    /// The closed Sensors header's battery note: the percent while on battery. It turns the header red only under 20%,
    /// since the header tints all its numbers and being on battery alone isn't a warning.
    static func batteryNote(_ p: Readings.Power?) -> (text: String, level: Int)? {
        guard let p, p.has_battery == true, p.on_battery == true, let pct = p.battery_pct else { return nil }
        return ("\(Int(pct))% battery", pct < 20 ? 2 : 0)
    }

    /// The Macs a memory notification can speak for, each named by its hosts.json label.
    static func alertNames(_ r: MacsReading) -> [(mac: Mac, name: String)] {
        r.macs.filter(\.reachable).map { ($0, $0.name) }
    }

    /// Replaces each Mac in `only` (a `json --only` reading) and keeps the rest.
    func merging(_ only: MacsReading) -> MacsReading {
        var out = self
        for m in only.macs {
            if let i = out.macs.firstIndex(where: { $0.key == m.key }) {
                out.macs[i] = m
                out.quiet = out.quiet ?? [:]
                out.quiet?[m.key] = only.quiet?[m.key]
            }
        }
        return out
    }
}

/// Runs mac-load's `menu.py json` every 10 seconds for every Mac, and `json --only KEY` every 2 seconds for
/// the Mac open in the popover. The installed copy sits outside the Desktop, so it needs no folder
/// permission; FLEET_MACS_MENU points it at another copy, such as one being built.
@MainActor
@Observable
final class MacsStore {
    private(set) var reading: MacsReading?
    private(set) var updatedAt: Date?
    private(set) var problem: String?
    private(set) var acting: String?
    private(set) var lastAction: String?
    /// The Mac open in the popover, by key.
    var selected: String?
    /// Each Mac's averaged load for every range, from mac-load's minute records and hourly rollup, keyed by
    /// Mac and then by the range's minutes.
    private(set) var long: [String: [Int: [LoadHistory.Bucket]]] = [:]
    /// Each Mac's average CPU busy percent over each range, for the graph's range row.
    private(set) var cpuAverage: [String: [Int: Double]] = [:]
    /// Whole days each Mac's hourly rollup reaches back, for a range longer than its records.
    private(set) var coveredDays: [String: Int] = [:]
    /// When each Mac's `long` was last read, and why its last read failed, by key. A Mac that doesn't answer keeps its
    /// last history, which is this old.
    private(set) var longAt: [String: Date] = [:]
    private(set) var longProblems: [String: String] = [:]
    /// When each Mac's hourly rows (the 30- and 90-day ranges) were last read, by key. A failed hourly read keeps the
    /// last rows, which are this old.
    private(set) var hourlyAt: [String: Date] = [:]
    /// Each Mac's hourly rows over 90 days, read with the full week every 30 minutes.
    @ObservationIgnored private var hourly: [String: [LoadHistory.Record]] = [:]
    /// Each Mac's last 7 days of records, oldest first: read whole every 30 minutes, topped up every minute.
    @ObservationIgnored private var records: [String: [LoadHistory.Record]] = [:]
    @ObservationIgnored private var fullReadAt: [String: Date] = [:]
    @ObservationIgnored private var longReadAt: [String: Date] = [:]
    /// Macs whose screen helper check failed, with the reason, by key (ScreenCheck).
    private(set) var screenFailures: [String: String] = [:]
    private var running = false
    private var fastRunning = false
    private var timer: Timer?
    private var fastTimer: Timer?
    @ObservationIgnored private lazy var alerts = Alerts()
    /// Every Mac's full reading once a minute, forever, in the archive's fleet-history/macs/.
    @ObservationIgnored private let log: ReadingLog? = Archive.records ? ReadingLog(Archive.macs, dropping: ["histories", "quiet"]) : nil
    @ObservationIgnored private lazy var hosts: [Host] = Host.near(menu: Self.menu)
    /// Shows readings taken elsewhere, as the phone does (FleetFeed): it reads and runs nothing, and none of the Macs
    /// is this one.
    private(set) var remote = false
    /// On the phone, the Screen button's link to a Mac by its label (the phone's screen app on that Mac), or nil
    /// while that app doesn't take links. It stands in for Screen Sharing's address.
    @ObservationIgnored var screenLink: (@MainActor (String) -> URL?)?
    /// Called with this Mac's Energy tab groups after each full read, for the battery log.
    @ObservationIgnored var onHereEnergy: (([(label: String, watts: Double)]) -> Void)?
    /// Who runs the power, fans, Stop and Shut down presses: this Mac through `menu.py act`, or another runner.
    @ObservationIgnored var controlRunner: ControlRunner = .here

    static let installedMenu = Readers.macLoadInstalled.appendingPathComponent("menu.py").path
    static var menu: String {
        let env = ProcessInfo.processInfo.environment["FLEET_MACS_MENU"] ?? ""
        return env.isEmpty ? installedMenu : (env as NSString).expandingTildeInPath
    }

    init(reading: MacsReading? = nil) {
        self.reading = reading?.hereFirst()
        selected = reading?.macs.first?.key
    }

    /// The phone's copy of the store: `apply` shows what another Mac read, and nothing reads here.
    static func remote() -> MacsStore {
        let s = MacsStore()
        s.remote = true
        s.hosts = []
        return s
    }

    /// The Macs as the phone knows them, from the glance: each one's tailnet name for its screen peek.
    func useHosts(_ hosts: [Host]) {
        self.hosts = hosts
    }

    func start() {
        guard !remote else { return }
        Task { await refresh() }
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
    }


    func refresh() async {
        // A remote copy reads nothing of its own, its screen check's result included: that comes with the reading.
        guard !remote else { return }
        guard !running else { return }
        running = true
        defer { running = false }
        guard Readers.pythonReady() else {
            problem = "Needs Xcode's command line tools. In Terminal: xcode-select --install"
            return
        }
        guard FileManager.default.fileExists(atPath: Self.menu) else {
            problem = "Not set up on this Mac yet: run macload/install.sh"
            return
        }
        guard let data = await Readers.run("/usr/bin/python3", ["-I", Self.menu, "json"], timeout: 20) else {
            problem = "Couldn't run menu.py"
            return
        }
        do {
            let r = try JSONDecoder().decode(MacsReading.self, from: data).hereFirst()
            rolling { reading = r }
            updatedAt = .now
            problem = nil
            log?.add(data)
            if let groups = r.macs.first(where: { $0.here == true })?.energy_groups {
                onHereEnergy?(groups.map { ($0.label, $0.watts) })
            }
            if selected == nil { selected = r.macs.first?.key }
            for (mac, name) in MacsReading.alertNames(r) {
                alerts.memory(mac, name: name)
                alerts.disk(mac, name: name, now: Date().timeIntervalSince1970)
                alerts.health(mac, name: name, now: Date().timeIntervalSince1970)
            }
        } catch {
            problem = "menu.py printed something unexpected"
        }
    }

    /// The popover opens on this Mac, whichever Mac it showed last, and samples the Mac it shows every 2 seconds
    /// while it's open.
    func popoverOpened() {
        guard !remote else { return }
        selected = here?.key ?? reading?.macs.first?.key
        fastTimer?.invalidate()
        fastTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refreshSelected() }
        }
        Task { await refreshSelected() }
    }

    func popoverClosed() {
        fastTimer?.invalidate()
        fastTimer = nil
    }

    func refreshSelected() async {
        guard let key = selected, !fastRunning, !running, !remote else { return }
        fastRunning = true
        defer { fastRunning = false }
        guard let data = await Readers.run("/usr/bin/python3", ["-I", Self.menu, "json", "--only", key], timeout: 12),
              let only = try? JSONDecoder().decode(MacsReading.self, from: data), let r = reading else { return }
        rolling { reading = r.merging(only) }
        updatedAt = .now
    }

    /// Reads a Mac's mac-load records, at most once a minute: the whole week every 30 minutes, and the last
    /// 15 minutes in between, appended. This Mac's come from its day files, another Mac's through ssh. Every
    /// range's graph and average come from the one week. The hourly rows come with each whole-week read; when they
    /// don't, the last ones stay with their own time, the Mac's problem says so, and the next read is a whole one.
    func readLong(_ mac: MacsReading.Mac, now: Date = .now,
                  hourlyRows: @Sendable (_ ssh: String?, _ hours: Double) async -> [LoadHistory.Record]? = LoadHistory.hourly) async {
        let key = mac.key
        guard !remote, (longReadAt[key].map { now.timeIntervalSince($0) >= 55 } ?? true) else { return }
        longReadAt[key] = now
        let full = records[key] == nil || (fullReadAt[key].map { now.timeIntervalSince($0) >= 1800 } ?? true)
        let hours = full ? TimeRange.d7.hours : 0.25
        let fresh: [LoadHistory.Record]?
        if mac.here == true {
            fresh = await Task.detached(priority: .utility) { LoadHistory.local(hours: hours, now: now) }.value
        } else if let host = actionHost(mac) {
            fresh = await LoadHistory.remote(ssh: host, hours: hours)
        } else {
            fresh = nil
        }
        guard let fresh else {
            longReadAt[key] = nil
            longProblems[key] = "Couldn't read \(mac.name)'s load records"
            return
        }
        var hourlyRead = false
        if full {
            let ssh = mac.here == true ? nil : actionHost(mac)
            if mac.here == true || ssh != nil, let rows = await hourlyRows(ssh, TimeRange.d90.hours) {
                hourly[key] = rows
                hourlyRead = true
            }
            fullReadAt[key] = hourlyRead ? now : nil
        }
        let last = full ? 0 : records[key]?.last?.ts ?? 0
        let since = now.timeIntervalSince1970 - TimeRange.d7.seconds
        let all = ((full ? [] : records[key] ?? []) + fresh.filter { $0.ts > last }).filter { $0.ts >= since }
        records[key] = all
        let rollup = hourly[key] ?? []
        let summary = await Task.detached(priority: .utility) { LoadHistory.summary(all, hourly: rollup, now: now) }.value
        rolling {
            coveredDays[key] = rollup.first.map { Int(now.timeIntervalSince1970 - $0.ts) / 86400 }
            long[key] = summary.buckets
            cpuAverage[key] = summary.cpu
            longAt[key] = now
            if hourlyRead { hourlyAt[key] = now }
            longProblems[key] = full && !hourlyRead ? "Couldn't read \(mac.name)'s hourly load records" : nil
        }
    }

    /// The host argument `menu.py act` takes: "local" for this Mac, else its ssh alias, from the entry or,
    /// from a menu.py older than the entry's `ssh`, the hosts.json beside it.
    func actionHost(_ mac: MacsReading.Mac) -> String? {
        mac.here == true ? "local" : mac.ssh ?? hosts.first { $0.key == mac.key }?.ssh
    }

    func peekURL(_ mac: MacsReading.Mac) -> URL? { nil }

    /// Screen Sharing's address for another Mac, by its ssh name; nil for this Mac. On the phone, the screen app's
    /// link to that Mac.
    func screenShareURL(_ mac: MacsReading.Mac) -> URL? {
        if remote { return screenLink?(mac.name) }
        guard mac.here != true, let host = actionHost(mac) else { return nil }
        return URL(string: "vnc://\(host)")
    }

    /// The Mac Fleet runs on, as menu.py last read it.
    var here: MacsReading.Mac? { reading?.macs.first { $0.here == true } }

    /// The Mac whose own rows the popovers show (the power mode, saver and Lid rows, Away): this Mac, or on the phone,
    /// which is none of them, the daily Mac (docs/plans/fleet-iphone.md, technical call 3).
    var own: MacsReading.Mac? { remote ? reading?.macs.first { $0.role == "daily" } : here }

    /// How long the minute records behind the 7-day and shorter ranges stay fresh: the feeding Mac reads them every 5
    /// minutes, and the feed's load history goes stale at 15 (Contracts).
    static let historyLimit: TimeInterval = 15 * 60
    /// The hourly rows behind the 30- and 90-day ranges come with the whole week's read every 30 minutes, so they go
    /// stale after two of those.
    static let hourlyLimit: TimeInterval = 60 * 60

    /// How old a Mac's history for a range is once past its limit, and why its last read failed. The 30- and 90-day
    /// ranges draw the hourly rows, so their age is `hourlyAt`'s; the shorter ones are `longAt`'s. Nil while fresh,
    /// before any read, and on the Mac, whose popover reads the history as it opens.
    func historyAge(_ key: String, range: TimeRange, now: Date = .now) -> (age: TimeInterval, why: String?)? {
        guard remote else { return nil }
        let hourly = range > .d7
        guard let at = hourly ? hourlyAt[key] : longAt[key] else { return nil }
        let age = max(0, now.timeIntervalSince(at))
        return age < (hourly ? Self.hourlyLimit : Self.historyLimit) ? nil : (age, longProblems[key])
    }

    /// Where `away` moves sessions to: the first other Mac whose hosts.json role is worker.
    var awayTarget: String { awayTargetMac?.name ?? "the worker" }

    private var awayTargetMac: MacsReading.Mac? { reading?.macs.first { $0.here != true && $0.role == "worker" } }

    /// The target doesn't answer, so nothing can move there: the Away and Check in buttons step aside.
    var awayTargetDown: Bool { awayTargetMac.map { !$0.reachable } ?? false }

    /// The power picker: `menu.py act powermode KEY MODE SOURCE`, on that Mac over ssh when it isn't this one.
    func setPowerMode(_ mac: MacsReading.Mac, _ mode: String, source: String) async {
        await act(.powerMode(mac: mac.key, mode: mode, source: source), host: nil, label: "\(mac.name) power \(PowerMode.word(mode))")
    }

    /// The fans picker: `menu.py act HOST fans MODE`.
    func setFans(_ mac: MacsReading.Mac, _ mode: String) async {
        await act(.fans(mac: mac.key, mode: mode), host: actionHost(mac), label: "Fans \(mode)")
    }

    /// A process row's Stop: `menu.py act HOST stop PID START`. A start time that isn't a whole number an Int holds
    /// (the reading is JSON) runs nothing.
    func stop(_ mac: MacsReading.Mac, _ s: MacsReading.Stop) async {
        guard let start = Int(exactly: s.start) else {
            lastAction = "Stop \(s.desc): its start time doesn't read, so nothing ran"
            return
        }
        await act(.stop(mac: mac.key, pid: s.pid, start: start), host: actionHost(mac), label: "Stop \(s.desc)")
    }

    /// The Network section's Test: `menu.py act HOST speedtest`, about 20 seconds of networkQuality on that Mac.
    func speedTest(_ mac: MacsReading.Mac) async {
        await act(.speedTest(mac: mac.key), host: actionHost(mac), label: "\(mac.name) speed test")
    }

    /// A simulator's Shut down: `menu.py act HOST sim-shutdown UDID`.
    func shutDown(_ mac: MacsReading.Mac, _ sim: MacsReading.Sim) async {
        await act(.simShutdown(mac: mac.key, udid: sim.udid), host: actionHost(mac), label: "Shut down \(sim.name)")
    }

    /// One clicked action. Here it runs through `menu.py act`, which logs it; `host` is `actionHost`'s for the Mac it
    /// acts on. Elsewhere the runner answers the line.
    private func act(_ control: Control, host: String?, label: String) async {
        if case .here = controlRunner, remote { return }
        acting = label
        defer { acting = nil }
        let line: String
        switch controlRunner {
        case .here:
            guard let args = Self.actArguments(control, host: host) else { return }
            let out = await Readers.run("/usr/bin/python3", ["-I", Self.menu, "act"] + args, timeout: 95)
            line = out.flatMap { String(data: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "no answer"
        case .elsewhere(let run):
            line = await run(control).line
        }
        lastAction = "\(label): " + line
        await refresh()
    }

    /// What `menu.py act` takes for one of the Macs item's controls: `powermode KEY MODE SOURCE`, which finds the Mac
    /// itself, and the others after `host`. Nil for any other control, or with no host to run it on.
    static func actArguments(_ control: Control, host: String?) -> [String]? {
        switch control {
        case .powerMode(let key, let mode, let source): return ["powermode", key, mode, source]
        case .fans(_, let mode): return host.map { [$0, "fans", mode] }
        case .stop(_, let pid, let start): return host.map { [$0, "stop", "\(pid)", "\(start)"] }
        case .simShutdown(_, let udid): return host.map { [$0, "sim-shutdown", udid] }
        case .speedTest: return host.map { [$0, "speedtest"] }
        default: return nil
        }
    }
}

extension MacsStore {
    /// What the Macs popover reads but its load history, as one value: `state` takes it, `apply` shows it in another
    /// copy of the popover. A stored property in neither this, `History` nor `localOnly` fails a test, so nothing the
    /// popover shows can be left out of it.
    struct State: Codable, Equatable {
        var reading: MacsReading?
        var updatedAt: Date?
        var problem: String?
        var screenFailures: [String: String]
    }

    /// Every Mac's load history for every range, with when each Mac's was last read, when its hourly rows were, and why
    /// its last read failed.
    struct History: Codable, Equatable {
        var long: [String: [Int: [LoadHistory.Bucket]]]
        var cpuAverage: [String: [Int: Double]]
        var coveredDays: [String: Int]
        var longAt: [String: Date]
        var longProblems: [String: String]
        var hourlyAt: [String: Date] = [:]
    }

    /// What reads on this Mac (the timers, the records behind the history, the readers and the alerts), what one
    /// popover picks (`selected`), a press's own progress and answer, which each copy keeps for its own presses, who
    /// runs them (`controlRunner`), and whether this copy is the phone's (`remote`, `screenLink`). `away` is its own
    /// store with its own state.
    static let localOnly: Set<String> = {
        var names: Set<String> = [
            "acting", "lastAction", "selected", "away", "hourly", "records", "fullReadAt", "longReadAt", "screenCheckedAt",
            "running", "fastRunning", "timer", "fastTimer", "alerts", "log", "hosts", "onHereEnergy", "remote", "screenLink",
            "controlRunner",
        ]
        return names
    }()

    var state: State { State(reading: reading, updatedAt: updatedAt, problem: problem, screenFailures: screenFailures) }

    var history: History {
        History(long: long, cpuAverage: cpuAverage, coveredDays: coveredDays, longAt: longAt, longProblems: longProblems, hourlyAt: hourlyAt)
    }

    /// Shows a reading taken elsewhere. It runs nothing.
    func apply(_ s: State) {
        if reading != s.reading { rolling { reading = s.reading } }
        updatedAt = s.updatedAt
        problem = s.problem
        if screenFailures != s.screenFailures { screenFailures = s.screenFailures }
        if selected == nil { selected = reading?.macs.first?.key }
    }

    func apply(_ h: History) {
        guard h != history else { return }
        rolling {
            long = h.long
            cpuAverage = h.cpuAverage
            coveredDays = h.coveredDays
        }
        longAt = h.longAt
        longProblems = h.longProblems
        hourlyAt = h.hourlyAt
    }

    /// Puts back the history last written to the feed, at a restart, unless the first reads finished before this. False
    /// when the Macs' part stayed as it is.
    @discardableResult
    func restore(_ h: History) -> Bool {
        let unread = long.isEmpty && longAt.isEmpty
        var back = unread ? h : history
        apply(back)
        return unread
    }
}

/// One Mac's power mode as menu.py reads it (`pmset -g custom`), and what its picker offers. macOS keeps a
/// mode per source, so the picker shows and sets the source the Mac draws from now.
struct PowerMode: Equatable {
    var battery: String?
    var charger: String?
    var offered: [String]
    var installed: Bool
    var install: String?
    var onBattery: Bool

    /// nil while the Mac hasn't answered or shows no power mode; then the picker and its install line stay hidden.
    static func of(_ mac: MacsReading.Mac) -> PowerMode? {
        guard mac.reachable, let m = mac.powermode else { return nil }
        let onBattery = mac.readings?.power?.on_battery ?? mac.battery.map { !$0.ac } ?? false
        return PowerMode(battery: m.battery, charger: m.charger, offered: mac.power_modes ?? ["low", "auto", "high"],
                         installed: mac.power_tool == true, install: mac.power_install, onBattery: onBattery)
    }

    var source: String { onBattery ? "battery" : "charger" }
    var current: String? { onBattery ? battery : charger }
    /// The other source's mode, worth a mention only when it differs.
    var other: String? {
        let o = onBattery ? charger : battery
        return o == current ? nil : o
    }

    static func word(_ mode: String) -> String {
        switch mode {
        case "low": "Low"
        case "high": "High"
        default: "Automatic"
        }
    }

    /// The line beside the picker: which source it sets, and the other source's mode when that differs.
    var caption: String {
        let now = onBattery ? "on battery" : "on charger"
        guard let o = other else { return now }
        return "\(now) · \(onBattery ? "charger" : "battery") \(Self.word(o))"
    }
}
