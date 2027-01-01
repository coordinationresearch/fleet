import Foundation
#if os(macOS)
import IOKit
#endif
import Observation

/// The battery of the Mac Fleet runs on, read from IOKit every 10 seconds. It keeps the last
/// 10 minutes in memory for the 5-minute averages, writes one sample a minute to
/// ~/.local/state/fleet/battery.jsonl for the 24-hour graphs and today's totals, appends the same sample
/// to a permanent day file in Archive.history's battery/, names the minute's top five energy
/// users in each sample (EnergyTally, fed by the Macs item's readings through noteEnergy), posts the
/// low-battery notifications, and runs `top` for energy users only while the popover is open. It also
/// keeps macOS's Charge Limit (ChargeLimit) and the popover's top-up, which charges to full until unplugged.
/// It reads the battery saver's mode (`saver.py --json`, Saver.swift) at start, once a minute, when macOS's Low
/// Power Mode or the charger changes, and when the popover opens: about 70 ms of CPU a read. Adrafinil's state
/// (Awake.swift) is read with it, about 30 ms more.
@MainActor
@Observable
final class BatteryStore {
    private(set) var reading: BatteryReading?
    private(set) var recent: [BatterySample] = []
    private(set) var day: [BatterySample] = []
    /// The last 10 minutes for the graphs' 10m range: every 10 seconds, every 2 while the popover is open, with the
    /// draw from the SMC (SMCPower), since macOS updates the battery's own readings about once a minute.
    private(set) var live: [BatterySample] = []
    private var liveTimer: Timer?
    /// The last 7 days in hours, read from the archive when the 7-day graphs show.
    private(set) var week: [BatteryHour] = []
    private var weekReadAt: Date?
    /// One row a day over the last 90 days, from the archive's day files, for the 30-day to 6-month graphs and
    /// tiles. A finished day is read once; today's is read again every 30 minutes.
    private(set) var days: [BatteryHour] = []
    @ObservationIgnored private var daysKept: [String: BatteryHour] = [:]
    private var daysReadAt: Date?
    private(set) var users: [EnergyUser] = []
    @ObservationIgnored private var energy = EnergyTally()
    private(set) var updatedAt: Date?
    private var timer: Timer?
    private var topTask: Task<Void, Never>?
    private let alerts: Alerts?
    private let log: URL?
    private let archive: URL?
    /// What macOS last read back as its charge limit, in percent, 100 while off: nil where there is no limit to read,
    /// before the first read, and after a write until a read succeeds. Never what a write asked for; the limit a
    /// top-up puts back is `topUp.restore`.
    private(set) var limit: Int?
    /// A write's readback failed, so `limit` is unknown and each reading reads it again until a read succeeds.
    @ObservationIgnored private var limitUnread = false
    /// macOS charging to full past the limit to recalibrate the gauge (ChargeLimit.gauging), read with the limit.
    private(set) var gauging = false
    private(set) var topUp: ChargeTopUp
    private let limits: (read: @MainActor () -> Int?, write: @MainActor (Int) -> ChargeWrite, gauging: @MainActor () -> Bool)?
    private let defaults: UserDefaults?
    private static let restoreKey = "chargeTopUpRestore"
    /// The battery saver's mode; nil before the first read, or where saver.py isn't installed or didn't answer.
    private(set) var saver: SaverState?
    @ObservationIgnored private let saverReader: (@Sendable () async -> SaverState?)?
    /// Adrafinil's state (Awake.swift), read with saver's; nil where it isn't installed or running.
    private(set) var awake: AwakeState?
    @ObservationIgnored private let awakeReader: (@Sendable () async -> AwakeState?)?
    @ObservationIgnored private var saverReading = false
    @ObservationIgnored private var powerObserver: NSObjectProtocol?
    /// Shows a battery read elsewhere, as the phone does (FleetFeed): it reads, writes, alerts and runs nothing.
    private(set) var remote = false

    init(log: URL? = BatteryLog.url, archive: URL? = Archive.installed ? Archive.battery : nil, alerts: Alerts? = Alerts(),
         limits: (read: @MainActor () -> Int?, write: @MainActor (Int) -> ChargeWrite, gauging: @MainActor () -> Bool)? = (ChargeLimit.read, ChargeLimit.set, ChargeLimit.gauging), defaults: UserDefaults? = .standard,
         saver: (@Sendable () async -> SaverState?)? = { await SaverState.read() },
         awake: (@Sendable () async -> AwakeState?)? = { await AwakeState.read() }) {
        saverReader = saver
        awakeReader = awake
        self.log = log
        self.archive = archive
        self.alerts = alerts
        self.limits = limits
        self.defaults = defaults
        topUp = ChargeTopUp(restore: defaults?.object(forKey: Self.restoreKey) as? Int)
    }

