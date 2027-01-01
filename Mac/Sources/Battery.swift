import Foundation

/// One read of the battery from IOKit's AppleSmartBattery, plus the temperature and raw charge
/// that newer macOS keeps only on its AppleSmartBatteryPack child. Units are converted on parse:
/// volts, amps (positive while charging), watts, °C, mAh.
struct BatteryReading: Codable, Equatable, Sendable {
    struct Adapter: Codable, Equatable, Sendable { var name: String; var watts: Double; var volts: Double?; var amps: Double? }

    var pct: Int
    var external: Bool
    var charging: Bool
    var full: Bool
    var remainingMAh: Double?
    var maxMAh: Double?
    var designMAh: Double?
    var cycles: Int?
    var volts: Double
    var amps: Double
    var celsius: Double?
    /// macOS's own estimate in minutes (what `pmset -g batt` prints), nil while it's still calculating.
    var macMinutes: Int?
    var adapter: Adapter?
    /// PowerTelemetryData's SystemLoad, or SystemPowerIn: the system's draw while on the charger.
    var telemetryW: Double?
    /// ChargerData.NotChargingReason, kept for the record; its bits aren't documented.
    var notChargingReason: Int?
    /// The strongest adapter plugged in, from AppleRawAdapterDetails, which lists every USB-C source: with a display
    /// and the 140 W adapter both plugged in, macOS sometimes takes the display's 96 W (Nova, 2026-12-10).
    var strongestW: Double? = nil

    /// Nova's own charger. Below it on the charger, a busy Mac draws past the adapter and drains or stops
    /// charging: at 6% on a display's 96 W on 2026-12-10 it sat at 86 W and gained 1% in 45 minutes.
    static let fullW: Double = 140
    /// On the charger at under fullW: a weaker charger, a display's USB-C power, or a 140 W adapter on a cable
    /// that carries less (60 W on 2026-12-08). The Battery item's bolt turns amber.
    var shortW: Double? {
        guard external, let w = adapter?.watts, w < Self.fullW else { return nil }
        return w
    }
    /// A stronger adapter that's plugged in and unused, in watts.
    var unusedW: Double? {
        guard let w = adapter?.watts, let s = strongestW, s > w + 1 else { return nil }
        return s
    }

    /// Signed: positive while charging, negative while the battery feeds the system.
    var batteryW: Double { volts * amps }
    /// What the whole Mac draws now. On the charger that's the telemetry; on battery it's the battery's drain.
    var drawW: Double {
        if external, let t = telemetryW, t > 0 { return t }
        return max(0, -batteryW)
    }
    var remainingWh: Double? { remainingMAh.map { $0 * volts / 1000 } }
    var fullWh: Double? { maxMAh.map { $0 * volts / 1000 } }
    var health: Double? {
        guard let m = maxMAh, let d = designMAh, d > 0 else { return nil }
        return m / d * 100
    }

    enum State: String, Sendable { case ac, charging, battery, draining }

    /// Draining means the battery gives more than 1.2 W (about 100 mA) while plugged in.
    var state: State {
        if !external { return .battery }
        if charging, amps > 0 { return .charging }
        if amps < -0.1 { return .draining }
        return .ac
    }

    var discharging: Bool { state == .battery || state == .draining }
    /// Charging while macOS already shows 100%: it shows 100 a few percent below the battery's true full
    /// (7435 of 7639 mAh on 2026-11-23) and refills that headroom after the charger has covered a load past it.
    var toppingOff: Bool { state == .charging && pct >= 100 }

    // MARK: parse

    /// Whether an AppleSmartBattery entry is a real battery. A Mac Studio has the entry too, with
    /// `BatteryInstalled` false and every reading 0 (Forge, 2026-12-15).
    static func installed(_ b: [String: Any]) -> Bool { bool(b["BatteryInstalled"]) != false }

