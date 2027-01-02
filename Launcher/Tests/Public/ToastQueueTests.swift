import CoreGraphics
import Foundation
import Testing
@testable import LauncherCore

private let t0 = Date(timeIntervalSince1970: 2_000_000)
private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

/// A made-up screen for a toast queue: what the app would see, and what the queue drew on it.
@MainActor
final class ToastScreen {
    let queue: ToastQueue
    var scene = ToastQueue.Scene()
    var active: String?
    /// False while there's nowhere to draw.
    var draws = true
    private(set) var shown: [QueuedToast] = []
    private(set) var redrawn: [QueuedToast] = []
    var told: [String] = []
    var seen: [String] = []
    private(set) var recalled: [String] = []
    private(set) var hides = 0
    var returns = 0
    private(set) var watching = false

    init(now: @escaping () -> Date) {
        queue = ToastQueue(now: now)
        queue.scene = { [unowned self] in self.scene }
        queue.active = { [unowned self] in self.active }
        queue.draw = { [unowned self] toast in
            if self.draws { self.shown.append(toast) }
            return self.draws
        }
        queue.redraw = { [unowned self] in self.redrawn.append($0) }
        queue.hide = { [unowned self] in self.hides += 1 }
        queue.returned = { [unowned self] in self.returns += 1 }
        queue.drew = { [unowned self] in self.told += $0.map(\.id) }
        queue.seen = { [unowned self] in self.seen += $0.map(\.id) }
        queue.recalled = { [unowned self] in self.recalled += $0.map(\.id) }
        queue.watch = { [unowned self] in self.watching = $0 }
    }

    /// Wires a launcher's intake to it, as the app does.
    func serve(_ intake: UrgentIntake) {
        queue.recheck = { [unowned intake] in await intake.recheck() }
        queue.returned = { [unowned self, unowned intake] in
            self.returns += 1
            intake.returned()
        }
        queue.drew = { [unowned self, unowned intake] in
            self.told += $0.map(\.id)
            intake.drew($0)
        }
        queue.seen = { [unowned self, unowned intake] in
            self.seen += $0.map(\.id)
            intake.seen($0)
        }
        queue.recalled = { [unowned self, unowned intake] in
            self.recalled += $0.map(\.id)
            intake.recalled($0)
        }
        intake.post = { [unowned self] in self.queue.post($0) }
        intake.takeDown = { [unowned self] in self.queue.takeDown($0) }
    }

    /// One look, with the draw it may end in done.
    func look() async {
        queue.look()
        while let checking = queue.checking { await checking.value }
    }

    /// Looks until nothing more shows, dismissing each toast.
    func run() async {
        var before = -1
        while shown.count != before {
            before = shown.count
            await look()
            if shown.count != before { queue.closed() }
        }
    }
}

@MainActor
@Suite struct ToastQueueTests {
    private final class Clock { var now: TimeInterval = 0 }
    private let clock: Clock
    private let screen: ToastScreen

    init() {
        let clock = Clock()
        self.clock = clock
        screen = ToastScreen { at(clock.now) }
    }

    private func item(_ name: String, by: String? = nil, sound: Bool = true, stay: TimeInterval = ToastQueue.stay, joins: Bool = true) -> ToastItem {
        ToastItem(id: name, title: name, by: by, body: "Quick: \(name)?", sound: sound, key: .init(host: "h", ws: "ws-" + name), stay: stay, joins: joins)
    }

    /// A look each second up to `end`.
    private func pass(to end: TimeInterval) async {
        while clock.now < end {
            clock.now += 1
            await screen.look()
        }
    }

    @Test func showsAtOnceForEightSecondsAndIsToldWhenDrawn() async {
        #expect(!screen.watching)
        screen.queue.post(item("a", by: "5:00 PM"))
        #expect(screen.told.isEmpty && screen.watching)
        await screen.look()
        #expect(screen.shown == [QueuedToast([item("a", by: "5:00 PM")])])
        #expect(screen.shown[0].first.key.ws == "ws-a" && screen.shown[0].first.by == "5:00 PM" && screen.shown[0].sound)
        #expect(screen.told == ["a"])
        await pass(to: 7)
        #expect(screen.hides == 0)
        await pass(to: 8)
        #expect(screen.hides == 1 && !screen.watching && screen.shown.count == 1)
    }