    /// A store with a fixed reading and history, for snapshots and tests. It reads and writes nothing.
    init(reading: BatteryReading, recent: [BatterySample], day: [BatterySample], users: [EnergyUser], now: Date, saver: SaverState? = nil,
         awake: AwakeState? = nil, limit: Int? = ChargeLimit.standard, gauging: Bool = false, week: [BatteryHour]? = nil, days: [BatteryHour] = []) {
        self.gauging = gauging
        saverReader = nil
        awakeReader = nil
        self.saver = saver
        self.awake = awake
        log = nil
        archive = nil
        alerts = nil
        limits = nil
        defaults = nil
        topUp = ChargeTopUp()
        self.limit = limit
        self.reading = reading
        self.recent = recent
        self.day = day
        self.users = users
        self.week = week ?? BatteryMath.hours(day)
        self.days = days
        updatedAt = now
    }

    /// The phone's copy of the store: `apply` shows the daily Mac's battery, and nothing reads here.
    static func remote() -> BatteryStore {
        let s = BatteryStore(log: nil, archive: nil, alerts: nil, limits: nil, defaults: nil, saver: nil, awake: nil)
        s.remote = true
        return s
    }

    /// Reads the week from the archive, at most every 5 minutes, merged with the last 24 hours.
    func readWeek(now: Date = .now) {
        guard let archive, (weekReadAt.map { now.timeIntervalSince($0) > 300 } ?? true) else { return }
        weekReadAt = now
        let day = day
        Task.detached(priority: .utility) {
            let seen = Set(day.map(\.t))
            let hours = BatteryMath.hours(BatteryLog.week(in: archive, now: now).filter { !seen.contains($0.t) } + day)
            await MainActor.run { self.week = hours }
        }
    }

    /// Reads the archive by day, back 90 days, at most every 30 minutes.
    func readDays(now: Date = .now) {
        guard let archive, (daysReadAt.map { now.timeIntervalSince($0) > 1800 } ?? true) else { return }
        daysReadAt = now
        let kept = daysKept
        Task.detached(priority: .utility) {
            let got = Self.dayRows(archive, kept: kept, now: now)
            await MainActor.run { self.daysKept = got; self.days = got.values.sorted { $0.t < $1.t } }
        }
    }

    /// The same read in place, for the snapshots, which draw before a background read would finish.
    func readDaysNow(from dir: URL = Archive.battery, now: Date = .now) {
        daysKept = Self.dayRows(dir, kept: daysKept, now: now)
        days = daysKept.values.sorted { $0.t < $1.t }
        daysReadAt = now
    }

    nonisolated static func dayRows(_ archive: URL, kept: [String: BatteryHour], now: Date) -> [String: BatteryHour] {
        var got = kept
        let today = Archive.dayName(now)
        for d in 0..<TimeRange.d90.days {
            let t = now.addingTimeInterval(-Double(d) * 86400), name = Archive.dayName(t)
            if name != today, got[name] != nil { continue }
            if let row = BatteryLog.dayTotal(in: archive, at: t) { got[name] = row }
        }
        return got
    }

    /// Whether this Mac has a battery at all. A Mac Studio has an AppleSmartBattery entry with no battery in it.
    static var present: Bool {
        #if os(macOS)
        guard let b = properties("AppleSmartBattery") else { return false }
        return BatteryReading.installed(b)
        #else
        return false
        #endif
    }

    var minutesLeft: (minutes: Double, averaged: Bool)? {
        reading.flatMap { BatteryMath.minutesLeft($0, recent: recent, now: (updatedAt ?? .now).timeIntervalSince1970) }
    }

    var chargeEstimate: BatteryMath.Charge? {
        guard let reading else { return nil }
        // No limit to read is macOS without one, which charges to full.
        return BatteryMath.charge(reading, to: toppingUp || gauging ? 100 : limit ?? 100, recent: recent, now: (updatedAt ?? .now).timeIntervalSince1970)
    }

    var today: (wh: Double, onBattery: Double) {
        BatteryMath.today(day + recent.suffix(1), now: updatedAt ?? .now)
    }

