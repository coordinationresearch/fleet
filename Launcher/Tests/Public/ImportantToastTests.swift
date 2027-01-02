import Foundation
import Testing
@testable import LauncherCore

private let t0 = Date(timeIntervalSince1970: 2_000_000)
private let key = UrgentBoard.Key(host: Mac.shed.hostId, ws: "ws-alpha")
private let minute: TimeInterval = 60

private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

/// The launcher's intake on a folder of its own, with the test's clock, dials and screen. The session asked at 0 s.
@MainActor
private final class Desk {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("toast-\(UUID().uuidString)")
    private let clock: Clock
    var now: TimeInterval {
        get { clock.now }
        set { clock.now = newValue }
    }
    var dials = ReachDials()
    private(set) var screen: ToastScreen
    private(set) var intake: UrgentIntake!
    /// What screens before the last restart drew.
    private var before: (shown: [QueuedToast], told: [String]) = ([], [])

    private final class Clock { var now: TimeInterval = 0 }

    init() {
        let clock = Clock()
        self.clock = clock
        screen = ToastScreen { at(clock.now) }
        start()
    }
    deinit { try? FileManager.default.removeItem(at: dir) }

    /// The launcher starts, or starts again.
    func start() {
        intake = UrgentIntake(macs: [.desk, .shed], state: dir, now: { [clock] in at(clock.now) })
        intake.dials = { [unowned self] in self.dials }
        before = (shown, before.told + screen.told)
        screen = ToastScreen { [clock] in at(clock.now) }
        screen.serve(intake)
    }

    var shown: [QueuedToast] { before.shown + screen.shown }

    /// The minute's reconcile, and what it shows.
    func reconcile() async {
        await intake.reconciled().value
        await screen.run()
    }

    func facts(asked: TimeInterval = 0, mine: TimeInterval? = nil, stage: String = "quick", dialog: Bool = false, due: Date? = nil) -> HookFacts {
        HookFacts(at: at(now), rows: [.init(ws: key.ws, priority: .high, saidAt: at(asked), kind: .stop, stage: stage,
                                            line: "\(stage.capitalized): ship it?", mine: mine.map(at), blocked: dialog, due: due)])
    }

    /// The minute's read of its Mac at `now`, then the reconcile and what it shows.
    func read(asked: TimeInterval = 0, mine: TimeInterval? = nil, mark: String = "⭐", stage: String = "quick", facts known: Bool = true) async {
        intake.read(.shed, list: [Workspace(id: key.ws, name: mark + " 🧪 Kiln check", projectId: "p-test", tags: "📌 Pinned")],
                    facts: known ? facts(asked: asked, mine: mine, stage: stage) : nil, started: at(now))
        await reconcile()
    }

    /// Reads each minute after `now` up to `end`.
    func minutes(to end: TimeInterval, asked: TimeInterval = 0, mine: TimeInterval? = nil, stage: String = "quick") async {
        while now + 1 < end * minute {
            now = min(now + minute, end * minute)
            await read(asked: asked, mine: mine, stage: stage)
        }
    }

    /// A read with nothing drawn or dismissed after it: what's up stays up.
    func hear(asked: TimeInterval = 0, stage: String = "quick", dialog: Bool = false) {
        intake.read(.shed, list: [Workspace(id: key.ws, name: "⭐ 🧪 Kiln check", projectId: "p-test", tags: "📌 Pinned")],
                    facts: facts(asked: asked, stage: stage, dialog: dialog), started: at(now))
    }

    /// Each toast drawn: false for a wait's first, true for its second.
    var again: [Bool] { (before.told + screen.told).map { $0.hasPrefix("high-again|") } }

    /// The response log's lines: what, how, and the id.
    var log: [[String]] { lines.map { o in [o["t"], o["channel"] ?? o["by"], o["id"]].map { $0 as? String ?? "?" } } }
    var repeats: [Bool] { lines.filter { $0["t"] as? String == "sent" }.map { $0["repeat"] as? Bool ?? false } }

    private var lines: [[String: Any]] {
        let folder = dir.appendingPathComponent("deliveries")
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        return files.flatMap { name in
            ((try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)) ?? "").split(separator: "\n").map {
                (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] ?? [:]
            }
        }
    }
}

