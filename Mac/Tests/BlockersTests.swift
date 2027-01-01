import XCTest
@testable import Quotas

final class BlockersTests: XCTestCase {
    private func day(_ d: Int, _ owner: Double) -> BlockersReading.Day {
        .init(day: String(format: "2026-12-%02d", d), working: 1, owner: owner, systems: 0, tokens: 0, compute: 0)
    }

    /// After the stage log's first line in the first test.
    private let base = 1_797_000_000.0

    private func bins(_ n: Int, width: Double, owner: Double) -> [BlockersReading.Bin] {
        (0..<n).map { .init(start: base + Double($0) * width, working: 1, owner: owner, systems: 0, tokens: 0, compute: 0) }
    }

    /// The menu bar's second count: a sleeping Mac keeps its last reading and says its age; an unread one names itself.
    @MainActor func testANamedMissingMacDropsTheLastCountAtOnce() {
        let store = PipelineStore()
        store.showWaiting(.now(WaitingNow(count: 3, oldest: nil, until: Date.now.timeIntervalSince1970 + 600)))
        for failed in [["blockers.py"], ["ParaDev"]] {
            store.showWaiting(.unknown(failed))
            XCTAssertEqual(store.waitingNow?.count, 3, "a read that didn't happen keeps the count: \(failed)")
        }
        store.showWaiting(.unknown(["Atlas"]))
        XCTAssertNil(store.waitingNow)
        XCTAssertEqual(store.waitingRead, .unknown(["Atlas"]))
    }

