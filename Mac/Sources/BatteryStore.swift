import Foundation
import IOKit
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
    /// macOS's charge limit in percent, 100 while off, nil where there is none or before the first read.
    private(set) var limit: Int?
    private(set) var topUp: ChargeTopUp
    private let limits: (read: @MainActor () -> Int?, write: @MainActor (Int) -> Bool)?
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

    init(log: URL? = BatteryLog.url, archive: URL? = Archive.installed ? Archive.battery : nil, alerts: Alerts? = Alerts(),
         limits: (read: @MainActor () -> Int?, write: @MainActor (Int) -> Bool)? = (ChargeLimit.read, ChargeLimit.set), defaults: UserDefaults? = .standard,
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
         awake: AwakeState? = nil) {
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
        limit = ChargeLimit.standard
        self.reading = reading
        self.recent = recent
        self.day = day
        self.users = users
        week = BatteryMath.hours(day)
        updatedAt = now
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

    /// Whether this Mac has a battery at all.
    static var present: Bool {
        let s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard s != 0 else { return false }
        IOObjectRelease(s)
        return true
    }

    var state: BatteryReading.State? { reading?.state }

    var minutesLeft: (minutes: Double, averaged: Bool)? {
        reading.flatMap { BatteryMath.minutesLeft($0, recent: recent, now: (updatedAt ?? .now).timeIntervalSince1970) }
    }

    var minutesToFull: (minutes: Double, averaged: Bool)? {
        reading.flatMap { BatteryMath.minutesToFull($0, recent: recent, now: (updatedAt ?? .now).timeIntervalSince1970) }
    }

    var today: (wh: Double, onBattery: Double) {
        BatteryMath.today(day + recent.suffix(1), now: updatedAt ?? .now)
    }

    func start() {
        if let log { day = BatteryLog.load(from: log) }
        limit = limits?.read()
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
        guard let r = Self.read() else { return }
        record(r, now: now)
    }

    /// Takes one reading: keeps it, samples it, and checks the alarm.
    func record(_ r: BatteryReading, now: Date) {
        let t = now.timeIntervalSince1970
        if let was = reading, was.external != r.external { refreshSaver() }
        rolling { reading = r }
        updatedAt = now
        let sample = BatterySample(t: t, pct: r.pct, draw: (r.drawW * 10).rounded() / 10, batt: (r.batteryW * 10).rounded() / 10, ac: r.external)
        recent = recent.filter { t - $0.t <= 600 } + [sample]
        if let restore = topUp.afterReading(external: r.external) {
            endTopUp(setting: restore)
        }
        if (day.last.map { t - $0.t >= 60 } ?? true) {
            limit = limits?.read() ?? limit  // a minute's lag behind a change in System Settings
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

    /// One of the Macs item's readings of this Mac's Energy tab groups, every 10 seconds.
    func noteEnergy(_ groups: [(label: String, watts: Double)]) {
        energy.add(groups)
    }

    // MARK: battery saver

    /// Reads saver's mode and Adrafinil's state again, one read at a time; a read that changes nothing leaves them alone.
    func refreshSaver() {
        guard let saverReader, !saverReading else { return }
        saverReading = true
        let awakeReader = awakeReader
        Task {
            async let a = awakeReader?()
            let s = await saverReader()
            if s != saver { saver = s }
            if let at = s?.auto_ended { alerts?.outEnded(at) }
            let w = await a
            saverReading = false
            if w != awake { awake = w }
        }
    }

    /// The mode row's End check-in and End out: `saver off`, which ends Check-in and sets the battery power mode
    /// back to High, then a fresh read.
    func endCheckIn() async { await runSaver("off") }

    /// The mode row's Go out: `saver out`, which sets the battery power mode to Low, then a fresh read.
    func goOut() async { await runSaver("out") }

    /// The verb `saver` last ran from the mode row, while it runs.
    private(set) var saverRunning: String?

    private func runSaver(_ verb: String) async {
        guard saverReader != nil, saverRunning == nil else { return }
        saverRunning = verb
        let (exe, args) = SaverState.command(verb)
        _ = await Readers.run(exe.path, args, timeout: 40)
        saverRunning = nil
        refreshSaver()
    }

    // MARK: charge limit

    var toppingUp: Bool { topUp.restore != nil }

    var limitState: LimitState {
        reading.map { LimitState.of($0, limit: limit, toppingUp: toppingUp, day: day, now: (updatedAt ?? .now).timeIntervalSince1970) } ?? .none
    }

    /// Charges to full now and puts the current limit (or the standard one) back once the Mac is unplugged.
    func startTopUp() {
        guard let limits, !toppingUp else { return }
        let back = limit.flatMap { $0 < 100 ? $0 : nil } ?? ChargeLimit.standard
        guard limits.write(100) else { return }
        topUp.restore = back
        defaults?.set(back, forKey: Self.restoreKey)
        limit = limits.read() ?? 100
    }

    /// Ends a top-up early, or after unplugging, setting the saved limit again.
    func endTopUp(setting pct: Int? = nil) {
        guard let back = pct ?? topUp.restore else { return }
        _ = limits?.write(back)
        topUp.restore = nil
        defaults?.removeObject(forKey: Self.restoreKey)
        limit = limits?.read() ?? back
    }

    /// Turns the limit on at the standard 80% where it's off.
    func limitCharge() {
        guard let limits, limits.write(ChargeLimit.standard) else { return }
        limit = limits.read() ?? ChargeLimit.standard
    }

    // MARK: energy users, only while the popover shows

    func popoverOpened() {
        refreshSaver()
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
        topTask?.cancel()
        topTask = nil
    }

    // MARK: IOKit

    static func read() -> BatteryReading? {
        guard let battery = properties("AppleSmartBattery") else { return nil }
        return BatteryReading.parse(battery: battery, pack: properties("AppleSmartBatteryPack"))
    }

    private static func properties(_ cls: String) -> [String: Any]? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(cls))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dict = props?.takeRetainedValue() as? [String: Any] else { return nil }
        return dict
    }
}
