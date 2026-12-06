import Foundation
import UserNotifications

/// Notifications for the two things worth interrupting for: every Claude
/// account full within 12 hours at the last 24 hours' rate, and Devin past
/// 80% of its week. Each fires once until it clears.
@MainActor
final class Alerts: NSObject, UNUserNotificationCenterDelegate {
    private let defaults = UserDefaults.standard
    private var asked = false

    override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().setNotificationCategories(Self.categories)
    }

    // MARK: Low Power on the 30-minute battery notification

    nonisolated static let lowPowerCategory = "battery.low-power"
    nonisolated static let lowPowerAction = "LOW_POWER"
    nonisolated static let powerTool = "/usr/local/sbin/fleet-powermode"
    /// Its sudoers rule: the helper alone, from an install cut short, can't run without a password.
    nonisolated static let powerRule = "/etc/sudoers.d/fleet-powermode"
    /// Low for the battery source on this Mac, through menu.py, which logs it like the pickers' changes.
    nonisolated static let lowPowerArgs = ["act", "local", "powermode", "low", "battery"]

    nonisolated static var categories: Set<UNNotificationCategory> {
        [UNNotificationCategory(identifier: lowPowerCategory,
                                actions: [UNNotificationAction(identifier: lowPowerAction, title: "Low Power", options: [])],
                                intentIdentifiers: []),
         // Foreground, so Fleet comes forward and opens the Macs popover, where the move's lines show.
         UNNotificationCategory(identifier: checkInCategory,
                                actions: [UNNotificationAction(identifier: checkInAction, title: "Switch to check-in", options: [.foreground])],
                                intentIdentifiers: [])]
    }

    // MARK: Switch to check-in on the wake nudge (battery saver plan, slice 9)

    nonisolated static let checkInCategory = "saver.check-in"
    nonisolated static let checkInAction = "CHECK_IN"
    /// One id, so a later wake's nudge replaces an earlier one in Notification Center instead of piling up.
    nonisolated static let wakeNudgeID = "saver.wake-nudge"
    /// What Switch to check-in does: the app delegate runs `saver check-in` and shows it in the Macs popover.
    static var onCheckIn: (() -> Void)?


    // MARK: Out ended on a real charger

    nonisolated static let outEndedKey = "saver.outEndedSeen"

    /// Out ended by itself after 5 minutes on a real charger (saver.py's auto_end_tick): one notification per end,
    /// and none for an end more than 15 minutes old, such as one from before Fleet started.
    func outEnded(_ at: String, now: Date = .now) {
        guard defaults.string(forKey: Self.outEndedKey) != at else { return }
        defaults.set(at, forKey: Self.outEndedKey)
        guard let t = Self.localTime(at), now.timeIntervalSince(t) < 15 * 60 else { return }
        post("Out mode ended", "You're on a real charger, so Low Power Mode is off again.", id: "saver.out-ended")
    }

    nonisolated static func localTime(_ text: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f.date(from: text)
    }

    /// The 30-minute mark carries the Low Power button, when fleet-powermode is installed to act on it.
    nonisolated static func batteryCategory(mark: Int, installed: Bool) -> String? {
        mark == 30 && installed ? lowPowerCategory : nil
    }

    /// Runs only when the user taps Low Power or Switch to check-in; nothing switches a mode on its own.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        switch response.actionIdentifier {
        case Self.lowPowerAction: await Self.lowPower()
        case Self.checkInAction: await MainActor.run { Self.onCheckIn?() }
        default: break
        }
    }

    static func lowPower() async {
        let out = await Readers.run("/usr/bin/python3", ["-I", MacsStore.menu] + lowPowerArgs, timeout: 60)
        let text = out.flatMap { String(data: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "no answer"
        if !text.hasPrefix("power mode low") { deliver("Low Power didn't switch on", text, category: nil) }
    }

    /// Show the banner even while the popover has the app active.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func check(fleet: Fleet, rates: [Double], devin: Sub?, claude: [Sub], now: Date) {
        // Once per expiry: re-arms when the account reads again.
        for sub in claude {
            let key = "alert.login." + sub.name
            if sub.needsLogin, !defaults.bool(forKey: key) {
                defaults.set(true, forKey: key)
                post("\(sub.label)'s Claude login expired", "Fleet can't read it until it's logged in again. Open Fleet and click Log in on its row.")
            } else if !sub.needsLogin {
                defaults.removeObject(forKey: key)
            }
        }
        for sub in claude {
            for mac in sub.loginExpiredOn {
                let key = "alert.login." + sub.name + "." + mac
                if !defaults.bool(forKey: key) {
                    defaults.set(true, forKey: key)
                    post("\(sub.label)'s Claude login expired on \(mac)", "Sessions there can't use it. On \(mac), log in with Claude Code, then run cswap add.")
                }
            }
            for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("alert.login." + sub.name + ".") {
                if !sub.loginExpiredOn.contains(String(key.dropFirst(("alert.login." + sub.name + ".").count))) { defaults.removeObject(forKey: key) }
            }
        }
        guard !fleet.subs.isEmpty else { return }
        let runway = Runway.project(subs: fleet.subs, rates: rates, extraSubs: 0, now: now)
        let dryIn = runway.dryHours.first
        // Buying takes days to pay off, since a new sub starts capped: say so as soon as the pace calls for it.
        let buy = runway.dryHours.isEmpty ? 0 : Runway.buyNow(subs: fleet.subs, rates: rates, now: now)
        let told = defaults.integer(forKey: "alert.buy")
        if buy > told {
            defaults.set(buy, forKey: "alert.buy")
            post("Buy \(buy > 5 ? "5+" : "\(buy)") Claude sub\(buy == 1 ? "" : "s") now",
                 "At the last 24h's rate Claude runs dry \(dryIn.map { Format.when(now.addingTimeInterval(Double($0) * 3600), now: now) } ?? "this week"). A new sub gives at most about \(Int(Runway.capPerHour)) points an hour for its first ~\(Runway.capDays) days.")
        } else if buy == 0 {
            defaults.set(0, forKey: "alert.buy")
        }
        // Warn inside 12 hours; re-arm only once the dry spell is a day off or gone, so it doesn't flap.
        if let h = dryIn, h <= 12 {
            if !defaults.bool(forKey: "alert.dry") {
                defaults.set(true, forKey: "alert.dry")
                let at = now.addingTimeInterval(Double(h) * 3600)
                let left = fleet.open.count
                post("Claude runs dry \(h == 0 ? "now" : "at " + Format.time(at))",
                     "At the last 24h's rate every account is full for \(runway.dryHours.count)h this week. \(left) of \(fleet.subs.count) have room now.")
            }
        } else if dryIn.map({ $0 >= 24 }) ?? true {
            defaults.set(false, forKey: "alert.dry")
        }

        if let devin, devin.weekUsed >= 80, let reset = devin.weekReset {
            let key = "alert.devin." + ISO8601DateFormatter().string(from: reset)
            if !defaults.bool(forKey: key) {
                defaults.set(true, forKey: key)
                post("Devin is at \(Int(devin.weekUsed))% for the week", "Resets \(Format.when(reset, now: now)). PR reviews draw on this quota.")
            }
        }
    }

    /// A Mac running out of memory: swap 90% full or macOS's pressure critical. Fires once, naming the
    /// groups holding the most memory and any Linux checks heavy kept there this hour, and re-arms once
    /// swap is under 75% with pressure below critical.
    func memory(_ mac: MacsReading.Mac?, name: String) {
        guard let mac else { return }
        let key = "alert.memory." + name
        switch MemoryAlert.state(mac) {
        case .fire:
            guard !defaults.bool(forKey: key), let text = MemoryAlert.text(mac, name: name) else { return }
            defaults.set(true, forKey: key)
            post(text.title, text.body)
        case .clear: defaults.removeObject(forKey: key)
        case .hold: break
        }
    }

    /// Disk guard still short after cleanup, or another disk guard problem: once per spell, re-armed once the
    /// disk is 10 GiB over the floor with the mirror fine, so a disk hovering at the floor doesn't repeat it.
    /// Separately, the live reading under 30 GB fires at once, even while a long disk guard run leaves its
    /// status stale; it re-arms over 40 GB. reap.py beeped Basso for that until 2026-11-25.
    func disk(_ mac: MacsReading.Mac, name: String, now: Double) {
        once("alert.disk." + name, DiskAlert.state(mac, now: now)) { DiskAlert.text(mac, name: name) }
        once("alert.diskcritical." + name, DiskAlert.criticalState(mac)) { DiskAlert.criticalText(mac, name: name) }
    }

    private func once(_ key: String, _ state: MemoryAlert.State, _ text: () -> (title: String, body: String)?) {
        switch state {
        case .fire:
            guard !defaults.bool(forKey: key), let text = text() else { return }
            defaults.set(true, forKey: key)
            post(text.title, text.body)
        case .clear: defaults.removeObject(forKey: key)
        case .hold: break
        }
    }

    /// One notification per check that newly fails in a way that stops work on that Mac, re-armed when it passes.
    func health(_ mac: MacsReading.Mac, name: String, now: Double) {
        guard let h = mac.health, HealthAlert.fresh(h, now: now) else { return }
        for c in h.checks ?? [] {
            let key = "alert.health.\(mac.key).\(c.name)"
            if HealthAlert.stopping(c) {
                guard !defaults.bool(forKey: key) else { continue }
                defaults.set(true, forKey: key)
                let t = HealthAlert.text(c, name: name)
                post(t.title, t.body)
            } else if c.ok == true {
                defaults.removeObject(forKey: key)
            }
        }
    }

    /// This Mac's battery at 30, 10, 5 and 2 minutes left, each once per discharge (`BatteryAlarm`).
    /// The alarm's state is kept in defaults, so a restart mid-discharge doesn't repeat a mark.
    func battery(discharging: Bool, minutesLeft: Double?, pct: Int, drawW: Double, now: Double) {
        let key = "alert.battery"
        var alarm = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(BatteryAlarm.self, from: $0) } ?? BatteryAlarm()
        let before = alarm
        let mark = alarm.update(discharging: discharging, minutesLeft: minutesLeft, now: now)
        if alarm != before, let data = try? JSONEncoder().encode(alarm) { defaults.set(data, forKey: key) }
        guard let mark, let minutesLeft else { return }
        let category = Self.batteryCategory(mark: mark, installed: [Self.powerTool, Self.powerRule].allSatisfy(FileManager.default.fileExists(atPath:)))
        post("\(max(1, Int(minutesLeft.rounded()))) minutes of battery left",
             "\(pct)% at \(Int(drawW.rounded())) W. Plug in, or move heavy work to another Mac." + (mark == 2 ? " macOS will sleep soon." : ""),
             category: category)
    }

    private func post(_ title: String, _ body: String, category: String? = nil, id: String? = nil) {
        let ask = !asked
        asked = true
        Self.deliver(title, body, category: category, ask: ask, id: id)
    }

    private static func deliver(_ title: String, _ body: String, category: String?, ask: Bool = false, id: String? = nil) {
        // Only the installed Fleet on the daily Mac posts, so Fleet Dev, its snapshots and the workers' copies never double up.
        guard Archive.live else { return }
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let category { content.categoryIdentifier = category }
        let request = UNNotificationRequest(identifier: id ?? UUID().uuidString, content: content, trigger: nil)
        Task {
            if ask { _ = try? await center.requestAuthorization(options: [.alert, .sound]) }
            try? await center.add(request)
        }
    }
}