    func start() {
        guard !remote else { return }
        if let log { day = BatteryLog.load(from: log) }
        limit = limits?.read()
        gauging = limits?.gauging() ?? false
        refresh()
        refreshSaver()
        powerObserver = NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshSaver() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh(now: Date = .now) {
        guard !remote, let r = Self.read() else { return }
        record(r, power: SMCPower.read(), now: now)
    }

    /// Takes one reading: keeps it, samples it, and checks the alarm.
    func record(_ r: BatteryReading, power: SMCPower? = nil, now: Date) {
        let t = now.timeIntervalSince1970
        if let was = reading, was.external != r.external { refreshSaver() }
        rolling { reading = r }
        updatedAt = now
        let sample = BatterySample(t: t, pct: r.pct, draw: (r.drawW * 10).rounded() / 10, batt: (r.batteryW * 10).rounded() / 10, ac: r.external,
                                   adapter: r.external ? r.adapter?.watts : nil)
        recent = recent.filter { t - $0.t <= 600 } + [sample]
        noteLive(r, power: power, now: now)
        if let restore = topUp.afterReading(external: r.external) {
            // Tried at each unplugged reading until macOS takes it.
            endTopUpHere(setting: restore)
        }
        let minute = day.last.map { t - $0.t >= 60 } ?? true
        // An unknown limit after a write lasts one reading when macOS answers; otherwise a minute's lag behind a
        // change in System Settings.
        if limitUnread || minute { readLimit() }
        if minute {
            if let limits { gauging = limits.gauging() }
            refreshSaver()
            var sample = sample
            sample.top = energy.top()
            energy = EnergyTally()
            day = day.filter { t - $0.t <= 86400 } + [sample]
            if let log { BatteryLog.save(day, to: log) }
            if let archive { BatteryLog.archive(sample, in: archive) }
        }
        alerts?.battery(discharging: r.discharging, minutesLeft: minutesLeft?.minutes, pct: r.pct, drawW: r.drawW, now: t)
    }

    /// One of the open popover's 2-second readings. A charger plugged in, unplugged or swapped is taken as a whole
    /// reading at once, so the draw never shows against the last charger's rating.
    func recordOpen(_ r: BatteryReading, power: SMCPower? = nil, now: Date) {
        if r.external != reading?.external || r.adapter?.watts != reading?.adapter?.watts {
            record(r, power: power, now: now)
        } else {
            noteLive(r, power: power, now: now)
        }
    }

    /// Adds one reading to the 10-minute graphs, with the draw the SMC gives now, or the reading's own without one.
    func noteLive(_ r: BatteryReading, power: SMCPower? = nil, now: Date) {
        let t = now.timeIntervalSince1970
        let sample = BatterySample(t: t, pct: r.pct, draw: power?.draw(external: r.external) ?? r.drawW, batt: r.batteryW, ac: r.external,
                                   adapter: r.external ? r.adapter?.watts : nil)
        live = live.filter { t - $0.t <= TimeRange.m10.seconds } + [sample]
    }

    /// The 10m range's samples, averaged by 10 seconds: `live`, after the minute samples from before Fleet started. The
    /// phone, whose copy has no `live`, draws `recent`.
    var tenMinutes: [BatterySample] {
        let samples = live.isEmpty ? recent : live
        let first = samples.first?.t ?? .infinity
        let since = asOf.timeIntervalSince1970 - TimeRange.m10.seconds
        return day.filter { $0.t >= since && $0.t < first } + BatteryMath.tens(samples.filter { $0.t >= since })
    }

    /// The draw now: the SMC's from the last 15 seconds, else the reading's.
    var drawNow: Double? {
        guard let r = reading else { return nil }
        guard let last = live.last, asOf.timeIntervalSince1970 - last.t < 15 else { return r.drawW }
        return last.draw
    }

    /// When the newest reading was taken, the open popover's 2-second ones included.
    var asOf: Date {
        guard let updatedAt else { return .now }
        return live.last.map { max(updatedAt, Date(timeIntervalSince1970: $0.t)) } ?? updatedAt
    }

    /// One of the Macs item's readings of this Mac's Energy tab groups, every 10 seconds.
    func noteEnergy(_ groups: [(label: String, watts: Double)]) {
        energy.add(groups)
    }

    // MARK: battery saver

    /// Reads saver's mode and Adrafinil's state again, one read at a time; a read that changes nothing leaves them alone.
    func refreshSaver() {
        guard let saverReader else { return }
        // A read asked for while one runs (a press that just finished) runs once that one ends, so it sees the press.
        guard !saverReading else { saverReadAgain = true; return }
        saverReading = true
        let awakeReader = awakeReader
        Task {
            async let a = awakeReader?()
            let s = await saverReader()
            take(s)
            if let at = s?.auto_ended { alerts?.outEnded(at) }
            let w = await a
            saverReading = false
            if w != awake { awake = w }
            if saverReadAgain { saverReadAgain = false; refreshSaver() }
        }
    }

    @ObservationIgnored private var saverReadAgain = false

    /// Shows saver's read, unless it's the mode from before a mode-row press that hasn't settled (`saverPress`).
    private func take(_ read: SaverState?) {
        var s = read?.shown
        saverRead = s
        if let p = saverPress {
            // An End check-in that saver took while a move runs reads as Check-in, ending: show that, not the press.
            if s?.ending != true, p.setsAside(s?.mode, now: .now) { return }
            saverPress = nil
        }
        if let mode = s?.mode, mode != failedIn, saverTrouble != nil { powerFailed = nil; fansFailed = nil }
        if let p = lowPress {
            if s?.mode == "out", p.setsAside(s?.low_power, now: .now) { s?.low_power = p.value } else { lowPress = nil }
        }
        if s != saver { saver = s }
    }

    /// A Low power or Full power press shown in the Out banner before saver reads it.
    private var lowPress: Pressed<Bool>?

    /// Shows Low Power Mode on or off in the Out banner at once. The press's id for `settleLow`, or nil when there's
    /// nothing to show: Out is off, or Low Power Mode is unread or already so.
    func expectLow(_ on: Bool) -> UUID? {
        guard var s = saver, s.mode == "out", let was = s.low_power, was != on else { return nil }
        if saverPress == nil, lowPress == nil { saverRead = s }
        let p = Pressed.replacing(lowPress, with: on, from: was)
        lowPress = p
        s.low_power = on
        saver = s
        return p.id
    }

    /// That press ended: one that ran holds until saver reads it or `Pressed.holdFor` passes; one that didn't shows
    /// saver's last read again. Either way saver reads again.
    func settleLow(_ id: UUID?, ran: Bool) {
        defer { refreshSaver() }
        guard let id, lowPress?.id == id else { return }
        guard ran else { lowPress = nil; take(saverRead); return }
        lowPress?.until = .now.addingTimeInterval(Pressed<Bool>.holdFor)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Pressed<Bool>.holdFor + 0.5))
            guard let self, self.lowPress?.id == id else { return }
            self.lowPress = nil
            self.take(self.saverRead)
            self.refreshSaver()
        }
    }

    /// The mode-row press shown before saver answers, and saver's last read, which shows again if the press fails.
    private var saverPress: Pressed<String>?
    @ObservationIgnored private var saverRead: SaverState?

    /// Shows `mode` in the mode row, the Out banner and the menu bar at once, before saver answers. `hold` starts the
    /// hold now, for a press whose run this store doesn't wait on (Check in, which AwayStore runs).
    func expectSaver(_ mode: String, hold: Bool = false) {
        guard let s = saver, s.mode != mode else { return }
        if saverPress == nil, lowPress == nil { saverRead = s }
        lowPress = nil  // the new mode sets its own Low Power Mode
        // An End check-in can come before saver read the Check in, so reads of the mode before that one are old too.
        saverPress = Pressed.replacing(saverPress, with: mode, from: s.mode)
        saver = SaverState.expecting(mode, from: s)
        if hold { settleSaver(ran: true) }
    }

    /// The press ended: one that ran keeps its mode until saver reads it or `Pressed.holdFor` passes; one that didn't
    /// shows saver's last read again. Either way saver reads again. With `mode`, only a press for that mode ends.
    func settleSaver(ran: Bool, mode: String? = nil) {
        guard let p = saverPress, mode == nil || p.value == mode else { return refreshSaver() }
        if ran {
            let until = Date.now.addingTimeInterval(Pressed<String>.holdFor)
            saverPress?.until = until
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(Pressed<String>.holdFor + 0.5))
                guard let self, self.saverPress?.id == p.id else { return }
                self.saverPress = nil
                self.take(self.saverRead)
                self.refreshSaver()
            }
        } else {
            saverPress = nil
            take(saverRead)
        }
        refreshSaver()
    }

    /// The mode row's End check-in and End out: `saver off`, which ends Check-in and Out and sets both power modes
    /// back to High, then a fresh read.
    /// Ending Out also sets the fans to follow load. True when it ran.
    @discardableResult
    func endCheckIn() async -> Bool { await runSaver("off", .saverOff) }

    /// The mode row's Go out: `saver out`, which turns Out on, sets both power modes to Low and the fans to
    /// automatic, then a fresh read. True when it ran.
    @discardableResult
    func goOut() async -> Bool { await runSaver("out", .saverOut) }

    /// Whether the Out banner offers Full power and Low power: only where `saver` runs on this Mac. The phone sets a
    /// power mode through the Macs popover's picker instead.
    var canSetLowPower: Bool {
        if case .here = controlRunner { return true }
        return false
    }

    /// The Out banner's Full power and Low power: `saver power high|low`, which leaves Out on, then a fresh read.
    /// A run that didn't exit 0 (a source that may not have changed) leaves `powerFailed` for the banner to say.
    /// The banner shows it at once (`expectLow`). True when it ran.
    @discardableResult
    func setLowPower(_ on: Bool) async -> Bool {
        guard case .here = controlRunner, saverReader != nil, saverRunning == nil else { return false }
        saverRunning = "power"
        let press = expectLow(on)
        let (exe, args) = SaverState.powerCommand(low: on)
        // saver waits up to 10 s for another power change, then two helper calls of up to 30 s each.
        let ok = await Readers.run(exe.path, args, timeout: 80) != nil
        powerFailed = ok ? nil : Self.powerTrouble(low: on)
        failedIn = "out"
        saverRunning = nil
        settleLow(press, ran: ok)
        return ok
    }

    /// Why the Out banner's last Full power or Low power didn't finish, until the next press.
    private(set) var powerFailed: String?

    /// Why the last Go out or End out may not have changed the fans, until the next one.
    private(set) var fansFailed: String?

    /// The mode those two are about: once saver reads another, they go.
    @ObservationIgnored private var failedIn: String?

    /// A mode-row press saver hasn't confirmed yet: the row's buttons wait, except End check-in (`canEndCheckIn`).
    var saverPending: Bool { saverPress != nil }

    /// Whether End check-in works. On this Mac it does from the moment Check in is pressed: saver stops a check-in pressed
    /// before it, even one that hasn't started (`--pressed`). On 2026-12-30 it stayed gray for up to 20 seconds while
    /// Check-in waited for Out's move. It waits until saver reads Check-in on the phone, which sends no press time, and
    /// with an older saver.py, which ignores it and reports no check_in_waiting.
    var canEndCheckIn: Bool {
        guard saver?.mode == "check-in", saverRunning == nil, saver?.ending != true else { return false }
        if case .here = controlRunner, saverRead?.check_in_waiting != nil { return true }
        return !saverPending
    }

    /// The verb `saver` last ran from the mode row, while it runs.
    private(set) var saverRunning: String?

    /// Who runs the mode row's and the Limit row's presses: this Mac (`saver`, and macOS's charge limit through
    /// ChargeLimit), or another runner.
    @ObservationIgnored var controlRunner: ControlRunner = .here

    /// Keeps what a Go out or End out (`verb`) left undone for the popover to say, in place of the last one's: a power
    /// mode that may not have changed (saver's only "unsure"), and the fans.
    func noteSaver(_ verb: String, _ outcome: ControlOutcome?) {
        failedIn = verb
        powerFailed = outcome?.kind == .unsure ? Self.powerTrouble(low: verb == "out") : nil
        fansFailed = outcome.flatMap { SaverState.fanTrouble($0.line) }
    }

    private static func powerTrouble(low: Bool) -> String {
        (low ? "Low power" : "Full power") + " may not be set on both battery and charger."
    }

    /// What the last Go out, End out, Low power or Full power left undone, a line for each, or nil.
    var saverTrouble: String? {
        let lines = [powerFailed, fansFailed].compactMap { $0 }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private func runSaver(_ verb: String, _ control: Control) async -> Bool {
        if case .here = controlRunner, saverReader == nil { return false }
        guard saverRunning == nil else { return false }
        saverRunning = verb
        expectSaver(verb)  // saver's verbs off and out are the modes they set
        noteSaver(verb, nil)
        let ran: Bool
        switch controlRunner {
        case .here:
            let (exe, args) = SaverState.command(verb)
            // saver waits up to 10 s for another power change and 10 s for another fan change, then sets the fans (their
            // status, a temperature sample and one worker-fans call of up to 60 s) and calls the power helper twice, up
            // to 30 s each. No answer counts as not run; the read after it says what's so.
            let outcome = await Readers.run(exe.path, args, timeout: 180).map { MacsStore.outcome(String(decoding: $0, as: UTF8.self)) }
            noteSaver(verb, outcome)
            ran = outcome.map { $0.kind != .refused } ?? false
        case .elsewhere(let run):
            ran = await run(control).kind != .refused
        }
        saverRunning = nil
        settleSaver(ran: ran)
        return ran
    }

    // MARK: charge limit

    var toppingUp: Bool { topUp.restore != nil }

    var limitState: LimitState {
        reading.map { LimitState.of($0, limit: limit, toppingUp: toppingUp, day: day, now: (updatedAt ?? .now).timeIntervalSince1970,
                                     gauging: gauging) } ?? .none
    }

    /// Top up to 100%: charges to full now and puts the limit back once the Mac is unplugged. Here it runs at once and
    /// says what came of it; elsewhere the runner's answer comes later, and this returns nil.
    @discardableResult
    func startTopUp() -> ControlOutcome? { charge(.chargeTopUp) }

    /// Cancel top-up: sets the limit the top-up saved again now.
    @discardableResult
    func endTopUp() -> ControlOutcome? { charge(.chargeCancel) }

    /// Limit to 80%: turns the limit on at the standard 80% where it's off.
    @discardableResult
    func limitCharge() -> ControlOutcome? { charge(.chargeLimit) }

    private func charge(_ control: Control) -> ControlOutcome? {
        switch controlRunner {
        case .here:
            return chargeHere(control)
        case .elsewhere(let run):
            Task { _ = await run(control) }
            return nil
        }
    }

    /// One of the Limit row's presses on this Mac. It reads the limit at the press, since the minute's read can be a
    /// minute behind System Settings, and goes by that reading: a top-up starts only while a limit is on and puts that
    /// limit back, and Limit to 80% writes only while none is. With `offered` it also refuses what the row wouldn't
    /// offer at that reading (chargeRefusal), for a press made from a copy of the row that may be a minute old. `mac`
    /// names this Mac in the refusals.
    func chargeHere(_ control: Control, offered: Bool = false, mac: String = "This Mac") -> ControlOutcome {
        guard let limits, !remote else { return .refused(Self.noLimits) }
        let now = limits.read()
        if let now { observe(now) }
        if offered, let why = chargeRefusal(control, limit: now, mac: mac) { return .refused(why) }
        switch control {
        case .chargeTopUp: return topUpHere(from: now, mac: mac)
        case .chargeCancel: return endTopUpHere(setting: nil, before: now)
        case .chargeLimit: return limitChargeHere(from: now, mac: mac)
        default: return .refused("\(control.name) isn't a charge control")
        }
    }

    /// Reads the limit, keeping the last one read when the read fails.
    private func readLimit() {
        if let read = limits?.read() { observe(read) }
    }

    /// A read that succeeded.
    private func observe(_ read: Int) {
        limit = read
        limitUnread = false
    }

    /// What a write's readback says, a failed one included: `limit` is unknown until a read succeeds.
    private func readBack(_ after: Int?) {
        limit = after
        limitUnread = after == nil
    }

    /// Saves the limit to put back before it writes, so a Fleet that stops mid-press still puts it back, and drops it
    /// again only when macOS refused the write and the limit reads on: nothing changed that needs putting back. A cap
    /// that is off, or may be off, keeps it, and the unplug puts it back. `before` is the limit read at the press.
    private func topUpHere(from before: Int?, mac: String) -> ControlOutcome {
        guard let limits else { return .refused(Self.noLimits) }
        guard !toppingUp else { return .refused("A top-up is already on") }
        guard let back = before else { return .refused(Self.unread(mac)) }
        guard back < 100 else { return .refused(Self.off(mac)) }
        keepRestore(back)
        let wrote = limits.write(100)
        let after = limits.read()
        readBack(after)
        if wrote == .refused, let after, after < 100 { keepRestore(nil) }
        switch Self.came(wrote, asked: 100, before: before, after: after) {
        case .ran: return .ran("Charging to 100%; the limit goes back to \(back)% when it's unplugged")
        case .refused: return .refused("macOS didn't turn the limit off")
        case .unsure:
            return .unsure(wrote == .refused ? "macOS didn't turn the limit off, but it \(Self.reads(after))"
                                             : "macOS took the top-up, but the limit \(Self.reads(after))")
        }
    }

    /// The limit a top-up puts back, here and in the defaults so a relaunch mid top-up still puts it back; nil ends
    /// the top-up.
    private func keepRestore(_ pct: Int?) {
        topUp.restore = pct
        if let pct { defaults?.set(pct, forKey: Self.restoreKey) } else { defaults?.removeObject(forKey: Self.restoreKey) }
    }

    /// Ends a top-up early (Cancel top-up, `before` the limit read at the press), or after unplugging (`setting` the
    /// saved limit), by setting the saved limit again. The top-up ends only when the cap reads on, or, with no
    /// readback, when macOS took the write. Otherwise it stays on: the row still offers Cancel top-up, and each
    /// unplugged reading tries again. A Mac that can't set a limit ends it at once, so it never holds a top-up it
    /// can't end. The press ran when the limit reads back as set; an ended top-up is never a plain refusal, since
    /// Fleet's own state changed.
    @discardableResult
    private func endTopUpHere(setting pct: Int?, before: Int? = nil) -> ControlOutcome {
        guard !remote else { return .refused(Self.noLimits) }
        guard let back = pct ?? topUp.restore else { return .refused("No top-up is on") }
        guard let limits else {
            keepRestore(nil)
            return .unsure("The top-up ended, but macOS didn't take the \(back)% limit")
        }
        let wrote = limits.write(back)
        let after = limits.read()
        readBack(after)
        let ended = after.map { $0 < 100 } ?? (wrote == .took)
        if ended { keepRestore(nil) }
        let came = Self.came(wrote, asked: back, before: before, after: after)
        if came == .ran { return .ran("Top-up ended; the limit is \(back)% again") }
        if ended { return .unsure("The top-up ended, but the \(back)% limit \(Self.reads(after))") }
        if came == .refused { return .refused("macOS didn't take the \(back)% limit; the top-up is still on") }
        switch wrote {
        case .partly: return .unsure("macOS set the \(back)% limit but didn't turn it on; the top-up is still on")
        case .took: return .unsure("macOS took the \(back)% limit, but it reads off; the top-up is still on")
        case .refused: return .unsure("macOS didn't take the \(back)% limit, and it \(Self.reads(after)); the top-up is still on")
        }
    }

    /// `before` is the limit read at the press.
    private func limitChargeHere(from before: Int?, mac: String) -> ControlOutcome {
        guard let limits else { return .refused(Self.noLimits) }
        guard let before else { return .refused(Self.unread(mac)) }
        guard before >= 100 else { return .refused(Self.already(before)) }
        let asked = ChargeLimit.standard
        let wrote = limits.write(asked)
        let after = limits.read()
        readBack(after)
        switch Self.came(wrote, asked: asked, before: before, after: after) {
        case .ran: return .ran("Limit on at \(asked)%")
        case .refused: return .refused("macOS didn't take the \(asked)% limit")
        case .unsure:
            switch wrote {
            case .took: return .unsure("macOS took the \(asked)% limit, but it \(Self.reads(after))")
            case .partly: return .unsure("macOS set the \(asked)% limit but didn't turn it on")
            case .refused: return .unsure("macOS didn't take the \(asked)% limit")
            }
        }
    }

    private static let noLimits = "Fleet can't read or set the charge limit here"
    private static func unread(_ mac: String) -> String { "Fleet couldn't read \(mac)'s charge limit" }
    private static func off(_ mac: String) -> String { "The limit is off, so \(mac) already charges to 100%" }
    private static func already(_ pct: Int) -> String { "The limit is already \(pct)%" }

    /// What a write of `asked` came to, by how far macOS took it and what the limit reads after it. It ran only when
    /// macOS took all of it and the limit reads `asked`, and it was refused only when macOS refused its first call and
    /// the limit reads as it did `before`. Anything else may have run, a limit set but not turned on among them.
    private static func came(_ wrote: ChargeWrite, asked: Int, before: Int?, after: Int?) -> ControlOutcome.Kind {
        switch wrote {
        case .took: after == asked ? .ran : .unsure
        case .partly: .unsure
        case .refused: after != nil && after == before ? .refused : .unsure
        }
    }

    /// How the limit read back after a write: "reads 80%", "reads off", or "didn't read back".
    private static func reads(_ pct: Int?) -> String {
        guard let pct else { return "didn't read back" }
        return pct >= 100 ? "reads off" : "reads \(pct)%"
    }

    /// Why the Limit row wouldn't offer this press now, or nil when it would: the buttons BatteryView's chargeLimit
    /// shows, by the store's last read of the limit. `mac` names this Mac.
    func chargeRefusal(_ control: Control, mac: String = "This Mac") -> String? { chargeRefusal(control, limit: limit, mac: mac) }

    private func chargeRefusal(_ control: Control, limit: Int?, mac: String) -> String? {
        guard let r = reading else { return "Fleet hasn't read \(mac)'s battery yet" }
        switch control {
        case .chargeTopUp:
            if toppingUp { return "A top-up is already on" }
            guard let limit else { return Self.unread(mac) }
            if limit >= 100 { return Self.off(mac) }
            if !r.external { return "\(mac) isn't on the charger" }
        case .chargeCancel:
            if !toppingUp { return "No top-up is on" }
        case .chargeLimit:
            if toppingUp { return "A top-up is on; Cancel top-up puts the limit back" }
            guard let limit else { return Self.unread(mac) }
            if limit < 100 { return Self.already(limit) }
        default:
            return "\(control.name) isn't a charge control"
        }
        return nil
    }

    // MARK: energy users, only while the popover shows

    func popoverOpened() {
        guard !remote else { return }
        refreshSaver()
        liveTimer?.invalidate()
        liveTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let r = Self.read() else { return }
                self.recordOpen(r, power: SMCPower.read(), now: .now)
            }
        }
        topTask?.cancel()
        topTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let data = await Readers.run("/usr/bin/top", ["-l", "2", "-n", "10", "-stats", "pid,command,power", "-o", "power"], timeout: 15) else { return }
                guard !Task.isCancelled else { return }
                self?.users = EnergyUser.parse(top: String(decoding: data, as: UTF8.self))
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    func popoverClosed() {
        liveTimer?.invalidate()
        liveTimer = nil
        topTask?.cancel()
        topTask = nil
    }

    // MARK: IOKit

    /// This Mac's battery; nil on iOS.
    static func read() -> BatteryReading? {
        #if os(macOS)
        guard let battery = properties("AppleSmartBattery") else { return nil }
        return BatteryReading.parse(battery: battery, pack: properties("AppleSmartBatteryPack"))
        #else
        return nil
        #endif
    }

    #if os(macOS)
    private static func properties(_ cls: String) -> [String: Any]? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(cls))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dict = props?.takeRetainedValue() as? [String: Any] else { return nil }
        return dict
    }
    #endif
}