    @Test func aLongerStayIsItsOwn() async {
        screen.queue.post(item("ping", stay: 20))
        await pass(to: 19)
        #expect(screen.hides == 0)
        await pass(to: 21)
        #expect(screen.hides == 1)
    }

    @Test func thePointerOverItKeepsItUp() async {
        screen.queue.post(item("a"))
        await screen.look()
        await pass(to: 6)
        screen.scene.pointerOver = true
        await pass(to: 30)
        #expect(screen.hides == 0)
        screen.scene.pointerOver = false
        await pass(to: 32)
        #expect(screen.hides == 0)
        await pass(to: 33)
        #expect(screen.hides == 1)
        #expect(screen.shown.count == 1)
    }

    @Test func dismissedIsGoneAndTheNextComesAfterIt() async {
        screen.queue.post(item("a"))
        await screen.look()
        screen.queue.post(item("b"))
        await pass(to: 2)
        #expect(screen.shown.map(\.first.title) == ["a"])
        screen.queue.closed()
        await screen.look()
        #expect(screen.shown.map(\.first.title) == ["a", "b"])
        #expect(screen.told == ["a", "b"])
    }

    @Test func waitsForAnotherToastToLeave() async {
        screen.scene.busy = true
        screen.queue.post(item("a"))
        await pass(to: 90)
        #expect(screen.shown.isEmpty && screen.told.isEmpty)
        screen.scene.busy = false
        await pass(to: 91)
        #expect(screen.told == ["a"])
    }

    @Test func anotherToastsTurnBringsItBackWithoutASoundAndToldOnce() async {
        screen.queue.post(item("a"))
        await screen.look()
        await pass(to: 3)
        screen.queue.cut()
        screen.scene.busy = true
        await pass(to: 6)
        #expect(screen.shown.count == 1 && screen.watching)
        screen.scene.busy = false
        await pass(to: 7)
        #expect(screen.shown.map(\.first.title) == ["a", "a"])
        #expect(screen.shown.map(\.sound) == [true, false])
        #expect(screen.told == ["a"])
        await pass(to: 14)
        #expect(screen.hides == 0, "its eight seconds start over")
        await pass(to: 15)
        #expect(screen.hides == 1 && !screen.watching)
    }

    @Test func oneThatCameBackSharesWithANewOneAndTheNewOneSounds() async {
        screen.queue.post(item("a"))
        await screen.look()
        screen.queue.cut()
        screen.queue.post(item("b"))
        await screen.look()
        #expect(screen.shown.last?.items.map(\.title) == ["a", "b"] && screen.shown.last?.sound == true)
        #expect(screen.told == ["a", "b"])
    }

    @Test func severalWaitingShowTogether() async {
        screen.scene.busy = true
        for one in [item("a", by: "5:00 PM"), item("b", sound: false), item("c")] { screen.queue.post(one) }
        screen.scene.busy = false
        await screen.look()
        #expect(screen.shown == [QueuedToast([item("a", by: "5:00 PM"), item("b", sound: false), item("c")])])
        #expect(screen.shown[0].sound && screen.told == ["a", "b", "c"])
    }

    @Test func thoseWithoutRoomWaitForTheNextTurnAndTheNearestDeadlineGoesFirst() async {
        func due(_ ws: String, _ by: TimeInterval?) -> ToastItem {
            ToastItem(wait: .init(key: .init(host: "h", ws: ws), level: .high, since: t0, ask: "Quick: ship it?", name: "⭐ 🧪 " + ws,
                                  due: by.map(at)), now: t0)
        }
        screen.queue.room = { 1 }
        screen.scene.busy = true
        for one in [due("none", nil), due("later", 9000), due("soon", 3000)] { screen.queue.post(one) }
        screen.scene.busy = false
        await screen.look()
        #expect(screen.shown.map { $0.items.map(\.key.ws) } == [["soon"]])
        #expect(screen.told.count == 1, "only the one that was drawn counts as shown")
        for _ in 0..<20 { clock.now += 1; await screen.look() }
        #expect(screen.shown.map { $0.items.map(\.key.ws) } == [["soon"], ["later"], ["none"]] && screen.told.count == 3)
    }

