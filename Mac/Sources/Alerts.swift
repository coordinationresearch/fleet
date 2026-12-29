import CryptoKit
import Foundation
import os
import UserNotifications

/// Fleet's alerts. Each keeps its "already told" state in defaults and re-arms when it clears, but only the kinds that
/// need your hands post a banner and reach the phone (`bannerKinds`, pinned-priority decision 13). The rest show
/// in their menu bar items alone.
@MainActor
final class Alerts: NSObject, UNUserNotificationCenterDelegate {
    /// One alert as this Fleet raised it, posted or not.
    struct Raised: Equatable, Sendable {
        /// The alert's key, the same from every Mac's Fleet: alert.battery.30, alert.login.<account hash>.<Mac>
        /// (loginKey). One Mac's Fleet writes each alert in `bannerKinds` to the outbox (AlertOutbox.swift): the daily
        /// Mac its battery, its nudges and its own logins; the worker the other Macs' logins. The outbox's reader
        /// refuses an alert from the other Mac and takes only the kinds of key it lists, so a new alert that banners
        /// needs its row there.
        var key: String
        var title: String
        var body: String
        /// The button it carries, by a short name: "low-power" or "check-in".
        var action: String?
    }

    typealias Outbox = @MainActor (Raised) -> Void
    /// Adds one notification on this Mac; `ask` is true the first time this instance posts. Calls `added` once macOS has
    /// taken it.
    typealias Poster = @MainActor (_ request: UNNotificationRequest, _ ask: Bool, _ added: @escaping @MainActor () -> Void) -> Void

    private let defaults: UserDefaults
    /// Only the installed Fleet on the daily Mac posts (Archive.live), so Fleet Dev, its snapshots and the workers'
    /// copies never double up.
    private let posts: Bool
    /// Gets every alert this Fleet raises, posted or not; nil for none.
    private let outbox: Outbox?
    private let poster: Poster
    /// Gets the key of each banner macOS took, for the response log; nil for none.
    private let delivered: ((String) -> Void)?
    /// This Mac's hosts.json entry. On a Mac that isn't the daily one nobody reads its notifications, so the alerts
    /// about this Mac alone (its login) name it.
    private let here: Host?
    private let relogin: Relogin
    private var asked = false

    /// This Mac's hosts.json entry, read once.
    nonisolated static let thisMac = Host.this(Host.all())

    /// The installed Fleet's outbox, else none.
    static var liveOutbox: Outbox? {
        return nil
    }

    /// Adds each banner to the response log (docs/plans/alert-router.md, slice C1):
    /// fleet-history/alerts/<day>.fleet.jsonl, kept forever. Only the installed Fleet on the daily Mac posts, and only
    /// it writes.
    static var liveDelivered: ((String) -> Void)? {
        return nil
    }