/// When disk guard's last run is worth a notification, and what it says. Pure, for the tests.
nonisolated enum DiskAlert {
    /// A run older than this says nothing about the disk now (it runs every 30 minutes).
    static let freshFor: Double = 2 * 3600
    static let rearmAbove: Double = 10

    static func fresh(_ g: MacsReading.DiskGuard, now: Double) -> Bool { g.ts.map { now - $0 < freshFor } ?? false }

    static func state(_ mac: MacsReading.Mac, now: Double) -> MemoryAlert.State {
        guard let g = mac.disk_guard, fresh(g, now: now) else { return .hold }
        if !(g.problems ?? []).isEmpty { return .fire }
        let floor = g.floor_gib ?? 100
        return (g.free_gib ?? 0) >= floor + rearmAbove && g.mirror_stuck != true ? .clear : .hold
    }

    static func text(_ mac: MacsReading.Mac, name: String) -> (title: String, body: String)? {
        guard let g = mac.disk_guard, let problems = g.problems, !problems.isEmpty else { return nil }
        let other = "\(name)'s disk guard reports a problem"
        let title = g.low == true ? String(format: "%@ has %.0f GB free after cleanup", name, g.free_gib ?? 0) : other
        var body = problems.joined(separator: "; ").prefix(1).uppercased() + problems.joined(separator: "; ").dropFirst() + "."
        if g.low == true { body += String(format: " Disk guard keeps clearing every 30 minutes toward %.0f GB.", g.floor_gib ?? 100) }
        return (title, body)
    }

    /// reap.py's CRITICAL_DISK_GB and heavy's MIN_FREE, in decimal GB like the live reading.
    static let criticalGB: Double = 30
    static let criticalRearmGB: Double = 40

    /// The disk's free space right now, from collect.py, in GB.
    static func liveGB(_ mac: MacsReading.Mac) -> Double? { mac.disk.map { $0.free / 1e9 } }

    static func criticalState(_ mac: MacsReading.Mac) -> MemoryAlert.State {
        guard let gb = liveGB(mac) else { return .hold }
        return gb < criticalGB ? .fire : gb >= criticalRearmGB ? .clear : .hold
    }

    static func criticalText(_ mac: MacsReading.Mac, name: String) -> (title: String, body: String)? {
        guard let gb = liveGB(mac), gb < criticalGB else { return nil }
        return (String(format: "%@ has %.0f GB free", name, gb),
                String(format: "Under %.0f GB, heavy sends it no builds. Disk guard and the hourly cleanup are clearing what they can, so something is still filling it.", criticalGB))
    }

    /// The Macs item's drive badge: 2 under 40 GB free (the live reading, or disk guard's last run), 1 while
    /// disk guard is still under its floor, else nil.
    static func badge(_ mac: MacsReading.Mac, now: Double) -> Int? {
        if let gb = liveGB(mac), gb < criticalRearmGB { return 2 }
        guard let g = mac.disk_guard, fresh(g, now: now) else { return nil }
        if let f = g.free_gib, f < 40 { return 2 }
        return g.low == true ? 1 : nil
    }
}