    private func keep(_ names: [String], room: Int) -> [String] {
        screen.queue.keep(Set(names.map { UrgentBoard.Key(host: "h", ws: "ws-" + $0) }), room: room).map(\.ws).sorted()
    }

    @Test func aRowThatLosesItsPlaceWaitsForTheNextTurnWithoutASound() async {
        screen.scene.busy = true
        for one in [item("a"), item("b"), item("c")] { screen.queue.post(one) }
        screen.scene.busy = false
        await screen.look()
        screen.queue.room = { 1 }
        #expect(keep(["a", "b", "c"], room: 1) == ["ws-a"])
        #expect(screen.recalled == ["b", "c"] && screen.hides == 0 && screen.redrawn.isEmpty)
        await pass(to: 7)
        #expect(screen.shown.count == 1, "the row that stayed keeps its time")
        await pass(to: 8)
        #expect(screen.shown.last == QueuedToast([item("b")], sound: false) && screen.told == ["a", "b", "c", "b"])
        await pass(to: 16)
        #expect(screen.shown.last == QueuedToast([item("c")], sound: false) && screen.shown.count == 3)
        await pass(to: 30)
        #expect(screen.shown.count == 3 && !screen.watching)
    }

    @Test func rowsThatWereRemovedByHandDontComeBack() async {
        screen.scene.busy = true
        for one in [item("a"), item("b")] { screen.queue.post(one) }
        screen.scene.busy = false
        await screen.look()
        #expect(keep(["b"], room: 4) == ["ws-b"])
        #expect(keep([], room: 4) == [])
        #expect(!screen.watching && screen.hides == 0 && screen.redrawn.isEmpty && screen.recalled.isEmpty)
        await pass(to: 20)
        #expect(screen.shown.count == 1)
    }

    @Test func aRowThatLostItsPlaceIsHeldWhileHesAway() async {
        screen.scene.busy = true
        for one in [item("a"), item("b")] { screen.queue.post(one) }
        screen.scene.busy = false
        await screen.look()
        _ = keep(["a", "b"], room: 1)
        screen.scene.idle = 90
        await pass(to: 20)
        #expect(screen.shown.count == 1)
        screen.scene.idle = 0
        await pass(to: 22)
        #expect(screen.returns == 1 && screen.shown.last?.items.map(\.id) == ["b"])
    }

    @Test func oneThatDoesntJoinHasItsOwn() async {
        screen.scene.busy = true
        for one in [item("a"), item("ping", joins: false), item("b")] { screen.queue.post(one) }
        screen.scene.busy = false
        await screen.run()
        #expect(screen.shown.map { $0.items.map(\.title) } == [["a", "b"], ["ping"]])
    }

    @Test func isHeldWhileYouAreAwayAndShowsOnceYouAreBack() async {
        for away in [ToastQueue.Scene(idle: 60), .init(locked: true), .init(asleep: true)] {
            clock.now = 0
            let screen = ToastScreen { [clock] in at(clock.now) }
            screen.scene = away
            screen.queue.post(item("a"))
            for second in 1...300 {
                clock.now = Double(second)
                await screen.look()
            }
            #expect(screen.shown.isEmpty && screen.told.isEmpty && screen.returns == 0)
            screen.scene = .init(idle: 0)
            await screen.look()
            #expect(screen.returns == 1 && screen.shown.isEmpty, "the first look back only asks for a fresh read")
            clock.now += 1
            await screen.look()
            #expect(screen.shown.count == 1 && screen.returns == 1)
        }
        screen.scene.idle = 59
        screen.queue.post(item("a"))
        await screen.look()
        #expect(screen.shown.count == 1, "under a minute counts as there")
    }

    @Test func aWaitsSecondTakesTheFirstsPlaceWhenThatWasCutShort() async {
        screen.queue.post(item("a"))
        await screen.look()
        screen.scene.busy = true
        screen.queue.cut()
        var second = item("a")
        second.id = "a-again"
        screen.queue.post(second)
        screen.scene.busy = false
        await screen.look()
        #expect(screen.shown.count == 2 && screen.shown[1] == QueuedToast([second]) && screen.shown[1].first.key.ws == "ws-a")
        #expect(screen.told == ["a", "a-again"])
    }

