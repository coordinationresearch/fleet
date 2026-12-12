import Foundation

/// mac-load's minute records (`sample.py`, one JSON line a minute in logs/load/yyyy-mm-dd.jsonl on each
/// Mac, kept forever), averaged into buckets for the Macs popover's graph, 30 minutes to 7 days; past that,
/// the same fields averaged by hour (`sample.py --hourly`), 30 days to 6 months.
enum LoadHistory {
    /// What a section chart can draw from the records. `cpu` is the busy share as a percent; the rest are the
    /// record's own units (percent, GB, °C, rpm, bytes per second, watts). The rates, watts, GPU temperature and fan
    /// speed start on 2026-11-27, when sample.py began recording them; Wi-Fi signal and speed tests on 2026-12-11.
    enum Metric: CaseIterable, Sendable {
        case cpu, perCore, mem, swap, gpu, cpuTemp, gpuTemp, fanRpm, diskFree, diskRead, diskWrite, netIn, netOut,
             cpuW, gpuW, sysW, inW, wifiRssi, speedDown, speedUp
    }

    struct Record: Decodable, Sendable {
        var ts: Double
        var busy: Double?
        var mem_used: Double?
        var gpu: Double?
        var per_core: Double?
        var swap_gb: Double?
        var cpu_temp: Double?
        var gpu_temp: Double?
        var fan_rpm: Double?
        var disk_free_gb: Double?
        var disk_r: Double?
        var disk_w: Double?
        var net_rx: Double?
        var net_tx: Double?
        var cpu_w: Double?
        var gpu_w: Double?
        var sys_w: Double?
        var in_w: Double?
        var wifi_rssi: Double?
        var speed_down: Double?
        var speed_up: Double?

        func value(_ m: Metric) -> Double? {
            switch m {
            case .cpu: busy.map { $0 * 100 }
            case .perCore: per_core
            case .mem: mem_used
            case .swap: swap_gb
            case .gpu: gpu
            case .cpuTemp: cpu_temp
            case .gpuTemp: gpu_temp
            case .fanRpm: fan_rpm
            case .diskFree: disk_free_gb
            case .diskRead: disk_r
            case .diskWrite: disk_w
            case .netIn: net_rx
            case .netOut: net_tx
            case .cpuW: cpu_w
            case .gpuW: gpu_w
            case .sysW: sys_w
            case .inW: in_w
            case .wifiRssi: wifi_rssi
            case .speedDown: speed_down
            case .speedUp: speed_up
            }
        }
    }

    /// One bucket's average of each metric, missing where no record in it had that field.
    struct Bucket: Equatable, Sendable, Identifiable {
        var t: Date
        var values: [Metric: Double]
        var cpu: Double? { values[.cpu] }
        var mem: Double? { values[.mem] }
        var gpu: Double? { values[.gpu] }
        var id: Double { t.timeIntervalSince1970 }
    }

    static let folder = Readers.macLoad.appendingPathComponent("logs/load")

    static func parse(_ text: String) -> [Record] {
        let d = JSONDecoder()
        return text.split(separator: "\n").compactMap { try? d.decode(Record.self, from: Data($0.utf8)) }
    }

    /// Records averaged into `size`-second buckets on local clock boundaries, oldest first.
    static func buckets(_ records: [Record], size: TimeInterval) -> [Bucket] {
        let offset = Double(TimeZone.current.secondsFromGMT())
        var groups: [Double: [Record]] = [:]
        for r in records { groups[((r.ts + offset) / size).rounded(.down) * size - offset, default: []].append(r) }
        return groups.keys.sorted().map { t in
            let g = groups[t]!
            var values: [Metric: Double] = [:]
            for m in Metric.allCases {
                let v = g.compactMap { $0.value(m) }
                if !v.isEmpty { values[m] = v.reduce(0, +) / Double(v.count) }
            }
            return Bucket(t: Date(timeIntervalSince1970: t), values: values)
        }
    }

    /// The bucket each range averages over: the raw minutes up to 2 hours, then 5 minutes, 10, an hour for 7 days,
    /// 6 hours for 30 days, and a day past that.
    static func bucketSize(_ r: TimeRange) -> TimeInterval {
        r <= .h2 ? 60 : r == .h12 ? 300 : r == .d1 ? 600 : r == .d7 ? 3600 : r == .d30 ? 21600 : 86400
    }