    func testWaitingReadsTheCountOrWhyItsUnknown() {
        let parse = { (s: String) in WaitingNow.parse(Data(s.utf8)) }
        XCTAssertEqual(parse(#"{"count": 3, "oldest": 5, "until": 900, "held": {}, "missing": []}"#), .now(WaitingNow(count: 3, oldest: 5, until: 900, held: [:])))
        XCTAssertEqual(parse(#"{"count": null, "oldest": null, "held": {}, "missing": ["Atlas"]}"#), .unknown(["Atlas"]))
        XCTAssertEqual(WaitingNow.parse(nil), .unknown(["blockers.py"]))
        let now = Date(timeIntervalSince1970: base)
        let w = WaitingNow(count: 3, oldest: nil, held: ["Atlas": base - 3 * 3600, "Ember": base - 60])
        XCTAssertEqual(w.heldLines(now: now), ["Atlas read \(MacsView.ago(3 * 3600)) ago"], "an ordinary missed read says nothing")
        XCTAssertEqual(WaitingNow.Read.unknown(["Atlas"]).warnings(), ["Atlas not listed"])
        XCTAssertEqual(w.heldLines(now: now, short: true), ["Atlas \(MacsView.ago(3 * 3600)) old"])
        XCTAssertEqual(WaitingNow.Read.now(w).macs(now: now), ["Atlas"], "Ember's minute-old hold shows no warning, so its log's stays")
        XCTAssertNil(WaitingNow.Read.unknown([]).known)
        // The script's clock decides: no second ten minutes from when the app read it.
        let held = WaitingNow(count: 3, oldest: nil, until: base + 60)
        XCTAssertTrue(held.fresh(now: now))
        XCTAssertFalse(held.fresh(now: now.addingTimeInterval(61)))
        XCTAssertFalse(WaitingNow(count: 3, oldest: nil).fresh(now: now))
    }

    /// Workspaces: the lists come with the read even when a Mac leaves the count unknown, and each Mac's row draws what
    /// waits on him first.
    @MainActor func testWorkspacesComeWithTheReadInStageOrder() {
        let data = Data(#"{"count": null, "missing": ["Ember"], "macs": [{"name": "Ember", "at": null, "workspaces": null}, {"name": "Atlas", "at": 5, "workspaces": [{"stage": null, "since": 1, "name": "A"}, {"stage": "running", "since": 2, "name": "B"}, {"stage": "quick", "since": 9, "name": "C"}, {"stage": "quick", "since": 3, "name": "D"}, {"stage": "odd", "since": 1, "name": "E"}, {"stage": "quick", "since": null, "name": "F", "id": "w6"}]}]}"#.utf8)
        XCTAssertEqual(WaitingNow.parse(data), .unknown(["Ember"]))
        let store = PipelineStore()
        store.showWorkspaces(WaitingNow.lists(data))
        store.showWorkspaces(WaitingNow.lists(nil))
        XCTAssertEqual(store.workspaces?.first, WaitingNow.MacWorkspaces(name: "Ember", at: nil, workspaces: nil), "an unread Mac reads unknown, not empty")
        XCTAssertEqual(store.workspaces?.last?.at, 5)
        let ws = store.workspaces?.last?.workspaces ?? []
        XCTAssertEqual(PipelineView.ordered(ws).map(\.name), ["D", "C", "F", "B", "A", "E"], "his first, the longest wait first; an unknown stage with no stage")
        XCTAssertNil(WaitingNow.lists(Data(#"{"count": 1, "until": 900, "held": {}, "missing": []}"#.utf8)), "an older blockers.py")
        let empty = WaitingNow.lists(Data(#"{"macs": [{"name": "Atlas", "at": 5, "workspaces": []}, {"name": "Ember", "at": 5, "workspaces": [], "builds_only": true}]}"#.utf8))
        XCTAssertEqual(empty?.map(\.none), ["idle", "builds only"], "a Mac that takes no sessions isn't idle")
        let review = { (since: Double?) in WaitingNow.Workspace(stage: "review", since: since, name: "R").onYou(now: self.base) }
        XCTAssertEqual([review(base - 3600), review(base - 86400), review(nil)], [true, false, true], "a day-old Review isn't on him, as the count reads it")
    }

    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "json")))
    }

    /// blockers.py's own output for two invented Macs (test_blockers.py keeps the fixture its own), in the phone's row keys.
    /// FleetPhoneKit's WaitingPartTests decodes the same waiting-part.json as the rows its list draws.
    func testTheListComesOutInThePhonesRowKeys() throws {
        let macs = try XCTUnwrap(WaitingNow.lists(fixture("waiting")))
        let part = WaitingPart(macs)
        XCTAssertEqual(part, try JSONDecoder().decode(WaitingPart.self, from: fixture("waiting-part")))
        XCTAssertEqual(macs[0].workspaces?.count, 10)
        XCTAssertFalse(part.workspaces.contains { $0.name == "🧨 Odd id" }, "an id no link can hold")
        let ember = part.workspaces.filter { $0.host == "Ember" }
        XCTAssertEqual(ember.map(\.name), ["🪁 Kite plans", "🧵 Thread chart"], "an unread Mac's rows stay")
        XCTAssertTrue(ember.allSatisfy { $0.old && $0.readAt == 1_797_530_400 }, "with when they were read")
        XCTAssertTrue(part.workspaces.filter { $0.host == "Atlas" }.allSatisfy { !$0.old && $0.readAt == 1_797_534_000 })
        XCTAssertEqual(part.unread, [])
        let bare = WaitingNow.MacWorkspaces(name: "Flint", at: nil, workspaces: nil)
        XCTAssertEqual(WaitingPart([bare]), WaitingPart([bare, .init(name: "Atlas", at: 5, workspaces: [])]), "never read, so named")
        XCTAssertEqual(WaitingPart([bare]).unread, ["Flint"])
    }

    func testAHeldMacsRowsSayTheyreOldAlsoWhileAnotherMacIsUnread() throws {
        let json = #"{"count": null, "missing": ["Flint"], "held": {"Ember": 40}, "macs": [{"name": "Flint", "at": null, "workspaces": null}, "#
            + #"{"name": "Ember", "at": 40, "workspaces": [{"stage": "quick", "since": 9, "name": "A", "id": "w1"}]}, "#
            + #"{"name": "Atlas", "at": 90, "workspaces": [{"stage": "quick", "since": 9, "name": "B", "id": "w2"}]}]}"#
        let part = WaitingPart(try XCTUnwrap(WaitingNow.lists(Data(json.utf8))))
        XCTAssertEqual(part.workspaces.map(\.old), [true, false])
        XCTAssertEqual(part.workspaces.map(\.readAt), [40, 90])
        XCTAssertEqual(part.unread, ["Flint"])
    }

    func testAMovedSessionIsOneRowAndAnOldEmptyListIsNamed() throws {
        func ws(_ id: String, _ stage: String) -> WaitingNow.Workspace { .init(stage: stage, since: nil, name: id, id: id) }
        let atlas = WaitingNow.MacWorkspaces(name: "Atlas", at: 90, workspaces: [ws("moved", "quick"), ws("a", "done")])
        let ember = WaitingNow.MacWorkspaces(name: "Ember", at: nil, workspaces: nil, last: .init(at: 40, workspaces: [ws("moved", "running")]))
        for macs in [[atlas, ember], [ember, atlas]] {
            let part = WaitingPart(macs)
            XCTAssertEqual(part.workspaces.map(\.id), ["moved", "a"])
            XCTAssertEqual(part.workspaces.first?.host, "Atlas")
            XCTAssertEqual(part.workspaces.first?.stage, "quick")
            XCTAssertEqual(part.unread, ["Ember"], "no row of its own is left to say it's old")
        }
        let empty = WaitingNow.MacWorkspaces(name: "Flint", at: nil, workspaces: nil, last: .init(at: 40, workspaces: []))
        let missed = WaitingNow.MacWorkspaces(name: "Slate", at: 60, workspaces: [], held: true)
        let idle = WaitingNow.MacWorkspaces(name: "Quartz", at: 90, workspaces: [])
        XCTAssertEqual(WaitingPart([atlas, empty, missed, idle]).unread, ["Flint", "Slate"])
    }

    /// The closing line, the question, pages, the worktree's path, the branch and the address stay on the Mac, whatever
    /// blockers.py prints one day.
    func testNothingElseOfASessionIsEverSent() throws {
        let never = ["line", "question", "page", "pages", "worktreePath", "branch", "url", "webUrl"]
        var row: [String: Any] = ["stage": "quick", "since": 9, "name": "SECRET 🚨 A", "id": "w1", "title": "A", "project": "Garden", "project_id": "p",
                                  "priority": "urgent", "created": 1, "due": 2]
        for key in never { row[key] = "SECRET" }
        let macs: [String: Any] = ["macs": [["name": "Atlas", "at": 5, "workspaces": [row]]]]
        let part = WaitingPart(try XCTUnwrap(WaitingNow.lists(JSONSerialization.data(withJSONObject: macs))))
        let sent = try JSONEncoder().encode(part)
        XCTAssertFalse(String(decoding: sent, as: UTF8.self).contains("SECRET"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: sent) as? [String: Any])
        let keys = try Set(XCTUnwrap((object["workspaces"] as? [[String: Any]])?.first).keys)
        XCTAssertEqual(keys, ["id", "name", "project", "project_id", "host", "stage", "peek", "scheduled", "priority", "wait_since", "due_at",
                              "created_at", "read_at", "old"])
        XCTAssertTrue(keys.isDisjoint(with: never))
    }

    func testAWorkspaceKeepsItsIdAndAnOlderReadingStillReads() throws {
        func read(_ json: String) throws -> WaitingNow.Workspace { try JSONDecoder().decode(WaitingNow.Workspace.self, from: Data(json.utf8)) }
        XCTAssertEqual(try read(#"{"stage": "quick", "since": 3, "name": "A"}"#), .init(stage: "quick", since: 3, name: "A"), "saved before ids")
        let full = WaitingNow.Workspace(stage: "peek", since: nil, name: "🐦 A 🟢 5m", id: "w-1_B", title: "🐦 A", project: "Garden", projectID: "p1",
                                        priority: "high", created: 1, due: 2)
        XCTAssertEqual(try JSONDecoder().decode(WaitingNow.Workspace.self, from: JSONEncoder().encode(full)), full)
        XCTAssertEqual(try read(#"{"stage": "quick", "since": 3, "name": "A", "title": 5, "created": "x", "due": [], "project": {}}"#),
                       .init(stage: "quick", since: 3, name: "A"), "a new field that doesn't read costs only itself")
        let long = String(repeating: "a", count: 128)
        for (id, kept) in [("w1", true), (long, true), (long + "a", false), ("", false), ("../a", false), ("a b", false), ("w1\\n", false), ("é", false)] {
            XCTAssertEqual(try read("{\"name\": \"A\", \"id\": \"\(id)\"}").id != nil, kept, id)
        }
    }

    func testBarsAndTotalsFollowTheRange() {
        let start = RangeGrain.day("2026-12-05")!.timeIntervalSince1970
        let r = BlockersReading(days: (4...10).map { day($0, $0 == 4 ? 9 : 1) },
                                hours: bins(24, width: 3600, owner: 1), slots: bins(12, width: 600, owner: 0),
                                first: start + 60, now: nil, replies: nil, missing: [])
        XCTAssertEqual(r.total(\.owner, over: .h2), 0)
        XCTAssertEqual(r.ownerShare(over: .d1), 0.5)
        // The day before the stage log began is unknown and adds nothing.
        XCTAssertNil(r.bars(.d7)?.first?.parts)
        XCTAssertEqual(r.total(\.owner, over: .d7), 6)
        // A week of days has no 90d bars.
        XCTAssertNil(r.total(\.owner, over: .d90))
        // A reading from before the hours and slots has nothing for 2h or 24h.
        let old = BlockersReading(days: r.days, now: nil, replies: nil, missing: [])
        XCTAssertNil(old.total(\.owner, over: .h2))
        XCTAssertNil(old.ownerShare(over: .d1))
        XCTAssertEqual(old.total(\.owner, over: .d7), 15)
        // Without the stage log the rows are zeros, not readings: no bars known and no totals.
        var unread = r
        unread.missing = ["stage log"]
        XCTAssertEqual(unread.bars(.d1)?.allSatisfy { $0.parts == nil }, true)
        XCTAssertNil(unread.total(\.owner, over: .d1))
    }

    func testComputeComesOutOfWorkingAndNeverOverfillsABar() {
        let day = { (working: Double, compute: Double) in
            BlockersReading.Day(day: "2026-12-10", working: working, owner: 4, systems: 0, tokens: 0, compute: compute)
        }
        XCTAssertEqual([day(6, 2).busy, day(6, 2).queued], [4, 2])
        XCTAssertEqual([day(1, 3).busy, day(1, 3).queued], [0, 1])
        for d in [day(6, 2), day(1, 3)] {
            XCTAssertEqual(BlockersReading.parts.reduce(0) { $0 + d[keyPath: $1.1] }, d.working + d.owner, "the stack's height stays")
        }
    }

    /// `systems` and `compute` hours on December `d` with their causes, nil as a row saved before them.
    private func held(_ d: Int, systems: Double = 0, compute: Double = 0, _ causes: [String: Double]?) -> BlockersReading.Day {
        .init(day: String(format: "2026-12-%02d", d), working: 9, owner: 0, systems: systems, tokens: 0, compute: compute, causes: causes)
    }

    private func reading(_ days: [BlockersReading.Day], missing: [String] = []) -> BlockersReading {
        BlockersReading(days: days, now: nil, replies: nil, missing: missing)
    }

    func testCausesDecodeInEveryRowAndAreNilInAnOlderOne() throws {
        let parts = #""working": 3, "owner": 1, "systems": 1.5, "tokens": 0, "compute": 0.33"#
        let causes = #""causes": {"queue": 1.0041, "failures": 0.4959, "dialogs": 0, "build": 0.3333, "loadcap": 0}"#
        let json = #"{"days": [{"day": "2026-12-09", \#(parts)}, {"day": "2026-12-10", \#(parts), \#(causes)}], "hours": [{"start": 5, \#(parts), \#(causes)}], "slots": [{"start": 5, \#(parts), \#(causes)}], "now": null, "replies": null, "missing": []}"#
        let r = try JSONDecoder().decode(BlockersReading.self, from: Data(json.utf8))
        XCTAssertNil(r.days[0].causes)
        XCTAssertEqual(r.days[1].causes?["queue"], 1.0041)
        XCTAssertEqual(r.hours?[0].parts.causes, r.days[1].causes)
        XCTAssertEqual(r.slots?[0].parts.causes, r.days[1].causes)
        XCTAssertEqual(try JSONDecoder().decode(BlockersReading.self, from: JSONEncoder().encode(r)), r, "the phone's feed keeps them")
    }

    func testCausesRankAndAddUpOverTheRange() throws {
        // The first day is outside 7d.
        let r = reading([held(3, systems: 50, compute: 5, ["dialogs": 50, "build": 5])]
            + (4...10).map { held($0, systems: 5.5, compute: 0.5, ["queue": 1, "failures": 2.996, "dialogs": 0, "build": 0.5, "loadcap": 1.5]) })
        let systems = try XCTUnwrap(r.causes("Systems", over: .d7)), compute = try XCTUnwrap(r.causes("Compute", over: .d7))
        XCTAssertEqual(systems.map(\.name), ["API or login", "Load cap", "Land queue", "Dialogs"], "rounding in the total is no unknown cause")
        XCTAssertEqual(systems.map(\.time), ["21h", "11h", "7h", "0m"])
        XCTAssertEqual(compute.map(\.name), ["Build waits"])
        XCTAssertEqual(compute.reduce(0) { $0 + $1.hours }, try XCTUnwrap(r.total(\.queued, over: .d7)), accuracy: 0.001)
        XCTAssertEqual(r.longestCause(over: .d7), systems[0].hours, "Compute's one cause is short beside Systems' longest, never a full bar")
        XCTAssertEqual(r.longestCause(over: .h2), 0)
        XCTAssertNil(r.causes("Compute", over: .d90), "8 days have no 90d bars")
        XCTAssertNil(r.causes("Compute", over: .h2), "no slots")
        // Hours and slots follow their own rows, less the ones before the stage log.
        let bins = { (n: Int, width: Double, queue: Double) in
            (0..<n).map { BlockersReading.Bin(start: self.base + Double($0) * width, working: 1, owner: 0, systems: queue, tokens: 0, compute: 0, causes: ["queue": queue]) }
        }
        let short = BlockersReading(days: [], hours: bins(24, 3600, 0.5), slots: bins(12, 600, 0.125), first: base + 6000, now: nil, replies: nil, missing: [])
        XCTAssertEqual(short.causes("Systems", over: .h2)?.first?.hours, 0.25)
        XCTAssertEqual(short.causes("Systems", over: .d1)?.first?.hours, 11.5)
    }

    func testHoursWithoutACauseAreUnknownNotZero() throws {
        let known: [String: Double] = ["queue": 1, "failures": 0, "dialogs": 0, "build": 0, "loadcap": 0]
        let old = reading((4...10).map { held($0, systems: 1, nil) })
        XCTAssertNil(old.causes("Systems", over: .d7))
        XCTAssertEqual(old.causes("Compute", over: .d7)?.map(\.time), ["0m"], "no hours, so no cause had any")
        let mixed = reading((4...10).map { held($0, systems: 1, $0 < 8 ? nil : known) })
        let rows = try XCTUnwrap(mixed.causes("Systems", over: .d7))
        XCTAssertEqual(rows.map(\.name), ["Land queue", BlockersReading.Cause.unknown], "unknown last, and no zero claimed beside it")
        XCTAssertEqual(rows.map(\.hours), [3, 4])
        XCTAssertEqual(mixed.longestCause(over: .d7), 4, "an unexplained bar is on the same scale")
        var unread = reading((4...10).map { held($0, systems: 1, known) })
        XCTAssertEqual(unread.causes("Systems", over: .d7)?.map(\.hours), [7, 0, 0, 0])
        // A reading from before the load cap moved: its hours stay in Compute, unexplained, never dropped.
        let before = reading((4...10).map { held($0, compute: 3, ["build": 2, "cap": 1]) })
        XCTAssertEqual(before.causes("Compute", over: .d7)?.map(\.time), ["14h", "7h"])
        XCTAssertEqual(before.causes("Compute", over: .d7)?.last?.name, BlockersReading.Cause.unknown)
        unread.missing = ["stage log"]
        XCTAssertNil(unread.causes("Systems", over: .d7))
    }

    func testUnreadWaitsAreBoundsOnTheirOwnCauses() {
        let row = { (build: Double) in (4...10).map { self.held($0, systems: 3, compute: build, ["build": build, "loadcap": 1, "queue": 2]) } }
        let missing = ["Atlas build waits"], times = { (r: BlockersReading, name: String) in r.causes(name, over: .d7)?.map(\.time) }
        XCTAssertEqual(times(reading(row(2), missing: missing), "Compute"), ["at least 14h"])
        XCTAssertEqual(times(reading(row(0), missing: missing), "Compute"), ["unknown"])
        XCTAssertEqual(times(reading(row(0)), "Compute"), ["0m"])
        XCTAssertEqual(reading(row(2), missing: missing + ["land sessions"]).unread("Systems"), ["land sessions"] + missing)
        XCTAssertEqual(times(reading(row(2), missing: missing), "Systems"), ["up to 14h", "up to 7h", "0m", "0m"])
        let partial = (4...10).map { held($0, systems: 6, compute: 100, ["build": 100, "loadcap": 3, "failures": 2, "dialogs": 1]) }
        XCTAssertEqual(reading(partial, missing: missing).longestCause(over: .d7), 14, "a bound has no bar, so it never flattens the others")
        XCTAssertEqual(reading(partial).longestCause(over: .d7), 700)
        // An unread land queue leaves only its own hours short.
        for unread in ["Atlas land queue", "land sessions"] {
            let r = reading(row(2), missing: [unread])
            XCTAssertEqual(times(r, "Systems"), ["at least 14h", "7h", "0m", "0m"])
            XCTAssertEqual(times(r, "Compute"), ["14h"])
            XCTAssertEqual([r.unread("Systems"), r.unread("Compute"), r.unread("Tokens")], [[unread], [], []])
            // With builds unread too, its hours could go either way.
            XCTAssertEqual(times(reading(row(2), missing: missing + [unread]), "Systems"), ["about 14h", "up to 7h", "0m", "0m"])
        }
        XCTAssertEqual(BlockersReading.Cause(name: "Land queue", hours: 0, bound: .either).time, "unknown")
        XCTAssertEqual(reading([], missing: missing + ["Ember stage log"]).unreadBuilds, missing)
        XCTAssertEqual(BlockersReading.Cause(name: "Build waits", hours: 42 / 3600.0, bound: .lower).time, ">0m")
        XCTAssertEqual(BlockersReading.Cause(name: "Load cap", hours: 89 / 3600.0, bound: .upper).time, "up to 2m")
        XCTAssertEqual(BlockersReading.Cause(name: "Load cap", hours: 37_785 / 3600.0).time, "10h", "10 h 29 min 45 s")
        XCTAssertEqual([0.004, 0.75, 38 + 2 / 3.0].map { BlockersReading.Cause(name: "", hours: $0).time }, ["<1m", "45m", "39h"])
    }


    func testMoreSaysWhichWhyAndHowSure() throws {
        let json = #"""
        {"days": [], "now": null, "replies": null, "missing": [], "more": {"pick": "owner", "sure": "likely", "days": 3,
         "hours": {"owner": 90, "systems": 6, "tokens": 0, "compute": 4}, "dry": null, "burn": 16.25, "ceiling": 12.01}}
        """#
        var m = try XCTUnwrap(JSONDecoder().decode(BlockersReading.self, from: Data(json.utf8)).more)
        XCTAssertEqual([m.title, m.confidence], ["Most needed: your time", "likely"])
        XCTAssertEqual(m.why, "90% of the hours sessions were held up, last 3 days")
        XCTAssertEqual(m.warning, "Tokens next: going 35% too fast to last until the next reset")
        m.ceiling = 16.2
        XCTAssertEqual(m.warning, "Tokens next: going 1% too fast to last until the next reset", "just over still warns")
        m.ceiling = 0
        XCTAssertEqual(m.warning, "Tokens next: every account is spent until a reset")
        m.ceiling = 12.01
        m.burn = 11
        XCTAssertNil(m.warning)
        m.sure = "close"
        XCTAssertEqual(m.confidence, "close with working systems")
        m = .init(pick: "tokens", sure: "likely", days: 3, hours: m.hours, dry: 31.4, burn: 16, ceiling: 12)
        XCTAssertEqual(m.why, "Every account is spent in about 31 h at the usual pace")
        XCTAssertNil(m.warning, "the pick already says it")
        let old = #"{"days": [], "now": null, "replies": null, "missing": []}"#
        XCTAssertNil(try JSONDecoder().decode(BlockersReading.self, from: Data(old.utf8)).more)
    }


    func testBinsBeforeTheStageLogAreUnknown() {
        // The log began 20 minutes before the last slot ended: the 10 slots before that are unknown, not zero.
        let r = BlockersReading(days: [], hours: bins(24, width: 3600, owner: 1), slots: bins(12, width: 600, owner: 1),
                                first: base + 6000, now: nil, replies: nil, missing: [])
        XCTAssertEqual(r.bars(.h2)?.filter { $0.parts == nil }.count, 10)
        XCTAssertEqual(r.total(\.owner, over: .h2), 2)
    }

    func testBatchLineSaysReadyWorkingOrWhen() throws {
        let now = Date(timeIntervalSince1970: base)
        let json = #"{"count": 14, "oldest": null, "batch": {"since": \#(base - 3000), "new": 4, "ready": false, "ready_at": \#(base + 1700)}}"#
        var b = try XCTUnwrap(JSONDecoder().decode(WaitingNow.self, from: Data(json.utf8)).batch)
        let about = Format.time(Date(timeIntervalSince1970: ((base + 1700) / 600).rounded() * 600))
        let since = Format.time(Date(timeIntervalSince1970: base - 3000))
        XCTAssertEqual(b.line(now: now), "4 new since \(since), next batch ~\(about)")
        XCTAssertEqual(b.short(now: now), "batch ~\(about)")
        let due = Date(timeIntervalSince1970: base + 3000)
        XCTAssertEqual(b.line(now: due), "4 new since \(since), next batch soon")
        XCTAssertEqual(b.short(now: due), "batch soon")
        b.readyAt = nil
        XCTAssertEqual(b.line(now: now), "4 new since \(since), none coming")
        XCTAssertNil(b.short(now: now))
        b.ready = true
        XCTAssertEqual(b.line(now: now), "Batch ready: 4 new since \(since)")
        b = .init(since: base - 60, new: 1, ready: false, readyAt: base + 1700)
        XCTAssertEqual(b.line(now: now), "In a batch now")
        XCTAssertNil(b.short(now: now))
        // blockers.py from before the batch, and a Mac whose mark didn't read.
        XCTAssertNil(try JSONDecoder().decode(WaitingNow.self, from: Data(#"{"count": 2, "oldest": 1, "batch": null}"#.utf8)).batch)
        XCTAssertNil(try JSONDecoder().decode(WaitingNow.self, from: Data(#"{"count": 2, "oldest": 1}"#.utf8)).batch)
    }

    func testRhythmDecodes() throws {
        let json = #"""
        {"days": [], "now": null, "replies": null, "missing": [], "rhythm": {"prior": null, "week": {"from": "2026-12-10", "days": 7,
         "messages": 70, "batches": 9.9, "length": 21.2, "rest": null, "hours": [1, 0.5]}}}
        """#
        let w = try XCTUnwrap(JSONDecoder().decode(BlockersReading.self, from: Data(json.utf8)).rhythm?.week)
        XCTAssertEqual(RhythmRows.peak(w.hours), "12am (1 a day)")
        var short = w
        short.days = 7
        XCTAssertEqual(RhythmRows.label("7 before", short), "7 before")
        short.days = 1
        XCTAssertEqual(RhythmRows.label("7 before", short), "1 of 7 before")
        XCTAssertEqual(RhythmRows.peak(Array(repeating: 0, count: 12) + [3]), "12pm (3 a day)")
        XCTAssertNil(RhythmRows.peak([0, 0]))
        XCTAssertEqual([RhythmRows.minutes(w.length), RhythmRows.minutes(w.rest)], ["21m", "–"])
    }
}