/// What the health check says about one Mac, for the row's mark, the Health section, the menu bar corner and
/// the notification. Pure, for the tests.
nonisolated enum HealthAlert {
    /// The check runs every 5 minutes; older than this, it has stopped running.
    static let freshFor: Double = 20 * 60

    static func fresh(_ h: MacsReading.Health, now: Double) -> Bool { h.time.map { now - $0 < freshFor } ?? false }

    static func stopping(_ c: MacsReading.Health.Check) -> Bool { c.ok == false && !(c.stops ?? []).isEmpty }

    /// The failing checks, plus one for the check itself when it has stopped running.
    static func failing(_ mac: MacsReading.Mac, now: Double) -> [MacsReading.Health.Check] {
        guard let h = mac.health else { return [] }
        var out = (h.checks ?? []).filter { $0.ok == false }
        if !fresh(h, now: now) {
            out.insert(.init(name: "Health check", ok: false, detail: h.time.map { "last ran " + Format.time(Date(timeIntervalSince1970: $0)) } ?? "never ran"), at: 0)
        }
        return out
    }

    /// Whether the menu bar marks this Mac: a fresh check with a failure that stops work there.
    static func corner(_ mac: MacsReading.Mac, now: Double) -> Bool {
        guard mac.reachable, let h = mac.health, fresh(h, now: now) else { return false }
        return (h.checks ?? []).contains(where: stopping)
    }

    static func work(_ stops: [String]) -> String {
        let words = ["sessions": "new sessions", "builds": "builds", "ui": "agent UI"]
        return stops.compactMap { words[$0] }.joined(separator: ", ")
    }

    static func text(_ c: MacsReading.Health.Check, name: String) -> (title: String, body: String) {
        let detail = (c.detail ?? "").isEmpty ? "" : (c.detail!.prefix(1).uppercased() + c.detail!.dropFirst() + ". ")
        return ("\(name): \(c.name) is failing", detail + "Stops \(work(c.stops ?? [])) there until it passes.")
    }

    /// Tools this Mac runs at an older version than another Mac, as "codex 0.165.0 (0.172.0 elsewhere)".
    static func behind(_ mac: MacsReading.Mac, among all: [MacsReading.Mac]) -> [String] {
        guard let mine = mac.health?.versions else { return [] }
        return mine.keys.sorted().compactMap { tool in
            guard let v = mine[tool] ?? nil else { return nil }
            let newest = all.compactMap { ($0.health?.versions?[tool] ?? nil) }.max(by: { newer($1, than: $0) })
            guard let newest, newer(newest, than: v) else { return nil }
            return "\(tool) \(v) (\(newest) elsewhere)"
        }
    }

    static func newer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        let y = b.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }
}