@MainActor
@Suite struct SecondToastTests {
    @Test func showsOnceMoreAfter30MinutesAndLogsItsOwnChannel() async {
        let desk = Desk()
        await desk.read()
        #expect(desk.again == [false])
        await desk.minutes(to: 29)
        #expect(desk.again == [false])
        await desk.minutes(to: 90)
        #expect(desk.again == [false, true])
        #expect(desk.shown.map(\.first.body) == ["Quick: ship it?", "Quick: ship it?"])
        let id = "\(key.host)|\(key.ws)|\(at(0).timeIntervalSince1970)"
        #expect(desk.log == [["sent", "banner", id], ["sent", "second banner", id]])
        #expect(desk.repeats == [false, true])
        desk.now += 1
        await desk.read(mine: desk.now - 0.5)
        #expect(desk.log.last == ["ended", "prompt", id] && desk.log.count == 3)
    }

    @Test func aRestartBetweenThemKeepsTheClockAndASecondRestartShowsNothing() async {
        let desk = Desk()
        await desk.read()
        await desk.minutes(to: 20)
        desk.start()
        await desk.minutes(to: 29)
        #expect(desk.again == [false])
        await desk.minutes(to: 30)
        #expect(desk.again == [false, true])
        desk.start()
        await desk.minutes(to: 90)
        #expect(desk.again == [false, true])
    }

    @Test func aWaitThatEndsAt29MinutesHasNoSecondAndTheNextWaitHasItsOwnTwo() async {
        let desk = Desk()
        await desk.read()
        await desk.minutes(to: 28)
        await desk.minutes(to: 35, mine: 29 * minute)
        #expect(desk.again == [false])
        let asked = 35 * minute + 1
        await desk.minutes(to: 37, asked: asked, mine: 29 * minute)
        #expect(desk.again == [false, false])
        await desk.minutes(to: 100, asked: asked, mine: 29 * minute)
        #expect(desk.again == [false, false, true])
    }

    @Test func beingInTheWorkspaceWhenItComesDueCountsAsSeeingIt() async {
        let desk = Desk()
        await desk.read()
        desk.screen.active = "ws-other"
        await desk.minutes(to: 29)
        desk.screen.active = key.ws
        await desk.minutes(to: 31)
        desk.screen.active = nil
        await desk.minutes(to: 90)
        #expect(desk.again == [false])
    }

    @Test func aWaitSeenAsItOpenedShowsOnce30MinutesLater() async {
        let desk = Desk()
        desk.screen.active = key.ws
        await desk.read()
        desk.screen.active = nil
        await desk.minutes(to: 29)
        #expect(desk.shown.isEmpty)
        await desk.minutes(to: 90)
        #expect(desk.again == [true])
        #expect(desk.log.map { $0[1] } == ["second banner"])
        #expect(desk.repeats == [false], "no first was sent")
    }

    @Test func zeroIsNeverAndAChangedDialCountsForAnOpenWait() async {
        let desk = Desk()
        desk.dials.againMin = 0
        await desk.read()
        await desk.minutes(to: 20)
        #expect(desk.again == [false])
        desk.dials.againMin = 60
        await desk.minutes(to: 40)
        #expect(desk.again == [false])
        desk.dials.againMin = 45
        await desk.minutes(to: 44)
        #expect(desk.again == [false])
        await desk.minutes(to: 45)
        #expect(desk.again == [false, true])
    }

    @Test func theSoundDialGoesWithEachToast() async {
        let desk = Desk()
        await desk.read()
        desk.dials.sound = false
        await desk.minutes(to: 31)
        #expect(desk.shown.map(\.sound) == [true, false])
    }

    @Test func afterASleepItShowsOnceAndOnlyIfAReadSaysItStillWaits() async {
        let desk = Desk()
        await desk.read()
        desk.now = 480 * minute
        // Awake, and nothing read yet; then a list without the hook's facts, which don't say the user answered.
        await desk.reconcile()
        await desk.read(facts: false)
        #expect(desk.again == [false])
        await desk.minutes(to: 482)
        #expect(desk.again == [false, true])

        let answered = Desk()
        await answered.read()
        answered.now = 480 * minute
        await answered.minutes(to: 485, mine: 60 * minute)
        #expect(answered.again == [false])
    }

