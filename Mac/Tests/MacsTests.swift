import AppKit
import SwiftUI
import XCTest
@testable import Quotas

/// The Macs item and popover over S2's `menu.py json` (Fixtures/macs.json, a live run on 2026-11-23).
@MainActor
final class MacsTests: XCTestCase {
    func testAPopoverThePressClosedStaysClosed() {
        // The press closed it at 100, and the release's action 0.3 seconds later must not open it again.
        XCTAssertTrue(AppDelegate.sameClick(closed: 100, now: 100.3))
        // The next click opens it.
        XCTAssertFalse(AppDelegate.sameClick(closed: 100, now: 100.6))
    }

    func testLoadHistorySummaryAveragesEachRange() throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        // An hour at 20% busy, then the last 30 minutes at 80%.
        let records = (0..<90).map { m in
            LoadHistory.Record(ts: now.timeIntervalSince1970 - Double(89 - m) * 60, busy: m >= 60 ? 0.8 : 0.2, mem_used: 50, gpu: nil)
        }
        // Ten days of hourly rows at 50% for the ranges past 7 days.
        let hourly = (0..<240).map { h in
            LoadHistory.Record(ts: now.timeIntervalSince1970 - Double(240 - h) * 3600, busy: 0.5, mem_used: 50, gpu: nil)
        }
        let s = LoadHistory.summary(records, hourly: hourly, now: now)
        XCTAssertEqual(s.cpu[30] ?? 0, 80, accuracy: 1e-9)
        XCTAssertEqual(s.cpu[120] ?? 0, (60 * 20 + 30 * 80) / 90, accuracy: 1e-9)
        XCTAssertEqual(s.buckets[30]?.count, 30)
        XCTAssertEqual(s.cpu[TimeRange.d30.minutes] ?? 0, 50, accuracy: 1e-9)
        XCTAssertEqual(Set(s.buckets.keys), [10, 30, 120, 1440, 10080, 43200, 129_600], "12 hours and 6 months are in no picker")
        // A range saved before the picks narrowed lands on the nearest one.
        XCTAssertEqual(TimeRange.pick(30), .h2)
        XCTAssertEqual(TimeRange.pick(720), .d1)
        XCTAssertEqual(TimeRange.pick(TimeRange.d182.minutes), .d90)
    }

    func testAnAverageKeepsFourDigits() {
        let short = [84.08888888888889, 0.34444444444444444, 95_249_572.22, -54.4444, 5777.2222, 0, 0.0001234567].map(LoadHistory.short)
        XCTAssertEqual(short, [84.09, 0.3444, 95_250_000, -54.44, 5777, 0, 0.0001235])
        for v in [1e-306, .leastNonzeroMagnitude, .greatestFiniteMagnitude] { XCTAssertTrue(LoadHistory.short(v).isFinite) }
    }

    /// Macs and Battery offer 10 minutes before the ranges every picker has, and a saved 10 stays there only.
    func testOnlyMacsAndBatteryKeepTenMinutes() throws {
        XCTAssertEqual(TimeRange.live, [.m10] + TimeRange.picks)
        let name = "fleet-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        for key in ["runwayMinutes", "macsGraphMinutes", "batteryGraphMinutes", "pipelineRange"] { defaults.set(10, forKey: key) }
        TimeRange.migrateSaved(defaults)
        XCTAssertEqual(["runwayMinutes", "macsGraphMinutes", "batteryGraphMinutes", "pipelineRange"].map { defaults.integer(forKey: $0) }, [120, 10, 10, 120])
    }

    /// One of Fleet's own readings reads as the minute record sample.py would write then.
    func testAReadingMakesTheMinuteRecordsFields() throws {
        var mac = MacsReading.Mac(key: "A", name: "A", status: "busy", level: 0, per_core: 9)
        mac.cores = 10
        mac.load = [20, 90, 90]
        mac.readings = try JSONDecoder().decode(MacsReading.Readings.self, from: Data("""
        {"cpu": {"user": 40, "system": 20, "usage": 99}, "memory": {"total": 200, "app": 60, "wired": 20, "compressed": 20, "swap_used": 2147483648},
         "gpu": {"util": 30}, "sensors": {"cpu_temp": 70, "gpu_temp": 60, "fans": [{"name": "a", "rpm": 100}, {"name": "b", "rpm": 300}]},
         "power": {"cpu_w": 5, "gpu_w": 2, "sys_w": 50, "sys_in_w": 60}, "disk": {"free": 5e11, "read_mbps": 2, "write_mbps": 3},
         "network": {"down_bps": 7, "up_bps": 8, "wifi": {"rssi": -50}, "speedtest": {"t": 95, "down_bps": 300, "up_bps": 100}}}
        """.utf8))
        let r = try XCTUnwrap(LoadHistory.Record(mac, at: 100, after: 90))
        let want: [LoadHistory.Metric: Double] = [
            .cpu: 60, .perCore: 2, .mem: 50, .swap: 2, .gpu: 30, .cpuTemp: 70, .gpuTemp: 60, .fanRpm: 300, .diskFree: 500, .diskRead: 2e6,
            .diskWrite: 3e6, .netIn: 7, .netOut: 8, .cpuW: 5, .gpuW: 2, .sysW: 50, .inW: 60, .wifiRssi: -50, .speedDown: 300, .speedUp: 100,
        ]
        for m in LoadHistory.Metric.allCases { XCTAssertEqual(try XCTUnwrap(r.value(m), "\(m)"), try XCTUnwrap(want[m]), accuracy: 1e-6, "\(m)") }
        XCTAssertNil(LoadHistory.Record(mac, at: 100, after: 96)?.speed_down, "a speed test counts once")
        mac.stale_s = 12
        XCTAssertNil(LoadHistory.Record(mac, at: 100, after: 90), "a held reading is an older one")
    }

    /// The 10-minute range keeps Fleet's own readings, 10 minutes of them, and falls back to the minute records where
    /// Fleet has none.
    func testTenMinutesDrawsFleetsOwnReadings() throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func mac(_ busy: Double) throws -> MacsReading.Mac {
            var m = MacsReading.Mac(key: "A", name: "A", status: "busy", level: 0, per_core: 1)
            m.readings = try JSONDecoder().decode(MacsReading.Readings.self, from: Data("{\"cpu\": {\"user\": \(busy), \"system\": 0}}".utf8))
            return m
        }
        let s = MacsStore.remote()
        XCTAssertNil(s.buckets("A", .m10))
        XCTAssertNil(s.cpuBusy("A", .m10, now: now))
        s.noteLive([try mac(10)], at: now.addingTimeInterval(-700))
        for i in 0..<30 { s.noteLive([try mac(80)], at: now.addingTimeInterval(Double(i - 29) * 10)) }
        s.noteLive([try mac(0)], at: now)
        XCTAssertEqual(s.buckets("A", .m10)?.count, 30, "the one from before 10 minutes ago went, and a time already kept added nothing")
        XCTAssertEqual(try XCTUnwrap(s.cpuBusy("A", .m10, now: now)), 80, accuracy: 1e-9)
        XCTAssertNil(s.cpuBusy("A", .m10, now: now.addingTimeInterval(900)), "readings that stopped aren't the last 10 minutes")

        let live = [0.0, 10, 20].map { LoadHistory.Bucket(t: now.addingTimeInterval($0), values: [.cpu: 1]) }
        let minutes = [-70.0, -10, 50].map { LoadHistory.Bucket(t: now.addingTimeInterval($0), values: [.cpu: 2]) }
        XCTAssertEqual(LoadHistory.filled(live, from: minutes).map { $0.t.timeIntervalSince(now) }, [-70, 0, 10, 20], "only where no reading is within 30 s")
        let disk = [LoadHistory.Bucket(t: now.addingTimeInterval(-10), values: [.cpu: 2, .diskFree: 5]), .init(t: now, values: [.cpu: 2, .gpu: 3])]
        let mixed = LoadHistory.filled(live, from: disk)
        XCTAssertEqual(mixed.map { $0.t.timeIntervalSince(now) }, [-10, 0, 10, 20])
        XCTAssertEqual(mixed[0].values, [.diskFree: 5], "a field the live readings lack still comes from the minute records")
        XCTAssertEqual(mixed[1].values, [.cpu: 1, .gpu: 3])
    }

    /// The daily Mac reads its open Mac alone between full reads, so a Mac that didn't change adds no new reading.
    func testThePhoneNotesOnlyMacsThatChanged() throws {
        func mac(_ key: String, _ busy: Double) throws -> MacsReading.Mac {
            var m = MacsReading.Mac(key: key, name: key, status: "busy", level: 0, per_core: 1)
            m.readings = try JSONDecoder().decode(MacsReading.Readings.self, from: Data("{\"cpu\": {\"user\": \(busy), \"system\": 0}}".utf8))
            return m
        }
        let s = MacsStore.remote(), now = Date(timeIntervalSince1970: 1_000_000)
        for (i, a) in [10.0, 20, 30].enumerated() {
            s.apply(MacsStore.State(reading: MacsReading(macs: [try mac("A", a), try mac("B", 50)]),
                                    updatedAt: now.addingTimeInterval(Double(i) * 10), problem: nil, screenFailures: [:]))
        }
        XCTAssertEqual(s.buckets("A", .m10)?.count, 3)
        XCTAssertEqual(s.buckets("B", .m10)?.count, 1)
        // With each Mac's read time, an idle Mac reading the same values twice still adds both.
        let t = now.timeIntervalSince1970
        for i in 3..<5 {
            s.apply(MacsStore.State(reading: MacsReading(macs: [try mac("A", 30), try mac("B", 50)]),
                                    updatedAt: now.addingTimeInterval(Double(i) * 10), problem: nil, screenFailures: [:],
                                    liveAt: ["A": t + Double(i) * 10, "B": t + Double(i) * 10]))
        }
        XCTAssertEqual(s.buckets("A", .m10)?.count, 5)
        XCTAssertEqual(s.buckets("B", .m10)?.count, 3)
    }

    /// A minute record counts for its minute, as six 10-second readings do.
    func testTenMinuteAveragesWeighByTime() throws {
        let minutes = (0..<9).map { (t: Double($0) * 60, v: 20.0) }
        let live = (0..<6).map { (t: 540 + Double($0) * 10, v: 100.0) }
        XCTAssertEqual(try XCTUnwrap(TimeRange.timeMean(minutes + live, end: 600)), 28, accuracy: 1e-9)
        XCTAssertNil(TimeRange.timeMean([], end: 600))
    }

    func testLoadHistoryAveragesRecordsIntoBuckets() throws {
        let start = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 24, hour: 9))).timeIntervalSince1970
        let text = """
        {"ts": \(start + 10), "busy": 0.2, "mem_used": 40, "gpu": 0}
        {"ts": \(start + 70), "busy": 0.4, "mem_used": 50, "gpu": null}
        not json
        {"ts": \(start + 3700), "busy": null, "mem_used": 60}
        """
        let b = LoadHistory.buckets(LoadHistory.parse(text), size: 3600)
        XCTAssertEqual(b.count, 2)
        XCTAssertEqual(b[0].t.timeIntervalSince1970, start)
        XCTAssertEqual(try XCTUnwrap(b[0].cpu), 30, accuracy: 0.001)
        XCTAssertEqual(b[0].mem, 45)
        XCTAssertEqual(b[0].gpu, 0)
        XCTAssertNil(b[1].cpu)
        XCTAssertEqual(b[1].mem, 60)
    }

    /// The signal averages like any field; a speed test is in only the one record after it ran.
    func testWifiAndSpeedTestBuckets() {
        let text = """
        {"ts": 7200, "wifi_rssi": -70}
        {"ts": 7260, "wifi_rssi": -60, "speed_down": 300000000, "speed_up": 100000000}
        {"ts": 7320}
        """
        let b = LoadHistory.buckets(LoadHistory.parse(text), size: 60)
        XCTAssertEqual(b.map { $0.values[.wifiRssi] }, [-70, -60, nil])
        XCTAssertEqual(b.map { $0.values[.speedDown] }, [nil, 300_000_000, nil])
        XCTAssertEqual(b[1].values[.speedUp], 100_000_000)
    }


    func testArchiveLineDropsHistoriesAndPutsTimeFirst() throws {
        let json = Data(#"{"macs":[{"key":"Laptop"}],"histories":{"Laptop":[[1,2,3,4]]}}"#.utf8)
        let line = try XCTUnwrap(Archive.line(json, dropping: ["histories"], at: Date(timeIntervalSince1970: 0)))
        XCTAssertEqual(String(decoding: line, as: UTF8.self), #"{"at":"1970-01-01T00:00:00Z","macs":[{"key":"Laptop"}]}"#)
        XCTAssertNil(Archive.line(Data("[]".utf8), at: .now))
    }

    private func reading() throws -> MacsReading {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "macs", withExtension: "json"))
        return try JSONDecoder().decode(MacsReading.self, from: Data(contentsOf: url))
    }

    /// The fixture as plain JSON, so the tests check against whatever a fresh capture holds.
    private func raw() throws -> [[String: Any]] {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "macs", withExtension: "json"))
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try XCTUnwrap(doc["macs"] as? [[String: Any]])
    }

    func testFixtureDecodesEveryMacInOrder() throws {
        let r = try reading()
        let json = try raw()
        XCTAssertEqual(r.macs.map(\.key), ["Laptop", "Server"])
        XCTAssertEqual(r.macs.map(\.name), ["Atlas", "Ember"])
        XCTAssertEqual(r.macs.map(\.color), ["green", "teal"])
        let p = r.macs[0]
        XCTAssertEqual(p.role, "daily")
        XCTAssertEqual(p.here, true)
        XCTAssertEqual(r.macs.map(\.per_core), json.map { $0["per_core"] as? Double })
        XCTAssertEqual(r.macs.map(\.free_gb), json.map { $0["free_gb"] as? Double })
        XCTAssertTrue(p.reachable)
        XCTAssertEqual(p.readings?.cpu?.clusters?.map(\.label), ["P", "S"])
        XCTAssertEqual(p.readings?.cpu?.cores?.count, 18)
        XCTAssertNotNil(p.readings?.memory?.pressure)
        XCTAssertEqual(p.readings?.power?.adapter_w, 140)
        XCTAssertEqual(p.readings?.sensors?.thermal, "nominal")
        XCTAssertNotNil(p.readings?.network?.down_bps)
        XCTAssertEqual(p.readings?.network?.wifi?.band, "6")
        XCTAssertEqual(p.readings?.network?.wifi?.level, 1, "−71 dBm through Wi-Fi is weak")
        XCTAssertEqual(r.macs[1].readings?.network?.wifi?.level, 0, "Wi-Fi off the default route doesn't color")
        XCTAssertEqual(p.readings?.network?.speedtest?.rpm, 239)
        XCTAssertNotNil(p.readings?.disk?.read_mbps)
        XCTAssertFalse(p.placements == nil || p.mem_groups == nil || p.pressure == nil)
        XCTAssertEqual(r.histories?.keys.sorted(), ["Laptop", "Server"])
        XCTAssertEqual(r.series("Laptop", 1).count, r.histories?["Laptop"]?.count)
    }

    func testAnUnreachableMacDecodesWithItsIdentityOnly() throws {
        let json = #"""
        {"macs": [{"key": "Server", "name": "Ember", "role": "worker", "color": "teal", "symbol": "server.rack", "here": false,
                   "status": "unreachable", "level": 1, "per_core": null, "load_level": null, "free_gb": null, "free_level": null,
                   "trend": null, "badge": null, "error": "timed out after 4.5 s", "readings": null}],
         "histories": {}, "only": "Server", "menu": "/x/menu.py", "python": "/usr/bin/python3", "elapsed": 4.6}
        """#
        let r = try JSONDecoder().decode(MacsReading.self, from: Data(json.utf8))
        XCTAssertFalse(r.macs[0].reachable)
        XCTAssertEqual(MacsItemController.tooltip(r), "Ember: doesn't answer (timed out after 4.5 s)")
        XCTAssertTrue(MacsReading.alertNames(r).isEmpty)
    }

    func testOnlyReadingReplacesItsMac() throws {
        let r = try reading()
        var server = r.macs[1]
        server.per_core = 0.4
        let merged = r.merging(MacsReading(macs: [server]))
        XCTAssertEqual(merged.macs.map(\.per_core), [r.macs[0].per_core, 0.4])
        XCTAssertEqual(merged.histories, r.histories)
    }

    func testAQuietMacKeepsItsLastReading() throws {
        let entry = #"{"key": "Server", "name": "Ember", "status": "overloaded", "level": 2, "per_core": 12.51}"#
        let off = #"{"key": "Server", "name": "Ember", "status": "unreachable", "level": 1, "error": "timed out"}"#
        let json = #"{"macs": [\#(off)], "quiet": {"Server": {"ts": 100, "why": "Online on Tailscale, but SSH times out.", "entry": \#(entry), "reach": [[0, 3, 4], [600, 0, 2]]}}}"#
        let r = try JSONDecoder().decode(MacsReading.self, from: Data(json.utf8))
        let q = try XCTUnwrap(r.quiet?["Server"])
        XCTAssertFalse(r.macs[0].reachable)
        XCTAssertEqual(q.answered, 0.5)
        XCTAssertEqual(q.overloaded, "It was overloaded when it went quiet: 13 per core.")
        XCTAssertEqual([[0, 4, 4], [0, 1, 4], [0, 0, 4], [0, 0, 0], nil].map(ReachStrip.color),
                       [Theme.green, Theme.amber, Theme.red, Theme.track, Theme.track])
        // A popover read of the Mac once it answers clears what was known while it was quiet, and the reverse.
        let back = MacsReading(macs: [try XCTUnwrap(q.entry)])
        XCTAssertNil(r.merging(back).quiet?["Server"])
        XCTAssertEqual(back.merging(r).quiet?["Server"], q)
    }

    func testNumberLevels() throws {
        XCTAssertEqual([0.5, 1.99, 2, 3.99, 4, 9].map { MacsReading.level($0, 2, 4) }, [0, 0, 1, 1, 2, 2])
        XCTAssertEqual([40, 16, 15.9, 8, 7.9].map(MacsReading.freeLevel), [0, 0, 1, 1, 2])
        XCTAssertEqual([nil, "nominal", "fair", "serious", "critical"].map(MacsReading.thermalLevel), [0, 0, 0, 1, 2])
        typealias P = MacsReading.Readings.Power
        func note(_ p: P?) -> String? { MacsReading.batteryNote(p).map { "\($0.text) \($0.level)" } }
        XCTAssertNil(note(nil))
        XCTAssertNil(note(P(has_battery: true, on_battery: false, battery_pct: 80, charging: false)))
        XCTAssertNil(note(P(has_battery: false, on_battery: true, battery_pct: 80)))
        XCTAssertEqual(note(P(has_battery: true, on_battery: true, battery_pct: 62.4)), "62% battery 0")
        XCTAssertEqual(note(P(has_battery: true, on_battery: true, battery_pct: 15)), "15% battery 2")
        let r = try reading()
        let json = try raw()
        XCTAssertEqual(r.macs.map(\.loadLevel), json.map { $0["load_level"] as? Int })
        XCTAssertEqual(r.macs.map(\.freeLevel), json.map { $0["free_level"] as? Int })
        // menu.py's levels agree with the marks.
        XCTAssertEqual(r.macs.map(\.loadLevel), r.macs.map { MacsReading.level($0.per_core!, 2, 4) })
        XCTAssertEqual(r.macs.map(\.freeLevel), r.macs.map { MacsReading.freeLevel($0.free_gb!) })
        // Without menu.py's levels, the numbers decide.
        var m = r.macs[1]
        m.load_level = nil
        m.free_level = nil
        m.per_core = 4.2
        m.free_gb = 7
        XCTAssertEqual(m.loadLevel, 2)
        XCTAssertEqual(m.freeLevel, 2)
        XCTAssertEqual(MacsItemController.levelColor(0), .labelColor)
        XCTAssertEqual(MacsItemController.levelColor(1), .barAmber)
        XCTAssertEqual(MacsItemController.levelColor(2), .systemRed)
        // A list row's load number and CPU bar, from the bottleneck he asked about on 2026-12-22.
        XCTAssertEqual([nil, 0.7, 2.7, 5.3, 11].map { MachineRow<EmptyView>.loadLevel($0) }, [0, 0, 1, 2, 2])
        XCTAssertEqual([nil, 27, 74.9, 75, 89.9, 90, 100].map(MacsItem.cpuLevel), [0, 0, 0, 1, 1, 2, 2])
        XCTAssertEqual(UseBar.Fill.cpu(64).color, Color(nsColor: MacsItem.cpuColor))
        XCTAssertEqual(UseBar.Fill.cpu(95).color, Theme.red)
        XCTAssertEqual(UseBar.Fill.memory(80).color, Color(nsColor: .systemTeal), "normal memory never wears a warning's orange")
        XCTAssertEqual(UseBar.Fill.memory(81).color, Theme.red)
        XCTAssertEqual(MacsItem.loadText(4.3), "4.3")
        XCTAssertEqual(MacsItem.loadText(12.4), "12")
        XCTAssertEqual(MacsItem.hostColor("teal"), .systemTeal)
        XCTAssertEqual(MacsItem.hostColor("nope"), .systemGray)
    }


    /// A row's icons say what its old words did, and its hover says them in words.
    func testRowIconsAndHover() throws {
        typealias B = MacsReading.Builds
        XCTAssertEqual(B(waiting: 0, room: 2, full: []).icons, [StatusIcon(symbol: "plus.circle", count: "2")])
        XCTAssertEqual(B(waiting: 0, room: 0, full: ["load", "memory", "heat"]).icons.map(\.symbol),
                       ["gauge.with.dots.needle.67percent", "memorychip", "thermometer.high"])
        XCTAssertEqual(B(waiting: nil, room: nil, full: nil).icons.map(\.symbol), ["questionmark.circle"])
        XCTAssertEqual(B(waiting: 0, room: 0, full: ["new-reason"]).icons.map(\.symbol), ["nosign"], "a reason Fleet doesn't know still shows full")
        var m = try JSONDecoder().decode(MacsReading.Mac.self,
                                         from: Data(#"{"key": "M", "name": "Atlas", "status": "calm", "level": 0, "per_core": 4}"#.utf8))
        m.builds = B(waiting: 16, room: 0, full: ["load", "memory", "heat"])
        let icons = MacsView.icons(m, screenFails: true)
        XCTAssertEqual(icons.suffix(2), [StatusIcon(symbol: "hourglass", count: "16"), MacsView.screenIcon])
        XCTAssertFalse(MacsView.icons(m, screenFails: false).contains(MacsView.screenIcon), "a health failure outlines the load, with no icon of its own")
        XCTAssertEqual(MacsView.rowTip(m, use: (88, 84), quiet: nil, stops: ["Disk stops builds"]),
                       "Atlas: 4.0 per core, 88% CPU, 84% memory\nFull on load and memory, hot\n16 builds waiting\nDisk stops builds")
        XCTAssertEqual(MacsView.rowTip(m, use: (nil, 84), quiet: nil, stops: []).components(separatedBy: "\n").first,
                       "Atlas: 4.0 per core, CPU unknown, 84% memory")
        XCTAssertFalse(MacsView.rowTip(m, use: (1e20, .infinity), quiet: nil, stops: []).isEmpty, "a reading far out of range reads, not traps")
        // Too many to fit: the reasons fold into one with a count, and the counts and the screen check stay.
        XCTAssertEqual(StatusIcons.folded(icons), [StatusIcon(symbol: "gauge.with.dots.needle.67percent", count: "+2"),
                                                   StatusIcon(symbol: "hourglass", count: "16"), MacsView.screenIcon])
        // Every limit, a long count, a stale reading and a failed screen check at once stay inside the column, off the bars.
        m.builds = B(waiting: 188, room: 0, full: ["load", "memory", "heat", "adapter", "saver"])
        m.stale_s = 40
        let kept = StatusIcons.kept(MacsView.icons(m, screenFails: true))
        XCTAssertEqual(kept, [StatusIcon(symbol: "hourglass", count: "188"), MacsView.screenIcon])
        let widest = NSHostingView(rootView: HStack(spacing: 6) { StatusIcons(icons: kept) }.font(.system(size: 12, weight: .medium)).monospacedDigit())
        XCTAssertLessThanOrEqual(widest.fittingSize.width, MachineRow<EmptyView>.statusW)
        m.status = "unreachable"
        XCTAssertEqual(MacsView.rowTip(m, use: (nil, nil), quiet: nil, stops: []), "Atlas hasn't answered yet")
    }

    func testBuildsWordsAndTileTint() throws {
        typealias B = MacsReading.Builds
        XCTAssertEqual(B(waiting: 0, room: 2, full: []).words, "room for 2")
        XCTAssertEqual(B(waiting: 4, room: 0, full: ["heat", "load"]).words, "full on load, hot")
        XCTAssertEqual(B(waiting: 0, room: 0, full: ["memory", "load"]).words, "full on memory and load")
        XCTAssertEqual(B(waiting: 0, room: 0, full: ["held"]).words, "full, held for UI")
        XCTAssertEqual(B(waiting: nil, room: nil, full: nil).words, "room unknown")
        // A reading from mac-load before 2026-12-19 has no builds, and reads as unknown, never as none waiting.
        var m = try JSONDecoder().decode(MacsReading.Mac.self,
                                         from: Data(#"{"key": "M", "name": "M", "status": "calm", "level": 0, "per_core": 1}"#.utf8))
        XCTAssertNil(m.waiting)
        XCTAssertEqual(MacsItemController.tint(m), 0)
        m.builds = B(waiting: 2, room: 0, full: ["load"])
        XCTAssertEqual(MacsItemController.tint(m), 0, "builds waiting leave the tile's color to its load")
        // Each tile's tint is its popover number's color.
        for (pc, level) in [(2.5, 1), (1.0, 0), (1.7, 0), (2.8, 1), (23, 2), (2.2, 1)] {
            var one = m
            one.per_core = pc
            XCTAssertEqual(MacsItemController.tint(one), level)
            XCTAssertEqual(MacsItemController.tint(one), MachineRow<EmptyView>.loadLevel(pc))
        }
        // A failure that stops work outlines the tile and leaves its tint alone.
        var failing = m
        failing.health = try JSONDecoder().decode(MacsReading.Health.self, from: Data(
            #"{"time": 1000, "checks": [{"name": "Disk", "ok": false, "stops": ["builds"]}]}"#.utf8))
        let stopped = MacsItemController.tiles([failing], now: 1000)
        XCTAssertEqual(stopped.map(\.stopped), [true])
        XCTAssertEqual(stopped.map(\.tint), [0])
        XCTAssertEqual(MacsItemController.tiles([m], now: 1000).map(\.stopped), [false])
        var quiet = m
        quiet.status = "unreachable"
        quiet.per_core = 9
        XCTAssertEqual(MacsItemController.tint(quiet), 0)
        XCTAssertNil(quiet.waiting, "a Mac that doesn't answer has no count")
        // CPU and memory from the Mac's own reading, else the history's newest point.
        m.readings = .init(cpu: .init(usage: 40), memory: .init(total: 100, app: 50, wired: 10, compressed: 25))
        XCTAssertEqual(MacsReading(macs: [m]).usage(m).cpu, 40)
        XCTAssertEqual(MacsReading(macs: [m]).usage(m).mem, 85)
        let t = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(MacsReading(macs: [m], histories: ["M": [[990, 70, 0, 30]]]).usage(m, now: t).mem, 85, "a fresh reading beats a point")
        m.readings = .init(cpu: nil, memory: .init(total: 100))
        XCTAssertNil(MacsReading(macs: [m]).usage(m).mem, "RAM alone isn't 0% used")
        XCTAssertEqual(MacsReading(macs: [m], histories: ["M": [[990, 70, 0, 30]]]).usage(m, now: t).mem, 30)
        XCTAssertEqual(MacsReading(macs: [m], histories: ["M": [[990, 70, 0, 30]]]).usage(m, now: t).cpu, 70)
        XCTAssertNil(MacsReading(macs: [m], histories: ["M": [[700, 70, 0, 30]]]).usage(m, now: t).mem, "a 5-minute-old point isn't now")
    }


    func testUsingTabsCarryStopToTheGroupTheyName() throws {
        let p = try reading().macs[0]
        let cpu = MacsView.useRows(p, tab: "CPU")
        XCTAssertEqual(cpu.map(\.label), p.groups?.map(\.label))
        let mem = MacsView.useRows(p, tab: "Memory")
        XCTAssertEqual(mem.map(\.label), p.mem_groups?.map(\.label))
        // A footprint group named "X" stops the same trees as the CPU tab's "X: Swift build".
        let stopped = try XCTUnwrap(p.groups?.first { $0.label.contains(":") && !($0.stop ?? []).isEmpty })
        let base = String(stopped.label.split(separator: ":")[0])
        var mac = p
        mac.mem_groups = [.init(label: base, mb: 2048, procs: 3)]
        XCTAssertEqual(MacsView.useRows(mac, tab: "Memory").first?.stop.map(\.pid), stopped.stop?.map(\.pid))
        XCTAssertEqual(MacsView.useRows(mac, tab: "Memory").first?.text, "2.0 G")
        let energy = MacsView.useRows(p, tab: "Energy")
        XCTAssertEqual(energy.map(\.value), energy.map(\.value).sorted(by: >))
        XCTAssertEqual(energy.first?.text, String(format: "%.1f W", p.energy_groups?.map(\.watts).max() ?? 0))
    }

    func testEntriesCarrySshPowerModeAndInstallCommands() throws {
        let r = try reading()
        let (p, w) = (r.macs[0], r.macs[1])
        XCTAssertNil(p.ssh)
        XCTAssertEqual(w.ssh, "ember")
        XCTAssertEqual(p.fan_install, "sudo ~/.local/share/fleet/mac-load/fans/install-fans.sh")
        XCTAssertEqual(w.fan_install, "ssh -t ember 'sudo ~/.local/share/fleet/mac-load/fans/install-fans.sh'")
        XCTAssertEqual(p.power_install, "sudo ~/.local/share/fleet/mac-load/power/install-power.sh")
        XCTAssertEqual(w.power_install, "ssh -t ember 'sudo ~/.local/share/fleet/mac-load/power/install-power.sh'")
        XCTAssertEqual(p.powermode, .init(battery: "auto", charger: "auto"))
        XCTAssertEqual(w.powermode, .init(battery: "auto", charger: "auto"))
        XCTAssertEqual(p.power_modes, ["low", "auto", "high"])
        XCTAssertEqual(w.power_modes, ["low", "auto"], "the M1 Pro has no High Power Mode")
        XCTAssertEqual(r.macs.map(\.power_tool), [false, false])
        XCTAssertEqual(MacsStore(reading: r).actionHost(w), "ember")
        XCTAssertEqual(MacsStore(reading: r).actionHost(p), "local")
        XCTAssertEqual(MacsStore(reading: r).here?.key, "Laptop")
    }


    func testAnOlderReadingWithoutPowerFieldsStillDecodes() throws {
        let json = #"""
        {"macs": [{"key": "Server", "name": "Ember", "status": "calm", "level": 0, "per_core": 0.5}], "histories": {}}
        """#
        let r = try JSONDecoder().decode(MacsReading.self, from: Data(json.utf8))
        XCTAssertNil(r.macs[0].powermode)
        XCTAssertNil(PowerMode.of(r.macs[0]))
    }
}

@MainActor
final class LowPowerAlertTests: XCTestCase {
    func testOnlyTheThirtyMinuteMarkCarriesLowPower() {
        XCTAssertEqual(Alerts.batteryCategory(mark: 30, installed: true), Alerts.lowPowerCategory)
        for mark in [10, 5, 2] { XCTAssertNil(Alerts.batteryCategory(mark: mark, installed: true), "\(mark)") }
        XCTAssertNil(Alerts.batteryCategory(mark: 30, installed: false), "no button that can't work")
    }

    func testTheCategoryHasOneLowPowerButton() throws {
        let category = try XCTUnwrap(Alerts.categories.first { $0.identifier == Alerts.lowPowerCategory })
        XCTAssertEqual(category.actions.map(\.identifier), [Alerts.lowPowerAction])
        XCTAssertEqual(category.actions.map(\.title), ["Low Power"])
        XCTAssertFalse(category.actions[0].options.contains(.foreground), "it acts without opening Fleet")
    }

    func testLowPowerSetsLowForTheBatteryOnThisMac() {
        XCTAssertEqual(Alerts.lowPowerArgs, ["act", "local", "powermode", "low", "battery"])
        XCTAssertEqual(Alerts.powerTool, "/usr/local/sbin/fleet-powermode")
    }
}

final class HealthAlertTests: XCTestCase {
    private func mac(_ health: String) throws -> MacsReading.Mac {
        let json = #"{"key":"Atlas","name":"Atlas","status":"calm","level":0,"per_core":0.4,"health":\#(health)}"#
        return try JSONDecoder().decode(MacsReading.Mac.self, from: Data(json.utf8))
    }

    func testAFailureThatStopsWorkMarksTheCorner() throws {
        let m = try mac(#"{"time":1000,"checks":[{"name":"Claude login","ok":false,"detail":"logged out","stops":["sessions"]},{"name":"Codex login","ok":false,"stops":[]}],"versions":{"codex":"0.165.0","node":null}}"#)
        XCTAssertTrue(HealthAlert.corner(m, now: 1100))
        XCTAssertEqual(HealthAlert.failing(m, now: 1100).map(\.name), ["Claude login", "Codex login"])
        XCTAssertEqual(HealthAlert.text(m.health!.checks![0], name: "Atlas").body, "Logged out. Stops new sessions there until it passes.")
    }

    func testAnUnreadCheckIsntCountedAsPassing() throws {
        let h = try mac(#"{"time":1800000000,"checks":[{"name":"Sync","ok":true},{"name":"Keychain","ok":null},{"name":"Disk","ok":false}]}"#).health!
        XCTAssertEqual(HealthAlert.passing(h), 1)
    }

    func testTheMedicsCaptionWritesItsTimesHere() throws {
        let now = 1_800_000_000.0
        let m = try mac(#"{"time":1800000000,"checks":[{"name":"Sync","ok":false,"medic":{"since":1799998200,"state":"watching","text":"session by","at":1800001800,"ws":null}},{"name":"Disk","ok":false,"medic":{"since":null,"state":"session","text":"session since","at":1799998200,"ws":"b6cf-1"}},{"name":"Guard","ok":false},{"name":"Screen","ok":false,"medic":{"text":"waiting on you","ws":"../x"}}]}"#)
        let c = m.health!.checks!
        func when(_ t: Double) -> String { Format.when(Date(timeIntervalSince1970: t), now: Date(timeIntervalSince1970: now)) }
        XCTAssertEqual(HealthAlert.medic(c[0], now: now), "since \(when(now - 1800)) · session by \(when(now + 1800))")
        XCTAssertNil(HealthAlert.session(c[0]))
        XCTAssertEqual(HealthAlert.medic(c[1], now: now), "session since \(when(now - 1800))")
        XCTAssertEqual(HealthAlert.session(c[1])?.absoluteString, "paradev://v2-workspace/b6cf-1")
        XCTAssertNil(HealthAlert.medic(c[2], now: now))
        XCTAssertEqual(HealthAlert.medic(c[3], now: now), "waiting on you")
        XCTAssertNotNil(HealthAlert.failing(m, now: now).first { $0.name == "Disk" }?.medic)
        let stale = HealthAlert.failing(m, now: now + HealthAlert.freshFor + 1)
        XCTAssertEqual(stale.count, 5)
        XCTAssertTrue(stale.allSatisfy { $0.medic == nil }, "a check that stopped running says nothing about the medic")
        XCTAssertNil(HealthAlert.session(c[3]), "an id with anything but letters, digits and dashes opens nothing")
    }

    func testAStaleCheckCountsAsAFailureButNotTheCorner() throws {
        let m = try mac(#"{"time":1000,"checks":[{"name":"Claude login","ok":false,"stops":["sessions"]}]}"#)
        XCTAssertFalse(HealthAlert.corner(m, now: 1000 + 3600))
        XCTAssertEqual(HealthAlert.failing(m, now: 1000 + 3600).first?.name, "Health check")
    }

    /// 2026-12-23: prompts the window janitor clears within 10 minutes kept putting red outlines on the tiles.
    func testAPromptMarksTheCornerOnlyOnceTheJanitorHadItsTurn() throws {
        let prompt = #"{"name":"System prompt","ok":false,"stops":["sessions"],"since":1000}"#
        let m = try mac(#"{"time":1700,"checks":[\#(prompt)]}"#)
        XCTAssertFalse(HealthAlert.corner(m, now: 1000 + HealthAlert.promptGrace - 1))
        XCTAssertTrue(HealthAlert.corner(m, now: 1000 + HealthAlert.promptGrace))
        XCTAssertEqual(HealthAlert.failing(m, now: 1100).map(\.name), ["System prompt"], "the popover still lists it")
        let both = try mac(#"{"time":1100,"checks":[\#(prompt),{"name":"Claude login","ok":false,"stops":["sessions"],"since":1000}]}"#)
        XCTAssertTrue(HealthAlert.corner(both, now: 1100), "another failure marks it at once")
        let undated = try mac(#"{"time":1000,"checks":[{"name":"System prompt","ok":false,"stops":["sessions"]}]}"#)
        XCTAssertTrue(HealthAlert.corner(undated, now: 1100), "a prompt with no start can't be held back")
    }

    func testOnlyAFailureWithoutStopsLeavesTheCornerClear() throws {
        let m = try mac(#"{"time":1000,"checks":[{"name":"Codex login","ok":false,"stops":[]}]}"#)
        XCTAssertFalse(HealthAlert.corner(m, now: 1100))
    }

    func testBehindComparesVersionsNumerically() throws {
        let a = try mac(#"{"time":1,"versions":{"codex":"0.165.0","gh":"2.96.0","node":null}}"#)
        var b = try mac(#"{"time":1,"versions":{"codex":"0.172.0","gh":"2.96.0","node":"26.8.2"}}"#)
        b.key = "Server"
        XCTAssertEqual(HealthAlert.behind(a, among: [a, b]), ["codex 0.165.0 (0.172.0 elsewhere)"])
        XCTAssertTrue(HealthAlert.newer("1.10.0", than: "1.9.3"))
        XCTAssertEqual(HealthAlert.behind(b, among: [a, b]), [])
    }

    func testPythonIsReadyOnlyWithDeveloperTools() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertFalse(Readers.pythonReady(in: [dir.path]))
        let bin = dir.appendingPathComponent("usr/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: bin.appendingPathComponent("python3").path, contents: Data(), attributes: [.posixPermissions: 0o755])
        XCTAssertTrue(Readers.pythonReady(in: ["/nonexistent", dir.path]))
        XCTAssertEqual(Readers.python(in: ["/nonexistent", dir.path]), bin.appendingPathComponent("python3").path)
    }

    // MARK: the collector inside the public app

    private let installed = URL(fileURLWithPath: "/home/mac-load")
    private func pick(_ files: Set<String>, override: String? = nil, python: String? = "/tools/usr/bin/python3") -> MacsCollector? {
        MacsCollector.pick(override: override, installed: installed, bundled: "/app/mac-load/alone.py", python: python) { files.contains($0) }
    }

    func testAnInstalledCollectorRunsAsItAlwaysHas() {
        let menu = "/home/mac-load/menu.py", all: Set = [menu, "/home/mac-load/hosts.json", "/app/mac-load/alone.py"]
        let want = MacsCollector(python: "/usr/bin/python3", arguments: ["-I", menu], script: menu)
        XCTAssertEqual(pick(all), want)
        XCTAssertEqual(pick([menu, "/app/mac-load/alone.py"]), want, "with no hosts.json too, since menu.py says what's wrong")
        XCTAssertEqual(MacsCollector.pick(override: nil, installed: installed, bundled: nil, python: nil) { all.contains($0) }, want,
                       "a build with no bundled copy runs it the same way")
    }

    func testTheBundledCollectorRunsOnlyWithNothingInstalled() {
        let bundled = "/app/mac-load/alone.py"
        XCTAssertEqual(pick([bundled]), MacsCollector(python: "/tools/usr/bin/python3", arguments: ["-I", "-B", bundled], script: bundled, alone: true))
        XCTAssertNil(pick([bundled, "/home/mac-load/hosts.json"]), "hosts.json without menu.py is a half-finished install")
        XCTAssertNil(pick([bundled], override: "/other/menu.py"), "FLEET_MACS_MENU names a copy that isn't there")
        XCTAssertEqual(pick([bundled, "/other/menu.py"], override: "/other/menu.py")?.script, "/other/menu.py")
        XCTAssertNil(pick([bundled], python: nil), "no developer tools")
        XCTAssertNil(pick([]), "a build with no bundled copy")
    }

    private func aloneReading() throws -> MacsReading {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "macs-alone", withExtension: "json"))
        return try JSONDecoder().decode(MacsReading.self, from: Data(contentsOf: url))
    }

    func testAnAloneMacShowsItsLoadAndMemory() throws {
        let r = try aloneReading(), mac = r.macs[0]
        XCTAssertTrue(mac.reachable)
        XCTAssertEqual(r.usage(mac).cpu, 30.3)
        XCTAssertEqual(try XCTUnwrap(r.usage(mac).mem), 55.3, accuracy: 0.1)
        XCTAssertEqual(MacsView.icons(mac, screenFails: false), [], "no question mark for room that heavy would know")
        XCTAssertEqual(MacsView.rowTip(mac, use: r.usage(mac), quiet: nil, stops: []), "Jamie's MacBook: 0.8 per core, 30% CPU, 55% memory")
    }

    /// The row's graph fills its width with the 10 minutes an alone Mac has, and with two hours for the rest.
    @MainActor
    func testAnAloneMacsRowGraphGoesBackTenMinutes() throws {
        let s = MacsStore(), now = Date(timeIntervalSince1970: 1_796_900_000), macs = try aloneReading().macs
        for i in stride(from: 54, through: 0, by: -1) { s.noteLive(macs, at: now.addingTimeInterval(-10 * Double(i))) }
        let short = LoadSpark.runs(s.twoHours("this-mac"), \.cpu, span: .m10, now: now), long = LoadSpark.runs(s.twoHours("this-mac"), \.cpu, now: now)
        XCTAssertLessThan(try XCTUnwrap(short.first?.first?.x), 0.25)
        XCTAssertGreaterThan(try XCTUnwrap(long.first?.first?.x), 0.9)
    }

    func testALiveReadingJoinsAHistoryReadMinutesBefore() {
        let now = Date(timeIntervalSince1970: 1_796_900_000)
        func runs(_ minutesAgo: [Double], read: Double?) -> [Int] {
            LoadSpark.runs(minutesAgo.map { .init(t: now.addingTimeInterval(-$0 * 60), values: [.cpu: 50]) }, \.cpu,
                           readAt: read.map { now.addingTimeInterval(-$0 * 60) }, now: now).map(\.count)
        }
        XCTAssertEqual(runs([12, 11, 10, 0], read: 9), [4], "the other Macs' history is up to 10 minutes old")
        XCTAssertEqual(runs([12, 11, 10, 1, 0], read: 9), [5])
        XCTAssertEqual(runs([12, 11, 10, 0], read: 1), [3, 1], "it had stopped before its history was read")
        XCTAssertEqual(runs([30, 29, 20, 19, 0], read: 19), [2, 2, 1], "a history too old to join")
        XCTAssertEqual(runs([12, 11, 10, 0], read: nil), [3, 1])
        let noGPU = [(10.0, 50.0), (6, nil), (2, nil), (0, 50)].map { LoadHistory.Bucket(t: now.addingTimeInterval(-$0.0 * 60), values: $0.1.map { [.cpu: 50, .gpu: $0] } ?? [.cpu: 50]) }
        XCTAssertEqual(LoadSpark.runs(noGPU, \.gpu, readAt: now.addingTimeInterval(-9 * 60), now: now).map(\.count), [1, 1], "live readings said it had none")
    }

    @MainActor
    func testAnAloneMacsMissedReadingAgesThenReadsUnknown() throws {
        let s = MacsStore(), t = Date(timeIntervalSince1970: 1_796_900_000)
        s.missed("Couldn't read this Mac", now: t)
        XCTAssertNil(s.reading, "nothing was read yet")
        s.show(try aloneReading(), at: t)
        XCTAssertNil(s.problem)

        s.missed("Couldn't read this Mac", now: t.addingTimeInterval(20))
        var mac = try XCTUnwrap(s.reading?.macs.first)
        XCTAssertEqual(mac.stale_s, 20)
        XCTAssertEqual(mac.per_core, 0.78)
        XCTAssertEqual(MacsView.icons(mac, screenFails: false), [StatusIcon(symbol: "clock")])
        s.missed("Couldn't read this Mac", now: t.addingTimeInterval(50))
        XCTAssertEqual(s.reading?.macs.first?.stale_s, 50, "from the last good reading, not the last miss")

        s.missed("Needs Xcode's command line tools", now: t.addingTimeInterval(180))
        mac = try XCTUnwrap(s.reading?.macs.first)
        XCTAssertFalse(mac.reachable)
        XCTAssertNil(mac.per_core)
        XCTAssertNil(s.reading?.usage(mac, now: t.addingTimeInterval(20)).cpu)
        let quiet = try XCTUnwrap(s.reading?.quiet?[mac.key])
        XCTAssertEqual(quiet.ts, t.timeIntervalSince1970)
        XCTAssertEqual(quiet.entry?.per_core, 0.78)
        XCTAssertEqual(quiet.why, "Needs Xcode's command line tools")
        XCTAssertEqual(s.updatedAt, t)

        s.showOne(try aloneReading(), at: t.addingTimeInterval(182))
        XCTAssertEqual(s.reading?.macs.first?.reachable, true)
        XCTAssertNil(s.problem, "a fast read that worked ends what the full one said")
        XCTAssertEqual(s.updatedAt, t.addingTimeInterval(182))
        s.missed("Couldn't read this Mac", now: t.addingTimeInterval(185))
        XCTAssertEqual(s.reading?.macs.first?.stale_s, 3, "from the fast read")

        s.show(try aloneReading(), at: t.addingTimeInterval(190))
        XCTAssertEqual(s.reading?.macs.first?.reachable, true)
        XCTAssertNil(s.problem)
    }

    @MainActor
    func testOtherMacsReadingsStayAsTheyWereWhenAReadMisses() throws {
        let r = MacsReading(macs: [try mac(#"{"time":1000,"checks":[]}"#)])
        let s = MacsStore()
        s.show(r)
        let before = s.reading
        s.missed("Couldn't run menu.py", now: .now.addingTimeInterval(600))
        XCTAssertEqual(s.reading, before)
        XCTAssertEqual(s.problem, "Couldn't run menu.py")
    }

    @MainActor
    func testSettingUpTheCloneReplacesTheAloneMac() throws {
        let s = MacsStore()
        s.show(try aloneReading())
        XCTAssertEqual(s.selected, "this-mac")
        let set = MacsReading(macs: [try mac(#"{"time":1000,"checks":[]}"#)])
        s.show(set)
        XCTAssertEqual(s.selected, set.macs[0].key)
        s.missed("Couldn't run menu.py")
        XCTAssertEqual(s.reading, set)
    }
}