    @Test func aPointerLeftOnItDoesntHoldItOnceYouHaveGone() async {
        screen.queue.post(item("a"))
        await screen.look()
        (screen.scene.pointerOver, screen.scene.locked) = (true, true)
        await pass(to: 8)
        #expect(screen.hides == 1)
        // The Mac slept with one up: the first look after it is past its time.
        screen.scene.locked = false
        screen.queue.post(item("b"))
        await screen.look()
        #expect(screen.shown.count == 2)
        clock.now += 600
        await screen.look()
        #expect(screen.hides == 2)
    }

    @Test func oneAlreadyShownDoesntComeBackAfterYouWereAway() async {
        screen.queue.post(item("a"))
        await screen.look()
        screen.scene.busy = true
        screen.queue.cut()
        screen.scene.idle = 90
        await pass(to: 5)
        (screen.scene.busy, screen.scene.idle) = (false, 0)
        await pass(to: 10)
        #expect(screen.shown.count == 1 && screen.told == ["a"] && !screen.watching)
        // Nothing is left to ask about, so nobody is "back" for anything.
        #expect(screen.returns == 0)
    }

    @Test func oneOfSeveralAnsweredWhileTheyreUpLeavesTheOthers() async {
        for name in ["a", "b", "c"] { screen.queue.post(item(name)) }
        await screen.look()
        #expect(screen.shown.last?.items.count == 3)
        screen.queue.takeDown("a")
        #expect(screen.redrawn == [QueuedToast([item("b"), item("c")], sound: false)])
        screen.queue.takeDown("b")
        #expect(screen.redrawn.last == QueuedToast([item("c")], sound: false) && screen.redrawn.last?.first.key.ws == "ws-c")
        #expect(screen.hides == 0 && screen.shown.count == 1 && screen.told == ["a", "b", "c"])
        screen.queue.takeDown("c")
        #expect(screen.hides == 1 && screen.redrawn.count == 2)
    }

    // The Mac slept with its lid shut and woke by a key, so no look saw the user gone.
    @Test func aGapBetweenLooksIsASleep() async {
        screen.scene.busy = true
        screen.queue.post(item("a"))
        await pass(to: 5)
        screen.scene.busy = false
        clock.now = 3600
        await screen.look()
        #expect(screen.returns == 1 && screen.shown.isEmpty)
        clock.now += 1
        await screen.look()
        #expect(screen.shown.count == 1)
    }

    @Test func beingAwayIsForgottenOnceNothingWaits() async {
        screen.scene.locked = true
        screen.queue.post(item("a"))
        await pass(to: 3)
        screen.queue.takeDown("a")
        #expect(!screen.watching)
        screen.scene.locked = false
        clock.now = 500
        screen.queue.post(item("b"))
        await screen.look()
        #expect(screen.shown.map(\.first.title) == ["b"] && screen.returns == 0)
    }

    @Test func takenDownBeforeOrDuringTheCheckNeverShows() async {
        screen.scene.busy = true
        screen.queue.post(item("a"))
        screen.queue.takeDown("a")
        screen.scene.busy = false
        await pass(to: 2)
        let queue = screen.queue
        queue.recheck = { [unowned queue] in queue.takeDown("b") }
        queue.post(item("b"))
        await pass(to: 4)
        #expect(screen.shown.isEmpty && screen.told.isEmpty)
    }

    @Test func takenDownWhileUpLeavesUnlessOthersShareIt() async {
        screen.queue.post(item("a"))
        await screen.look()
        screen.queue.takeDown("other")
        #expect(screen.hides == 0)
        screen.queue.takeDown("a")
        #expect(screen.hides == 1 && !screen.watching)
        screen.scene.busy = true
        screen.queue.post(item("b"))
        screen.queue.post(item("c"))
        screen.scene.busy = false
        await screen.look()
        screen.queue.takeDown("b")
        #expect(screen.hides == 1)
        screen.queue.takeDown("c")
        #expect(screen.hides == 2)
    }

    @Test func theWorkspaceYouAreInNeedsNone() async {
        screen.scene.busy = true
        screen.queue.post(item("a"))
        screen.queue.post(item("b"))
        screen.scene.busy = false
        screen.active = "ws-a"
        await screen.look()
        #expect(screen.shown.map(\.first.title) == ["b"])
        #expect(screen.seen == ["a"] && screen.told == ["b"])
    }