    @Test func aSecondHeldBehindAnotherToastShowsAfterIt() async {
        let desk = Desk()
        await desk.read()
        await desk.minutes(to: 29)
        desk.screen.scene.busy = true
        await desk.minutes(to: 30)
        #expect(desk.again == [false])
        desk.screen.scene.busy = false
        desk.now += 5
        await desk.screen.run()
        #expect(desk.again == [false, true])
        await desk.minutes(to: 60)
        #expect(desk.log.map { $0[1] } == ["banner", "second banner"])
    }

    // A Mac whose facts stopped reading doesn't say whether it still waits.
    @Test func aHeldSecondNeedsAFullReadOfTheLastHalfMinute() async {
        func held() async -> Desk {
            let desk = Desk()
            await desk.read()
            await desk.minutes(to: 29)
            desk.screen.scene.busy = true
            await desk.minutes(to: 30)
            while desk.now < 30 * minute + 100 {
                desk.now += 5
                await desk.reconcile()
            }
            desk.screen.scene.busy = false
            await desk.reconcile()
            await desk.read(facts: false)
            desk.intake.read(.desk, list: [], facts: HookFacts(at: at(desk.now), rows: []), started: at(desk.now))
            await desk.reconcile()
            #expect(desk.again == [false], "nothing says yet whether it still waits")
            desk.now += minute
            return desk
        }
        let answered = await held()
        await answered.read(mine: 30 * minute + 50)
        #expect(answered.again == [false])
        let waits = await held()
        await waits.read()
        #expect(waits.again == [false, true])
    }

    // The reads from before the sleep came after it was due, but say nothing about the time since.
    @Test func aSecondHeldThroughASleepWaitsForANewRead() async {
        for (seconds, answered) in [(20, false), (20, true), (27_000, true)] as [(TimeInterval, Bool)] {
            let desk = Desk()
            await desk.read()
            await desk.minutes(to: 29)
            desk.screen.scene.busy = true
            await desk.minutes(to: 30)
            desk.screen.scene.busy = false
            desk.now += seconds
            await desk.screen.run()
            #expect(desk.again == [false], "nothing read since the sleep")
            desk.now += 5
            await desk.read(mine: answered ? desk.now - 10 : nil)
            #expect(desk.again == (answered ? [false] : [false, true]), "answered on another Mac: \(answered)")
        }
    }

    @Test func anUrgentWaitHasNone() async {
        let desk = Desk()
        await desk.read()
        for _ in 0..<40 {
            desk.now += minute
            await desk.read(mark: "🚨")
        }
        #expect(desk.again == [false])
    }

    // A board from before the second toast knows a wait was told, not when.
    @Test func aWaitToldBeforeThisVersionHasNoSecond() async throws {
        let desk = Desk()
        await desk.read()
        let file = desk.dir.appendingPathComponent("board.json")
        var text = try String(contentsOf: file, encoding: .utf8)
        let field = try #require(text.firstMatch(of: #/"notifiedAt":[-0-9.e]+,/#))
        text.removeSubrange(field.range)
        try text.write(to: file, atomically: true, encoding: .utf8)
        desk.start()
        await desk.minutes(to: 90)
        #expect(desk.again == [false])
    }

    // A late stop shows the wait began earlier before its toast is drawn: still one wait, told once.
    @Test func aWaitWhoseStartMovesBeforeItsToastIsToldOnce() async {
        let desk = Desk()
        desk.screen.queue.recheck = { [unowned desk] in
            desk.intake.read(.shed, list: nil, facts: HookFacts(at: at(1), rows: [
                .init(ws: key.ws, priority: .high, saidAt: at(-5), kind: .stop, stage: "quick", line: "Quick: ship it?")]), started: at(0))
            await desk.intake.recheck()
        }
        await desk.read()
        #expect(desk.intake.board.wait(key)?.since == at(-5))
        #expect(desk.again == [false])
        await desk.minutes(to: 90)
        #expect(desk.again == [false, true])
    }

