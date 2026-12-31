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
                if !v.isEmpty { values[m] = short(v.reduce(0, +) / Double(v.count)) }
            }
            return Bucket(t: Date(timeIntervalSince1970: t), values: values)
        }
    }

    /// An average to 4 digits, all a chart draws. With all 17, seven Macs' buckets passed the feed's 1 MB on 2026-12-30, and
    /// the phone got no load history for 7 hours.
    static func short(_ v: Double) -> Double {
        guard v != 0, v.isFinite else { return v }
        // Scaled by a whole power of ten, so the result is the nearest double to the short number and prints short.
        let digits = 3 - Int(log10(abs(v)).rounded(.down)), scale = pow(10, Double(abs(digits)))
        let out = digits >= 0 ? (v * scale).rounded() / scale : (v / scale).rounded() * scale
        return out.isFinite ? out : v  // the scale overflows at either end, and one NaN would stop the whole part's encoding
    }

    /// The bucket each range averages over: 10 seconds for 10 minutes, the raw minutes up to 2 hours, then 5 minutes, 10, an hour for 7 days,
    /// 6 hours for 30 days, and a day past that.
    static func bucketSize(_ r: TimeRange) -> TimeInterval {
        r == .m10 ? 10 : r <= .h2 ? 60 : r == .h12 ? 300 : r == .d1 ? 600 : r == .d7 ? 3600 : r == .d30 ? 21600 : 86400
    }

    /// The ranges whose buckets something draws: the ones Macs offers, and 30 minutes for the summary's sparklines. The others
    /// were a quarter of the feed's part.
    static let drawn = Set(TimeRange.live + [.m30])

    /// Every range from one set of records: its graph's buckets, when it's `drawn`, and its average CPU busy
    /// percent (nil with no records in it), keyed by the range's minutes.
    /// The ranges past 7 days come from `hourly`, each row one hour's average.
    static func summary(_ records: [Record], hourly: [Record] = [], now: Date) -> (buckets: [Int: [Bucket]], cpu: [Int: Double]) {
        var buckets: [Int: [Bucket]] = [:], cpu: [Int: Double] = [:]
        for r in TimeRange.allCases {
            let since = now.timeIntervalSince1970 - r.seconds
            let rows = (r > .d7 ? hourly : records).filter { $0.ts > since }
            if drawn.contains(r) { buckets[r.minutes] = Self.buckets(rows, size: bucketSize(r)) }
            let busy = rows.compactMap(\.busy)
            if !busy.isEmpty { cpu[r.minutes] = busy.reduce(0, +) / Double(busy.count) * 100 }
        }
        return (buckets, cpu)
    }

    /// The 10-minute range's buckets: `live`'s, and each metric the live ones lack within 30 seconds (Fleet just
    /// started, its reads failed, or they came without that field) from the minute records' `minutes`. A speed test
    /// is in one record of each, up to a minute apart, so it fills only where no live one is within 90 seconds.
    static func filled(_ live: [Bucket], from minutes: [Bucket]) -> [Bucket] {
        var out = Dictionary(live.map { ($0.t, $0) }, uniquingKeysWith: { a, _ in a })
        for m in minutes {
            let missing = m.values.filter { metric, _ in
                let near: TimeInterval = metric == .speedDown || metric == .speedUp ? 90 : 30
                return !live.contains { $0.values[metric] != nil && abs($0.t.timeIntervalSince(m.t)) <= near }
            }
            guard !missing.isEmpty else { continue }
            out[m.t, default: Bucket(t: m.t, values: [:])].values.merge(missing) { live, _ in live }
        }
        return out.values.sorted { $0.t < $1.t }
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

    /// The end of a command run on another Mac: its output as raw deflate, about an eighth of the size. A command that
    /// failed still fails.
    static let deflate = " | /usr/bin/python3 -c \"import sys,zlib;c=zlib.compressobj(9,zlib.DEFLATED,-15);"
        + "sys.stdout.buffer.write(c.compress(sys.stdin.buffer.read())+c.flush())\""

    /// `deflate`'s output back as it was; nil when it's cut short.
    static func inflate(_ data: Data) -> Data? {
        try? (data as NSData).decompressed(using: .zlib) as Data
    }

    /// What `command` prints on another Mac, packed on the way; nil when it doesn't answer, fails or prints nothing.
    static func packed(_ host: String, _ command: String, timeout: TimeInterval) async -> Data? {
        guard let data = await Readers.run("/usr/bin/ssh", ssh(host, "set -o pipefail; " + command + deflate), timeout: timeout),
              let plain = inflate(data), !plain.isEmpty else { return nil }
        return plain
    }

    /// A Mac's hourly rows for the last `hours` from `sample.py --hourly`: this Mac's own copy, or another's over ssh.
    static func hourly(ssh: String?, hours: Double) async -> [Record]? {
        let script = "~/\(Readers.macLoadPath)/sample.py --hourly \(Int(hours))"
        let out = if let ssh {
            await packed(ssh, "/usr/bin/python3 " + script, timeout: 120)
        } else {
            await Readers.run("/bin/sh", ["-c", "/usr/bin/python3 " + script], timeout: 120)
        }
        guard let out else { return nil }
        return parse(String(decoding: out, as: UTF8.self))
    }

    /// Another Mac's records from the last `hours`, through its own `sample.py --dump` over ssh; nil when it doesn't answer.
    static func remote(ssh: String, hours: Double) async -> [Record]? {
        let cmd = "/usr/bin/python3 ~/\(Readers.macLoadPath)/sample.py --dump \(String(format: "%.2f", hours))"
        guard let data = await packed(ssh, cmd, timeout: hours > 1 ? 180 : 60) else { return nil }
        return parse(String(decoding: data, as: UTF8.self))
    }
}

