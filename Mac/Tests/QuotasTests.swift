import XCTest
@testable import Quotas

final class QuotasTests: XCTestCase {
    @MainActor
    func testSpendArchiveAppendsOneLinePerReading() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("spend-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        UsageStore.archiveSpend(["2026-11-23": (claude: 12.5, codex: 3)], at: Date(timeIntervalSince1970: 0), to: url)
        UsageStore.archiveSpend(["2026-11-24": (claude: 1, codex: 0)], at: Date(timeIntervalSince1970: 60), to: url)
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(String(lines[0]), #"{"at":"1970-01-01T00:00:00Z","days":{"2026-11-23":{"claude":12.5,"codex":3}}}"#)
    }

    private func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "json"))
        return try Data(contentsOf: url)
    }
    private let now = Parse.date("2026-11-23T05:40:00Z")!

    func testCswapAccountsBecomeClaudeSubs() throws {
        let subs = try Parse.claudeSubs(cswap: fixture("cswap"), now: now)
        XCTAssertEqual(subs.map(\.name), ["personal", "work", "someone"])
        XCTAssertTrue(subs[0].isFull)
        XCTAssertEqual(subs[0].weekReset, Parse.date("2026-11-23T18:00:00Z"))
        XCTAssertEqual(subs[1].sessionUsed, 88)
        XCTAssertTrue(subs[1].active)
        XCTAssertEqual(subs[1].status, .open)
        XCTAssertEqual(subs[2].weekUsed, 0)
    }

    func testCodexBarReadsOneClaudeAccount() throws {
        let json = """
        [{"provider": "claude", "pace": {"secondary": {"expectedUsedPercent": 50}}, "usage": {
          "primary": {"usedPercent": 30, "windowMinutes": 300, "resetsAt": "2026-11-23T08:00:00Z"},
          "secondary": {"usedPercent": 68, "windowMinutes": 10080, "resetsAt": "2026-11-26T04:00:00Z"}}}]
        """
        let sub = try XCTUnwrap(Parse.providerSub(Data(json.utf8), kind: .claude, now: now))
        XCTAssertEqual(sub.weekUsed, 68)
        XCTAssertEqual(sub.weekReset, Parse.date("2026-11-26T04:00:00Z"))
        XCTAssertEqual(sub.sessionUsed, 30)
        XCTAssertEqual(sub.pace, 50)
        XCTAssertEqual(sub.label, "Claude")
        // The 5-hour session alone isn't a week.
        let session = #"[{"provider": "claude", "usage": {"primary": {"usedPercent": 30, "windowMinutes": 300}}}]"#
        XCTAssertNil(try Parse.providerSub(Data(session.utf8), kind: .claude, now: now))
    }

    func testOnlyServicesTurnedOnInCodexBarAreRead() {
        let json = #"[{"provider": "claude", "enabled": true, "displayName": "Claude"}, {"provider": "codex", "enabled": false}, {"provider": "cursor", "enabled": true}]"#
        XCTAssertEqual(Parse.servicesOn(Data(json.utf8)), [.claude])
        XCTAssertEqual(Parse.servicesOn(Data("not json".utf8)), [.claude, .codex, .devin], "an older CodexBar can't say")
    }

    func testAServiceNotInUseIsNeverReportedUnread() {
        let all: Set<Sub.Kind> = [.claude, .codex, .devin]
        XCTAssertEqual(UsageStore.unread(read: [.claude], on: all, inUse: [.claude]), [])
        XCTAssertEqual(UsageStore.unread(read: [.claude], on: all, inUse: all), [.codex, .devin])
        XCTAssertEqual(UsageStore.unread(read: [], on: [.codex], inUse: all), [.codex], "off in CodexBar isn't a failure")
    }

    func testExpiredLoginKeepsTheLastReading() throws {
        let json = """
        {"accounts": [
          {"number": 3, "alias": "coordination", "usageStatus": "relogin_required", "usage": null,
           "lastGoodUsage": {"sevenDay": {"pct": 100.0, "resetsAt": "2026-11-25T22:00:00.491874+00:00"}}},
          {"number": 4, "alias": "gone", "usageStatus": "relogin_required", "usage": null,
           "lastGoodUsage": {"sevenDay": {"pct": 80.0, "resetsAt": "2026-11-20T22:00:00+00:00"}}},
          {"number": 5, "alias": "fresh", "usage": {"sevenDay": {"pct": 0, "resetsAt": null}}}
        ]}
        """
        let subs = try Parse.claudeSubs(cswap: Data(json.utf8), now: now)
        XCTAssertTrue(subs[0].needsLogin)
        XCTAssertTrue(subs[0].isFull)
        XCTAssertEqual(subs[0].weekReset, Parse.date("2026-11-25T22:00:00Z"))
        XCTAssertEqual(subs[0].extras.count, 1)
        // A last reading from a week that has since reset says nothing about now.
        XCTAssertEqual(subs[1].weekUsed, 0)
        XCTAssertNil(subs[1].weekReset)
        XCTAssertFalse(subs[1].unstarted)
        XCTAssertTrue(subs[2].unstarted)
    }

    func testCodexShowsResetCreditAndCredits() throws {
        let sub = try XCTUnwrap(Parse.providerSub(fixture("codex"), kind: .codex, now: now))
        XCTAssertEqual(sub.weekUsed, 98)
        XCTAssertEqual(sub.pace, 61)
        XCTAssertEqual(sub.extras.count, 2)
        XCTAssertTrue(sub.extras[0].hasPrefix("1 full reset · expires Dec 12"), sub.extras[0])
        XCTAssertEqual(sub.extras[1], "17,785 credits")
    }

    func testSpentBalanceStaysAtZero() throws {
        var sub = try XCTUnwrap(Parse.providerSub(fixture("devin"), kind: .devin, now: now))
        sub.extras = []
        sub.balance = nil
        let empty = sub.withEmptyBalance()
        XCTAssertEqual(empty.balance, 0)
        XCTAssertEqual(empty.extras, ["$0 extra usage left"])
        let codex = try XCTUnwrap(Parse.providerSub(fixture("codex"), kind: .codex, now: now))
        XCTAssertEqual(codex.withEmptyBalance(), codex)
    }

    func testDevinShowsExtraSpendAndElapsedPace() throws {
        let sub = try XCTUnwrap(Parse.providerSub(fixture("devin"), kind: .devin, now: now))
        XCTAssertEqual(sub.extras, ["$1.1k extra usage left"])
        XCTAssertEqual(sub.pace!, 100 - (sub.weekReset!.timeIntervalSince(now) / Sub.week * 100), accuracy: 0.01)
        XCTAssertEqual(sub.status, .ahead)
    }

    func testSpendSumsByDay() throws {
        let spend = try Parse.spend(fixture("cost"))
        XCTAssertEqual(spend["2026-11-22"]?.claude, 3568.4)
        XCTAssertEqual(spend["2026-11-22"]?.codex, 37.0)
        XCTAssertEqual(spend["2026-11-21"]?.claude, 0)
    }

    func testHistoryMatchesWindowByResetTime() throws {
        let points = try Parse.weeklyHistory(fixture("history"), reset: Parse.date("2026-11-28T12:00:00Z")!)
        XCTAssertEqual(points.map(\.used), [5, 20])
    }


    func testResetCountdownStaysInHoursUnder48() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(Format.until(now.addingTimeInterval(5 * 3600), now: now), "5h")
        XCTAssertEqual(Format.until(now.addingTimeInterval(26 * 3600), now: now), "26h")
        XCTAssertEqual(Format.until(now.addingTimeInterval(47 * 3600), now: now), "47h")
        XCTAssertEqual(Format.until(now.addingTimeInterval(49 * 3600), now: now), "2d")
    }

    func testBandFloorIsTheMostAnyResetNeeds() {
        // a: 20 left in 10h (2/h). a and b: 80 left in 20h (4/h). The floor is 4.
        let subs = [Sub(name: "a", kind: .claude, weekUsed: 80, weekReset: now.addingTimeInterval(10 * 3600)),
                    Sub(name: "b", kind: .claude, weekUsed: 40, weekReset: now.addingTimeInterval(20 * 3600))]
        let band = Band.from(subs: subs, forecast: [1], now: now)
        XCTAssertEqual(band.floor, 4, accuracy: 0.001)
        // Before a resets: 80 / 10h. Before b: 80 + a's fresh 100 over 20h = 9. The ceiling is 8.
        XCTAssertEqual(band.ceiling, 8, accuracy: 0.001)
        XCTAssertEqual(band.next?.name, "A")
        // At 1 an hour, a gets 10 of its 20 by its reset and the pair 20 of 80 by b's.
        XCTAssertEqual(band.deadlines.map(\.short), [10, 60])
        XCTAssertEqual(band.shortest?.name, "B")
        XCTAssertEqual(band.shortRate, 3, accuracy: 0.001)
        XCTAssertEqual(band.zone(3), .under)
        XCTAssertEqual(band.zone(5), .inside)
        XCTAssertEqual(band.zone(9), .over)
        XCTAssertEqual(band.ratio(6), 1.5, accuracy: 0.001)
    }

    func testBandSkipsResetsMinutesAwayAndDeadLogins() {
        var dead = Sub(name: "c", kind: .claude, weekUsed: 0, weekReset: now.addingTimeInterval(5 * 3600))
        dead.needsLogin = true
        let subs = [Sub(name: "a", kind: .claude, weekUsed: 90, weekReset: now.addingTimeInterval(600)), dead,
                    Sub(name: "b", kind: .claude, weekUsed: 50, weekReset: now.addingTimeInterval(30 * 3600))]
        let band = Band.from(subs: subs, forecast: [10], now: now)
        // a's 10 minutes away doesn't set the floor; its points count toward b's deadline: 60 over 30h.
        XCTAssertEqual(band.floor, 2, accuracy: 0.001)
        XCTAssertNil(band.shortest)
    }

    func testBandForecastRepeatsTheSameHoursOfPastWeeks() {
        let steps = [Burn.Step(at: now.addingTimeInterval(-Sub.week + 1800), points: 4),
                     Burn.Step(at: now.addingTimeInterval(-2 * Sub.week + 1800), points: 2),
                     Burn.Step(at: now.addingTimeInterval(-Sub.week + 5 * 3600 + 60), points: 6)]
        let f = Band.forecast(steps: steps, since: now.addingTimeInterval(-3 * Sub.week), now: now)
        XCTAssertEqual(f.count, Runway.hours)
        XCTAssertEqual(f[0], 3, accuracy: 0.001)
        XCTAssertEqual(f[5], 3, accuracy: 0.001)
        // A log under a week old forecasts nothing, and the store falls back to a flat rate.
        XCTAssertTrue(Band.forecast(steps: steps, since: now.addingTimeInterval(-86_400), now: now).isEmpty)
        XCTAssertEqual(Band.points([2], hours: 1.5), 3, accuracy: 0.001)
    }

    func testRunwayLastsWhenResetsArriveInTime() {
        let subs = [Sub(name: "a", kind: .claude, weekUsed: 100, weekReset: now.addingTimeInterval(10 * 3600)),
                    Sub(name: "b", kind: .claude, weekUsed: 50, weekReset: now.addingTimeInterval(100 * 3600))]
        // b covers the first 10 hours; then a's fresh window covers 159 hours at 0.5 an hour.
        let r = Runway.project(subs: subs, burnPerHour: 0.5, extraSubs: 0, now: now)
        XCTAssertTrue(r.dryHours.isEmpty)
        XCTAssertEqual(r.points.first?.left, 49.5)
    }

    func testRunwayRunsDryAndAnExtraSubHelps() {
        let subs = [Sub(name: "a", kind: .claude, weekUsed: 90, weekReset: now.addingTimeInterval(50 * 3600))]
        let base = Runway.project(subs: subs, burnPerHour: 2, extraSubs: 0, now: now)
        // 10 points left at 2 an hour runs out after hour 4, and a is back at hour 50.
        XCTAssertEqual(base.dryHours.first, 5)
        XCTAssertEqual(base.dryHours.filter { $0 < 50 }.count, 45)
        let plus = Runway.project(subs: subs, burnPerHour: 2, extraSubs: 1, now: now)
        XCTAssertTrue(plus.dryHours.filter { $0 < 50 }.isEmpty)
        XCTAssertLessThan(plus.dryHours.count, base.dryHours.count)
    }

    func testRunwayRatesFollowLastWeeksHoursAtThePickedLevel() {
        // 7 points used 100 hours before now, and an old step so the log reaches back a week.
        let steps = [Burn.Step(at: now.addingTimeInterval(-8 * 86_400), points: 3),
                     Burn.Step(at: now.addingTimeInterval(-100 * 3600 + 60), points: 7)]
        let r = Runway.rates(steps: steps, level: 2, now: now)
        XCTAssertEqual(r.count, 168)
        // All of last week's use fell in hour 68 of it, so that hour carries the whole week at 2 an hour.
        XCTAssertEqual(r[68], 2 * 168, accuracy: 1e-9)
        XCTAssertEqual(r.reduce(0, +) / 168, 2, accuracy: 1e-9)
        // A log that starts yesterday gives the flat level.
        XCTAssertEqual(Runway.rates(steps: [Burn.Step(at: now.addingTimeInterval(-3600), points: 1)], level: 2, now: now), [2])
    }

    func testRunwayPaceAveragesThreeHoursAgainstWhatTheSubsSustain() {
        // 1 sub sustains 100/168 points an hour; 3 points in one hour, 6 hours ago.
        let steps = [Burn.Step(at: now.addingTimeInterval(-6 * 3600 + 60), points: 3)]
        let pace = Runway.pace(steps: steps, subs: 1, now: now)
        XCTAssertEqual(pace[-6]!, 1 * 168 / 100, accuracy: 1e-9)
        XCTAssertEqual(pace[-5]!, pace[-6]!, accuracy: 1e-9)
        XCTAssertEqual(pace[-3], 0)
        XCTAssertEqual(pace.count, 168)
    }

    func testRunwayUsesEachHoursRate() {
        let subs = [Sub(name: "a", kind: .claude, weekUsed: 90, weekReset: now.addingTimeInterval(500 * 3600))]
        // 10 points left: nothing used the first 3 hours, then 5 an hour runs dry at hour 5.
        let r = Runway.project(subs: subs, rates: [0, 0, 0] + Array(repeating: 5, count: 165), extraSubs: 0, now: now)
        XCTAssertEqual(r.points[2].left, 10)
        XCTAssertEqual(r.dryHours.first, 5)
    }

    func testRunwayPastSumsEachSampleAndLeavesGaps() {
        let ids = ["claude:a", "claude:b"]
        let samples: [(at: Date, used: [String: Double], resets: [String: Date])] = [
            (now.addingTimeInterval(-10 * 3600), ["claude:a": 40], [:]),
            (now.addingTimeInterval(-3 * 3600 - 60), ["claude:a": 90, "claude:b": 20], [:]),
            (now.addingTimeInterval(-2 * 3600 - 60), ["claude:a": 90, "claude:b": 20], ["claude:a": now.addingTimeInterval(-2 * 3600 - 30)]),
        ]
        let p = Runway.past(samples, ids: ids, now: now)
        // Hour -10: b wasn't there yet, so a's 60. Hours -9 to -4 have no sample within the hour.
        XCTAssertEqual(p.first { $0.hour == -10 }?.left, 60)
        XCTAssertNil(p.first { $0.hour == -5 })
        XCTAssertEqual(p.first { $0.hour == -3 }?.left, 90)
        // By hour -2 a's reset had passed, so it counts full even though the sample says 90.
        XCTAssertEqual(p.first { $0.hour == -2 }?.left, 180)
        // Hours -1 and 0 are more than an hour past the last sample.
        XCTAssertEqual(p.last?.hour, -2)
    }



    func testOtherMacsComeFromHostsJSONAndLoginsAreMarked() {
        let hosts = Host.parse(Data("""
        {"Laptop": {"name": "Laptop", "ssh": "daily-mac", "min_slots": 3},
         "Server": {"name": "the worker", "label": "Ember", "role": "worker", "ssh": "ember"},
         "Third": {"name": "Third", "ssh": "third-mac"}}
        """.utf8))
        XCTAssertEqual(hosts.map(\.key), ["Laptop", "Server", "Third"])
        XCTAssertEqual(Host.others(hosts, hostname: "Laptop-MacBook-Pro.local").map(\.name), ["Ember", "Third"])
        let moved = Host.parse(Data("""
        {"Laptop": {"label": "Nova", "ssh": "daily-mac", "hostnames": ["Nova", "MacBook-Pro"]},
         "Atlas": {"label": "Atlas", "ssh": "atlas", "hostnames": ["Atlas", "Laptop-MacBook-Pro"]},
         "Server": {"label": "Ember", "ssh": "ember"}}
        """.utf8))
        XCTAssertEqual(Host.others(moved, hostname: "Laptop-MacBook-Pro").map(\.name), ["Nova", "Ember"])
        XCTAssertEqual(Host.others(moved, hostname: "MacBook-Pro.local").map(\.name), ["Atlas", "Ember"])
        XCTAssertEqual(Host.others(moved, hostname: "Nova").map(\.name), ["Atlas", "Ember"])
        XCTAssertEqual(Host.others(moved, hostname: "Server-MacBook-Pro").map(\.name), ["Atlas", "Nova"], "sorted by key")
        let dead = RemoteLogins.parse(Data("""
        {"schemaVersion": 3, "accounts": {"1": {"email": "cr@x.com", "authDeadStrikes": 1}, "2": {"email": "wla@x.com", "authDeadStrikes": 0}}}
        """.utf8))!
        var cr = Sub(name: "cr", kind: .claude, weekUsed: 10); cr.email = "cr@x.com"
        var open = Sub(name: "openai", kind: .claude, weekUsed: 0); open.email = "openai@x.com"
        let out = RemoteLogins.annotate([cr, open], with: [.init(host: hosts[1], dead: dead)])
        XCTAssertEqual(out[0].loginExpiredOn, ["Ember"])
        XCTAssertEqual(out[1].missingOn, ["Ember"])
        XCTAssertEqual(out[1].extras, ["Not on Ember"])
        XCTAssertEqual(open.label, "OpenAI")
        XCTAssertEqual(cr.label, "CR")
    }

    /// cswap rotates its log at 1 MB; the backups still count.
    @MainActor
    func testBurnLogReadsRotatedBackupsOldestFirst() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("claude-swap.log")
        try "2026-12-01 10:00:00,000 - INFO - usage a@x: 7d 10%\n".write(to: dir.appendingPathComponent("claude-swap.log.2"), atomically: true, encoding: .utf8)
        try "2026-12-06 19:00:00,000 - INFO - usage a@x: 7d 30%\n".write(to: dir.appendingPathComponent("claude-swap.log.1"), atomically: true, encoding: .utf8)
        try "2026-12-06 20:00:00,000 - INFO - usage a@x: 7d 35%\n".write(to: log, atomically: true, encoding: .utf8)
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm"
        let kept = dir.appendingPathComponent("kept")
        let reader = BurnLog(url: log, archive: kept)
        XCTAssertEqual(reader.read(now: f.date(from: "2026-12-06 21:00")!).map(\.points), [20, 5])
        XCTAssertEqual(reader.first, f.date(from: "2026-12-01 10:00"))
        // A rotation (a new file under the same name) reads the backups again rather than starting over.
        for (from, to) in [("claude-swap.log.2", "claude-swap.log.3"), ("claude-swap.log.1", "claude-swap.log.2"), ("claude-swap.log", "claude-swap.log.1")] {
            try FileManager.default.moveItem(at: dir.appendingPathComponent(from), to: dir.appendingPathComponent(to))
        }
        try "2026-12-06 21:00:00,000 - INFO - usage a@x: 7d 37%\n".write(to: log, atomically: true, encoding: .utf8)
        XCTAssertEqual(reader.read(now: f.date(from: "2026-12-06 22:00")!).map(\.points).reduce(0, +), 27)
        // Each backup is kept once under its first time, however cswap renumbers it.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: kept.path).sorted(), [
            "claude-swap-2026-12-01_10-00-00.log", "claude-swap-2026-12-06_19-00-00.log", "claude-swap-2026-12-06_20-00-00.log"])
    }

    func testBurnCountsEachRiseInCswapsLog() {
        let log = """
        2026-11-23 08:00:00,100 - INFO - usage a@x.com: 7d 40% (resets Nov 28 03:59)
        2026-11-23 08:05:00,100 - INFO - usage b@x.com: 5h 13% (resets 13:29) · 7d 10% (resets Nov 28 03:59)
        2026-11-23 09:00:00,100 - INFO - usage a@x.com: 7d 46% (resets Nov 28 03:59)
        2026-11-23 09:01:00,100 - INFO - usage a@x.com: 7d 45% (resets Nov 28 03:59)
        2026-11-23 09:02:00,100 - INFO - usage a@x.com: 7d 46% (resets Nov 28 03:59)
        2026-11-23 09:30:00,100 - INFO - usage b@x.com: 5h 20% (resets 13:29) · 7d 12% (resets Nov 28 03:59)
        2026-11-23 09:40:00,100 - INFO - Switched from account 7 to 6
        2026-11-23 09:50:00,100 - INFO - usage b@x.com: 7d 0% (resets Dec 5 03:59)
        2026-11-23 09:55:00,100 - INFO - usage b@x.com: 7d 3% (resets Dec 5 03:59)
        """
        var last: [String: Double] = [:]
        let steps = Burn.steps(Substring(log), last: &last)
        // a: +6; the 1-point dip is a stale reading, not a climb to count twice. b: +2, reset, +3.
        XCTAssertEqual(steps.map(\.points), [6, 2, 3])
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"
        let at = f.date(from: "2026-11-23 10:00")!
        let burn = Burn.from(steps, subs: 7, now: at)
        XCTAssertNil(burn.perHour[30])               // 30m is no longer a window
        XCTAssertEqual(burn.perHour[120], 11.0 / 2)
        XCTAssertEqual(burn.perHour[Burn.menuBar], 11.0 / 4)
        XCTAssertEqual(burn.ratio(120), 5.5 / (700.0 / 168), accuracy: 0.001)
        // With the log starting at 9:00, a 30-day window averages the hour it holds and shows a dash.
        let short = Burn.from(steps, subs: 7, now: at, since: f.date(from: "2026-11-23 09:00")!)
        XCTAssertEqual(short.perHour[TimeRange.d30.minutes], 11)
        XCTAssertTrue(short.covers(120))
        XCTAssertFalse(short.covers(TimeRange.d30.minutes))
    }

    func testNewSubsFillOnlyFiveHourWindowsAtATime() {
        // Every sub full for the week, burning 8 points an hour.
        let subs = [Sub(name: "a", kind: .claude, weekUsed: 100, weekReset: now.addingTimeInterval(200 * 3600))]
        // One new sub gives at most 26 points per 5 hours, about 5 an hour: short every window.
        let one = Runway.project(subs: subs, burnPerHour: 8, extraSubs: 1, now: now)
        XCTAssertEqual(one.dryHours.first, 3)
        // Two keep pace hour by hour until their 200 points run out.
        let two = Runway.project(subs: subs, burnPerHour: 8, extraSubs: 2, now: now)
        XCTAssertFalse(two.dryHours.contains { $0 < 20 })
        XCTAssertEqual(Runway.buyNow(subs: subs, burnPerHour: 0, now: now), 0)
    }

    func testASubStillCappedWaitsForItsWindow() {
        let capped = Sub(name: "new", kind: .claude, weekUsed: 30, weekReset: now.addingTimeInterval(150 * 3600),
                         sessionUsed: 100, sessionReset: now.addingTimeInterval(2 * 3600))
        let r = Runway.project(subs: [capped], burnPerHour: 4, extraSubs: 0, now: now)
        XCTAssertEqual(Array(r.dryHours.prefix(2)), [0, 1])
        XCTAssertFalse(r.dryHours.contains(2))
    }

    func testEachEmptyHourKnowsHowManyExtraSubsFillIt() {
        let subs = [Sub(name: "a", kind: .claude, weekUsed: 90, weekReset: now.addingTimeInterval(50 * 3600))]
        let base = Runway.project(subs: subs, burnPerHour: 2, extraSubs: 0, now: now)
        let needs = Runway.extraNeeded(subs: subs, burnPerHour: 2, now: now)
        XCTAssertEqual(Set(needs.keys), Set(base.dryHours))
        // One extra sub covers the gap before a resets.
        XCTAssertEqual(needs[5], 1)
        for (h, k) in needs {
            XCTAssertFalse(Runway.project(subs: subs, burnPerHour: 2, extraSubs: min(k, 5), now: now).dryHours.contains(h) && k <= 5)
        }
        let w = try! XCTUnwrap(base.weakest(extraNeeded: needs))
        XCTAssertEqual(needs[w], needs.values.max())
    }

    func testOpenSubsComeFirstThenFullOnesByReturn() {
        let t = { (h: Double) in self.now.addingTimeInterval(h * 3600) }
        let subs = [Sub(name: "fullLate", kind: .claude, weekUsed: 100, weekReset: t(90)),
                    Sub(name: "openLate", kind: .claude, weekUsed: 30, weekReset: t(150)),
                    Sub(name: "fullSoon", kind: .claude, weekUsed: 100, weekReset: t(5)),
                    Sub(name: "openSoon", kind: .claude, weekUsed: 60, weekReset: t(40))]
        XCTAssertEqual(Sub.ordered(subs).map(\.name), ["openSoon", "openLate", "fullSoon", "fullLate"])
    }

    func testCurveValueInterpolates() {
        let pts = [UsagePoint(at: now, used: 0), UsagePoint(at: now.addingTimeInterval(100), used: 50)]
        XCTAssertEqual(HistoryStore.value(pts, at: now.addingTimeInterval(50)), 25)
        XCTAssertEqual(HistoryStore.value(pts, at: now.addingTimeInterval(500)), 50)
    }

    func testFleetPace() {
        // Seven subs should use one full limit, 100 points, a day.
        let subs = (0..<7).map { Sub(name: "s\($0)", kind: .claude, weekUsed: $0 < 5 ? 100 : 30) }
        let fleet = Fleet(subs: subs, lastDay: 81)
        XCTAssertEqual(fleet.targetPerDay, 100)
        XCTAssertEqual(fleet.ratio, 0.81, accuracy: 0.001)
        XCTAssertEqual(fleet.paceLabel, "Below pace")
        XCTAssertEqual(fleet.open.count, 2)
        XCTAssertEqual(Fleet(subs: subs, lastDay: 105).paceLabel, "On pace")
        // One sub gives 100/7 a day, so 140 points a day needs 9.8 subs.
        XCTAssertEqual(Fleet(subs: subs, lastDay: 140).subsNeeded, 9.8, accuracy: 0.01)
        XCTAssertEqual(Fleet(subs: subs, lastDay: 100).subsNeeded, 7, accuracy: 0.01)
    }

    // MARK: weekly need

    private func sample(_ reset: Date, hoursIn: Double, _ used: Double) -> Need.Sample {
        Need.Sample(reset: reset, point: UsagePoint(at: reset.addingTimeInterval(-Sub.week + hoursIn * 3600), used: used))
    }

    func testWindowsMergeReadingsWhoseResetsDisagreeByAMinute() {
        let r = now.addingTimeInterval(3600)
        let w = Need.windows([sample(r, hoursIn: 10, 20), sample(r.addingTimeInterval(-60), hoursIn: 20, 15), sample(r, hoursIn: 30, 50)])
        XCTAssertEqual(w.count, 1)
        // Usage never goes down inside a window, so the 15 reads as 20.
        XCTAssertEqual(w[0].curve.map(\.used), [0, 20, 20, 50])
    }

    func testAWeekWithRoomCountsPointsUsed() {
        // Two accounts that reset at `now`, each 100 used by the end, room the whole week until the last sample.
        let windows = Need.windows([sample(now, hoursIn: 167, 90), sample(now.addingTimeInterval(4 * 3600), hoursIn: 167, 60)])
        let week = Need.weeks(windows, now: now, count: 1)[0]
        XCTAssertEqual(week.dryHours, 0)
        XCTAssertGreaterThan(week.used, 140)
        XCTAssertEqual(week.subs, week.used / 100, accuracy: 0.01)
    }

    func testDryHoursStretchTheWeek() {
        // One account full halfway through: it used 100 in 84 hours, so the week needed about 2 subs.
        let windows = Need.windows([sample(now, hoursIn: 84, 100)])
        let week = Need.weeks(windows, now: now, count: 1)[0]
        // Full counts from 98%, which this account reaches at hour 82.
        XCTAssertEqual(week.dryHours, 86)
        XCTAssertEqual(week.subs, 2.05, accuracy: 0.01)
    }

    func testUnusedCountsWhatWasLeftAtEachPastReset() {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.timeZone = cal.timeZone
        let past = now.addingTimeInterval(-2 * 86_400), later = now.addingTimeInterval(86_400)
        let windows = Need.windows([
            sample(past, hoursIn: 167, 85),                            // reset two days ago with 15 left
            sample(past.addingTimeInterval(-8 * 3600), hoursIn: 160, 100), // full at its reset
            sample(past.addingTimeInterval(-30 * 3600), hoursIn: 100, 40),  // last read 68 hours before its reset
            sample(later, hoursIn: 100, 10),                           // still running
        ])
        let byDay = Unused.byDay(windows, now: now, calendar: cal)
        XCTAssertEqual(byDay[f.string(from: past)] ?? 0, 15, accuracy: 0.01)
        XCTAssertEqual(byDay.values.reduce(0, +), 15, accuracy: 0.01)
    }

    func testUnusedUsedSumsGrowthInsideTheSpan() {
        // 0 at the window's start to 70 at hour 70, so the last day of that climb is 24 points.
        let reset = now.addingTimeInterval(98 * 3600)
        let windows = Need.windows([sample(reset, hoursIn: 70, 70)])
        XCTAssertEqual(Unused.used(windows, from: now.addingTimeInterval(-24 * 3600), to: now), 24, accuracy: 0.01)
    }

    func testAdviceAddsOnAnyHeavyWeekAndDropsOnlyWhenAllAreLight() {
        func weeks(_ subs: [Double]) -> [WeekNeed] { subs.map { WeekNeed(end: now, used: 0, dryHours: 0, subs: $0) } }
        XCTAssertEqual(Need.advice(weeks([7.3, 5.7, 4.1, 4.0]), have: 7), .add(1))
        XCTAssertEqual(Need.advice(weeks([6.9, 5.7, 4.1, 4.0]), have: 7), .keep)
        XCTAssertEqual(Need.advice(weeks([6.0, 5.7, 4.1, 4.0]), have: 7), .drop(1))
    }

    // MARK: memory alert and heavy's runs

    private func mac(swapUsed: Double, swapTotal: Double = 10, pressure: Int = 1, hereLinux: Int = 0) throws -> MacsReading.Mac {
        let gib = 1_073_741_824.0
        let json = """
        {"key": "Laptop", "name": "Atlas", "cores": 18, "load": [9, 9, 9], "status": "busy", "level": 1, "per_core": 5, "trend": "steady",
         "swap": {"total": \(swapTotal * gib), "used": \(swapUsed * gib)}, "pressure": \(pressure),
         "mem_groups": [{"label": "Claude Code", "mb": 21504, "procs": 115}, {"label": "Paradev", "mb": 5489, "procs": 1}],
         "placements": {"here": 7, "there": 2, "cloud": 1, "here_linux": \(hereLinux), "there_linux": 0,
                        "linux_here": [{"cmd": "npm run types", "project": "notes", "peak_mb": 2189, "t": 1}]}}
        """
        return try JSONDecoder().decode(MacsReading.Mac.self, from: Data(json.utf8))
    }

    func testMemoryAlertFiresAtNinetyPercentSwapOrCriticalPressure() throws {
        XCTAssertEqual(MemoryAlert.state(try mac(swapUsed: 9.1)), .fire)
        XCTAssertEqual(MemoryAlert.state(try mac(swapUsed: 1, pressure: 4)), .fire)
        XCTAssertEqual(MemoryAlert.state(try mac(swapUsed: 8)), .hold)
        XCTAssertEqual(MemoryAlert.state(try mac(swapUsed: 7)), .clear)
        XCTAssertEqual(MemoryAlert.state(try mac(swapUsed: 0, swapTotal: 0)), .clear)
    }

    func testMemoryAlertNamesTheBiggestGroupsAndLinuxChecksHere() throws {
        let text = try XCTUnwrap(MemoryAlert.text(try mac(swapUsed: 9.5, hereLinux: 4), name: "Laptop"))
        XCTAssertEqual(text.title, "Laptop is short on memory: swap is 9.5 of 10.0 GB")
        XCTAssertEqual(text.body, "Most memory: Claude Code 21.0 GB (115 processes) · Paradev 5.4 GB. "
                       + "4 Linux checks ran here this hour; the cloud lane can take them.")
        let quiet = try XCTUnwrap(MemoryAlert.text(try mac(swapUsed: 1, pressure: 4), name: "The worker"))
        XCTAssertEqual(quiet.title, "The worker is short on memory: memory pressure is critical")
    }

    private func guarded(free: Double, problems: [String], ts: Double = 1_000_000, mirror: Bool = false) throws -> MacsReading.Mac {
        let list = problems.map { "\"\($0)\"" }.joined(separator: ", ")
        let json = """
        {"key": "Server", "name": "Ember", "cores": 10, "load": [1, 1, 1], "status": "calm", "level": 0, "per_core": 0.1, "trend": "steady",
         "disk_guard": {"t": "2026-11-23T20:18:42", "ts": \(ts), "free_gib": \(free), "floor_gib": 100, "worktrees_removed": 0,
                        "offloaded": 0, "mirror_generations": 14, "mirror_stuck": \(mirror), "low": \(free < 100), "problems": [\(list)]}}
        """
        return try JSONDecoder().decode(MacsReading.Mac.self, from: Data(json.utf8))
    }

    func testDiskAlertFiresOnProblemsAndRearmsTenOverTheFloor() throws {
        let now = 1_000_600.0
        let low = try guarded(free: 93.2, problems: ["only 93 GiB free after cleanup and offload"])
        XCTAssertEqual(DiskAlert.state(low, now: now), .fire)
        XCTAssertEqual(DiskAlert.state(try guarded(free: 104, problems: []), now: now), .hold)
        XCTAssertEqual(DiskAlert.state(try guarded(free: 111, problems: []), now: now), .clear)
        XCTAssertEqual(DiskAlert.state(try guarded(free: 111, problems: [], mirror: true), now: now), .hold)
        // A run from hours ago says nothing about the disk now.
        XCTAssertEqual(DiskAlert.state(low, now: now + 3 * 3600), .hold)
        XCTAssertNil(DiskAlert.badge(low, now: now + 3 * 3600))
        let text = try XCTUnwrap(DiskAlert.text(low, name: "Ember"))
        XCTAssertEqual(text.title, "Ember has 93 GB free after cleanup")
        XCTAssertEqual(text.body, "Only 93 GiB free after cleanup and offload. Disk guard keeps clearing every 30 minutes toward 100 GB.")
    }

    func testCriticalDiskAlertFollowsTheLiveReadingEvenWithAStaleGuard() throws {
        func live(_ gb: Double) throws -> MacsReading.Mac {
            let json = #"{"key": "Server", "name": "Ember", "cores": 10, "load": [1, 1, 1], "status": "calm", "level": 0, "per_core": 0.1, "trend": "steady", "disk": {"free": \#(gb * 1e9), "total": 1e12}}"#
            return try JSONDecoder().decode(MacsReading.Mac.self, from: Data(json.utf8))
        }
        XCTAssertEqual(DiskAlert.criticalState(try live(22)), .fire)
        XCTAssertEqual(DiskAlert.criticalState(try live(35)), .hold)
        XCTAssertEqual(DiskAlert.criticalState(try live(45)), .clear)
        XCTAssertEqual(DiskAlert.criticalText(try live(22), name: "Ember")?.title, "Ember has 22 GB free")
        XCTAssertNil(DiskAlert.criticalText(try live(45), name: "Ember"))
        // No disk guard status at all, yet the badge is red.
        XCTAssertEqual(DiskAlert.badge(try live(35), now: 0), 2)
        XCTAssertNil(DiskAlert.badge(try live(150), now: 0))
    }

    func testDiskBadgeIsAmberUnderTheFloorAndRedUnderForty() throws {
        let now = 1_000_600.0
        XCTAssertEqual(DiskAlert.badge(try guarded(free: 93, problems: ["x"]), now: now), 1)
        XCTAssertEqual(DiskAlert.badge(try guarded(free: 30, problems: ["x"]), now: now), 2)
        XCTAssertNil(DiskAlert.badge(try guarded(free: 130, problems: []), now: now))
        var m = try guarded(free: 93, problems: ["x"]), calm = try guarded(free: 130, problems: [])
        m.here = true
        calm.here = true
        // Low disk marks the graph's corner on every Mac, and never widens the item.
        for here in [true, false] {
            m.here = here
            calm.here = here
            XCTAssertEqual(MacsItemController.columns([m], now: now)[0].flag, 1)
            XCTAssertEqual(MacsItemController.columns([calm], now: now)[0].flag, 0)
            XCTAssertEqual(MacsItemController.columns([m], now: now)[0].x.upperBound,
                           MacsItemController.columns([calm], now: now)[0].x.upperBound, accuracy: 0.5)
        }
    }

    func testLoadMeterTrackIsTheMacsShareOfTheBiggestMacsCores() throws {
        func mac(_ key: String, _ cores: Int?) throws -> MacsReading.Mac {
            let c = cores.map { #", "cores": \#($0)"# } ?? ""
            let json = #"{"key": "\#(key)", "name": "\#(key)", "load": [1, 1, 1], "status": "calm", "level": 0, "per_core": 0.1, "trend": "steady"\#(c)}"#
            return try JSONDecoder().decode(MacsReading.Mac.self, from: Data(json.utf8))
        }
        let macs = [try mac("Laptop", 18), try mac("Atlas", 18), try mac("Server", 10), try mac("Gone", nil)]
        XCTAssertEqual(macs.map { MacsReading.coreShare($0, macs) }, [1, 1, 10.0 / 18, 1])
    }

    func testMacReadingDecodesWithoutTheNewFields() throws {
        let json = #"{"key": "Server", "name": "Ember", "cores": 10, "load": [1, 1, 1], "status": "idle", "level": 0, "per_core": 0.1, "trend": "steady"}"#
        let m = try JSONDecoder().decode(MacsReading.Mac.self, from: Data(json.utf8))
        XCTAssertNil(m.placements)
        XCTAssertEqual(MemoryAlert.state(m), .clear)
    }

    func testSessionsCountOnceAcrossMacsByHourAndDay() throws {
        // A Mac set up from another holds copies of its transcripts: a session counts once, for the larger copy.
        let hosts = [Host(key: "Laptop", name: "Nova", ssh: "-", hostnames: ["Nova"]),
                     Host(key: "Atlas", name: "Atlas", ssh: "atlas", hostnames: ["Atlas"])]
        let json = { (host: String, kb: Int) in
            Data(#"{"host":"\#(host)","at":[495000,495001],"kind":[0,1],"id":["aaa","\#(host)"],"kb":[\#(kb),1]}"#.utf8)
        }
        let readings = try [json("Nova", 5), json("Atlas", 9)].map { try JSONDecoder().decode(SessionReading.self, from: $0) }
        let merged = SessionReading.merge(readings, hosts: hosts)
        XCTAssertEqual(merged.count, 3)
        XCTAssertEqual(merged.first { $0.kind == .yours }?.mac, "Atlas")
        XCTAssertEqual(merged.first?.at, Date(timeIntervalSince1970: 495000 * 3600))

        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let now = cal.date(from: DateComponents(year: 2026, month: 11, day: 23, hour: 13))!
        let eleven = cal.date(from: DateComponents(year: 2026, month: 11, day: 23, hour: 11, minute: 5))!
        let starts = [SessionStart(at: eleven, kind: .yours), SessionStart(at: eleven, kind: .subagent),
                      SessionStart(at: eleven, kind: .cloud)] + Array(repeating: SessionStart(at: eleven, kind: .headless), count: 3)
        let h = SessionHours.from(starts, now: now, calendar: cal)
        XCTAssertEqual(h.days.count, 7)
        XCTAssertEqual(h.mine[6][11], 1)
        XCTAssertEqual(h.counts[.headless]?[6][11], 3)
        XCTAssertEqual(h.sum(SessionKind.shown(all: false))[6][11], 2)
        XCTAssertEqual(h.sum(SessionKind.shown(all: true))[6][11], 6)

        // By day: whole weeks from the first session's week (Sunday Nov 15) through this one; today is Monday.
        let d = SessionDays.from(starts + [SessionStart(at: cal.date(byAdding: .day, value: -8, to: eleven)!, kind: .yours, mac: "Atlas")],
                                 now: now, calendar: cal)
        XCTAssertEqual(d.first, cal.date(from: DateComponents(year: 2026, month: 11, day: 15)))
        XCTAssertEqual(d.weeks, 2)
        XCTAssertEqual(d.today, 8)
        XCTAssertEqual(d.counts[.yours]?[0], 1)
        XCTAssertEqual(d.counts[.yours]?[8], 1)
        XCTAssertEqual(d.counts[.headless]?[8], 3)
        XCTAssertEqual(d.counts[.subagent]?[8], 1)
        XCTAssertEqual(d.total(.yours, days: 30), 2)
        XCTAssertEqual(d.total(.yours, days: 7), 1)
        XCTAssertEqual(SessionDays.from([], now: now, calendar: cal).weeks, 26)
    }


    func testTodayCountsSinceMidnightAndProjectsTheLastDaysRate() {
        let cal = Calendar.current
        let now = cal.date(bySettingHour: 6, minute: 0, second: 0, of: Date())!
        // 24 hourly buckets of $10 ending now: six fall after midnight.
        var s = LiveSeries(start: now, sessions: [], subagents: [], headless: [], cloud: [], usd: [], hosts: [],
                           usdMinutes: [1440: 240], coveredHours: 24)
        s.usdBuckets = [1440: Array(repeating: 10, count: 24)]
        let t = s.today(now: now)!
        XCTAssertEqual(t.soFar, 60, accuracy: 0.001)
        XCTAssertEqual(t.projected, 60 + 10 * 18, accuracy: 0.001)
    }

    func testAccountSectionSummarySaysWhatAClosedSectionHolds() {
        let claude = [Sub(name: "a", kind: .claude, weekUsed: 100), Sub(name: "b", kind: .claude, weekUsed: 40),
                      Sub(name: "c", kind: .claude, weekUsed: 0, needsLogin: true)]
        XCTAssertEqual(PopoverView.summary(claude), "30% left avg · 1 spent · 1 login")
        let other = [Sub(name: "codex", kind: .codex, weekUsed: 41.6), Sub(name: "devin", kind: .devin, weekUsed: 12)]
        XCTAssertEqual(PopoverView.summary(other), "Codex 58% left · Devin 88% left")
    }

    func testHeaderBarsCoverTheWholeSpanInAtMost24() {
        XCTAssertEqual(MiniBars.binned([1, 2, 3]), [1, 2, 3])
        let days = (1...30).map(Double.init)
        let bars = MiniBars.binned(days)
        XCTAssertLessThanOrEqual(bars.count, 24)
        XCTAssertEqual(bars.reduce(0, +), days.reduce(0, +))
        XCTAssertEqual(bars.last, 59)  // the newest two days, 29 and 30
    }
}
