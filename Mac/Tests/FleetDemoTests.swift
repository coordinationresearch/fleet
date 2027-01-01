import XCTest
@testable import Quotas

/// The iPhone app's invented Fleet tab (PublicPhone/FleetDemo.swift): every part reads as a Mac's own does, and says what the
/// Inbox's invented sessions say (PublicPhone/demo.json).
final class FleetDemoTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_797_286_440)

    private func state<State: Decodable>(_ name: String, _ type: State.Type) throws -> State {
        let data = try XCTUnwrap(FleetDemo.part(name, now: now))
        return try Feed.decoder().decode(Feed.File<State>.self, from: data).state
    }

    private func fields(_ name: String) throws -> [String: Any] {
        let file = try JSONSerialization.jsonObject(with: XCTUnwrap(FleetDemo.part(name, now: now))) as? [String: Any]
        return try XCTUnwrap(file?["state"] as? [String: Any])
    }

    func testEveryPartReads() throws {
        XCTAssertEqual(try state("quotas", QuotasStore.State.self).claude.count, 3)
        XCTAssertNotNil(try state("pipeline", PipelineStore.State.self).live)
        XCTAssertNotNil(try state("pipeline-history", PipelineStore.HistoryState.self).history)
        XCTAssertEqual(try state("macs", MacsStore.State.self).reading?.macs.count, 2)
        XCTAssertEqual(try state("macs-history", MacsStore.History.self).long.count, 2)
        XCTAssertNotNil(try state("daily", Feed.Daily.self).battery.reading)
        XCTAssertEqual(try state("glance", Glance.self).macs?.macs.count, 2)
        XCTAssertNil(FleetDemo.part("other", now: now))
    }

    func testItSaysWhatTheInboxSays() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let inbox = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("PublicPhone/demo.json"))) as? [String: Any])
        let rows = try XCTUnwrap(inbox["workspaces"] as? [[String: Any]]), projects = try XCTUnwrap(inbox["projects"] as? [[String: Any]])
        XCTAssertEqual(Dictionary(grouping: rows.filter { $0["stage"] as? String == "running" && $0["scheduled"] as? Bool != true }) { $0["host"] as? String ?? "" }.mapValues(\.count), FleetDemo.working)
        XCTAssertEqual(inbox["waiting"] as? Int, FleetDemo.waiting)
        XCTAssertEqual(Set(projects.compactMap { $0["name"] as? String }), Set(FleetDemo.bars + FleetDemo.rest))
        let held = try XCTUnwrap((fields("pipeline")["blockers"] as? [String: Any])?["now"] as? [String: Any])
        XCTAssertEqual(held["owner"] as? Int, FleetDemo.waiting)
    }

    /// The card and its screen are made from the same numbers.
    func testACardSaysWhatItsScreenSays() throws {
        let glance = try fields("glance")
        let hours = try XCTUnwrap((glance["pipeline"] as? [String: Any])?["hours"] as? [[Int]])
        let merges = try XCTUnwrap((fields("pipeline")["reading"] as? [String: Any])?["merges"] as? [String: [String: Any]])
        let last = merges.values.compactMap { ($0["hours"] as? [Int])?.last }.reduce(0, +)
        XCTAssertEqual(hours.last?.reduce(0, +), last)
        XCTAssertEqual((glance["pipeline"] as? [String: Any])?["last_hour"] as? Int, last)
        let battery = (try fields("daily")["battery"] as? [String: Any])?["reading"] as? [String: Any]
        XCTAssertEqual((glance["battery"] as? [String: Any])?["pct"] as? Int, battery?["pct"] as? Int)
        let daily = try state("daily", Feed.Daily.self).battery
        let left = try BatteryMath.minutesLeft(XCTUnwrap(daily.reading), recent: daily.recent, now: now.timeIntervalSince1970)
        XCTAssertEqual(try XCTUnwrap((glance["battery"] as? [String: Any])?["minutes"] as? Double), try XCTUnwrap(left?.minutes), accuracy: 2)
    }

    /// The card says "lasts the week", and so does the screen, whichever day it's opened: before, during and after a usage offer.
    @MainActor func testTheWeekLasts() throws {
        for days in [0.0, 7, 14, 17, 17.5, 18, 18.5, 19, 30] {
            let now = now.addingTimeInterval(days * 86_400), data = try XCTUnwrap(FleetDemo.part("quotas", now: now))
            let quotas = try Feed.decoder().decode(Feed.File<QuotasStore.State>.self, from: data).state
            let level = try XCTUnwrap(quotas.burn?.perHour[TimeRange.d1.minutes])
            let runway = Runway.project(subs: quotas.claude, rates: Runway.rates(steps: quotas.burnSteps, level: level, now: now), extraSubs: 0, now: now)
            XCTAssertEqual(runway.dryHours, [], "\(days) days on")
            let glance = try Feed.decoder().decode(Feed.File<Glance>.self, from: XCTUnwrap(FleetDemo.part("glance", now: now))).state
            XCTAssertEqual(glance.quotas?.dry, QuotasView.dry(runway.dryHours.first))
        }
    }

    func testEachLongRangeHasItsOwnBurn() throws {
        let burn = try XCTUnwrap(state("quotas", QuotasStore.State.self).burn?.perHour)
        let long = [10_080, 43_200, 129_600].compactMap { burn[$0] }
        XCTAssertEqual(Set(long).count, 3, "\(long)")
    }

    /// Days around a change of the clocks: one lasts 23 or 25 hours, and in Santiago one begins at 1:00.
    func testEachDayIsItsOwn() throws {
        let zone = NSTimeZone.default
        defer { NSTimeZone.default = zone }
        for (name, month, day) in [("America/Santiago", 9, 5), ("America/Santiago", 9, 20), ("America/New_York", 3, 20), ("America/New_York", 11, 20)] {
            NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: name))
            let calendar = Calendar.current, now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: month, day: day, hour: 15)))
            XCTAssertEqual(calendar.timeZone.identifier, name)
            func state(_ part: String) throws -> [String: Any] {
                let file = try JSONSerialization.jsonObject(with: XCTUnwrap(FleetDemo.part(part, now: now))) as? [String: Any]
                return try XCTUnwrap(file?["state"] as? [String: Any])
            }
            let macs = try XCTUnwrap(state("macs-history")["long"] as? [String: [String: [[Double]]]])
            let battery = try XCTUnwrap((state("daily")["battery"] as? [String: Any])?["days"] as? [[String: Any]])
            for starts in try macs.values.map({ try XCTUnwrap($0["129600"]).map { $0[0] } }) + [battery.compactMap { $0["t"] as? Double }] {
                XCTAssertEqual(starts.count, 91)
                for (one, next) in zip(starts, starts.dropFirst()) {
                    let at = Date(timeIntervalSince1970: one)
                    XCTAssertEqual(at, calendar.startOfDay(for: at), name)
                    XCTAssertEqual(calendar.dateInterval(of: .day, for: at)?.end.timeIntervalSince1970, next, name)
                }
            }
        }
    }

    /// The Inbox's times all move together, so its rows keep their ages.
    func testTheInboxIsReadNow() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: folder.appendingPathComponent("PublicPhone/demo.json"), encoding: .utf8)
        func read(_ text: String) throws -> (at: Int, ages: [Int]) {
            let inbox = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]), at = try XCTUnwrap(inbox["at"] as? Int)
            let rows = try XCTUnwrap(inbox["workspaces"] as? [[String: Any]])
            return (at, rows.flatMap { row in row.keys.sorted().compactMap { (row[$0] as? Int).flatMap { $0 > 1_000_000_000 ? at - $0 : nil } } })
        }
        let later = now.addingTimeInterval(40 * 86_400), kept = try read(text), moved = try read(FleetDemo.inbox(text, now: later))
        XCTAssertEqual(moved.at, Int(later.timeIntervalSince1970))
        XCTAssertFalse(moved.ages.isEmpty)
        XCTAssertEqual(moved.ages, kept.ages)
    }

    /// A reading made later is the same one, so nothing jumps as a screen reads it again.
    func testItStandsStill() throws {
        let later = try JSONSerialization.jsonObject(with: XCTUnwrap(FleetDemo.part("glance", now: now.addingTimeInterval(300)))) as? [String: Any]
        let was = try fields("glance")["quotas"] as? [String: Any], new = (later?["state"] as? [String: Any])?["quotas"] as? [String: Any]
        XCTAssertEqual(was?["left_pct"] as? Int, new?["left_pct"] as? Int)
        XCTAssertEqual(was?["pace"] as? Double, new?["pace"] as? Double)
    }
}