/// When a Mac's memory is worth a notification, and what it says. Pure, for the tests.
enum MemoryAlert {
    enum State { case fire, hold, clear }

    static func swapShare(_ mac: MacsReading.Mac) -> Double? {
        guard let s = mac.swap, s.total > 0 else { return nil }
        return s.used / s.total
    }

    static func state(_ mac: MacsReading.Mac) -> State {
        let share = swapShare(mac) ?? 0, critical = (mac.pressure ?? 1) >= 4
        if critical || share >= 0.9 { return .fire }
        return share < 0.75 ? .clear : .hold
    }

    static func text(_ mac: MacsReading.Mac, name: String) -> (title: String, body: String)? {
        let gib = 1_073_741_824.0
        let why = (mac.pressure ?? 1) >= 4 ? "memory pressure is critical"
            : swapShare(mac).map { _ in String(format: "swap is %.1f of %.1f GB", mac.swap!.used / gib, mac.swap!.total / gib) } ?? "memory is short"
        let groups = (mac.mem_groups ?? []).prefix(3).map { g in
            String(format: "%@ %.1f GB", g.label, Double(g.mb) / 1024) + (g.procs > 1 ? " (\(g.procs) processes)" : "")
        }
        var body = groups.isEmpty ? "" : "Most memory: " + groups.joined(separator: " · ") + "."
        if let p = mac.placements, p.here_linux > 0 {
            body += " \(p.here_linux) Linux check\(p.here_linux == 1 ? "" : "s") ran here this hour; the cloud lane can take them."
        }
        return ("\(name) is short on memory: \(why)", body.trimmingCharacters(in: .whitespaces))
    }
}