    // And while the toast is up, it stays up.
    @Test func aToastStaysUpWhenItsWaitsStartMoves() async {
        let desk = Desk()
        desk.intake.read(.shed, list: [Workspace(id: key.ws, name: "⭐ 🧪 Kiln check", projectId: "p-test", tags: "📌 Pinned")],
                         facts: desk.facts(), started: at(0))
        await desk.screen.look()
        #expect(desk.again == [false])
        desk.intake.read(.shed, list: nil, facts: HookFacts(at: at(1), rows: [
            .init(ws: key.ws, priority: .high, saidAt: at(-5), kind: .stop, stage: "quick", line: "Quick: ship it?")]), started: at(0))
        #expect(desk.intake.board.wait(key)?.since == at(-5) && desk.screen.hides == 0)
        await desk.minutes(to: 5)
        #expect(desk.again == [false])
    }
}

/// `portable.card` off: an important session shows nothing, and still owes its alert once the card is on again.
@MainActor
@Suite struct CardOffTests {
    @Test func anImportantWaitShowsOnlyOnceTheCardIsOnAgain() async {
        let desk = Desk()
        desk.dials.card = false
        await desk.read()
        await desk.minutes(to: 40)
        #expect(desk.shown.isEmpty && desk.intake.board.waits.map(\.key) == [key])
        desk.dials.card = true
        await desk.minutes(to: 42)
        #expect(desk.again == [false])
    }
}

/// `portable.important_done`: an important session that is Done shows a toast only with the dial on.
@MainActor
@Suite struct ImportantDoneTests {
    @Test func aDoneShowsNoToastAndStaysOnTheBoard() async throws {
        let desk = Desk()
        await desk.read(stage: "done")
        await desk.minutes(to: 90, stage: "done")
        #expect(desk.shown.isEmpty && desk.log.isEmpty && !desk.screen.watching)
        #expect(desk.intake.board.waits.map(\.key) == [key] && desk.intake.board.waits[0].done)
        let status = try JSONSerialization.jsonObject(with: Data(contentsOf: desk.dir.appendingPathComponent("status.json"))) as? [String: Any]
        #expect((status?["high"] as? [[String: Any]])?.map { $0["ws"] as? String } == [key.ws], "Fleet still lists it")
    }

    @Test func withTheDialOnItShowsAsAnyOtherAndOnceMore() async {
        let desk = Desk()
        desk.dials.importantDone = true
        await desk.read(stage: "done")
        await desk.minutes(to: 90, stage: "done")
        #expect(desk.again == [false, true] && desk.shown[0].first.body == "Done: ship it?")
    }

    @Test func aQuickThatBecomesDoneHasNoSecond() async {
        for on in [false, true] {
            let desk = Desk()
            desk.dials.importantDone = on
            await desk.read()
            await desk.minutes(to: 90, stage: "done")
            #expect(desk.again == (on ? [false, true] : [false]))
        }
    }

    @Test func oneThatsUpLeavesWhenItBecomesDone() async {
        for on in [false, true] {
            let desk = Desk()
            desk.dials.importantDone = on
            desk.hear()
            await desk.screen.look()
            #expect(desk.shown.count == 1 && desk.screen.hides == 0)
            desk.now = 3
            desk.hear(stage: "done")
            #expect(desk.screen.hides == (on ? 0 : 1) && desk.screen.watching == on)
        }
    }

    @Test func oneThatsQueuedLeavesWhenItBecomesDone() async {
        for on in [false, true] {
            let desk = Desk()
            desk.dials.importantDone = on
            desk.screen.scene.busy = true
            desk.hear()
            await desk.screen.look()
            #expect(desk.screen.watching)
            desk.now = 3
            desk.hear(stage: "done")
            #expect(desk.screen.watching == on)
            desk.screen.scene.busy = false
            desk.now = 4
            await desk.screen.look()
            #expect(desk.shown.count == (on ? 1 : 0))
        }
    }