extension BatteryStore {
    /// What the Battery popover and item read, as one value: `state` takes it, `apply` shows it in another copy of the
    /// popover. A stored property in neither this nor `localOnly` fails a test, so nothing the popover shows can be
    /// left out of it.
    struct State: Codable, Equatable {
        var reading: BatteryReading?
        var recent: [BatterySample]
        var day: [BatterySample]
        var week: [BatteryHour]
        var days: [BatteryHour]
        var updatedAt: Date?
        var limit: Int?
        var gauging: Bool
        var topUp: ChargeTopUp
        var saver: SaverState?
        var awake: AwakeState?
    }

    /// What reads and writes on this Mac (timers, readers, the log, the archive, macOS's charge limit and whether its
    /// last readback failed, the alerts), the minute's energy tally, a press of the mode row while it runs and until saver
    /// reads what it set, `top`'s
    /// energy users, which stay with this Mac's popover: another copy shows each minute's recorded top five from `day`
    /// instead, who runs its presses (`controlRunner`), whether this copy is the phone's (`remote`), and the SMC's last
    /// 10 minutes (`live`), where another copy draws `recent`.
    static let localOnly: Set<String> = [
        "weekReadAt", "daysKept", "daysReadAt", "users", "energy", "timer", "topTask", "alerts", "log", "archive", "limits",
        "limitUnread", "defaults", "saverReader", "awakeReader", "saverReading", "powerObserver", "saverRunning", "powerFailed", "fansFailed", "failedIn", "saverReadAgain", "saverPress", "lowPress", "saverRead", "remote",
        "controlRunner", "live", "liveTimer",
    ]

    var state: State {
        State(reading: reading, recent: recent, day: day, week: week, days: days, updatedAt: updatedAt, limit: limit,
              gauging: gauging, topUp: topUp, saver: saverPress == nil && lowPress == nil ? saver : saverRead, awake: awake)
    }

    /// Shows a battery read elsewhere. It reads, writes and alerts nothing.
    func apply(_ s: State) {
        if reading != s.reading { rolling { reading = s.reading } }
        recent = s.recent
        if day != s.day { day = s.day }
        if week != s.week { week = s.week }
        if days != s.days { days = s.days }
        updatedAt = s.updatedAt
        limit = s.limit
        gauging = s.gauging
        topUp = s.topUp
        take(s.saver)
        if awake != s.awake { awake = s.awake }
    }
}