extension LoadHistory.Record {
    /// One of Fleet's own readings of a Mac as the minute record sample.py would write then, field for field, so the
    /// 10-minute range draws the same measures as the others: load is the 1-minute one, and memory is what's used of the
    /// RAM. Nil for a Mac that didn't answer, whose entry is an older reading. A speed test counts once, in the
    /// first reading after it ran.
    init?(_ mac: MacsReading.Mac, at t: Double, after last: Double?) {
        guard mac.reachable, mac.stale_s == nil, let r = mac.readings else { return nil }
        self.init(ts: t)
        if let user = r.cpu?.user, let system = r.cpu?.system { busy = (user + system) / 100 }
        if let load = (r.cpu?.load ?? mac.load)?.first, let cores = mac.cores, cores > 0 { per_core = load / Double(cores) }
        if let m = r.memory {
            if let total = m.total, total > 0, let app = m.app, let wired = m.wired, let compressed = m.compressed {
                mem_used = (app + wired + compressed) / total * 100
            }
            swap_gb = m.swap_used.map { $0 / 1_073_741_824 }
        }
        gpu = r.gpu?.util
        cpu_temp = r.sensors?.cpu_temp
        gpu_temp = r.sensors?.gpu_temp
        fan_rpm = r.sensors?.fans?.map(\.rpm).max().map(Double.init)
        disk_free_gb = r.disk?.free.map { $0 / 1e9 }
        disk_r = r.disk?.read_mbps.map { $0 * 1e6 }
        disk_w = r.disk?.write_mbps.map { $0 * 1e6 }
        net_rx = r.network?.down_bps
        net_tx = r.network?.up_bps
        cpu_w = r.power?.cpu_w
        gpu_w = r.power?.gpu_w
        sys_w = r.power?.sys_w
        in_w = r.power?.sys_in_w
        wifi_rssi = r.network?.wifi?.rssi.map(Double.init)
        if let test = r.network?.speedtest, test.error == nil, let last, test.t > last {
            speed_down = test.down_bps
            speed_up = test.up_bps
        }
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