    /// Every range from one set of records: its graph's buckets and its average CPU busy
    /// percent (nil with no records in it), keyed by the range's minutes.
    /// The ranges past 7 days come from `hourly`, each row one hour's average.
    static func summary(_ records: [Record], hourly: [Record] = [], now: Date) -> (buckets: [Int: [Bucket]], cpu: [Int: Double]) {
        var buckets: [Int: [Bucket]] = [:], cpu: [Int: Double] = [:]
        for r in TimeRange.allCases {
            let since = now.timeIntervalSince1970 - r.seconds
            let rows = (r > .d7 ? hourly : records).filter { $0.ts > since }
            buckets[r.minutes] = Self.buckets(rows, size: bucketSize(r))
            let busy = rows.compactMap(\.busy)
            if !busy.isEmpty { cpu[r.minutes] = busy.reduce(0, +) / Double(busy.count) * 100 }
        }
        return (buckets, cpu)
    }

    /// This Mac's records from the last `hours`, read from its day files.
    static func local(hours: Double, now: Date = .now, folder: URL = folder) -> [Record] {
        let since = now.timeIntervalSince1970 - hours * 3600
        let days = Int((hours / 24).rounded(.up))
        return (0...days).reversed().flatMap { d -> [Record] in
            let url = Archive.dayFile(in: folder, at: now.addingTimeInterval(-Double(d) * 86400))
            return parse((try? String(contentsOf: url, encoding: .utf8)) ?? "")
        }
        .filter { $0.ts >= since }
    }

    /// Reuses the connection menu.py keeps open to that Mac (hostload.SHARED_SSH), since a new one over a slow link
    /// can take longer than the 8 seconds it gets.
    static func ssh(_ host: String, _ command: String) -> [String] {
        ["-o", "ConnectTimeout=8", "-o", "BatchMode=yes", "-o", "ControlMaster=no", "-o", "ControlPath=~/.ssh/cm-swiftbar-%r@%h", host, command]
    }

    /// A Mac's hourly rows for the last `hours` from `sample.py --hourly`: this Mac's own copy, or another's over ssh.
    static func hourly(ssh: String?, hours: Double) async -> [Record]? {
        let script = "~/\(Readers.macLoadPath)/sample.py --hourly \(Int(hours))"
        let out = if let ssh {
            await Readers.run("/usr/bin/ssh", Self.ssh(ssh, "/usr/bin/python3 " + script), timeout: 120)
        } else {
            await Readers.run("/bin/sh", ["-c", "/usr/bin/python3 " + script], timeout: 120)
        }
        guard let out else { return nil }
        return parse(String(decoding: out, as: UTF8.self))
    }

    /// Another Mac's records from the last `hours`, through its own `sample.py --dump` over ssh; nil when it doesn't answer.
    static func remote(ssh: String, hours: Double) async -> [Record]? {
        let cmd = "/usr/bin/python3 ~/\(Readers.macLoadPath)/sample.py --dump \(String(format: "%.2f", hours))"
        guard let data = await Readers.run("/usr/bin/ssh", Self.ssh(ssh, cmd), timeout: 60)
        else { return nil }
        return parse(String(decoding: data, as: UTF8.self))
    }
}

/// A bucket encodes as one array: its time in epoch seconds, then each metric in `Metric.allCases` order, null where the
/// bucket has none. A keyed object per bucket would make every Mac's history for every range several times larger.
extension LoadHistory.Bucket: Codable {
    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        t = Date(timeIntervalSince1970: try c.decode(Double.self))
        var values: [LoadHistory.Metric: Double] = [:]
        for m in LoadHistory.Metric.allCases where !c.isAtEnd {
            if let v = try c.decodeIfPresent(Double.self) { values[m] = v }
        }
        self.values = values
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(t.timeIntervalSince1970)
        // Metrics past the last one with a value are left off, so a bucket from before the newer fields stays short.
        let all = LoadHistory.Metric.allCases
        let last = all.lastIndex { values[$0] != nil } ?? -1
        for m in all.prefix(last + 1) { try c.encode(values[m]) }
    }
}