    static func parse(battery b: [String: Any], pack: [String: Any]?) -> BatteryReading? {
        guard installed(b) else { return nil }
        let data = b["BatteryData"] as? [String: Any] ?? [:]
        let packData = pack?["BatteryData"] as? [String: Any] ?? [:]
        func first(_ key: String, in dicts: [[String: Any]]) -> Double? {
            for d in dicts { if let v = number(d[key]) { return v } }
            return nil
        }
        guard let pct = first("CurrentCapacity", in: [b, data, packData]) else { return nil }
        let telemetry = b["PowerTelemetryData"] as? [String: Any] ?? [:]
        let load = number(telemetry["SystemLoad"]) ?? 0, powerIn = number(telemetry["SystemPowerIn"]) ?? 0
        let ad = b["AdapterDetails"] as? [String: Any]
        let adapter: Adapter? = ad.flatMap { ad in
            guard let w = number(ad["Watts"]), w > 0 else { return nil }
            return Adapter(name: (ad["Name"] as? String) ?? (ad["Description"] as? String) ?? "Adapter",
                           watts: w, volts: number(ad["AdapterVoltage"]).map { $0 / 1000 }, amps: number(ad["Current"]).map { $0 / 1000 })
        }
        let raw = (b["AppleRawAdapterDetails"] as? [[String: Any]] ?? []).compactMap { number($0["Watts"]) }
        // 65535 means macOS is still working out its estimate.
        let minutes = number(b["TimeRemaining"]).map(Int.init).flatMap { (1..<6000).contains($0) ? $0 : nil }
        let charger = b["ChargerData"] as? [String: Any]
        return BatteryReading(
            pct: Int(pct),
            external: bool(b["ExternalConnected"]) ?? false,
            charging: bool(b["IsCharging"]) ?? bool(charger?["IsCharging"]) ?? false,
            full: bool(b["FullyCharged"]) ?? false,
            remainingMAh: first("AppleRawCurrentCapacity", in: [b, packData]) ?? number(data["RemainingCapacity"]),
            maxMAh: first("AppleRawMaxCapacity", in: [b]) ?? first("NominalChargeCapacity", in: [b, data, packData]),
            designMAh: first("DesignCapacity", in: [b, data, packData]),
            cycles: number(b["CycleCount"]).map(Int.init),
            volts: (number(b["Voltage"]) ?? number(b["AppleRawBatteryVoltage"]) ?? 0) / 1000,
            amps: (number(b["InstantAmperage"]) ?? number(b["Amperage"]) ?? 0) / 1000,
            celsius: first("Temperature", in: [b, packData]).map { $0 / 100 },
            macMinutes: minutes.flatMap { $0 > 0 && $0 < 65535 ? $0 : nil },
            adapter: (bool(b["ExternalConnected"]) ?? false) ? adapter : nil,
            telemetryW: max(load, powerIn) > 0 ? max(load, powerIn) / 1000 : nil,
            notChargingReason: number(charger?["NotChargingReason"]).map(Int.init),
            strongestW: raw.max())
    }

    /// IOKit hands back signed currents as 64-bit two's complement, and a plist read of
    /// `ioreg -a` gives them as unsigned: both come out signed here.
    static func number(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let type = String(cString: n.objCType)
        if type == "Q" || type == "L" { return Double(Int64(bitPattern: n.uint64Value)) }
        if type == "d" || type == "f" { return n.doubleValue }
        return Double(n.int64Value)
    }

    static func bool(_ v: Any?) -> Bool? {
        if let b = v as? Bool { return b }
        return (v as? NSNumber).map { $0.intValue != 0 }
    }
}

/// One reading kept for averages and graphs: every 10 seconds in memory, one a minute on disk.
struct BatterySample: Codable, Equatable, Sendable {
    var t: Double
    var pct: Int
    /// System draw in watts.
    var draw: Double
    /// Battery power in watts, positive while charging.
    var batt: Double
    var ac: Bool
    /// The minute's top five energy users, largest first, from the Macs item's Energy tab readings
    /// (EnergyTally). Nil in samples from before 2026-11-25 and in a minute with no reading.
    var top: [EnergyShare]? = nil
    /// The adapter's watts on the charger. Nil off the charger and in samples from before 2026-12-10.
    var adapter: Double? = nil

    /// On the charger at under BatteryReading.fullW.
    var short: Bool { ac && (adapter.map { $0 < BatteryReading.fullW } ?? false) }
}

/// One energy user in a minute sample: a process group's label, as the Macs item's Energy tab names it,
/// and its average watts over the minute.
struct EnergyShare: Codable, Equatable, Sendable {
    var n: String
    var w: Double
}

/// The Macs item's Energy tab groups for this Mac, added up between minute samples. menu.py reads each
/// process's energy counter (rusage's ri_energy_nj) over a 0.8 s window in every 10-second read Fleet
/// already makes, so this costs nothing beyond that read. It can't see other users' processes, so
/// WindowServer and root daemons are missing, and the five never add up to the whole draw.
struct EnergyTally: Equatable, Sendable {
    private(set) var watts: [String: Double] = [:]
    private(set) var reads = 0

