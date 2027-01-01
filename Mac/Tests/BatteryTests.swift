import SwiftUI
import XCTest
@testable import Quotas

final class BatteryTests: XCTestCase {
    /// AppleSmartBattery and its AppleSmartBatteryPack from Laptop on 2026-11-23, plugged into the
    /// 140 W adapter and full, with serial numbers and byte blobs removed.
    private func fixture() throws -> (battery: [String: Any], pack: [String: Any]) {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "battery-ac", withExtension: "plist"))
        let root = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        return (try XCTUnwrap(root["battery"] as? [String: Any]), try XCTUnwrap(root["pack"] as? [String: Any]))
    }

    func testParsesTheFixture() throws {
        let f = try fixture()
        let r = try XCTUnwrap(BatteryReading.parse(battery: f.battery, pack: f.pack))
        XCTAssertEqual(r.pct, 100)
        XCTAssertTrue(r.external)
        XCTAssertTrue(r.full)
        XCTAssertFalse(r.charging)
        XCTAssertEqual(r.state, .ac)
        XCTAssertEqual(r.remainingMAh, 7435)
        XCTAssertEqual(r.maxMAh, 7883, "NominalChargeCapacity, since this macOS has no AppleRawMaxCapacity")
        XCTAssertEqual(r.designMAh, 8579)
        XCTAssertEqual(r.health ?? 0, 91.9, accuracy: 0.1)
        XCTAssertEqual(r.cycles, 228)
        XCTAssertEqual(r.volts, 12.832, accuracy: 0.001)
        XCTAssertEqual(r.amps, 0)
        XCTAssertEqual(r.celsius ?? 0, 28.69, accuracy: 0.01, "from the pack: the battery itself has no Temperature here")
        XCTAssertNil(r.macMinutes, "65535 means macOS is still calculating")
        XCTAssertEqual(r.adapter?.name, "140W USB-C Power Adapter")
        XCTAssertEqual(r.adapter?.watts, 140)
        XCTAssertEqual(r.adapter?.volts ?? 0, 28, accuracy: 0.01)
        XCTAssertEqual(r.adapter?.amps ?? 0, 4.99, accuracy: 0.001)
        XCTAssertEqual(r.drawW, 115.282, accuracy: 0.001, "SystemLoad from PowerTelemetryData")
        XCTAssertEqual(r.notChargingReason, 4194305)
    }

    func testNegativeCurrentInBothEncodings() throws {
        var b = try fixture().battery
        b["ExternalConnected"] = false
        b["FullyCharged"] = false
        b["PowerTelemetryData"] = [String: Any]()
        // As IOKit hands it over (signed) and as a plist from `ioreg -a` holds it (unsigned two's complement).
        for amps in [NSNumber(value: Int64(-6900)), NSNumber(value: UInt64(bitPattern: -6900))] {
            b["InstantAmperage"] = amps
            let r = try XCTUnwrap(BatteryReading.parse(battery: b, pack: nil))
            XCTAssertEqual(r.amps, -6.9, accuracy: 0.0001)
            XCTAssertEqual(r.state, .battery)
            XCTAssertEqual(r.drawW, 12.832 * 6.9, accuracy: 0.01, "on battery the draw is the battery's drain")
            XCTAssertNil(r.adapter)
        }
    }

    /// A Mac Studio's AppleSmartBattery, as Forge reported it on 2026-12-15: no battery, every reading 0.
    func testAMacStudioHasNoBattery() throws {
        var b = try fixture().battery
        XCTAssertTrue(BatteryReading.installed(b))
        b["BatteryInstalled"] = false
        b["CurrentCapacity"] = 0
        XCTAssertFalse(BatteryReading.installed(b))
        XCTAssertNil(BatteryReading.parse(battery: b, pack: nil))
        b.removeValue(forKey: "BatteryInstalled")
        XCTAssertTrue(BatteryReading.installed(b), "an entry without the key reads as a battery, as before")
    }

    func testStates() throws {
        var b = try fixture().battery
        b["FullyCharged"] = false
        b["IsCharging"] = true
        b["InstantAmperage"] = 4100
        XCTAssertEqual(BatteryReading.parse(battery: b, pack: nil)?.state, .charging)
        b["IsCharging"] = false
        b["InstantAmperage"] = -2200
        XCTAssertEqual(BatteryReading.parse(battery: b, pack: nil)?.state, .draining)
        b["InstantAmperage"] = -50
        XCTAssertEqual(BatteryReading.parse(battery: b, pack: nil)?.state, .ac, "a trickle under 100 mA isn't draining")
    }

    /// A display's 96 W chosen over the plugged-in 140 W adapter (Nova, 2026-12-10 18:21 to 19:09).
    @MainActor func testShortOfTheFullAdapter() throws {
        var b = try fixture().battery
        b["ExternalConnected"] = true
        b["AdapterDetails"] = ["Watts": 96, "AdapterVoltage": 20000, "Current": 4800]
        b["AppleRawAdapterDetails"] = [["Watts": 96], ["Watts": 140, "Name": "140W USB-C Power Adapter"]]
        let r = try XCTUnwrap(BatteryReading.parse(battery: b, pack: nil))
        XCTAssertEqual(r.shortW, 96)
        XCTAssertEqual(r.unusedW, 140)
        XCTAssertNotEqual(BatteryItemController.icon(pct: 50, height: 22, short: true).tiffRepresentation,
                          BatteryItemController.icon(pct: 50, height: 22).tiffRepresentation, "the bolt is amber")

        b["AdapterDetails"] = ["Watts": 140]
        let full = try XCTUnwrap(BatteryReading.parse(battery: b, pack: nil))
        XCTAssertNil(full.shortW)
        XCTAssertNil(full.unusedW, "the 140 W adapter is the one in use")

        b["ExternalConnected"] = false
        XCTAssertNil(try XCTUnwrap(BatteryReading.parse(battery: b, pack: nil)).shortW, "on battery nothing is short")
    }

    @MainActor func testChargeRateAndShortMinutes() {
        var r = reading(external: true, charging: true, amps: 2.8)  // 12 V × 2.8 A
        XCTAssertEqual(BatteryView.chargeRate(r), "+34 W")
        r.amps = -0.7
        XCTAssertEqual(BatteryView.chargeRate(r), "−8 W", "draining on the charger")
        r.amps = 0.05
        XCTAssertNil(BatteryView.chargeRate(r), "under 1 W")
        XCTAssertNil(BatteryView.chargeRate(reading(amps: -6)), "on battery the Power header has the draw")

        let s = [BatterySample(t: 0, pct: 50, draw: 80, batt: 0, ac: true, adapter: 96),
                 BatterySample(t: 60, pct: 50, draw: 80, batt: 0, ac: true, adapter: 140),
                 BatterySample(t: 120, pct: 50, draw: 80, batt: -80, ac: false),
                 BatterySample(t: 180, pct: 50, draw: 80, batt: 0, ac: true)]
        XCTAssertEqual(s.map(\.short), [true, false, false, false], "a sample from before the field isn't short")
        XCTAssertEqual(BatteryMath.hours(s).first?.short, 0.25)
    }

    @MainActor func testPowerScaleIgnoresASpike() {
        let day = Array(repeating: 120.0, count: 300) + [176, 217.5]
        XCTAssertEqual(YScale(peak: BatteryView.powerPeak(adapterW: 140, draws: day)).top, 150, "the 140 W adapter tops out at 150")
        XCTAssertEqual(BatteryView.powerPeak(adapterW: 96, draws: day), 140, "a weaker adapter keeps the 140 W scale")
        XCTAssertEqual(BatteryView.powerPeak(adapterW: nil, draws: day), 120, "on battery one spike doesn't set the scale")
        XCTAssertEqual(BatteryView.powerPeak(adapterW: nil, draws: []), 0)
    }

    private func reading(pct: Int = 50, external: Bool = false, charging: Bool = false, amps: Double, macMinutes: Int? = nil) -> BatteryReading {
        BatteryReading(pct: pct, external: external, charging: charging, full: false, remainingMAh: 4000, maxMAh: 8000, designMAh: 8500,
                       cycles: 1, volts: 12, amps: amps, celsius: nil, macMinutes: macMinutes, adapter: nil, telemetryW: nil, notChargingReason: nil)
    }

    private func samples(_ batt: Double, seconds: Int, now: Double, ac: Bool = false) -> [BatterySample] {
        stride(from: seconds, through: 0, by: -10).map { BatterySample(t: now - Double($0), pct: 50, draw: abs(batt), batt: batt, ac: ac) }
    }

    func testTimeLeftUsesTheFiveMinuteAverage() {
        let now = 1_000_000.0
        let r = reading(amps: -10, macMinutes: 200)  // 48 Wh left, 120 W right now
        // Under 5 minutes of samples: macOS's estimate.
        let early = BatteryMath.minutesLeft(r, recent: samples(-60, seconds: 120, now: now), now: now)
        XCTAssertEqual(early?.minutes, 200)
        XCTAssertEqual(early?.averaged, false)
        // 5 minutes at 60 W, then a spike: the average, not the spike, sets it.
        var recent = samples(-60, seconds: 300, now: now - 10)
        recent.append(BatterySample(t: now, pct: 50, draw: 120, batt: -120, ac: false))
        let avg = recent.filter { now - $0.t <= 300 }.map(\.batt).reduce(0, +) / Double(recent.filter { now - $0.t <= 300 }.count)
        let late = BatteryMath.minutesLeft(r, recent: recent, now: now)
        XCTAssertEqual(late?.averaged, true)
        XCTAssertEqual(late?.minutes ?? 0, 48 / -avg * 60, accuracy: 0.01)
        // A charge inside the window breaks the run: back to macOS's estimate.
        recent[recent.count - 3].batt = 5
        XCTAssertEqual(BatteryMath.minutesLeft(r, recent: recent, now: now)?.minutes, 200)
        // Not discharging: no time left.
        XCTAssertNil(BatteryMath.minutesLeft(reading(external: true, amps: 0), recent: recent, now: now))
    }

    @MainActor func testChargingAtAHundredIsToppingOff() {
        XCTAssertTrue(reading(pct: 100, external: true, charging: true, amps: 1.1).toppingOff)
        XCTAssertFalse(reading(pct: 99, external: true, charging: true, amps: 1.1).toppingOff)
        XCTAssertFalse(reading(pct: 100, external: true, amps: 0).toppingOff)
        let full = BatteryItemController.image(reading(pct: 100, external: true, charging: true, amps: 1.1), minutes: 13)
        XCTAssertEqual(full.size, BatteryItemController.icon(pct: 100, height: 22).size, "the battery icon, not a time to full")
    }

    func testDrainingOnTheChargerFallsBackToTheDrainNow() {
        let r = reading(external: true, amps: -2, macMinutes: 999)  // 24 W from the battery
        XCTAssertEqual(r.state, .draining)
        XCTAssertEqual(BatteryMath.minutesLeft(r, recent: [], now: 0)?.minutes ?? 0, 48.0 / 24 * 60, accuracy: 0.01,
                       "macOS's estimate means time to full on the charger, so it isn't used")
    }

    func testTimeToFull() {
        let now = 1_000_000.0
        let r = reading(external: true, charging: true, amps: 4, macMinutes: 90)  // 48 of 96 Wh
        XCTAssertEqual(BatteryMath.minutesToFull(r, recent: samples(48, seconds: 60, now: now, ac: true), now: now)?.minutes, 90)
        XCTAssertEqual(BatteryMath.minutesToFull(r, recent: samples(48, seconds: 300, now: now, ac: true), now: now)?.minutes, 90,
                       "macOS's estimate wins: it knows charging slows near full")
        let noMac = reading(external: true, charging: true, amps: 4, macMinutes: nil)
        let full = BatteryMath.minutesToFull(noMac, recent: samples(48, seconds: 300, now: now, ac: true), now: now)
        XCTAssertEqual(full?.averaged, true)
        XCTAssertEqual(full?.minutes ?? 0, 60, accuracy: 0.01, "48 Wh to go at 48 W")
        XCTAssertNil(BatteryMath.minutesToFull(reading(amps: -1), recent: [], now: now))
    }

    @MainActor func testChargingToTheLimit() throws {
        let now = Date(timeIntervalSince1970: 1000)
        var r = reading(pct: 64, external: true, charging: true, amps: 4, macMinutes: 197)
        r.remainingMAh = 5120  // 64% of 8000 mAh at 12 V
        let recent = samples(24, seconds: 300, now: 1000, ac: true)
        let store = BatteryStore(reading: r, recent: recent, day: [], users: [], now: now)
        let charge = try XCTUnwrap(store.chargeEstimate)
        XCTAssertEqual(charge.target, 80)
        XCTAssertEqual(charge.minutes, 38.4, accuracy: 0.01, "15.36 Wh to go at 24 W")
        XCTAssertEqual(charge.time, "80% in 38m")
        XCTAssertEqual(charge.source, "5-min rate")

        var s = store.state
        s.limit = 85
        s.recent = []
        store.apply(s)
        XCTAssertEqual(store.chargeEstimate?.minutes ?? 0, 25.2, accuracy: 0.01, "1680 mAh at 4 A")
        s.gauging = true
        store.apply(s)
        XCTAssertEqual(store.chargeEstimate?.minutes, 197)
        s.gauging = false
        s.topUp.restore = 85
        store.apply(s)
        XCTAssertEqual(store.chargeEstimate?.target, 100)
        s.topUp.restore = nil
        s.limit = 64
        store.apply(s)
        XCTAssertNil(store.chargeEstimate)
        s.limit = nil
        store.apply(s)
        XCTAssertEqual(store.chargeEstimate?.target, 100, "a Mac with no limit to read charges to full")
        s.limit = 80
        s.reading?.maxMAh = nil
        store.apply(s)
        XCTAssertNil(store.chargeEstimate, "macOS's time to full can't stand in for missing capacity")
    }

    func testAlarmFiresEachMarkOncePerDischarge() {
        var a = BatteryAlarm()
        var t = 0.0
        func step(_ discharging: Bool, _ minutes: Double?) -> Int? {
            t += 10
            return a.update(discharging: discharging, minutesLeft: minutes, now: t)
        }
        XCTAssertNil(step(true, 45))
        XCTAssertEqual(step(true, 29), 30)
        XCTAssertNil(step(true, 28))
        XCTAssertNil(step(true, 31), "back above 30 doesn't re-arm")
        XCTAssertNil(step(true, 29))
        XCTAssertEqual(step(true, 4), 5, "skipping past 10 posts only the lower mark")
        XCTAssertNil(step(true, 9))
        XCTAssertEqual(step(true, 2), 2)
        XCTAssertNil(step(true, 1))
        // A minute on the charger isn't a new discharge.
        for _ in 0..<6 { XCTAssertNil(step(false, nil)) }
        XCTAssertNil(step(true, 1.5))
        // Three minutes on the charger is.
        for _ in 0..<19 { XCTAssertNil(step(false, nil)) }
        XCTAssertEqual(a.fired, [])
        XCTAssertEqual(step(true, 25), 30)
        XCTAssertEqual(step(true, 9), 10)
    }

    func testAlarmSurvivesARestart() throws {
        var a = BatteryAlarm()
        XCTAssertEqual(a.update(discharging: true, minutesLeft: 20, now: 0), 30)
        var b = try JSONDecoder().decode(BatteryAlarm.self, from: JSONEncoder().encode(a))
        XCTAssertNil(b.update(discharging: true, minutesLeft: 19, now: 10))
    }

    func testToday() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let midnight = 1_795_392_000.0  // 2026-11-23 00:00 UTC
        let now = Date(timeIntervalSince1970: midnight + 3 * 3600)
        var s: [BatterySample] = [BatterySample(t: midnight - 60, pct: 90, draw: 999, batt: 0, ac: true)]
        // An hour at 60 W on the charger, then a gap (asleep), then 30 minutes at 100 W on battery.
        s += (0...60).map { BatterySample(t: midnight + Double($0) * 60, pct: 90, draw: 60, batt: 0, ac: true) }
        s += (0...30).map { BatterySample(t: midnight + 7200 + Double($0) * 60, pct: 80, draw: 100, batt: -100, ac: false) }
        let today = BatteryMath.today(s, now: now, calendar: cal)
        XCTAssertEqual(today.wh, 60 + 50, accuracy: 0.01)
        XCTAssertEqual(today.onBattery, 1800)
    }

    func testLogRoundTripsAndTrims() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("battery-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let now = Date(timeIntervalSince1970: 2_000_000)
        let s = [BatterySample(t: 2_000_000 - 90000, pct: 1, draw: 1, batt: 1, ac: true),
                 BatterySample(t: 2_000_000 - 60, pct: 55, draw: 72.5, batt: -70.1, ac: false)]
        BatteryLog.save(s, to: url)
        XCTAssertEqual(BatteryLog.load(from: url, now: now), [s[1]])
    }

    func testArchiveAppendsEachSampleToItsDayFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("battery-archive-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let noon = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 24, hour: 12)))
        let a = BatterySample(t: noon.timeIntervalSince1970, pct: 80, draw: 20, batt: -18.5, ac: false)
        let b = BatterySample(t: a.t + 60, pct: 79, draw: 21, batt: -19, ac: false)
        let c = BatterySample(t: a.t + 86_400, pct: 50, draw: 10, batt: 5, ac: true)
        for s in [a, b, c] { BatteryLog.archive(s, in: dir) }
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        XCTAssertEqual(names, ["2026-11-24.jsonl", "2026-11-25.jsonl"])
        let day = try String(contentsOf: dir.appendingPathComponent("2026-11-24.jsonl"), encoding: .utf8)
        let read = day.split(separator: "\n").map { try? JSONDecoder().decode(BatterySample.self, from: Data($0.utf8)) }
        XCTAssertEqual(read, [a, b])
    }

    func testHoursAverageDrawAndKeepTheChargeRange() throws {
        let start = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 24, hour: 9))).timeIntervalSince1970
        let s = [BatterySample(t: start + 60, pct: 80, draw: 10, batt: -9, ac: false),
                 BatterySample(t: start + 120, pct: 78, draw: 30, batt: -29, ac: false),
                 BatterySample(t: start + 180, pct: 79, draw: 20, batt: 5, ac: true),
                 BatterySample(t: start + 3600, pct: 85, draw: 40, batt: 20, ac: true)]
        let h = BatteryMath.hours(s)
        XCTAssertEqual(h.count, 2)
        XCTAssertEqual(h[0].t.timeIntervalSince1970, start)
        XCTAssertEqual(h[0].draw, 20, accuracy: 0.001)
        XCTAssertEqual([h[0].peak, Double(h[0].low), Double(h[0].high), Double(h[0].last)], [30, 78, 80, 79])
        XCTAssertEqual(h[0].onBattery, 2.0 / 3, accuracy: 0.001)
        XCTAssertEqual(h[1].onBattery, 0)
    }

    func testWeekReadsOnlyTheLastSevenDaysOfDayFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("battery-week-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 24, hour: 12)))
        let old = BatterySample(t: now.timeIntervalSince1970 - 8 * 86400, pct: 1, draw: 1, batt: 1, ac: true)
        let mid = BatterySample(t: now.timeIntervalSince1970 - 3 * 86400, pct: 50, draw: 5, batt: 1, ac: true)
        let new = BatterySample(t: now.timeIntervalSince1970 - 60, pct: 90, draw: 9, batt: 1, ac: true)
        for s in [old, mid, new] { BatteryLog.archive(s, in: dir) }
        XCTAssertEqual(BatteryLog.week(in: dir, now: now), [mid, new])
    }

    func testTopEnergyUsersReadTheSecondSample() {
        let top = """
        Processes: 900 total
        PID    COMMAND          POWER
        1      launchd          0.0
        99     first-sample     999.0

        Processes: 901 total
        PID    COMMAND          POWER
        81088  swift-frontend   158.6
        72384  Notes Helper 22.0
        5      idle             0.0
        """
        let users = EnergyUser.parse(top: top)
        XCTAssertEqual(users.map(\.command), ["swift-frontend", "Notes Helper"])
        XCTAssertEqual(users.first?.power, 158.6)
        XCTAssertEqual(users.last?.pid, 72384)
    }

    func testEnergyTallyAveragesTheMinutesReadsAndKeepsTheTopFive() {
        var tally = EnergyTally()
        XCTAssertNil(tally.top(), "no reads, no list")
        tally.add([("Notes", 6), ("Paradev", 12), ("Claude Code", 0.3)])
        tally.add([("Notes", 4), ("Paradev", 10), ("Xcode", 30), ("Safari", 0.08), ("idle", 0)])
        XCTAssertEqual(tally.top(), [EnergyShare(n: "Xcode", w: 15), EnergyShare(n: "Paradev", w: 11),
                                     EnergyShare(n: "Notes", w: 5), EnergyShare(n: "Claude Code", w: 0.2)],
                       "a group missing from a read counts 0 there; under 0.1 W drops out")
        for i in 0..<8 { tally.add([("g\(i)", Double(i + 1))]) }
        XCTAssertEqual(tally.top()?.count, 5)
    }

    func testSamplesWithTheirTopUsersRoundTripAndOldLinesStillRead() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("battery-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let now = Date(timeIntervalSince1970: 2_000_000)
        var s = BatterySample(t: 2_000_000 - 60, pct: 55, draw: 72.5, batt: -70.1, ac: false)
        s.top = [EnergyShare(n: "Paradev", w: 11.6), EnergyShare(n: "Notes", w: 6)]
        BatteryLog.save([s], to: url)
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains(#""top":[{"n":"Paradev","w":11.6},{"n":"Notes","w":6}]"#), text)
        XCTAssertEqual(BatteryLog.load(from: url, now: now), [s])
        let old = #"{"ac":true,"batt":0,"draw":40,"pct":80,"t":1999990}"#
        XCTAssertEqual(try JSONDecoder().decode(BatterySample.self, from: Data(old.utf8)).top, nil)
    }

    func testTopUsersOverAnHour() {
        var a = BatterySample(t: 0, pct: 50, draw: 100, batt: -100, ac: false)
        a.top = [EnergyShare(n: "Xcode", w: 40), EnergyShare(n: "Paradev", w: 10)]
        var b = BatterySample(t: 60, pct: 49, draw: 60, batt: -60, ac: false)
        b.top = [EnergyShare(n: "Paradev", w: 12)]
        let c = BatterySample(t: 120, pct: 49, draw: 60, batt: -60, ac: false)
        XCTAssertEqual(BatteryMath.topUsers([a, b, c]), [EnergyShare(n: "Xcode", w: 20), EnergyShare(n: "Paradev", w: 11)],
                       "averaged over the samples that name users")
        XCTAssertEqual(BatteryMath.topUsers([c]), [])
    }

    /// The 10-minute graphs take the SMC's draw, counted as drawW counts it; the minute log keeps macOS's own.
    @MainActor
    func testTenMinutesDrawsTheSMCsWatts() {
        let smc = SMCPower(adapterIn: 120, system: 90, battery: -40)
        XCTAssertEqual(smc.draw(external: true), 120)
        XCTAssertEqual(smc.draw(external: false), 40)
        XCTAssertEqual(SMCPower(adapterIn: 0, system: 90).draw(external: true), 90)
        XCTAssertNil(SMCPower(adapterIn: 0).draw(external: true))
        XCTAssertNil(SMCPower(system: 90).draw(external: false))

        let store = BatteryStore(log: nil, archive: nil, alerts: nil, limits: nil, defaults: nil)
        let r = reading(amps: -5)
        XCTAssertNil(store.drawNow)
        store.record(r, power: smc, now: Date(timeIntervalSince1970: 1000))
        XCTAssertEqual(store.drawNow, 40)
        XCTAssertEqual(store.day.last?.draw ?? 0, r.drawW, accuracy: 0.1)
        // The open popover's 2-second readings average into one sample every 10 seconds.
        for (i, w) in [20.0, 30, 40, 50, 60].enumerated() {
            store.noteLive(r, power: SMCPower(battery: -w), now: Date(timeIntervalSince1970: 1010 + Double(i) * 2))
        }
        XCTAssertEqual(store.tenMinutes.map(\.draw), [40, 40])
        XCTAssertEqual(store.tenMinutes.map(\.t), [1000, 1018])
        XCTAssertEqual(store.asOf, Date(timeIntervalSince1970: 1018))
        store.record(r, now: Date(timeIntervalSince1970: 1700))
        XCTAssertEqual(store.tenMinutes.map(\.t), [1700], "older than 10 minutes drops out")
        XCTAssertEqual(store.drawNow ?? 0, r.drawW, accuracy: 1e-9, "no SMC reading leaves macOS's")
        // Plugged in while the popover is open: the whole reading, so the draw and the charger agree.
        var plugged = r
        plugged.external = true
        store.recordOpen(plugged, power: smc, now: Date(timeIntervalSince1970: 1702))
        XCTAssertEqual(store.reading?.external, true)
        XCTAssertEqual(store.drawNow, 120)
    }

    @MainActor
    func testARecordedMinuteCarriesTheTallyAndStartsANewOne() {
        let store = BatteryStore(log: nil, archive: nil, alerts: nil, limits: nil, defaults: nil)
        let r = reading(amps: -5)
        store.noteEnergy([("Paradev", 12)])
        store.record(r, now: Date(timeIntervalSince1970: 1000))
        XCTAssertEqual(store.day.last?.top, [EnergyShare(n: "Paradev", w: 12)])
        store.record(r, now: Date(timeIntervalSince1970: 1061))
        XCTAssertNil(store.day.last?.top, "a minute with no Macs reading names nobody")
    }

    /// The user, 2026-12-05: Out and Check-in put the item on a fill instead of a symbol, so the item never widens:
    /// the fill holds macOS's own padding, which the item then drops (its length is the image's width).
    @MainActor
    func testASaverModeFillsTheItemWithoutWideningIt() {
        let readings: [(String, BatteryReading, Double?, LimitState)] = [
            ("battery", reading(amps: -5), 70, .none),
            ("low", reading(pct: 18, amps: -5), 20, .none),
            ("charging", reading(external: true, charging: true, amps: 3), 40, .none),
            ("draining", reading(external: true, amps: -2), 90, .none),
            ("on the charger", reading(pct: 80, external: true, amps: 0), nil, .none),
            ("settling", reading(pct: 90, external: true, amps: -1), nil, .settling(80)),
        ]
        for (name, r, minutes, limit) in readings {
            let base = BatteryItemController.base(r, minutes: minutes, limit: limit).size
            XCTAssertEqual(BatteryItemController.image(r, minutes: minutes, limit: limit, saver: "off").size, base, "\(name), off")
            XCTAssertEqual(BatteryItemController.image(r, minutes: minutes, limit: limit).size, base, "\(name), unknown")
            for mode in ["out", "check-in"] {
                let filled = BatteryItemController.image(r, minutes: minutes, limit: limit, saver: mode).size
                XCTAssertEqual(filled.height, ceil(SaverFill.height * NSImage.barScale), "\(name), \(mode)")
                XCTAssertEqual(filled.width, base.width + 2 * SaverFill.pad * NSImage.barScale, accuracy: 1.5,
                               "\(name), \(mode): wider by macOS's own padding, which the item drops")
            }
        }
        XCTAssertTrue(SaverFill.on("out"))
        XCTAssertTrue(SaverFill.on("check-in"))
        XCTAssertFalse(SaverFill.on("off"))
        XCTAssertFalse(SaverFill.on(nil))
        XCTAssertEqual(SaverFill.fill("out", level: 0), .systemYellow, "Apple's Low Power yellow")
        XCTAssertEqual(SaverFill.fill("out", level: 1), .systemYellow, "the 20% warning is in the ink")
        XCTAssertEqual(SaverFill.ink("out", level: 1), .saverWarnInk)
        XCTAssertEqual(SaverFill.fill("out", level: 2), .systemRed)
        XCTAssertEqual(SaverFill.ink("out", level: 2), .white)
        XCTAssertEqual(SaverFill.fill("check-in", level: 0), .systemBlue)
        XCTAssertNil(SaverFill.ink("off", level: 0))
        XCTAssertEqual(SaverMark.symbol("out"), "leaf.fill")
        XCTAssertEqual(SaverMark.symbol("check-in"), "moon.fill")
        XCTAssertNil(SaverMark.symbol("off"))
        XCTAssertEqual(SaverMark.color("out"), .systemYellow, "the popover badge matches the fill")
        XCTAssertEqual(SaverMark.color("check-in"), .systemBlue)
        XCTAssertNil(SaverMark.color("off"))
        XCTAssertEqual(SaverMark.word("check-in"), "Check-in mode")
    }

    @MainActor
    func testOutBannerCountsDownOnARealCharger() throws {
        let json = Data(#"{"mode":"out","why":"","on_the_move":false,"adapter_w":140.2,"auto_end_in":170,"auto_ended":null}"#.utf8)
        let s = try JSONDecoder().decode(SaverState.self, from: json)
        XCTAssertEqual(OutBanner.detail(s), "On a 140 W charger, so it ends in 3 min.")
        XCTAssertEqual(OutBanner.detail(SaverState(mode: "out", why: "", on_the_move: true)), "Builds and tests go to the worker until you end it.")
        // 2026-12-26: at full power on a weak charger, builds run here until 30%. A Low power press ends that at once.
        var burn = SaverState(mode: "out", why: "", on_the_move: true, low_power: false)
        burn.builds_here = true
        XCTAssertEqual(OutBanner.detail(burn), "Builds and tests run here until the battery is at 30%.")
        burn.out_move = .init(state: "done", moved: 3, left: 0)
        XCTAssertEqual(OutBanner.detail(burn), "3 sessions moved. Builds and tests run here until the battery is at 30%.")
        // 2026-12-27: its sessions stay too, until he unplugs or the battery is at 30%, and Low power starts them moving.
        burn.out_move = .init(state: "waiting", held: true)
        XCTAssertEqual(OutBanner.detail(burn), "Sessions, builds and tests stay here until you unplug or the battery is at 30%.")
        burn.out_move = .init(state: "waiting", moved: 2, left: 9, held: true)
        XCTAssertEqual(OutBanner.detail(burn), "2 sessions moved. The other sessions, builds and tests stay here until you unplug or the battery is at 30%.")
        XCTAssertNil(burn.out_move?.progress, "nothing is moving")
        burn.out_move?.look = 1
        burn.builds_here = false  // macOS is throttling it
        XCTAssertEqual(OutBanner.detail(burn), "1 needs a look. 2 moved. The other sessions stay here until you unplug or the battery is at 30%.")
        burn.low_power = true
        XCTAssertEqual(OutBanner.detail(burn), "1 needs a look. 2 moved, 9 still to go. Keep the lid open.")
        burn.builds_here = true
        burn.out_move = nil
        XCTAssertEqual(OutBanner.detail(burn), "Builds and tests go to the worker until you end it.")
        XCTAssertEqual(Alerts.localTime("2026-12-05T07:20:00").map { Calendar.current.component(.hour, from: $0) }, 7)
    }

    /// Go out moves this Mac's sessions, and the banner says how far it is.
    @MainActor
    func testOutBannerSaysHowItsMoveGoes() throws {
        func detail(_ move: String) throws -> String {
            OutBanner.detail(try JSONDecoder().decode(SaverState.self, from: Data(#"{"mode":"out","why":"","on_the_move":true,"out_move":\#(move)}"#.utf8)))
        }
        func move(_ state: String, _ moved: Int, _ left: String, _ stays: Int, _ total: String, _ reached: String, look: Int = 0) -> String {
            #"{"state":"\#(state)","moved":\#(moved),"look":\#(look),"left":\#(left),"stays":\#(stays),"total":\#(total),"reached":\#(reached)}"#
        }
        XCTAssertEqual(try detail(move("waiting", 0, "null", 0, "null", "null")), "Sessions are about to move. Keep the lid open.")
        XCTAssertEqual(try detail(move("moving", 4, "null", 0, "12", "null")), "Moving sessions, 4 of 12. Keep the lid open.")
        XCTAssertEqual(try detail(move("waiting", 0, "null", 0, "null", "false")), "No session moved yet, still trying. Keep the lid open.")
        XCTAssertEqual(try detail(move("waiting", 3, "null", 0, "null", "false")), "3 sessions moved, the rest still to go. Keep the lid open.")
        XCTAssertEqual(try detail(move("waiting", 0, "2", 0, "null", "true")), "No session moved yet, 2 still to go. Keep the lid open.")
        XCTAssertEqual(try detail(move("waiting", 10, "2", 1, "null", "true", look: 1)), "1 needs a look. 10 moved, 2 still to go. Keep the lid open.")
        XCTAssertEqual(try detail(move("moving", 4, "7", 0, "12", "null", look: 1)), "Moving sessions, 5 of 12. Keep the lid open.")
        XCTAssertEqual(try detail(move("waiting", 1, "2", 1, "null", "true")), "1 session moved, 2 still to go. Keep the lid open.")
        XCTAssertEqual(try detail(move("done", 12, "0", 1, "null", "true")), "12 sessions moved, 1 stays here.")
        // One whose agent may still run here is never counted as moved (the land's second review, 2026-12-27).
        XCTAssertEqual(try detail(move("done", 11, "0", 1, "null", "true", look: 1)), "1 needs a look before you close the lid. 11 moved, 1 stays.")
        XCTAssertEqual(try detail(move("done", 0, "0", 0, "null", "true", look: 2)), "2 need a look before you close the lid.")
        XCTAssertEqual(try detail(#"{"state":"done","moved":3,"left":0,"stays":0,"total":null,"reached":true}"#), "3 sessions moved.")
        XCTAssertEqual(try detail(move("done", 0, "0", 0, "null", "true")), "Builds and tests go to the worker until you end it.")
        XCTAssertEqual(try detail("null"), "Builds and tests go to the worker until you end it.")
        XCTAssertEqual(try detail(move("done", 0, "0", 2, "null", "true")), "No session moved, 2 stay here.")
        // The bar under it (his rule: data that can be a bar isn't left as text), and none with nothing to count.
        func progress(_ state: String, _ moved: Int, look: Int? = nil, left: Int? = nil, total: Int? = nil) -> Double? {
            SaverState.OutMove(state: state, moved: moved, look: look, left: left, total: total).progress
        }
        XCTAssertEqual(progress("moving", 2, look: 1, left: 9, total: 12), 0.25)
        XCTAssertEqual(progress("waiting", 9, left: 3), 0.75)
        XCTAssertNil(progress("waiting", 3))
        XCTAssertNil(progress("moving", 0))
        XCTAssertNil(progress("done", 12, left: 0))
        let off = SaverState(mode: "off", why: "", on_the_move: true)
        XCTAssertEqual(SaverState.expecting("out", from: off).out_move?.state, "waiting")
        XCTAssertNil(SaverState.expecting("off", from: SaverState.expecting("out", from: off)).out_move)
    }

    /// The user, 2026-12-26: "it's always elipses". Beside both buttons each title fits on one line, and the line
    /// under them wraps, however long a failed press makes it.
    @MainActor
    func testOutBannerNeverCutsItsText() {
        func height(_ low: Bool, _ failed: String? = nil) -> CGFloat {
            let banner = OutBanner(saver: SaverState(mode: "out", why: "", on_the_move: true, low_power: low), ending: false,
                                   failed: failed, power: {}, end: {})
            let host = NSHostingController(rootView: banner)
            return host.sizeThatFits(in: NSSize(width: 332, height: 1000)).height  // the popover's 360 less its padding
        }
        let calm = height(false)
        XCTAssertEqual(height(true), calm, accuracy: 0.5)
        XCTAssertLessThan(calm, 60, "one line each")
        let power = "Full power may not be set on both battery and charger."
        let fans = SaverState.fanTrouble("The fans may not be following load")!
        XCTAssertEqual(height(true, power), calm, accuracy: 0.5, "each trouble fits on one line")
        XCTAssertEqual(height(true, fans), calm, accuracy: 0.5)
        let both = height(true, power + "\n" + fans) - calm
        XCTAssertTrue(both > 5 && both < 20, "two troubles, two lines: \(both) more")
        XCTAssertGreaterThan(height(false, String(repeating: "Low power may not have taken. ", count: 6)), calm + 20)
    }

    /// Codex, slice 7 round 3, finding 8: the lid can close only once the move finished with nothing left here.
    @MainActor
    func testCheckInTooltipWaitsForTheMoveToFinish() {
        func tip(_ move: String?) -> String? { SaverMark.tooltip(SaverState(mode: "check-in", why: "", on_the_move: true, move: move)) }
        XCTAssertEqual(tip("done"), "Check-in mode: sessions run on the worker, so the lid can close.")
        for move in ["moving", "partial", nil] {
            XCTAssertFalse(tip(move)?.contains("lid can close") ?? true, move ?? "nil")
        }
        XCTAssertTrue(tip("moving")?.contains("keep the lid open") ?? false)
        XCTAssertTrue(tip("partial")?.contains("some sessions stayed on this Mac") ?? false)
        let json = Data(#"{"mode":"check-in","why":"","on_the_move":true,"move":"partial"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(SaverState.self, from: json).move, "partial")
        let older = Data(#"{"mode":"out","why":"","on_the_move":true}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(SaverState.self, from: older).move)
    }

    /// The user, 2026-11-25 22:55: amber means running low, 20% or less or under 30 minutes. Draining on the
    /// charger is the orange bolt alone, and color in the item means warnings only.
    @MainActor
    func testAmberMeansRunningLowOnly() {
        func ink(_ r: BatteryReading, _ minutes: Double?) -> NSColor {
            BatteryItemController.ink(BatteryItem.level(r, minutes: minutes))
        }
        XCTAssertEqual(ink(reading(amps: -5), 70), .labelColor, "a calm reading, in any mode")
        XCTAssertEqual(ink(reading(amps: -5), 29), .barAmber, "under 30 minutes")
        XCTAssertEqual(ink(reading(amps: -5), 30), .labelColor, "30 minutes is not under 30")
        XCTAssertEqual(ink(reading(pct: 20, amps: -5), 70), .barAmber, "20%")
        XCTAssertEqual(ink(reading(pct: 21, amps: -5), 70), .labelColor, "21%")
        XCTAssertEqual(ink(reading(external: true, amps: -2), 90), .labelColor, "draining on the charger isn't amber")
        XCTAssertEqual(ink(reading(pct: 18, external: true, amps: -2), 90), .barAmber, "draining on the charger at 18% is")
        XCTAssertEqual(ink(reading(external: true, amps: -2), 20), .barAmber, "and so is under 30 minutes")
        XCTAssertEqual(ink(reading(amps: -5), 8), .systemRed, "under 10 minutes")
        XCTAssertEqual(ink(reading(pct: 9, amps: -5), 70), .systemRed, "10% or under")
        XCTAssertEqual(BatteryItem.level(reading(pct: 90, external: true, charging: true, amps: 2), minutes: 20, limit: .notHolding(80)), 1,
                       "lim stays amber")
        XCTAssertEqual(BatteryItemController.iconFill(pct: 9), .systemRed)
        XCTAssertEqual(BatteryItemController.iconFill(pct: 80), .labelColor)
    }


    @MainActor
    func testStoreReadsTheSaverAtStartAndOnAChargerChange() async throws {
        final class Count: @unchecked Sendable { var n = 0 }
        let count = Count()
        let store = BatteryStore(log: nil, archive: nil, alerts: nil, limits: nil, defaults: nil, saver: {
            count.n += 1
            return SaverState(mode: count.n == 1 ? "out" : "check-in", why: "", on_the_move: true)
        }, awake: nil)
        store.refreshSaver()
        for _ in 0..<50 where store.saver == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.saver?.mode, "out")
        store.record(reading(amps: -5), now: Date(timeIntervalSince1970: 1000))  // first sample of the minute reads again
        for _ in 0..<50 where store.saver?.mode == "out" { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.saver?.mode, "check-in")
        XCTAssertEqual(count.n, 2)
    }

    @MainActor
    func testMenuBarWidths() {
        let full = BatteryItemController.image(reading(external: true, amps: 0), minutes: nil)
        let charging = BatteryItemController.image(reading(external: true, charging: true, amps: 4), minutes: 42)
        let onBattery = BatteryItemController.image(reading(amps: -5), minutes: 70)
        XCTAssertEqual(full.size.height, ceil(22 * NSImage.barScale))
        XCTAssertLessThan(full.size.width, 26 * NSImage.barScale, "the icon alone")
        XCTAssertGreaterThan(charging.size.width, onBattery.size.width, "charging adds the bolt")
        XCTAssertEqual(BatteryMath.clock(70), "1:10")
        XCTAssertEqual(BatteryItem.level(reading(external: true, amps: -2), minutes: 90), 0, "draining on the charger is the orange bolt, not amber")
        XCTAssertEqual(BatteryItem.level(reading(amps: -5), minutes: 9), 2)
    }
    @MainActor
    func testTopUpChargesToFullAndPutsTheLimitBackOnceUnplugged() throws {
        let suite = "fleet-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var current = 80, writes: [Int] = []
        let store = BatteryStore(log: nil, archive: nil, alerts: nil,
                                 limits: (read: { current }, write: { current = $0; writes.append($0); return .took }, gauging: { false }),
                                 defaults: defaults)
        store.start()
        XCTAssertEqual(store.limit, 80)
        store.startTopUp()
        XCTAssertTrue(store.toppingUp)
        XCTAssertEqual(store.limit, 100)
        XCTAssertEqual(writes, [100])
        XCTAssertEqual(defaults.integer(forKey: "chargeTopUpRestore"), 80, "kept so a relaunch mid top-up still restores it")
        store.record(reading(pct: 97, external: true, charging: true, amps: 3), now: Date(timeIntervalSince1970: 1000))
        XCTAssertTrue(store.toppingUp, "still on the charger")
        store.record(reading(pct: 100, amps: -1), now: Date(timeIntervalSince1970: 1010))
        XCTAssertFalse(store.toppingUp)
        XCTAssertEqual(store.limit, 80)
        XCTAssertEqual(writes, [100, 80])
        XCTAssertNil(defaults.object(forKey: "chargeTopUpRestore"))
    }

    @MainActor
    func testTopUpGoesByTheLimitAtThePressAndCancelRestoresAtOnce() {
        var current = 100, writes: [Int] = []
        let store = BatteryStore(log: nil, archive: nil, alerts: nil,
                                 limits: (read: { current }, write: { current = $0; writes.append($0); return .took }, gauging: { false }),
                                 defaults: nil)
        store.start()
        store.limitCharge()
        XCTAssertEqual(store.limit, 80)
        store.startTopUp()
        store.endTopUp()
        XCTAssertEqual(store.limit, 80)
        XCTAssertEqual(writes, [80, 100, 80])
        XCTAssertFalse(store.toppingUp)
        current = 100
        XCTAssertEqual(store.startTopUp(), .refused("The limit is off, so This Mac already charges to 100%"),
                       "turned off in System Settings since the minute's read: nothing to top up, and nothing to put back")
        XCTAssertEqual(store.limit, 100)
        XCTAssertEqual(writes, [80, 100, 80])
        XCTAssertEqual(ChargeTopUp(restore: 85).afterReading(external: false), 85)
        XCTAssertNil(ChargeTopUp(restore: 85).afterReading(external: true))
    }

    @MainActor
    func testLimitStateAgainstTheChargeLimit() {
        let now = 10_000.0
        func held(_ pct: Int, batt: Double = 0) -> [BatterySample] {
            stride(from: 3600, through: 0, by: -60).map { BatterySample(t: now - Double($0), pct: pct, draw: 30, batt: batt, ac: true) }
        }
        let draining = reading(pct: 92, external: true, amps: -1.5)
        XCTAssertEqual(LimitState.of(draining, limit: 80, toppingUp: false, day: [], now: now), .settling(80), "macOS bringing it down")
        XCTAssertEqual(BatteryItem.level(draining, minutes: 90, limit: .settling(80)), 0, "not amber while it comes down to the limit")
        XCTAssertEqual(BatteryItem.level(draining, minutes: 20), 1, "the same drain with no limit is amber under 30 minutes")
        XCTAssertEqual(LimitState.of(reading(pct: 90, external: true, charging: true, amps: 2), limit: 80, toppingUp: false, day: [], now: now),
                       .notHolding(80), "charging past the limit")
        XCTAssertEqual(LimitState.of(reading(pct: 84, external: true, charging: true, amps: 2), limit: 80, toppingUp: false, day: [], now: now),
                       .settling(80), "within the 5% slack")
        let still = reading(pct: 97, external: true, amps: 0)
        XCTAssertEqual(LimitState.of(still, limit: 80, toppingUp: false, day: held(97), now: now), .notHolding(80), "an hour at 97% without draining")
        XCTAssertEqual(LimitState.of(still, limit: 80, toppingUp: false, day: held(97, batt: -2), now: now), .settling(80), "draining down slowly")
        XCTAssertEqual(LimitState.of(still, limit: 80, toppingUp: false, day: Array(held(97).suffix(20)), now: now), .settling(80), "under an hour")
        XCTAssertEqual(LimitState.of(still, limit: 80, toppingUp: true, day: held(97), now: now), .none, "a top-up")
        XCTAssertEqual(LimitState.of(still, limit: 100, toppingUp: false, day: held(97), now: now), .none, "no limit")
        XCTAssertEqual(LimitState.of(reading(pct: 97, amps: -3), limit: 80, toppingUp: false, day: [], now: now), .none, "off the charger")
        XCTAssertEqual(LimitState.of(reading(pct: 80, external: true, amps: 0), limit: 80, toppingUp: false, day: [], now: now), .holding(80), "at the limit")
        let charging = reading(pct: 98, external: true, charging: true, amps: 1.7)
        XCTAssertEqual(LimitState.of(charging, limit: 80, toppingUp: false, day: [], now: now, gauging: true), .calibrating(80),
                       "macOS charging to full to recalibrate isn't the limit failing")
        XCTAssertEqual(LimitState.of(charging, limit: 80, toppingUp: true, day: [], now: now, gauging: true), .none, "a top-up")
        XCTAssertEqual(BatteryItem.level(charging, minutes: 13, limit: .calibrating(80)), 0, "not amber")
        XCTAssertFalse(LimitState.calibrating(80).stops, "it keeps its time to full")
        XCTAssertEqual(BatteryItemController.image(charging, minutes: 13, limit: .calibrating(80)).size,
                       BatteryItemController.image(charging, minutes: 13).size, "drawn as plain charging")
        let settling = BatteryItemController.image(draining, minutes: 90, limit: .settling(80))
        XCTAssertEqual(settling.size.width, BatteryItemController.icon(pct: 92, height: 22).size.width, "the plain icon, no wider")
    }

    /// The user, 2026-12-07: at the limit, the battery covering a load spike is macOS holding it there, not draining.
    @MainActor
    func testHoldingAtTheLimitIsNotDraining() {
        func state(_ r: BatteryReading, toppingUp: Bool = false) -> LimitState {
            LimitState.of(r, limit: 80, toppingUp: toppingUp, day: [], now: 0)
        }
        let spike = reading(pct: 80, external: true, amps: -0.6)
        XCTAssertEqual(spike.state, .draining)
        XCTAssertEqual(state(spike), .holding(80))
        XCTAssertEqual(state(reading(pct: 75, external: true, amps: -0.6)), .holding(80), "within the 5% slack")
        XCTAssertEqual(state(reading(pct: 74, external: true, amps: -0.6)), .none, "past the slack it's draining")
        XCTAssertEqual(state(reading(pct: 78, external: true, charging: true, amps: 2)), .none, "charging up to the limit")
        XCTAssertEqual(state(spike, toppingUp: true), .none, "a top-up")
        XCTAssertEqual(state(reading(pct: 80, amps: -5)), .none, "off the charger")
        // 2026-12-26: 75% on a 60 W charger said "held at limit" while the battery lost 46 W.
        func after(_ minutes: Int, batt: Double, ac: Bool = true, slept: Double = 0, _ r: BatteryReading) -> LimitState {
            let day = (0..<10).reversed().map {
                BatterySample(t: 1000 - Double($0) * 60 - ($0 > 2 ? slept : 0), pct: 76, draw: 106, batt: $0 < minutes ? batt : 0, ac: ac || $0 > 2)
            }
            return LimitState.of(r, limit: 80, toppingUp: false, day: day, now: 1010)
        }
        let outrun = reading(pct: 75, external: true, amps: -3.8)
        XCTAssertEqual(after(10, batt: -46, outrun), .none, "the load has outrun the charger")
        XCTAssertEqual(after(6, batt: -46, outrun), .none, "six samples a minute apart cover five minutes")
        XCTAssertEqual(after(5, batt: -46, outrun), .holding(80), "a spike under five minutes")
        XCTAssertEqual(after(10, batt: -46, slept: 60, outrun), .holding(80), "a sleep between two spikes")
        XCTAssertEqual(after(10, batt: -7, reading(pct: 80, external: true, amps: -0.6)), .holding(80), "a small steady drain")
        XCTAssertEqual(after(10, batt: -46, reading(pct: 76, external: true, amps: 0)), .holding(80), "the drain just stopped")
        XCTAssertEqual(after(10, batt: -46, ac: false, outrun), .holding(80), "plugged in under five minutes ago")
        XCTAssertEqual(after(10, batt: -46, reading(pct: 81, external: true, amps: -3.8)), .settling(80), "macOS bringing it down")
        XCTAssertEqual(BatteryItem.level(spike, minutes: 20, limit: .holding(80)), 0, "never amber")
        let held = BatteryItemController.image(spike, minutes: 4000, limit: .holding(80))
        XCTAssertEqual(held.size.width, BatteryItemController.icon(pct: 80, height: 22).size.width, "the icon with its limit tick, no wider")
        XCTAssertLessThan(held.size.width, BatteryItemController.image(spike, minutes: 4000).size.width, "not the draining percent and time")
    }

    func testThePublicReaderRefusesANumberTheScreensCantRound() throws {
        let read = { (w: String) in try Feed.decoder().decode(EnergyShare.self, from: Data(#"{"n":"Xcode","w":\#(w)}"#.utf8)) }
        XCTAssertEqual(try read("1.5"), EnergyShare(n: "Xcode", w: 1.5))
        XCTAssertEqual(try read("1798765432123456").w, 1_798_765_432_123_456, "a process's start, in microseconds")
        for bad in ["\"nan\"", "\"inf\"", "\"-inf\"", "1e999", "1e20", "-1e20", "9223372036854775807"] { XCTAssertThrowsError(try read(bad), bad) }
        let list = Data(#"[{"n":"Xcode","w":1},{"n":"Mail","w":1e20}]"#.utf8)
        XCTAssertThrowsError(try Feed.decoder().decode([EnergyShare].self, from: list))
    }
}