    // It's Done, and then a page moves it to Review, or it opens a dialog: each needs an answer.
    @Test func aDoneThatAsksAfterAllShowsItsToast() async {
        let review = Desk()
        await review.read(stage: "done")
        await review.minutes(to: 2, stage: "review")
        #expect(review.again == [false])
        let dialog = Desk()
        await dialog.read(stage: "done")
        dialog.now = 60
        dialog.hear(stage: "quick", dialog: true)
        await dialog.reconcile()
        #expect(dialog.again == [false] && dialog.shown[0].first.body == "Approval needed")
    }

    // As the hook's notices say it, before any facts read.
    @Test func aStopsOwnWordSaysDone() {
        var board = UrgentBoard()
        board.apply(list: [Workspace(id: key.ws, name: "⭐ 🧪 Kiln check", projectId: "p-test", tags: "📌 Pinned")], host: key.host, started: at(0))
        func stop(_ stage: String, _ seconds: TimeInterval) -> Bool? {
            board.apply(Notice(ws: key.ws, hostId: key.host, kind: .stop, at: at(seconds), level: .high, stage: stage, line: stage))
            return board.wait(key)?.done
        }
        #expect(stop("quick", 1) == false)
        #expect(stop("done", 2) == true)
        #expect(stop("review", 3) == false)
    }

    @Test func turningTheDialCountsForAnOpenWait() async {
        let desk = Desk()
        await desk.read(stage: "done")
        desk.dials.importantDone = true
        desk.now = 60
        desk.hear(stage: "done")
        await desk.screen.look()
        #expect(desk.again == [false] && desk.screen.hides == 0)
        desk.dials.importantDone = false
        desk.now = 62
        desk.hear(stage: "done")
        #expect(desk.screen.hides == 1)
    }

    // Two share a toast, and one of them becomes Done.
    @Test func aSharedToastDropsTheOneThatBecomesDone() async {
        let desk = Desk()
        func read(_ stage: String) {
            let names = ["ws-alpha": "⭐ 🧪 Kiln check", "ws-beta": "⭐ 🧪 Glaze check"]
            desk.intake.read(.shed, list: names.map { Workspace(id: $0.key, name: $0.value, projectId: "p-test", tags: "📌 Pinned") },
                             facts: HookFacts(at: at(desk.now), rows: [
                                .init(ws: "ws-alpha", priority: .high, saidAt: at(0), kind: .stop, stage: stage, line: "Quick: ship it?"),
                                .init(ws: "ws-beta", priority: .high, saidAt: at(0), kind: .stop, stage: "quick", line: "Quick: which glaze?")]),
                             started: at(desk.now))
        }
        read("quick")
        await desk.screen.look()
        #expect(desk.shown.map { $0.items.map(\.title) } == [["🧪 Kiln check", "🧪 Glaze check"]])
        desk.now = 3
        read("done")
        #expect(desk.screen.hides == 0 && desk.screen.redrawn.map(\.first.title) == ["🧪 Glaze check"])
    }

    // A row that urgent ones took the place of (UrgentCardPanel.changed).

    /// Both sessions still wait, and what's up leaves once its time is over.
    private func readBoth(_ desk: Desk) async {
        let names = ["ws-alpha": "⭐ 🧪 Kiln check", "ws-beta": "⭐ 🧪 Glaze check"]
        desk.intake.read(.shed, list: names.map { Workspace(id: $0.key, name: $0.value, projectId: "p-test", tags: "📌 Pinned") },
                         facts: HookFacts(at: at(desk.now), rows: names.keys.sorted().map {
                             .init(ws: $0, priority: .high, saidAt: at(0), kind: .stop, stage: "quick", line: "Quick: ship it?")
                         }), started: at(desk.now))
        await desk.screen.look()
    }
    private let beta = UrgentBoard.Key(host: Mac.shed.hostId, ws: "ws-beta")

    @Test func aRowThatLostItsPlaceIsOwedAgainAfterARestartAndTheOneThatStayedIsnt() async {
        let desk = Desk()
        await readBoth(desk)
        #expect(desk.screen.queue.keep([key, beta], room: 1) == [key])
        desk.start()
        desk.now = 5
        await readBoth(desk)
        #expect(desk.shown.map { $0.items.map(\.key) } == [[key, beta], [beta]])
    }