    mutating func add(_ groups: [(label: String, watts: Double)]) {
        reads += 1
        for g in groups where g.watts > 0 { watts[g.label, default: 0] += g.watts }
    }

    /// The top `count` by average over the reads (a group missing from a read counts 0 there), rounded to
    /// 0.1 W, under 0.1 W left out. Nil with no reads.
    func top(_ count: Int = 5) -> [EnergyShare]? {
        guard reads > 0 else { return nil }
        // In steps with types: Xcode 26 can't type-check it as one expression.
        let n = Double(reads)
        let shares: [EnergyShare] = watts.map { (label: String, sum: Double) -> EnergyShare in
            EnergyShare(n: label, w: (sum / n * 10).rounded() / 10)
        }
        let kept = shares.filter { $0.w >= 0.1 }
        let sorted = kept.sorted { (a: EnergyShare, b: EnergyShare) -> Bool in a.w != b.w ? a.w > b.w : a.n < b.n }
        return Array(sorted.prefix(count))
    }
}

/// One hour of battery samples, for the 7-day graphs.
struct BatteryHour: Codable, Equatable, Identifiable, Sendable {
    var t: Date
    /// Average and highest draw in watts.
    var draw: Double
    var peak: Double
    /// Lowest, highest and last charge in the hour.
    var low: Int
    var high: Int
    var last: Int
    /// The share of the hour's samples taken off the charger, 0 to 1.
    var onBattery: Double
    /// The share taken on the charger at under BatteryReading.fullW, 0 to 1.
    var short: Double = 0
    var id: Double { t.timeIntervalSince1970 }
}

enum BatteryMath {
    static let window: Double = 300

    /// Samples grouped into local clock hours (or `size`-second spans, such as days), oldest first; one with no
    /// samples is left out.
    static func hours(_ samples: [BatterySample], size: Double = 3600) -> [BatteryHour] {
        let offset = Double(TimeZone.current.secondsFromGMT())
        var groups: [Double: [BatterySample]] = [:]
        for s in samples { groups[((s.t + offset) / size).rounded(.down) * size - offset, default: []].append(s) }
        return groups.keys.sorted().map { start in
            let g = groups[start]!.sorted { $0.t < $1.t }
            return BatteryHour(t: Date(timeIntervalSince1970: start), draw: g.map(\.draw).reduce(0, +) / Double(g.count),
                               peak: g.map(\.draw).max()!, low: g.map(\.pct).min()!, high: g.map(\.pct).max()!,
                               last: g.last!.pct, onBattery: Double(g.filter { !$0.ac }.count) / Double(g.count),
                               short: Double(g.filter(\.short).count) / Double(g.count))
        }
    }

    /// The top `count` energy users across samples, by average watts over the samples that name any,
    /// for asking what drew power in an hour.
    static func topUsers(_ samples: [BatterySample], count: Int = 5) -> [EnergyShare] {
        let named = samples.compactMap(\.top)
        guard !named.isEmpty else { return [] }
        var sums: [String: Double] = [:]
        for top in named { for u in top { sums[u.n, default: 0] += u.w } }
        return sums.map { EnergyShare(n: $0.key, w: ($0.value / Double(named.count) * 10).rounded() / 10) }
            .sorted { $0.w != $1.w ? $0.w > $1.w : $0.n < $1.n }
            .prefix(count).map { $0 }
    }

    /// Minutes left while discharging: remaining Wh over the battery's average drain across the
    /// last 5 minutes, once 5 minutes of discharging samples exist. Before that, macOS's own
    /// estimate on battery, or the drain right now while draining on the charger.
    static func minutesLeft(_ r: BatteryReading, recent: [BatterySample], now: Double) -> (minutes: Double, averaged: Bool)? {
        guard r.discharging, let wh = r.remainingWh else { return nil }
        if let avg = average(recent, now: now, where: { $0.batt < 0 }) {
            return (wh / max(-avg, 0.1) * 60, true)
        }
        if r.state == .battery, let m = r.macMinutes { return (Double(m), false) }
        if r.batteryW < -0.5 { return (wh / -r.batteryW * 60, false) }
        return nil
    }