    // An empty desk with the workspace left open on it.
    @Test func aWorkspaceOpenWhileYouAreAwayIsntSeen() async {
        screen.scene.idle = 600
        screen.active = "ws-a"
        screen.queue.post(item("a"))
        await pass(to: 5)
        #expect(screen.seen.isEmpty)
        (screen.scene.idle, screen.active) = (0, "ws-b")
        await pass(to: 7)
        #expect(screen.shown.count == 1)
    }

    @Test func oneThatCouldntBeDrawnIsntTold() async {
        screen.draws = false
        screen.queue.post(item("a"))
        await pass(to: 5)
        #expect(screen.told.isEmpty && screen.watching)
        screen.draws = true
        await pass(to: 6)
        #expect(screen.told == ["a"])
    }

    @Test func postingAgainChangesTheWordsAndNotTheTurn() async {
        screen.scene.busy = true
        screen.queue.post(item("a"))
        var newer = item("a")
        newer.body = "Review: B"
        screen.queue.post(newer)
        screen.scene.busy = false
        await screen.run()
        #expect(screen.shown.map(\.first.body) == ["Review: B"])
    }
}

@Suite struct AskWordsTests {
    private let long = "Quick: keep the old importer running beside the new one for a week, or switch every feed over tonight and watch the first run, which takes a"

    @Test func anAskTheHookCutEndsAtAWord() {
        #expect(long.unicodeScalars.count == UrgentBoard.askMax)
        #expect(AskWords.whole(long) == long.dropLast(2) + "…")
        #expect(AskWords.whole("Quick: ship it") == "Quick: ship it")
        #expect(AskWords.whole(String(long.dropLast()) + ".") == long.dropLast() + ".", "a whole sentence")
        #expect(AskWords.whole(String(long.dropLast()) + " ") == long.dropLast(2) + "…")
        let path = "Quick: open " + String(repeating: "x", count: UrgentBoard.askMax - 12)
        #expect(AskWords.whole(path) == path + "…")
        let comma = String(repeating: "a", count: UrgentBoard.askMax - 6) + " b, cd"
        #expect(AskWords.whole(comma) == String(repeating: "a", count: UrgentBoard.askMax - 6) + " b…")
    }

    @Test func aDialogsAskIsCutSooner() {
        let command = String(("scripts/rename.sh " + String(repeating: "--apply ", count: 20)).prefix(UrgentBoard.dialogMax - 1)) + "x"
        #expect(AskWords.whole("Approve Bash: " + command).hasSuffix("--apply…"))
        #expect(AskWords.whole("Approve Bash: scripts/rename.sh") == "Approve Bash: scripts/rename.sh")
    }

    @Test func fitsAtAWord() {
        #expect(AskWords.fit("one two three") { $0.count <= 20 } == "one two three")
        #expect(AskWords.fit("one two, three") { $0.count <= 9 } == "one two…")
        #expect(AskWords.fit("one two…") { $0.count <= 5 } == "one…")
        #expect(AskWords.fit("incomprehensible") { $0.count <= 6 } == "incom…")
    }
}

@Suite struct ToastSpotTests {
    private let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)

    private func left(_ card: CGRect?, on screen: CGRect? = nil) -> CGFloat? {
        ToastSpot.left(width: 360, height: 160, top: 930, screen: screen ?? self.screen, card: card)
    }

    @Test func staysInTheMiddleClearOfTheCard() {
        #expect(left(nil) == 576)
        #expect(left(CGRect(x: 1000, y: 700, width: 380, height: 240)) == 576)
        #expect(left(CGRect(x: 800, y: 100, width: 380, height: 240)) == 576, "far below it")
        #expect(left(CGRect(x: -900, y: 700, width: 380, height: 240)) == 576, "on another display")
    }

    @Test func goesBesideACardItWouldTouch() {
        #expect(left(CGRect(x: 940, y: 700, width: 380, height: 240)) == 564, "left of it, 16 pt clear")
        #expect(left(CGRect(x: 300, y: 700, width: 380, height: 240)) == 696, "right of it, with no room on the left")
        #expect(left(CGRect(x: 300, y: 700, width: 380, height: 240), on: CGRect(x: 0, y: 0, width: 1000, height: 982)) == nil, "no room")
    }
}