    @Test func itsSecondCountsFromWhenItHadItsTurn() async {
        let desk = Desk()
        await readBoth(desk)
        _ = desk.screen.queue.keep([key, beta], room: 1)
        desk.screen.queue.closed()
        desk.now = 5 * minute
        desk.start()
        await readBoth(desk)
        desk.screen.queue.closed()
        while desk.now < 34 * minute {
            desk.now += minute
            await readBoth(desk)
            desk.screen.queue.closed()
        }
        #expect(desk.shown.map { $0.items.map(\.key) } == [[key, beta], [beta], [key]], "at 30 minutes only the first")
        desk.now += minute
        await readBoth(desk)
        #expect(desk.shown.last?.items.map(\.key) == [beta] && desk.again == [false, false, false, true, true])
        #expect(desk.log.filter { $0[0] == "sent" && $0[1] == "banner" }.count == 2, "one line for each wait's first")
    }

    @Test func aSecondThatLostItsPlaceShowsOnceMore() async {
        let desk = Desk()
        await readBoth(desk)
        desk.screen.queue.closed()
        desk.now = 31 * minute
        desk.start()
        await readBoth(desk)
        #expect(desk.shown.last?.items.count == 2)
        _ = desk.screen.queue.keep([key, beta], room: 1)
        desk.screen.queue.closed()
        for _ in 0..<40 {
            desk.now += 1
            await readBoth(desk)
            desk.screen.queue.closed()
        }
        #expect(desk.shown.map { $0.items.map(\.key) } == [[key, beta], [key, beta], [beta]])
    }
}

@Suite struct DeadlineTests {
    private func board(_ facts: HookFacts...) -> UrgentBoard {
        var board = UrgentBoard()
        board.apply(list: [Workspace(id: key.ws, name: "🚨 🧪 Kiln check", projectId: "p-test", tags: "📌 Pinned")], host: key.host, started: at(0))
        for read in facts { board.apply(facts: read, host: key.host, now: read.at) }
        return board
    }

    private func read(_ seconds: TimeInterval, due: Date?) -> HookFacts {
        HookFacts(at: at(seconds), rows: [.init(ws: key.ws, saidAt: at(1), kind: .stop, stage: "quick", line: "Quick: go?", due: due)])
    }