    struct Charge: Equatable, Sendable {
        let target: Int
        let minutes: Double
        let source: String
        var destination: String { target == 100 ? "full" : "\(target)%" }
        var time: String { "\(destination) in \(BatteryMath.words(minutes))" }
    }

    /// Reserve macOS's estimate for 100%. For a lower target use the watts going into the battery.
    static func charge(_ r: BatteryReading, to target: Int, recent: [BatterySample], now: Double) -> Charge? {
        if target == 100 {
            return minutesToFull(r, recent: recent, now: now).map {
                Charge(target: 100, minutes: $0.minutes, source: $0.averaged ? "5-min rate" : "macOS")
            }
        }
        guard r.state == .charging, (1..<100).contains(target), r.pct < target,
              let have = r.remainingWh, have >= 0, let full = r.fullWh else { return nil }
        let needed = full * Double(target) / 100 - have
        guard needed > 0 else { return nil }
        let avg = average(recent, now: now, where: { $0.ac && $0.batt > 0 })
            .flatMap { $0.isFinite && $0 > 0.1 ? $0 : nil }
        let rate = avg ?? r.batteryW
        guard rate.isFinite, rate > 0.1 else { return nil }
        let minutes = needed / rate * 60
        guard minutes < Double(Int.max) else { return nil }
        return Charge(target: target, minutes: minutes, source: avg == nil ? "current rate" : "5-min rate")
    }

    /// Minutes to full from macOS, falling back to the last 5 minutes' charge rate.
    static func minutesToFull(_ r: BatteryReading, recent: [BatterySample], now: Double) -> (minutes: Double, averaged: Bool)? {
        guard r.state == .charging else { return nil }
        // macOS's estimate first: charging slows near full (the current tapers once the cell reaches
        // its top voltage), which macOS models and a straight line at today's rate doesn't. At 87% the
        // straight line said 26 minutes where macOS said 41.
        if let m = r.macMinutes { return (Double(m), false) }
        guard let have = r.remainingWh, let full = r.fullWh else { return nil }
        if let avg = average(recent, now: now, where: { $0.batt > 0 }), avg > 0.1 {
            return (max(0, full - have) / avg * 60, true)
        }
        return nil
    }

    /// The mean battery watts over the last 5 minutes, only if every sample in that stretch
    /// matches and the stretch reaches back the full 5 minutes.
    static func average(_ recent: [BatterySample], now: Double, where match: (BatterySample) -> Bool) -> Double? {
        var run: [BatterySample] = []
        for s in recent.reversed() {
            guard match(s) else { break }
            run.append(s)
        }
        guard let oldest = run.last, now - oldest.t >= window - 5 else { return nil }
        let span = run.filter { now - $0.t <= window }
        guard !span.isEmpty else { return nil }
        return span.map(\.batt).reduce(0, +) / Double(span.count)
    }

    /// Samples averaged by 10 seconds, each at its last sample's time with that sample's charge and charger, so the
    /// stretch the popover read every 2 seconds weighs the same as the rest.
    static func tens(_ samples: [BatterySample]) -> [BatterySample] {
        Dictionary(grouping: samples) { ($0.t / 10).rounded(.down) }.values.compactMap { g in
            guard var s = g.max(by: { $0.t < $1.t }) else { return nil }
            s.draw = g.map(\.draw).reduce(0, +) / Double(g.count)
            s.batt = g.map(\.batt).reduce(0, +) / Double(g.count)
            return s
        }
        .sorted { $0.t < $1.t }
    }

    /// Watt-hours the Mac used since midnight and seconds it spent on battery, from minute samples.
    /// Gaps over 3 minutes (asleep, or Fleet not running) count as nothing.
    static func today(_ samples: [BatterySample], now: Date, calendar: Calendar = .current) -> (wh: Double, onBattery: Double) {
        let start = calendar.startOfDay(for: now).timeIntervalSince1970
        let day = samples.filter { $0.t >= start }
        var wh = 0.0, off = 0.0
        for (a, b) in zip(day, day.dropFirst()) {
            let dt = b.t - a.t
            guard dt > 0, dt <= 180 else { continue }
            wh += a.draw * dt / 3600
            if !a.ac { off += dt }
        }
        return (wh, off)
    }

    /// "1:10" for 70 minutes.
    static func clock(_ minutes: Double) -> String {
        let m = max(0, Int(minutes.rounded()))
        return "\(m / 60):" + String(format: "%02d", m % 60)
    }