    /// One banner's line. `kind` is the key's first two parts, so every Mac's login alert is one kind.
    nonisolated static func deliveryLine(_ key: String, at: Date) -> Data? {
        let kind = key.split(separator: ".").prefix(2).joined(separator: ".")
        return try? JSONSerialization.data(withJSONObject: ["v": 1, "t": "sent", "at": at.timeIntervalSince1970,
                                                            "channel": "banner", "kind": kind, "id": key] as [String: Any],
                                           options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static let center: Poster = { request, ask, added in
        let center = UNUserNotificationCenter.current()
        Task {
            if ask { _ = try? await center.requestAuthorization(options: [.alert, .sound]) }
            guard (try? await center.add(request)) != nil else { return }
            added()
        }
    }

    init(defaults: UserDefaults = .standard, posts: Bool = Archive.live, outbox: Outbox? = Alerts.liveOutbox,
         poster: @escaping Poster = Alerts.center, here: Host? = Alerts.thisMac, relogin: @escaping Relogin = Alerts.liveRelogin,
         delivered: ((String) -> Void)? = Alerts.liveDelivered) {
        self.defaults = defaults
        self.posts = posts
        self.outbox = outbox
        self.poster = poster
        self.here = here
        self.relogin = relogin
        self.delivered = delivered
        super.init()
        #if os(macOS)
        // The phone's copy of the stores makes one too (QuotasStore's), and must leave the app's own notification
        // delegate and categories alone.
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().setNotificationCategories(Self.categories)
        #endif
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
        post("Out mode ended", "You're on a real charger, so Low Power Mode is off again.", key: "saver.out-ended", id: "saver.out-ended")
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
        case Self.lowPowerAction: await lowPower()
        case Self.checkInAction: await MainActor.run { Self.onCheckIn?() }
        default: break
        }
    }

    func lowPower() async {
        let out = await Readers.run("/usr/bin/python3", ["-I", MacsStore.menu] + Self.lowPowerArgs, timeout: 60)
        let text = out.flatMap { String(data: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "no answer"
        if !text.hasPrefix("power mode low") { post("Low Power didn't switch on", text, key: "alert.low-power-failed") }
    }

    /// Show the banner even while the popover has the app active.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    /// Which logins a check's readings are fresh for: this Mac's own when its Claude read worked this time, and each other
    /// Mac that answered this time (RemoteLogins). Only those start, continue or clear a login's clock.
    struct LoginReads: Equatable, Sendable {
        var own: Bool
        var macs: Set<String>
    }

    func check(fleet: Fleet, rates: [Double], devin: Sub?, claude: [Sub], logins: LoginReads, now: Date) {
        // Once per expiry: re-arms when the account reads again. Each flag has its alert's own key (loginKey), so the
        // account under a new cswap name isn't told again. A Mac read stale this time (out of reach, a failed Claude read,
        // a restart before its first reading) keeps its flags and clock as they are.
        for sub in claude { moveLoginFlags(sub) }
        if logins.own {
            for sub in claude {
                let text = elsewhere.map { (Self.loginTitle(sub, on: $0), Self.loginBody(on: $0)) }
                    ?? ("\(sub.label)'s Claude login expired", Self.ownLoginBody)
                login(ownLoginKey(sub), sub, dead: sub.needsLogin && sub.disabled != true, own: true, text: text, now: now)
            }
        }
        for sub in claude {
            // A Mac whose cswap lacks the account reads as not expired there.
            for mac in logins.macs.sorted() where mac != here?.name {
                login(Self.loginKey(sub, on: mac), sub, dead: sub.loginExpiredOn.contains(mac), own: false,
                      text: (Self.loginTitle(sub, on: mac), Self.loginBody(on: mac)), now: now)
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
                 "At the last 24h's rate Claude runs dry \(dryIn.map { Format.when(now.addingTimeInterval(Double($0) * 3600), now: now) } ?? "this week"). A new sub gives at most about \(Int(Runway.capPerHour)) points an hour for its first ~\(Runway.capDays) days.",
                 key: "alert.buy.\(min(buy, 6))")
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
                     "At the last 24h's rate every account is full for \(runway.dryHours.count)h this week. \(left) of \(fleet.subs.count) have room now.",
                     key: "alert.dry")
            }
        } else if dryIn.map({ $0 >= 24 }) ?? true {
            defaults.set(false, forKey: "alert.dry")
        }

        if let devin, devin.weekUsed >= 80, let reset = devin.weekReset {
            let key = "alert.devin." + ISO8601DateFormatter().string(from: reset)
            if !defaults.bool(forKey: key) {
                defaults.set(true, forKey: key)
                post("Devin is at \(Int(devin.weekUsed))% for the week", "Resets \(Format.when(reset, now: now)). PR reviews draw on this quota.",
                     key: key)
            }
        }
    }

    // MARK: Logins relogin couldn't fix

    /// A login banners once fresh readings have shown it dead this long: longer than relogin's own 35-minute limit, so
    /// relogin has had its full try (pinned-priority decision 13).
    nonisolated static let loginWait: TimeInterval = 40 * 60
    /// Any login but the daily Mac's own: that Mac's Fleet first tries it an hour in (LoginWatch).
    nonisolated static let farLoginWait: TimeInterval = LoginWatch.firstTry + LoginWatch.tryLimit

    /// Starts relogin for this Mac's own expired login, without waiting for it.
    typealias Relogin = @MainActor (Sub) -> Void

    /// relogin.sh in the installed Fleet; nothing in Fleet Dev, the public build, or for an account with no slot or email.
    static let liveRelogin: Relogin = { sub in
    }

    /// When fresh readings first showed the login under `key` (loginKey) dead, kept beside its flag so a restart keeps it.
    nonisolated static func sinceKey(_ key: String) -> String { "alert.loginSince." + key.dropFirst("alert.login.".count) }

    /// One fresh reading of one login. Dead starts its clock, and relogin for this Mac's own login on the daily Mac, then
    /// tells once when the clock reaches its wait; alive clears the flag and the clock, so the next expiry is told again.
    private func login(_ key: String, _ sub: Sub, dead: Bool, own: Bool, text: (title: String, body: String), now: Date) {
        let since = Self.sinceKey(key)
        guard dead else {
            defaults.removeObject(forKey: key)
            defaults.removeObject(forKey: since)
            return
        }
        guard !defaults.bool(forKey: key) else { return }
        guard defaults.object(forKey: since) != nil else {
            defaults.set(now.timeIntervalSince1970, forKey: since)
            if own, posts { relogin(sub) }
            return
        }
        guard now.timeIntervalSince1970 - defaults.double(forKey: since) >= (own && elsewhere == nil ? Self.loginWait : Self.farLoginWait) else { return }
        defaults.set(true, forKey: key)
        post(text.title, text.body, key: key)
    }

    /// A Mac running out of memory: swap 90% full or macOS's pressure critical. Posts nothing (`bannerKinds`). Fires once, naming the
    /// groups holding the most memory and any Linux checks heavy kept there this hour, and re-arms once
    /// swap is under 75% with pressure below critical.
    func memory(_ mac: MacsReading.Mac?, name: String) {
        guard let mac else { return }
        let key = "alert.memory." + name
        switch MemoryAlert.state(mac) {
        case .fire:
            guard !defaults.bool(forKey: key), let text = MemoryAlert.text(mac, name: name) else { return }
            defaults.set(true, forKey: key)
            post(text.title, text.body, key: key)
        case .clear: defaults.removeObject(forKey: key)
        case .hold: break
        }
    }


    /// Disk guard still short after cleanup, or another disk guard problem: once, then again each day it lasts
    /// (`DiskAlert.repeatAfter`), re-armed once the disk is 10 GiB over the floor with the mirror fine, so a disk
    /// hovering at the floor doesn't repeat it sooner. Separately, the live reading under 30 GB fires at once,
    /// even while a long disk guard run leaves its status stale; it re-arms over 40 GB. reap.py beeped Basso
    /// for that until 2026-11-25.
    func disk(_ mac: MacsReading.Mac, name: String, now: Double) {
        let key = "alert.disk." + name
        switch DiskAlert.state(mac, now: now) {
        case .fire:
            // A Bool from before the daily repeat reads as 1, so it counts as long since sent.
            guard DiskAlert.due(lastSent: defaults.double(forKey: key), now: now),
                  let text = DiskAlert.text(mac, name: name) else { break }
            defaults.set(now, forKey: key)
            post(text.title, text.body, key: key)
        case .clear: defaults.removeObject(forKey: key)
        case .hold: break
        }
        once("alert.diskcritical." + name, DiskAlert.criticalState(mac)) { DiskAlert.criticalText(mac, name: name) }
    }

    private func once(_ key: String, _ state: MemoryAlert.State, _ text: () -> (title: String, body: String)?) {
        switch state {
        case .fire:
            guard !defaults.bool(forKey: key), let text = text() else { return }
            defaults.set(true, forKey: key)
            post(text.title, text.body, key: key)
        case .clear: defaults.removeObject(forKey: key)
        case .hold: break
        }
    }

    /// One alert per check that newly fails in a way that stops work on that Mac, re-armed when it passes. It posts
    /// nothing (`bannerKinds`): the Macs item marks the Mac.
    func health(_ mac: MacsReading.Mac, name: String, now: Double) {
        guard let h = mac.health, HealthAlert.fresh(h, now: now) else { return }
        for c in h.checks ?? [] {
            let key = "alert.health.\(mac.key).\(c.name)"
            if HealthAlert.stopping(c) {
                guard !defaults.bool(forKey: key) else { continue }
                defaults.set(true, forKey: key)
                let t = HealthAlert.text(c, name: name)
                post(t.title, t.body, key: key)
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
             key: "alert.battery.\(mark)", category: category)
    }

    /// This Mac's name when hosts.json knows it and it isn't the daily Mac; nil on the daily Mac or an unknown one.
    private var elsewhere: String? { here.flatMap { $0.role == "daily" ? nil : $0.name } }

    /// One account's expired login on one Mac, the same key from every Mac's Fleet whatever cswap calls the account
    /// there: alert.login.<account>.<Mac> (loginAccount). It is the alert's key and its "already told" flag.
    nonisolated static func loginKey(_ sub: Sub, on mac: String) -> String {
        "alert.login.\(loginAccount(sub)).\(mac)"
    }

    /// The account in a login's key: the first 16 hex digits of SHA-256 of its email (RemoteLogins matches Macs by
    /// email), else of its cswap name. The email itself stays off the outbox.
    nonisolated static func loginAccount(_ sub: Sub) -> String {
        let account = sub.email.map { "email:" + $0.lowercased() } ?? "name:" + sub.name
        return SHA256.hash(data: Data(account.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// This Mac's own login flag for the account.
    private func ownLoginKey(_ sub: Sub) -> String { Self.loginKey(sub, on: here?.name ?? "") }

    /// The flags from before loginKey, under the cswap name: alert.login.<name> for this Mac's login and
    /// alert.login.<name>.<Mac> for another's. One still set moves to its new key, while that Mac's login is still out,
    /// and then every old one goes, so an old flag can't be carried over months later.
    private func moveLoginFlags(_ sub: Sub) {
        let old = "alert.login." + sub.name
        if defaults.bool(forKey: old) { defaults.set(true, forKey: ownLoginKey(sub)) }
        for mac in sub.loginExpiredOn where defaults.bool(forKey: old + "." + mac) {
            defaults.set(true, forKey: Self.loginKey(sub, on: mac))
        }
        defaults.removeObject(forKey: old)
        // A cswap name that is the account's own 16 digits would make the old flags the new ones.
        guard sub.name != Self.loginAccount(sub) else { return }
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(old + ".") { defaults.removeObject(forKey: key) }
    }

    nonisolated static func loginTitle(_ sub: Sub, on mac: String) -> String { "\(sub.label)'s Claude login expired on \(mac)" }
    nonisolated static func loginBody(on mac: String) -> String {
        "Sessions there can't use it. On \(mac), log in with Claude Code, then run cswap add."
    }
    /// This Mac's own expired login.
    nonisolated static var ownLoginBody: String {
        "Fleet can't read it until it's logged in again. Log in with Claude Code, then run cswap add."
    }

    /// A category's button by its short name (Raised.action).
    nonisolated static func action(_ category: String?) -> String? {
        switch category {
        case lowPowerCategory: "low-power"
        case checkInCategory: "check-in"
        default: nil
        }
    }

    /// The alerts that need your hands: battery running out and Low Power failing to switch on, a Claude login
    /// relogin couldn't fix, the wake and Check-in nudges, Out mode ending (pinned-priority decision 13), session watch
    /// going blind, ParaDev upkeep's problems (docs/plans/alert-router.md), an automation whose rerun failed too, a failing
    /// job (docs/plans/jobs.md) and each time Fleet signed Codex in again, or couldn't (docs/plans/codex-parity.md). Only these post a banner and reach the outbox, so the phone. Every other alert (Fable
    /// leads, the Macs' health, disk and memory, the land servers, Devin, buying subs, Claude running dry) keeps its
    /// flags and shows only in its menu bar item. A kind ending in a dot covers every key under it. The phone's push service takes these alone (AlertOutbox).
    nonisolated static let bannerKinds = ["alert.battery.", "alert.low-power-failed", "alert.login.", wakeNudgeID,
                                          "saver.check-in-done", "saver.out-ended", "alert.session-watch.", "alert.upkeep.",
                                          "alert.automations.", "alert.jobs.", "alert.codex-login."]

    nonisolated static func banners(_ key: String) -> Bool {
        bannerKinds.contains { $0.hasSuffix(".") ? key.hasPrefix($0) : key == $0 }
    }

    /// The alerts that reach the outbox, so the phone while he's away, and post no banner on the daily Mac: a Mac's disk
    /// running short while he's away (`diskAway`). Each ends in a dot and covers every key under it.
    nonisolated static let phoneKinds: [String] = []

    /// Whether the alert `key` reaches the outbox: the kinds that banner and the phone's alone.
    nonisolated static func outboxes(_ key: String) -> Bool {
        banners(key) || phoneKinds.contains { key.hasPrefix($0) }
    }

    /// key: Raised.key. id: the notification's id, so a later one replaces it; a new one each time when nil. The banner
    /// goes first, and the outbox only queues the alert (AlertOutbox.Writer), so neither waits on the file. A key
    /// outside `bannerKinds` posts no banner, and one outside `phoneKinds` too writes nothing.
    private func post(_ title: String, _ body: String, key: String, category: String? = nil, id: String? = nil) {
        guard Self.outboxes(key) else { return }
        if posts, Self.banners(key) {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            if let category { content.categoryIdentifier = category }
            let ask = !asked
            asked = true
            poster(UNNotificationRequest(identifier: id ?? UUID().uuidString, content: content, trigger: nil), ask) { [delivered] in delivered?(key) }
        }
        outbox?(Raised(key: key, title: title, body: body, action: Self.action(category)))
    }
}


/// When disk guard's last run is worth a notification, and what it says. Pure, for the tests.
nonisolated enum DiskAlert {
    /// A run older than this says nothing about the disk now (it runs every 30 minutes).
    static let freshFor: Double = 2 * 3600
    static let rearmAbove: Double = 10
    /// While a Mac stays short, the notification repeats this often. Once per spell let Atlas sit near its floor
    /// from 2026-11-30 to 2026-12-10 on one notification.
    static let repeatAfter: Double = 24 * 3600

    /// Whether a short disk's notification is due, given when it was last sent (0 for never).
    static func due(lastSent: Double, now: Double) -> Bool { lastSent <= 0 || now - lastSent >= repeatAfter }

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
            // The medic's notes were merged when the check last ran, so they're as old as it is.
            for i in out.indices { out[i].medic = nil }
            out.insert(.init(name: "Health check", ok: false, detail: h.time.map { "last ran " + Format.time(Date(timeIntervalSince1970: $0)) } ?? "never ran"), at: 0)
        }
        return out
    }

    /// How many checks pass. One with no answer isn't counted: it wasn't read, or doesn't run on that Mac.
    static func passing(_ h: MacsReading.Health) -> Int { (h.checks ?? []).count { $0.ok == true } }

    /// How long the window janitor has a permission prompt to itself. It runs every 5 minutes and starts a session for
    /// one still up on its third run (STUCK_RUNS), so a prompt older than this got past it.
    static let promptGrace: Double = 12 * 60

    /// A prompt the window janitor may still answer: it stops work, but nobody needs to look yet.
    static func waiting(_ c: MacsReading.Health.Check, now: Double) -> Bool {
        c.name == "System prompt" && c.since.map { now - $0 < promptGrace } ?? false
    }

    /// Whether the menu bar marks this Mac: a fresh check with a failure that stops work there, once the janitor has
    /// had its turn at a prompt.
    static func corner(_ mac: MacsReading.Mac, now: Double) -> Bool {
        guard mac.reachable, let h = mac.health, fresh(h, now: now) else { return false }
        return (h.checks ?? []).contains { stopping($0) && !waiting($0, now: now) }
    }

    static func work(_ stops: [String]) -> String {
        let words = ["sessions": "new sessions", "builds": "builds", "ui": "agent UI"]
        return stops.compactMap { words[$0] }.joined(separator: ", ")
    }

    /// The medic's caption under a failing row: "since 10:25am · session by 11:25am". Nil when it said nothing.
    static func medic(_ c: MacsReading.Health.Check, now: Double) -> String? {
        guard let m = c.medic, let text = m.text, !text.isEmpty else { return nil }
        func when(_ t: Double) -> String { Format.when(Date(timeIntervalSince1970: t), now: Date(timeIntervalSince1970: now)) }
        return [m.since.map { "since " + when($0) }, text + (m.at.map { " " + when($0) } ?? "")].compactMap { $0 }.joined(separator: " · ")
    }

    /// The medic's session in ParaDev, for an id that is only letters, digits and dashes.
    static func session(_ c: MacsReading.Health.Check) -> URL? {
        guard let ws = c.medic?.ws, !ws.isEmpty, ws.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        return URL(string: "paradev://v2-workspace/" + ws)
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
