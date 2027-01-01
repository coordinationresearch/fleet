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
        /// The mode as read: an older reading gives only `pinned`.
        var picked: String { mode ?? (pinned == true ? "pinned" : "auto") }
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
        struct Check: Codable, Equatable {
            var name: String
            var ok: Bool?
            var detail: String?
            var stops: [String]?
            /// When the prompt a failing "System prompt" names was first seen.
            var since: Double?
            /// What the check's script wants told (Alerts.scriptAlerts): nil when its state couldn't be read.
            var alerts: [Alert]?
            /// The ids of alerts whose state the script couldn't read, "*" for each one `alerts` doesn't hold.
            var unread: [String]?
            /// What the health medic is doing about a failing row (check.py's merge_medic): nil when it says nothing.
            var medic: Medic?
        }
        /// `text` in the medic's words, then the time `at` that ends it ("session by" + 4:30pm). A number, not a clock in
        /// the text: the medic's Mac can be in another time zone. `ws` is the session's ParaDev workspace.
        struct Medic: Codable, Equatable { var since: Double?; var state: String?; var text: String?; var at: Double?; var ws: String? }
        /// One problem a script reports: its id `[a-z0-9-]`, and when it began, which tells a problem that went and came
        /// back while Fleet wasn't reading from one that stood all along.
        struct Alert: Codable, Equatable { var id: String; var title: String; var body: String; var since: Double? }
        var time: Double?
        var checks: [Check]?
        var stops: [String]?
        var repairs: [String]?
        var versions: [String: String?]?
    }

    /// What memguard holds and what it killed in the last day (collect.py's memguard_state); it posts no banner.
    struct Memguard: Codable, Equatable {
        struct Kill: Codable, Equatable { var at: Double; var text: String }
        /// When memguard last wrote its state, every 15 s while it runs.
        var at: Double
        var paused: Int
        var paused_since: Double?
        var kills: [Kill]?

        func stale(now: Double) -> Bool { now - at > 600 }
        /// Kills less than a day old, newest first.
        func recentKills(now: Double) -> [Kill] { (kills ?? []).filter { now - $0.at < 86400 }.sorted { $0.at > $1.at } }
    }


    /// One hosts.json Mac. `name` is its label (Atlas), `color` a named color from hosts.json.
    struct Mac: Codable, Equatable {
        var key: String
        var name: String
        var role: String?
        var color: String?
        var symbol: String?
        var here: Bool?
        /// The worker marked "ui" in hosts.json, where away sends Fleet and Planner sessions and UI work runs. Nil
        /// from an older menu.py.
        var ui: Bool?
        /// A worker away and Check-in may move sessions to (menu.py's hostload.takes_sessions, and only the ui one
        /// while the spread is off). Nil from an older menu.py.
        var away: Bool?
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
        var memguard: Memguard?
        /// Builds on this Mac (hostload's builds_state): how many wait, how many more would start, and why none would.
        /// Nil from a mac-load copy before 2026-12-19, or when its read failed: the item shows it as unknown.
        var builds: Builds?
        /// True for a Mac read by the collector inside the public app (MacsCollector), with no clone behind it: it has no
        /// heavy, no load records and no other Macs, and the item says so where each would be.
        var alone: Bool?

        /// Whether it's a rented Mac; the public build has none.
        var isRented: Bool {
            return false
        }

        var reachable: Bool { status != "unreachable" && per_core != nil }
        /// The top number's level: the entry's, or hostload's busy (2) and overloaded (4) marks.
        var loadLevel: Int { load_level ?? per_core.map { MacsReading.level($0, 2, 4) } ?? 0 }
        /// Builds waiting there, or nil when unknown.
        var waiting: Int? { reachable ? builds?.waiting : nil }
        /// Memory in use from its own reading: app, wired and compressed over the RAM, as Activity Monitor's Memory Used.
        var memUsed: Double? {
            guard let m = readings?.memory, let t = m.total, t > 0, m.app != nil || m.wired != nil || m.compressed != nil else { return nil }
            return min(100, ((m.app ?? 0) + (m.wired ?? 0) + (m.compressed ?? 0)) / t * 100)
        }
        /// The bottom number's level: amber under 16 GB free, red under 8.
        var freeLevel: Int { free_level ?? free_gb.map(MacsReading.freeLevel) ?? 0 }
    }

    /// hostload's builds_state for one Mac. `full` names, in heavy's order, each reason it starts no more builds.
    struct Builds: Codable, Equatable {
        var waiting: Int?
        var room: Int?
        var full: [String]?

        /// The list's words for it: "room for 2", "full on load, hot", or "room unknown" when nothing says.
        var words: String {
            let full = full ?? []
            if full.isEmpty { return room.map { "room for \($0)" } ?? "room unknown" }
            let main = ["load": "load", "memory": "memory", "jobs": "slots"].compactMap { k, v in full.contains(k) ? (k, v) : nil }
                .sorted { full.firstIndex(of: $0.0)! < full.firstIndex(of: $1.0)! }.map(\.1)
            let more = full.compactMap { Self.others[$0] }
            return ([main.isEmpty ? "full" : "full on " + main.joined(separator: " and ")] + more).joined(separator: ", ")
        }

        private static let others = ["heat": "hot", "adapter": "over adapter", "battery": "on battery", "saver": "battery saver",
                                     "held": "held for UI", "health": "health check"]

        /// The row's icons for it: one grey icon per reason it's full, else a green plus with its room; the row's hover
        /// has the words.
        var icons: [StatusIcon] {
            let full = full ?? []
            if full.isEmpty {
                return [room.map { StatusIcon(symbol: "plus.circle", count: "\($0)") }
                    ?? StatusIcon(symbol: "questionmark.circle")]
            }
            let known = full.compactMap { Self.symbols[$0].map { StatusIcon(symbol: $0) } }
            return known.isEmpty ? [StatusIcon(symbol: "nosign")] : known
        }

        static let symbols = ["load": "gauge.with.dots.needle.67percent", "memory": "memorychip", "jobs": "square.stack.3d.up",
                              "heat": "thermometer.high", "adapter": "powerplug", "battery": "battery.25percent", "saver": "leaf",
                              "held": "hand.raised", "health": "stethoscope"]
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

    /// A Mac's CPU and memory in use now, 0 to 100: its own reading, else the newest point of its history while that
    /// point is under 2 minutes old (a single-Mac refresh doesn't add one). Nil when it doesn't answer or neither has a
    /// fresh number, so an old point never reads as now.
    func usage(_ m: Mac, now: Date = .now) -> (cpu: Double?, mem: Double?) {
        guard m.reachable else { return (nil, nil) }
        let point = histories?[m.key]?.last.flatMap { p -> [Double?]? in
            guard let t = p.first ?? nil, now.timeIntervalSince1970 - t < 120 else { return nil }
            return p
        }
        func at(_ i: Int) -> Double? { point.flatMap { $0.indices.contains(i) ? $0[i] : nil } }
        return (m.readings?.cpu?.usage ?? at(1), m.memUsed ?? at(3))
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
    private(set) var reading: MacsReading? {
        didSet {
            if !powerPress.isEmpty { settlePowerPresses() }
            if !fanPress.isEmpty { settleFanPresses() }
        }
    }
    private(set) var updatedAt: Date?
    private(set) var problem: String?
    private(set) var acting: String?
    private(set) var lastAction: String?
    /// The power picker's presses shown before the Mac answers, by Mac key and power source (`pressKey`).
    private(set) var powerPress: [String: Pressed<String>] = [:]
    /// The fan picker's presses shown before the Mac answers, by Mac key.
    private(set) var fanPress: [String: Pressed<String>] = [:]
    /// The Mac open in the popover, by key. Picking one, even the same one, puts All Macs, the land servers and a rented
    /// Mac away.
    var selected: String? {
        didSet {
        }
    }
    /// Each Mac's averaged load for every range, from mac-load's minute records and hourly rollup, keyed by
    /// Mac and then by the range's minutes.
    private(set) var long: [String: [Int: [LoadHistory.Bucket]]] = [:]
    /// When each Mac was last read fresh, in epoch seconds; the phone's copy comes with State.
    @ObservationIgnored private(set) var liveAt: [String: Double] = [:]
    /// When each Mac's entry in `reading` was last replaced, in epoch seconds: every Mac on a full read, one on a read
    /// of the open Mac. Unlike `updatedAt`, a read of another Mac doesn't move it.
    @ObservationIgnored private(set) var readAt: [String: Double] = [:]

    /// Whether the popover shows this Mac's sections: it's selected, and nothing else is picked over it.
    func shows(_ key: String) -> Bool {
        return selected == key
    }

    /// When this Mac's entry was last replaced, or `updatedAt` before any read said.
    func entryReadAt(_ key: String) -> Date? { readAt[key].map(Date.init(timeIntervalSince1970:)) ?? updatedAt }
    /// Each Mac's last 10 minutes of Fleet's own readings, 10 seconds apart and 2 for the open Mac, and their buckets.
    /// Every copy keeps its own, the phone's from the readings it's shown.
    @ObservationIgnored private var liveRecords: [String: [LoadHistory.Record]] = [:]
    private(set) var liveBuckets: [String: [LoadHistory.Bucket]] = [:]
    private(set) var liveMinutes: [String: [LoadHistory.Bucket]] = [:]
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
    /// Each Mac's last 7 days of records, oldest first: read whole once, topped up every minute.
    @ObservationIgnored private var records: [String: [LoadHistory.Record]] = [:]
    @ObservationIgnored private var fullReadAt: [String: Date] = [:]
    @ObservationIgnored private var longReadAt: [String: Date] = [:]
    /// Macs whose records are being read now, and when one whose read failed is tried again.
    @ObservationIgnored private var longReading: Set<String> = []
    @ObservationIgnored private var longRetryAt: [String: Date] = [:]
    /// Macs whose screen helper check failed, with the reason, by key (ScreenCheck).
    private(set) var screenFailures: [String: String] = [:]
    private var running = false
    private var fastRunning = false
    private var timer: Timer?
    private var fastTimer: Timer?
    @ObservationIgnored private lazy var alerts = Alerts()
    /// Every Mac's full reading once a minute, forever, in the archive's fleet-history/macs/. Made at its first reading,
    /// for the same reason as the other archive log.
    @ObservationIgnored private lazy var log: ReadingLog? = Archive.records ? ReadingLog(Archive.macs, dropping: ["histories", "quiet"]) : nil
    @ObservationIgnored private lazy var hosts: [Host] = Host.near(menu: Self.menu)
    /// An `alone` Mac's last good reading and when it was read, for the reads that miss after it.
    @ObservationIgnored private var aloneGood: (reading: MacsReading, at: Date)?
    /// Shows readings taken elsewhere, as the phone does (FleetFeed): it reads and runs nothing, and none of the Macs
    /// is this one.
    private(set) var remote = false
    /// On the phone, the Screen button's link to a Mac by its label (the phone's screen app on that Mac), or nil
    /// while that app doesn't take links. It stands in for Screen Sharing's address.
    @ObservationIgnored var screenLink: (@MainActor (String) -> URL?)?
    /// Opens a Mac's screen address; a test records it instead.
    @ObservationIgnored var openShare: @MainActor (URL) -> Void = { Platform.open($0) }
    /// Called with this Mac's Energy tab groups after each full read, for the battery log.
    @ObservationIgnored var onHereEnergy: (([(label: String, watts: Double)]) -> Void)?
    /// Who runs the power, fans, Stop and Shut down presses: this Mac through `menu.py act`, or another runner.
    @ObservationIgnored var controlRunner: ControlRunner = .here

    static let installedMenu = Readers.macLoadInstalled.appendingPathComponent("menu.py").path
    static var menu: String { menuOverride ?? installedMenu }
    nonisolated static var menuOverride: String? {
        let env = ProcessInfo.processInfo.environment["FLEET_MACS_MENU"] ?? ""
        return env.isEmpty ? nil : (env as NSString).expandingTildeInPath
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
            missed("Needs Xcode's command line tools. In Terminal: xcode-select --install")
            return
        }
        guard let collector = MacsCollector.current() else {
            missed("Not set up on this Mac yet: run macload/install.sh")
            return
        }
        guard let data = await collector.run(["json"], timeout: 20) else {
            missed(collector.alone ? "Couldn't read this Mac" : "Couldn't run menu.py")
            return
        }
        do {
            let r = try JSONDecoder().decode(MacsReading.self, from: data).hereFirst()
            if let mac = r.macs.first(where: { $0.alone == true }), !mac.reachable {
                missed("Couldn't read this Mac" + (mac.error.map { ": \($0)" } ?? ""))
                return
            }
            show(r)
            log?.add(data)
            if let groups = r.macs.first(where: { $0.here == true })?.energy_groups {
                onHereEnergy?(groups.map { ($0.label, $0.watts) })
            }
            for (mac, name) in MacsReading.alertNames(r) {
                alerts.memory(mac, name: name)
                alerts.disk(mac, name: name, now: Date().timeIntervalSince1970)
                alerts.health(mac, name: name, now: Date().timeIntervalSince1970)
            }
        } catch {
            missed("menu.py printed something unexpected")
        }
    }

    /// Shows a full reading. One from the other collector than the last (someone set up the clone while Fleet ran) brings
    /// other keys, so the pick and the hosts start over.
    func show(_ r: MacsReading, at now: Date = .now) {
        let alone = r.macs.contains { $0.alone == true }
        if alone != (aloneGood != nil), reading != nil {
            if r.mac(selected ?? "") == nil { selected = nil }
            hosts = Host.near(menu: Self.menu)
        }
        aloneGood = alone ? (r, now) : nil
        rolling { reading = r }
        updatedAt = now
        noteRead(r.macs, at: now)
        noteLive(r.macs, at: now)
        problem = nil
        selectFirst()
    }

    /// A read that gave nothing. The last reading stays as it was, and an `alone` Mac's ages with it (`missed(at:)`):
    /// menu.py does that itself for the Macs it reads.
    func missed(_ why: String, now: Date = .now) {
        problem = why
        guard let good = aloneGood else { return }
        rolling { reading = good.reading.missed(at: good.at, why: why, now: now) }
    }

    /// The popover opens on All Macs, whatever it showed last, and samples the Mac it shows every 2 seconds while it's
    /// open. The public build has no All Macs and opens on this Mac.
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
        guard let data = await MacsCollector.current()?.run(["json", "--only", key], timeout: 12),
              let only = try? JSONDecoder().decode(MacsReading.self, from: data) else { return }
        showOne(only)
    }

    /// Puts one Mac's fast reading into the last full one.
    func showOne(_ only: MacsReading, at now: Date = .now) {
        guard let r = reading else { return }
        if let mac = only.macs.first(where: { $0.alone == true }) {
            // The full read every 10 seconds says when an `alone` Mac's readings miss.
            guard mac.reachable else { return }
            aloneGood = (r.merging(only), now)
            problem = nil  // it was about this Mac, the only one there is
        }
        rolling { reading = r.merging(only) }
        updatedAt = now
        noteRead(only.macs, at: now)
        noteLive(only.macs, at: now)
    }

    /// Notes when each of these Macs' entries was replaced.
    func noteRead(_ macs: [MacsReading.Mac], at now: Date) {
        for mac in macs { readAt[mac.key] = now.timeIntervalSince1970 }
    }

    /// Keeps each Mac's reading for the 10-minute range. A time already kept adds nothing.
    func noteLive(_ macs: [MacsReading.Mac], at now: Date) {
        let t = now.timeIntervalSince1970
        for mac in macs {
            let kept = liveRecords[mac.key] ?? [], last = kept.last?.ts
            guard last.map({ $0 < t }) ?? true, let record = LoadHistory.Record(mac, at: t, after: last) else { continue }
            let rows = kept.filter { $0.ts > t - TimeRange.m10.seconds } + [record]
            liveRecords[mac.key] = rows
            liveAt[mac.key] = t
            liveBuckets[mac.key] = LoadHistory.buckets(rows, size: LoadHistory.bucketSize(.m10))
            liveMinutes[mac.key] = LoadHistory.buckets(rows, size: LoadHistory.bucketSize(.h2))
        }
    }

    /// A Mac's history over a range, for its charts; nil before any read.
    func buckets(_ key: String, _ range: TimeRange) -> [LoadHistory.Bucket]? {
        guard range == .m10, let live = liveBuckets[key] else { return long[key]?[range.minutes] }
        return LoadHistory.filled(live, from: long[key]?[range.minutes] ?? [])
    }

    /// A Mac's last two hours for its row: the minute records, which can be 10 minutes old for a Mac that isn't open, then Fleet's
    /// own readings since, by the minute.
    func twoHours(_ key: String) -> [LoadHistory.Bucket] {
        let minutes = long[key]?[TimeRange.h2.minutes] ?? [], last = minutes.last?.t ?? .distantPast
        return minutes + (liveMinutes[key] ?? []).filter { $0.t > last }
    }

    /// A Mac's average CPU busy percent over a range; nil before any read, and with no reading in the last 10 minutes.
    func cpuBusy(_ key: String, _ range: TimeRange, now: Date = .now) -> Double? {
        guard range == .m10 else { return cpuAverage[key]?[range.minutes] }
        let vs = (buckets(key, range) ?? []).filter { $0.t >= now.addingTimeInterval(-range.seconds) }
            .compactMap { b in b.cpu.map { (t: b.t.timeIntervalSince1970, v: $0) } }
        return TimeRange.timeMean(vs, end: now.timeIntervalSince1970)
    }

    /// Reads a Mac's mac-load records, at most once a minute and one read of a Mac at a time: the whole week first, then
    /// what came since the last record, appended. This Mac's come from its day files, another Mac's through ssh, after
    /// the UI worker's ready-made buckets (`copyHistories`), which draw while the week is on its way and stay when it
    /// doesn't come. Every range's graph and average come from the one week. The hourly rows are read every 30 minutes;
    /// when they don't come, the last ones stay with their own time, the Mac's problem says so, and the next read asks
    /// again.
    ///
    /// `copy` is off in a test that has no worker to ask.
    func readLong(_ mac: MacsReading.Mac, now: Date = .now, copy: Bool = true,
                  minuteRows: @Sendable (_ ssh: String, _ hours: Double) async -> [LoadHistory.Record]? = LoadHistory.remote,
                  hourlyRows: @Sendable (_ ssh: String?, _ hours: Double) async -> [LoadHistory.Record]? = LoadHistory.hourly) async {
        let key = mac.key
        // An `alone` Mac has no sampler, so there are no records to read.
        guard !remote, mac.alone != true, !longReading.contains(key), longRetryAt[key].map({ now >= $0 }) ?? true,
              longReadAt[key].map({ now.timeIntervalSince($0) >= 55 }) ?? true else { return }
        longReading.insert(key)
        defer { longReading.remove(key) }
        longReadAt[key] = now
        let full = records[key] == nil || (fullReadAt[key].map { now.timeIntervalSince($0) >= 1800 } ?? true)
        let kept = records[key] ?? []
        // Reaches back past the last record, 2 hours every half hour, for one written late.
        let hours = kept.last.map { min(TimeRange.d7.hours, max(0, now.timeIntervalSince1970 - $0.ts) / 3600 + (full ? 2 : 0.25)) }
            ?? TimeRange.d7.hours
        let fresh: [LoadHistory.Record]?
        if mac.here == true {
            fresh = await Task.detached(priority: .utility) { LoadHistory.local(hours: hours, now: now) }.value
        } else if let host = actionHost(mac) {
            fresh = await minuteRows(host, hours)
        } else {
            fresh = nil
        }
        guard let fresh else {
            longReadAt[key] = nil
            longProblems[key] = "Couldn't read \(mac.name)'s load records"
            return
        }
        longRetryAt[key] = nil
        var newHourly: [LoadHistory.Record]?
        if full {
            let ssh = mac.here == true ? nil : actionHost(mac)
            if mac.here == true || ssh != nil { newHourly = await hourlyRows(ssh, TimeRange.d90.hours) }
            // With a copy's ranges drawn, the rows are asked for again after 10 minutes, not every minute.
            let copied = hourly[key] == nil && hourlyAt[key].map { now.timeIntervalSince($0) < Self.hourlyLimit } ?? false
            fullReadAt[key] = newHourly != nil ? now : copied ? now.addingTimeInterval(600 - 1800) : nil
        }
        let since = now.timeIntervalSince1970 - TimeRange.d7.seconds
        let all = Dictionary((kept + fresh).map { ($0.ts, $0) }, uniquingKeysWith: { _, new in new }).values
            .filter { $0.ts >= since }.sorted { $0.ts < $1.ts }
        records[key] = all
        let rollup = newHourly ?? hourly[key]
        let summary = await Task.detached(priority: .utility) { LoadHistory.summary(all, hourly: rollup ?? [], now: now) }.value
        rolling {
            // A copy can have come during the waits above, so what's newest is asked here. `hourly`, the ranges past 7
            // days, coveredDays and hourlyAt change together: rows held mean those ranges were built from them, and
            // without any the ranges stay as they were, a copy's or none.
            let newest = now >= hourlyAt[key] ?? .distantPast
            if let newHourly, newest {
                hourly[key] = newHourly
                hourlyAt[key] = now
            }
            let built = newHourly != nil ? newest : hourly[key] != nil
            let minutes = now >= longAt[key] ?? .distantPast
            long[key] = Self.ranges(minutes ? summary.buckets : long[key] ?? [:], past: built ? summary.buckets : long[key])
            cpuAverage[key] = Self.ranges(minutes ? summary.cpu : cpuAverage[key] ?? [:], past: built ? summary.cpu : cpuAverage[key])
            if built { coveredDays[key] = rollup?.first.map { Int(now.timeIntervalSince1970 - $0.ts) / 86400 } }
            guard minutes else { return }
            longAt[key] = now
            let why = "Couldn't read \(mac.name)'s hourly load records"
            longProblems[key] = (full ? newHourly == nil : longProblems[key] == why) ? why : nil
        }
    }

    /// The ranges up to 7 days, which the minute records fill, from one read, and those past it, the hourly rows', from
    /// another.
    private static func ranges<V>(_ minutes: [Int: V], past: [Int: V]?) -> [Int: V] {
        minutes.filter { $0.key <= TimeRange.d7.minutes }.merging((past ?? [:]).filter { $0.key > TimeRange.d7.minutes }) { a, _ in a }
    }


    /// The host argument `menu.py act` takes: "local" for this Mac, else its ssh alias, from the entry or,
    /// from a menu.py older than the entry's `ssh`, the hosts.json beside it.
    func actionHost(_ mac: MacsReading.Mac) -> String? {
        mac.here == true ? "local" : mac.ssh ?? hosts.first { $0.key == mac.key }?.ssh
    }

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
    /// before any read, on the Mac while its reads work, since its popover reads the history as it opens, and for 10 minutes, which each copy
    /// draws from the readings it's shown: when those stop, the line does.
    func historyAge(_ key: String, range: TimeRange, now: Date = .now) -> (age: TimeInterval, why: String?)? {
        guard remote || longProblems[key] != nil, range > .m10 else { return nil }
        let hourly = range > .d7
        guard let at = hourly ? hourlyAt[key] : longAt[key] else { return nil }
        let age = max(0, now.timeIntervalSince(at))
        return age < (hourly ? Self.hourlyLimit : Self.historyLimit) ? nil : (age, longProblems[key])
    }

    /// Where `away` moves sessions to, by name: "Atlas and Forge" while it spreads them.
    var awayTarget: String { Self.joined(awayTargetMacs.map(\.name)) ?? "the worker" }

    /// The worker marked "ui", where Out sends builds and away sends Fleet and Planner sessions.
    var uiWorker: String { uiWorkerMac?.name ?? "the worker" }

    private var uiWorkerMac: MacsReading.Mac? {
        let workers = reading?.macs.filter { $0.here != true && $0.role == "worker" } ?? []
        return workers.first { $0.ui == true } ?? workers.first
    }

    /// The workers away may move sessions to: the ones menu.py marks "away", else (an older menu.py) the ui one.
    private var awayTargetMacs: [MacsReading.Mac] {
        let others = reading?.macs.filter { $0.here != true } ?? []
        guard others.contains(where: { $0.away != nil }) else { return uiWorkerMac.map { [$0] } ?? [] }
        return others.filter { $0.away == true }
    }

    /// No target answers, so nothing can move: the Away and Check in buttons step aside. One down still leaves
    /// the other, and away says which took nothing.
    var awayTargetDown: Bool {
        let targets = awayTargetMacs
        // A reading that marks no worker "away" names nowhere to move to (land review).
        if targets.isEmpty { return reading?.macs.contains { $0.here != true && $0.away != nil } ?? false }
        return targets.allSatisfy { !$0.reachable }
    }

    /// "A", "A and B", "A, B and C", or nil for none.
    static func joined(_ names: [String]) -> String? {
        switch names.count {
        case 0: nil
        case 1: names[0]
        default: names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        }
    }

    /// The power picker: `menu.py act powermode KEY MODE SOURCE`, on that Mac over ssh when it isn't this one.
    /// The picker shows `mode` at once, and keeps it after the press ran until the Mac reads it or `Pressed.holdFor`
    /// passes; a press that didn't run shows the Mac's reading again. True when it ran, or may have.
    @discardableResult
    func setPowerMode(_ mac: MacsReading.Mac, _ mode: String, source: String) async -> Bool {
        let id = expectPower(mac, mode, source: source)
        let outcome = await act(.powerMode(mac: mac.key, mode: mode, source: source), host: nil, label: "\(mac.name) power \(PowerMode.word(mode))")
        let ran = Self.mayHaveRun(outcome)
        settlePress(\.powerPress, Self.pressKey(mac.key, source), id, ran: ran)
        return ran
    }

    private static func mayHaveRun(_ outcome: ControlOutcome?) -> Bool { outcome.map { $0.kind != .refused } ?? false }

    private func expectPower(_ mac: MacsReading.Mac, _ mode: String, source: String) -> UUID {
        let key = Self.pressKey(mac.key, source)
        let p = Pressed.replacing(powerPress[key], with: mode,
                                  from: PowerMode.of(mac).map { source == "battery" ? $0.battery : $0.charger } ?? nil)
        powerPress[key] = p
        return p.id
    }

    private func expectFans(_ mac: MacsReading.Mac, _ mode: String) -> UUID {
        let p = Pressed.replacing(fanPress[mac.key], with: mode, from: mac.fans?.picked)
        fanPress[mac.key] = p
        return p.id
    }

    /// The press `id` ended: one that ran holds until the Mac reads it or `Pressed.holdFor` passes; one that didn't
    /// shows the Mac's reading again. A newer press on the same control is left alone.
    private func settlePress(_ presses: ReferenceWritableKeyPath<MacsStore, [String: Pressed<String>]>, _ key: String, _ id: UUID, ran: Bool) {
        guard self[keyPath: presses][key]?.id == id else { return }
        guard ran else { self[keyPath: presses][key] = nil; return }
        self[keyPath: presses][key]?.until = .now.addingTimeInterval(Pressed<String>.holdFor)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Pressed<String>.holdFor + 0.5))
            if let self, self[keyPath: presses][key]?.id == id { self[keyPath: presses][key] = nil }
        }
    }

    /// Go out or End out, run by `press` (BatteryStore's, true when it ran), with what saver sets along with Out shown
    /// on this Mac's pickers at once: Low power and automatic fans going out, High and follow load coming back.
    func withOut(_ out: Bool, _ press: () async -> Bool) async {
        await expecting(low: out, fans: out ? "auto" : "follow", press)
    }

    /// The Out banner's Low power or Full power, run by `press`, with both sources' power mode shown at once.
    func withLowPower(_ low: Bool, _ press: () async -> Bool) async { await expecting(low: low, fans: nil, press) }

    private func expecting(low: Bool, fans mode: String?, _ press: () async -> Bool) async {
        guard let mac = own else { _ = await press(); return }
        var power: [(key: String, id: UUID)] = []
        if PowerMode.of(mac)?.installed == true {
            power = ["battery", "charger"].map { (Self.pressKey(mac.key, $0), expectPower(mac, low ? "low" : "high", source: $0)) }
        }
        let fans = mac.fans?.installed == true ? mode.map { expectFans(mac, $0) } : nil
        let ran = await press()
        for p in power { settlePress(\.powerPress, p.key, p.id, ran: ran) }
        if let fans { settlePress(\.fanPress, mac.key, fans, ran: ran) }
        await refresh()
    }

    /// The power mode the picker shows for a Mac: the one he picked for its current source while the Mac still reads
    /// the one before it.
    func shownPower(_ key: String, _ power: PowerMode, now: Date = .now) -> String? {
        powerPress[Self.pressKey(key, power.source)].map { $0.shown(power.current, now: now) } ?? power.current
    }

    /// A press changes one Mac's power mode on one source, battery or charger.
    static func pressKey(_ mac: String, _ source: String) -> String { mac + "\u{1}" + source }

    /// Ends each power press whose Mac now reads something other than the mode from before it, so a later change made
    /// elsewhere shows at once.
    private func settlePowerPresses(now: Date = .now) {
        for (key, p) in powerPress {
            let parts = key.split(separator: "\u{1}", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 2, let mac = reading?.macs.first(where: { $0.key == parts[0] }) else { continue }
            let read = PowerMode.of(mac).map { parts[1] == "battery" ? $0.battery : $0.charger } ?? nil
            if !p.setsAside(read, now: now) { powerPress[key] = nil }
        }
    }

    /// The fans picker: `menu.py act HOST fans MODE`, shown at once as `setPowerMode` is.
    func setFans(_ mac: MacsReading.Mac, _ mode: String) async {
        let id = expectFans(mac, mode)
        let outcome = await act(.fans(mac: mac.key, mode: mode), host: actionHost(mac), label: "Fans \(mode)")
        settlePress(\.fanPress, mac.key, id, ran: Self.mayHaveRun(outcome))
    }

    /// The fan mode the picker shows for a Mac: the one he picked while the Mac still reads the one before it.
    func shownFans(_ mac: MacsReading.Mac, now: Date = .now) -> String? {
        let read = mac.fans?.picked
        return fanPress[mac.key].map { $0.shown(read, now: now) } ?? read
    }

    /// Ends each fan press whose Mac now reads something other than the mode from before it.
    private func settleFanPresses(now: Date = .now) {
        for (key, p) in fanPress {
            guard let mac = reading?.macs.first(where: { $0.key == key }) else { continue }
            if !p.setsAside(mac.fans?.picked, now: now) { fanPress[key] = nil }
        }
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
    @discardableResult
    private func act(_ control: Control, host: String?, label: String) async -> ControlOutcome? {
        if case .here = controlRunner, remote { return nil }
        acting = label
        defer { acting = nil }
        let outcome: ControlOutcome
        switch controlRunner {
        case .here:
            guard let args = Self.actArguments(control, host: host) else { return nil }
            outcome = .ran(await Self.actLine(args))
        case .elsewhere(let run):
            outcome = await run(control)
        }
        lastAction = "\(label): " + outcome.line
        await refresh()
        return outcome
    }

    private static func actLine(_ args: [String]) async -> String {
        let out = await MacsCollector.current()?.run(["act"] + args, timeout: 95)
        return out.flatMap { String(data: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "no answer"
    }


    /// The outcome line `--outcome` ends with, from menu.py or saver.py. Anything else may have run.
    static func outcome(_ text: String) -> ControlOutcome {
        let last = text.split(separator: "\n").last.map(String.init) ?? ""
        guard let json = try? JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any],
              let line = json["line"] as? String else { return .unsure(text.isEmpty ? "no answer" : text) }
        switch json["outcome"] as? String {
        case "ran": return .ran(line)
        case "refused": return .refused(line)
        default: return .unsure(line)
        }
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
        /// When each Mac was last read fresh, in epoch seconds: the phone adds a Mac's reading to its 10m range only
        /// when this moves, since `updatedAt` also moves with every read of the open Mac alone.
        var liveAt: [String: Double]? = nil
        /// When each Mac's entry was last replaced (`MacsStore.readAt`), so another copy ages it the same way.
        var readAt: [String: Double]? = nil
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

    /// What reads on this Mac (the timers, the records behind the history, the readers, the alerts and the presence
    /// they read, `ownerPlace`), the last 10
    /// minutes, which each copy keeps from the readings it's shown, what one
    /// popover picks (`selected`), a press's own progress and answer, which each copy keeps for its own presses, who
    /// runs them (`controlRunner`), and whether this copy is the phone's (`remote`, `screenLink`). `away` is its own
    /// store with its own state.
    static let localOnly: Set<String> = {
        var names: Set<String> = [
            "acting", "lastAction", "powerPress", "fanPress", "selected", "away", "hourly", "records", "liveRecords", "liveBuckets", "liveMinutes", "fullReadAt", "longReadAt", "longReading", "longRetryAt", "screenCheckedAt",
            "running", "fastRunning", "timer", "fastTimer", "alerts", "log", "hosts", "aloneGood", "onHereEnergy", "remote", "screenLink", "openShare",
            "controlRunner",
        ]
        return names
    }()

    var state: State {
        State(reading: reading, updatedAt: updatedAt, problem: problem, screenFailures: screenFailures, liveAt: liveAt, readAt: readAt)
    }

    var history: History {
        History(long: long, cpuAverage: cpuAverage, coveredDays: coveredDays, longAt: longAt, longProblems: longProblems, hourlyAt: hourlyAt)
    }

    /// Shows a reading taken elsewhere. It runs nothing.
    func apply(_ s: State) {
        let before = reading?.macs ?? []
        if reading != s.reading { rolling { reading = s.reading } }
        updatedAt = s.updatedAt
        // A copy from before readAt: each Mac at the copy's own read time.
        readAt = s.readAt ?? Dictionary((s.reading?.macs ?? []).compactMap { m in
            s.updatedAt.map { (m.key, $0.timeIntervalSince1970) }
        }, uniquingKeysWith: { a, _ in a })
        if let r = s.reading {
            for mac in r.macs {
                // Each Mac at its own read time; a copy from before liveAt, only when its reading changed.
                if let at = s.liveAt?[mac.key] {
                    noteLive([mac], at: Date(timeIntervalSince1970: at))
                } else if s.liveAt == nil, let at = s.updatedAt, !before.contains(mac) {
                    noteLive([mac], at: at)
                }
            }
        }
        problem = s.problem
        if screenFailures != s.screenFailures { screenFailures = s.screenFailures }
        selectFirst()
    }

    /// Gives the first reading's first Mac to `selected`, and leaves All Macs picked when it is.
    private func selectFirst() {
        guard selected == nil, let first = reading?.macs.first?.key else { return }
        selected = first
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

    /// The line beside the picker: which source it sets, and the other source's mode when that differs. Empty on a
    /// Mac with no battery (a Mac Studio's pmset has only "AC Power"), where there's no other source to name.
    var caption: String {
        guard battery != nil || onBattery else { return "" }
        let now = onBattery ? "on battery" : "on charger"
        guard let o = other else { return now }
        return "\(now) · \(onBattery ? "charger" : "battery") \(Self.word(o))"
    }
}