    /// "1.1h" for 70 minutes, "25m" under an hour.
    static func words(_ minutes: Double) -> String {
        let m = max(0, Int(minutes.rounded()))
        return m >= 60 ? Format.hours(Double(m)) : "\(m)m"
    }
}

/// The low-battery notifications at 30, 10, 5 and 2 minutes left, each once per discharge.
/// Crossing two marks at once posts only the lower one. A discharge ends once the Mac has
/// stopped discharging for 3 minutes, so a brief charge between drains doesn't re-arm them.
struct BatteryAlarm: Codable, Equatable {
    static let marks = [30, 10, 5, 2]
    var fired: [Int] = []
    var calmSince: Double?

    mutating func update(discharging: Bool, minutesLeft: Double?, now: Double) -> Int? {
        guard discharging else {
            if calmSince == nil { calmSince = now }
            if let c = calmSince, now - c >= 180 { fired = [] }
            return nil
        }
        calmSince = nil
        guard let m = minutesLeft else { return nil }
        let crossed = Self.marks.filter { m <= Double($0) }
        guard let lowest = crossed.min(), !fired.contains(lowest) else { return nil }
        fired = Array(Set(fired + crossed)).sorted(by: >)
        return lowest
    }
}

/// The battery's minute samples on disk: the last 24 hours at ~/.local/state/fleet/battery.jsonl for the
/// graphs, and every sample ever in day files under Archive.history's battery/.
enum BatteryLog {
    static let url = Readers.home.appendingPathComponent(".local/state/fleet/battery.jsonl")

    static func load(from url: URL = url, now: Date = .now) -> [BatterySample] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        let cutoff = now.timeIntervalSince1970 - 86400
        return text.split(separator: "\n").compactMap { try? decoder.decode(BatterySample.self, from: Data($0.utf8)) }
            .filter { $0.t >= cutoff }
    }

    /// Rewrites the whole file: at one line a minute, 24 hours is about 80 KB.
    static func save(_ samples: [BatterySample], to url: URL = url) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let lines = samples.compactMap { try? encoder.encode($0) }.compactMap { String(data: $0, encoding: .utf8) }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    /// The last 7 days of samples from the day files in `dir`, oldest first.
    static func week(in dir: URL, now: Date = .now) -> [BatterySample] {
        let cutoff = now.timeIntervalSince1970 - 7 * 86400
        let decoder = JSONDecoder()
        return (0...7).reversed().flatMap { d -> [BatterySample] in
            let url = Archive.dayFile(in: dir, at: now.addingTimeInterval(-Double(d) * 86400))
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
            return text.split(separator: "\n").compactMap { try? decoder.decode(BatterySample.self, from: Data($0.utf8)) }
        }
        .filter { $0.t >= cutoff }
    }

    /// One day's file in `dir` as one BatteryHour spanning the day, nil with no samples.
    static func dayTotal(in dir: URL, at t: Date) -> BatteryHour? {
        guard let text = try? String(contentsOf: Archive.dayFile(in: dir, at: t), encoding: .utf8) else { return nil }
        let decoder = JSONDecoder()
        let samples = text.split(separator: "\n").compactMap { try? decoder.decode(BatterySample.self, from: Data($0.utf8)) }
        return BatteryMath.hours(samples, size: 86400).first
    }

    /// Appends one sample to its day's file in `dir`, about 100 bytes a minute.
    static func archive(_ sample: BatterySample, in dir: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(sample) else { return }
        Archive.append(data, to: Archive.dayFile(in: dir, at: Date(timeIntervalSince1970: sample.t)))
    }
}

/// The processes using the most energy, from `top -l 2 -n 10 -stats pid,command,power -o power`.
/// The first sample has no interval behind it, so only the second block counts.
struct EnergyUser: Equatable, Sendable, Identifiable {
    var pid: Int
    var command: String
    var power: Double
    var id: Int { pid }

    static func parse(top: String) -> [EnergyUser] {
        let blocks = top.components(separatedBy: "\nPID ")
        guard blocks.count > 1, let last = blocks.last else { return [] }
        return last.split(separator: "\n").dropFirst().compactMap { line in
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 3, let pid = Int(parts[0]), let power = Double(parts[parts.count - 1]) else { return nil }
            return EnergyUser(pid: pid, command: parts[1..<(parts.count - 1)].joined(separator: " "), power: power)
        }
        .filter { $0.power > 0 }
    }
}