    @Test func theNewestReadOrNoticeSaysWhetherAWaitHasADeadline() throws {
        #expect(board(read(5, due: at(900))).wait(key)?.due == at(900))
        #expect(board(read(5, due: at(900)), read(65, due: nil)).wait(key)?.due == nil)
        #expect(board(read(65, due: nil), read(5, due: at(900))).wait(key)?.due == nil, "a late read says nothing new")
        var told = board(read(5, due: nil))
        told.apply(Notice(ws: key.ws, hostId: key.host, kind: .stop, at: at(10), stage: "quick", line: "Quick: go?", due: at(600)))
        #expect(told.wait(key)?.due == at(600))
        let old = """
        {"v": 2, "ws": "\(key.ws)", "host_id": "\(key.host)", "kind": "stop", "at": \(at(20).timeIntervalSince1970),
         "level": "high", "stage": "quick", "line": "Quick: go?"}
        """
        told.apply(try JSONDecoder().decode(Notice.self, from: Data(old.utf8)))
        #expect(told.wait(key)?.due == at(600), "a hook without deadlines says nothing about one")
        func facts(_ seconds: TimeInterval, _ due: String) throws -> HookFacts {
            try JSONDecoder().decode(HookFacts.self, from: Data("""
            {"v": 1, "at": \(at(seconds).timeIntervalSince1970), "rows": [{"ws": "\(key.ws)", "priority": "high", "said_at": \(at(20).timeIntervalSince1970),
             "kind": "stop", "stage": "quick", "blocked": false\(due)}]}
            """.utf8))
        }
        told.apply(host: key.host, list: nil, facts: try facts(80, ""), started: at(80))
        #expect(told.wait(key)?.due == at(600), "nor does its facts row")
        var taken = told
        taken.apply(host: key.host, list: nil, facts: try facts(85, #", "due": null"#), started: at(85))
        #expect(taken.wait(key)?.due == nil)
        #expect(try JSONDecoder().decode(UrgentBoard.self, from: JSONEncoder().encode(told)).wait(key)?.due == at(600))
    }

    @Test func dueDecodesFromNoticesAndFacts() throws {
        for (due, by) in [(#", "due": {"by": 900.5, "cost": "the seat goes"}"#, 900.5), (#", "due": {"by": 900}"#, 900), (#", "due": null"#, nil),
                          ("", nil), (#", "due": "17:00""#, nil), (#", "due": {"cost": "x"}"#, nil)] as [(String, Double?)] {
            let notice = #"{"v": 2, "ws": "w", "host_id": "h", "kind": "stop", "at": 5, "level": "urgent"\#(due)}"#
            #expect(try JSONDecoder().decode(Notice.self, from: Data(notice.utf8)).due?.timeIntervalSince1970 == by)
            let facts = #"{"v": 1, "at": 5, "rows": [{"ws": "w", "priority": "urgent", "auto": "self"\#(due)}]}"#
            let rows = try JSONDecoder().decode(HookFacts.self, from: Data(facts.utf8)).rows
            #expect(rows.count == 1 && rows.first?.due?.timeIntervalSince1970 == by)
        }
    }

    @Test func theWords() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        func on(_ day: Int, _ hour: Int, _ minute: Int = 0) throws -> Date {
            try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute)))
        }
        #expect(try Deadline.time(on(23, 17), now: on(23, 9), calendar: calendar) == "5:00 PM")
        #expect(try Deadline.time(on(24, 9, 30), now: on(23, 22), calendar: calendar) == "Thu 9:30 AM")
        #expect(try Deadline.time(on(23, 17), now: on(23, 18), calendar: calendar) == "5:00 PM")

        let noon = try #require(Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: t0))
        var wait = UrgentBoard.Wait(key: key, level: .high, since: noon, ask: "Quick: go?", name: "🧪 Kiln check ⏳ 5m")
        let first = ToastItem(wait: wait, now: noon)
        #expect([first.title, first.by, first.body] == ["🧪 Kiln check", nil, "Quick: go?"])
        #expect(first.stay == 8 && first.joins && first.sound && first.key == key && first.wait == wait)
        wait.due = noon.addingTimeInterval(5 * 3600)
        let second = ToastItem(wait: wait, again: true, sound: false, now: noon)
        #expect(second.by == "5:00 PM" && !second.sound && second.id != first.id)
    }
}

@MainActor
@Suite struct ReachTests {
    @Test func aMissingBrokenOrWrongFileMeansTheDefaultsAndIsReportedOnce() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("reach-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        var reports: [String] = []
        let reach = ReachFile(file) { reports.append($0) }
        #expect(reach.read() == ReachDials() && reports.isEmpty)
        for (text, dials, problems) in [
            (#"{"rev": 3, "portable.sound": false, "portable.again_min": 5}"#, ReachDials(sound: false, againMin: 5), 0),
            (#"{"rev": 3, "calls.on": false}"#, ReachDials(), 0),
            (#"{"portable.card": false}"#, ReachDials(card: false), 0), (#"{"portable.card": "off"}"#, ReachDials(), 1),
            (#"{"portable.again_min": 0}"#, ReachDials(againMin: 0), 0),
            (#"{"portable.sound": 1, "portable.again_min": 10}"#, ReachDials(againMin: 10), 1),
            (#"{"portable.sound": false, "portable.again_min": 1441}"#, ReachDials(sound: false), 1),
            (#"{"portable.important_done": true}"#, ReachDials(importantDone: true), 0),
            (#"{"portable.important_done": 1, "portable.sound": false}"#, ReachDials(sound: false), 1),
            (#"{"portable.again_min": true}"#, ReachDials(), 1), (#"{"portable.again_min": null}"#, ReachDials(), 1),
            (#"{"portable.again_min": -1}"#, ReachDials(), 1), ("", ReachDials(), 1), ("{", ReachDials(), 1), ("[]", ReachDials(), 1),
        ] {
            try Data("{}".utf8).write(to: file)
            _ = reach.read()
            reports = []
            try Data(text.utf8).write(to: file)
            #expect(reach.read() == dials && reach.read() == dials, "\(text)")
            #expect(reports.count == problems, "\(text)")
        }
    }
}
