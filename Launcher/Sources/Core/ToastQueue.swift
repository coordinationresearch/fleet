import CoreGraphics
import Foundation

/// Something that waits for its turn and for the user to be at the Mac: an important (⭐) workspace's wait, for the card
/// (UrgentCard.swift), or a session's ping (`act --ping`), for the launcher's toast.
nonisolated public struct ToastItem: Equatable, Sendable, Identifiable {
    /// Its poster's own. Posting an id again changes its words, and `ToastQueue.takeDown` takes it.
    public var id: String
    public var title: String
    /// "5:00 PM", for one with a deadline.
    public var by: String?
    public var body: String
    public var sound: Bool
    /// The workspace a click opens.
    public var key: UrgentBoard.Key
    /// How long it stays up, in seconds.
    public var stay: TimeInterval
    /// Several that wait together show together. One that doesn't join has a turn of its own.
    public var joins: Bool
    public var symbol: String
    /// An important wait, which the card draws as a row. nil for a ping.
    public var wait: UrgentBoard.Wait?

    public init(id: String, title: String, by: String? = nil, body: String, sound: Bool, key: UrgentBoard.Key,
                stay: TimeInterval = ToastQueue.stay, joins: Bool = true, symbol: String = "star.fill") {
        self.id = id
        self.title = title
        self.by = by
        self.body = body
        self.sound = sound
        self.key = key
        self.stay = stay
        self.joins = joins
        self.symbol = symbol
    }

    /// An important wait's. `again` is its second, `portable.again_min` after its first.
    public init(wait: UrgentBoard.Wait, again: Bool = false, sound: Bool = true, now: Date) {
        self.init(id: "\(again ? "high-again" : "high")|\(wait.key.host)|\(wait.key.ws)|\(wait.since.timeIntervalSince1970)",
                  title: TaggedName(wait.name).label, by: wait.due.map { Deadline.time($0, now: now) },
                  body: AskWords.whole(wait.ask), sound: sound, key: wait.key)
        self.wait = wait
    }
}

/// One turn of the queue's, as the app draws it: an item, or several that waited together.
nonisolated public struct QueuedToast: Equatable, Sendable {
    /// Never empty.
    public var items: [ToastItem]
    public var sound: Bool
    public var first: ToastItem { items[0] }

    public init(_ items: [ToastItem], sound: Bool? = nil) {
        self.items = items
        self.sound = sound ?? items.contains(where: \.sound)
    }
}

/// Which queued toast shows, and when. An item shows once no other toast is up and the user is at the Mac, in the order
/// posted, and several that waited together show together, as many as there's room for and the nearest deadline first. The
/// rest have the next turn. The card and the toast each have a queue of their own. The app supplies what's on the screen
/// and draws; the poster (UrgentIntake, or another part) keeps what's owed on disk, and hears that an item was shown only once
/// it was drawn.
public final class ToastQueue {
    /// What the app sees at one look.
    public struct Scene: Equatable, Sendable {
        /// Another toast is up, or one is still leaving.
        public var busy: Bool
        /// Seconds since the last key, click or pointer move.
        public var idle: TimeInterval
        public var locked: Bool
        /// The display is asleep.
        public var asleep: Bool
        /// The pointer is over the queue's toast.
        public var pointerOver: Bool

        public init(busy: Bool = false, idle: TimeInterval = 0, locked: Bool = false, asleep: Bool = false, pointerOver: Bool = false) {
            self.busy = busy
            self.idle = idle
            self.locked = locked
            self.asleep = asleep
            self.pointerOver = pointerOver
        }
    }

    nonisolated public static let stay: TimeInterval = 8
    /// No input for this long means the user isn't there.
    public static let awayAfter: TimeInterval = 60
    /// Looks are a second apart while something waits, so a gap this long is the Mac asleep.
    public static let asleepAfter: TimeInterval = 10
    /// A toast stays at least this long once the pointer leaves it.
    public static let afterPointer: TimeInterval = 3

    public var scene: () -> Scene = { Scene() }
    /// How many that join one turn can draw. It never counts one as shown that has no row.
    public var room: () -> Int = { .max }
    /// The workspace on screen, nil when that's unknown.
    public var active: () -> String? = { nil }
    /// Runs before each draw, so a poster can take down what no longer waits.
    public var recheck: () async -> Void = {}
    /// The user is back after items were held.
    public var returned: () -> Void = {}
    /// Puts a toast on the screen. False when it couldn't, and its items keep waiting.
    public var draw: (QueuedToast) -> Bool = { _ in false }
    /// Changes the words and the click of the queue's toast that's up, in place and without a sound.
    public var redraw: (QueuedToast) -> Void = { _ in }
    /// Takes the queue's toast off the screen.
    public var hide: () -> Void = {}
    /// These were just drawn, each told once.
    public var drew: ([ToastItem]) -> Void = { _ in }
    /// These were drawn and lost their place before their time was up (`keep`): they wait again, and don't count as shown.
    public var recalled: ([ToastItem]) -> Void = { _ in }
    /// These needn't show: the user is in their workspace.
    public var seen: ([ToastItem]) -> Void = { _ in }
    /// Whether anything waits or shows, so the app calls `look` each second only then.
    public var watch: (Bool) -> Void = { _ in }

    private struct Entry {
        var item: ToastItem
        /// It was drawn, and another toast took its place.
        var drawn = false
        /// Its turn has begun once, with whatever sound it had.
        var sounded = false
    }

    private var waiting: [Entry] = []
    private var up: (entries: [Entry], until: Date)?
    private var away = false
    private var lookedAt: Date?
    /// The look that may draw, while it runs.
    private(set) var checking: Task<Void, Never>?
    private var watching = false
    private let now: () -> Date

    public init(now: @escaping () -> Date = Date.init) { self.now = now }

    /// Queues an item, or changes the words of one that's queued. What's already on the screen keeps its words.
    public func post(_ item: ToastItem) {
        if let i = waiting.firstIndex(where: { $0.item.id == item.id }) {
            waiting[i].item = item
        } else if let i = up?.entries.firstIndex(where: { $0.item.id == item.id }) {
            up!.entries[i].item = item
        } else {
            // A wait's second toast takes the place of its first, when another toast had cut that one short.
            if item.joins { waiting.removeAll { $0.drawn && $0.item.joins && $0.item.key == item.key } }
            waiting.append(Entry(item: item))
        }
        look()
    }

    /// Drops an item, on the screen or waiting. A toast of several stays while any of them is left, and says so.
    public func takeDown(_ id: String) {
        waiting.removeAll { $0.item.id == id }
        if up?.entries.contains(where: { $0.item.id == id }) == true {
            up!.entries.removeAll { $0.item.id == id }
            if up!.entries.isEmpty {
                up = nil
                hide()
            } else {
                redraw(QueuedToast(up!.entries.map(\.item), sound: false))
            }
        }
        rest()
    }

    /// Another toast took the screen: what was up shows again after it, without a sound.
    public func cut() {
        guard let up else { return }
        self.up = nil
        waiting.insert(contentsOf: up.entries, at: 0)
        rest()
    }

    /// What's still up of a turn drawn as rows: `keys` are the rows left on the screen, and `room` is how many it has a
    /// place for now. A row gone from `keys` was closed by the user. One without a place waits for the next turn, without a
    /// sound. Returns the rows that stay, and calls none of `draw`, `redraw` and `hide`: the caller draws.
    public func keep(_ keys: Set<UrgentBoard.Key>, room: Int) -> Set<UrgentBoard.Key> {
        guard let up else { return [] }
        let left = up.entries.filter { keys.contains($0.item.key) }
        let stay = Array(left.prefix(max(1, room))), out = left.dropFirst(stay.count).map(\.item)
        self.up = stay.isEmpty ? nil : (stay, up.until)
        if !out.isEmpty {
            waiting.insert(contentsOf: out.map { Entry(item: $0, sounded: true) }, at: 0)
            recalled(out)
        }
        rest()
        return Set(stay.map(\.item.key))
    }

    /// The user clicked or dismissed the queue's toast.
    public func closed() {
        up = nil
        rest()
    }

    /// Each second while `watch` is on, and at each post.
    public func look() {
        let scene = scene(), now = now()
        if let showing = up {
            // A pointer left on it doesn't count once the user has gone, nor past its time after a sleep.
            if scene.pointerOver, now < showing.until, !Self.gone(scene) { up!.until = max(showing.until, now.addingTimeInterval(Self.afterPointer)) }
            if now >= up!.until {
                up = nil
                hide()
            }
        }
        rest()
        guard isHere(scene, now), up == nil, !waiting.isEmpty, !scene.busy, checking == nil else { return }
        checking = Task {
            await recheck()
            checking = nil
            show()
        }
    }

    private func show() {
        let scene = scene()
        guard isHere(scene, now()), up == nil, !scene.busy else { return }
        if let ws = active() {
            let there = waiting.filter { $0.item.key.ws == ws }
            waiting.removeAll { $0.item.key.ws == ws }
            let new = there.filter { !$0.drawn }.map(\.item)
            if !new.isEmpty { seen(new) }
        }
        if let first = waiting.first {
            let entries = first.item.joins ? Array(Self.byDeadline(waiting.filter(\.item.joins)).prefix(max(1, room()))) : [first]
            let new = entries.filter { !$0.drawn }.map(\.item)
            if draw(QueuedToast(entries.map(\.item), sound: entries.contains { $0.item.sound && !$0.drawn && !$0.sounded })) {
                let ids = Set(entries.map(\.item.id))
                waiting.removeAll { ids.contains($0.item.id) }
                let stay = entries.map(\.item.stay).max() ?? Self.stay
                up = (entries.map { Entry(item: $0.item, drawn: true, sounded: true) }, now().addingTimeInterval(stay))
                if !new.isEmpty { drew(new) }
            }
        }
        rest()
    }

    /// The nearest deadline first, then those without one, each in the order posted.
    private static func byDeadline(_ entries: [Entry]) -> [Entry] {
        entries.enumerated().sorted {
            ($0.element.item.wait?.due ?? .distantFuture, $0.offset) < ($1.element.item.wait?.due ?? .distantFuture, $1.offset)
        }.map(\.element)
    }

    /// Whether the user is at the Mac. The first look that finds them back calls `returned` and shows nothing yet. One
    /// already shown, which another toast replaced before they left, goes: it may have been answered elsewhere since.
    private func isHere(_ scene: Scene, _ now: Date) -> Bool {
        guard !waiting.isEmpty else { return false }
        let slept = lookedAt.map { now.timeIntervalSince($0) > Self.asleepAfter } ?? false
        lookedAt = now
        if Self.gone(scene) {
            away = true
            return false
        }
        guard away || slept else { return true }
        away = false
        waiting.removeAll(where: \.drawn)
        rest()
        if !waiting.isEmpty { returned() }
        return false
    }

    private static func gone(_ scene: Scene) -> Bool {
        scene.locked || scene.asleep || scene.idle >= awayAfter
    }

    private func rest() {
        if waiting.isEmpty { (away, lookedAt) = (false, nil) }
        let on = up != nil || !waiting.isEmpty
        guard on != watching else { return }
        watching = on
        watch(on)
    }
}

/// An ask cut at a word.
nonisolated public enum AskWords {
    /// The hook cuts an ask at `askMax` characters, and what a dialog asks at `dialogMax`, mid-word. This ends such an ask
    /// at its last whole word with "…".
    public static func whole(_ ask: String) -> String {
        guard isCut(ask), let last = ask.unicodeScalars.last, !".?!…".unicodeScalars.contains(last) else { return ask }
        if last.properties.isWhitespace { return ended(ask) }
        guard let space = ask.lastIndex(where: \.isWhitespace), ask.distance(from: space, to: ask.endIndex) <= 30 else { return ask + "…" }
        return ended(String(ask[..<space]))
    }

    /// The text, or as many of its first words as `fits` takes, with "…".
    public static func fit(_ text: String, _ fits: (String) -> Bool) -> String {
        guard !fits(text) else { return text }
        var words = text.split(whereSeparator: \.isWhitespace)
        while words.count > 1 {
            words.removeLast()
            let short = ended(words.joined(separator: " "))
            if fits(short) { return short }
        }
        var one = String(words.first ?? "")
        while one.count > 1, !fits(one + "…") { one.removeLast() }
        return one + "…"
    }

    private static func isCut(_ ask: String) -> Bool {
        if ask.unicodeScalars.count >= UrgentBoard.askMax { return true }
        guard ask.hasPrefix("Approve "), let colon = ask.range(of: ": ") else { return false }
        return ask[colon.upperBound...].unicodeScalars.count == UrgentBoard.dialogMax
    }

    private static func ended(_ text: String) -> String {
        var text = text
        while let last = text.last, last.isWhitespace || ",;:-–…".contains(last) { text.removeLast() }
        return text + "…"
    }
}

/// A deadline in words.
nonisolated public enum Deadline {
    /// "5:00 PM", or "Thu 9:00 AM" on another day than `now`'s.
    public static func time(_ by: Date, now: Date, calendar: Calendar = .current) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = calendar.timeZone
        format.dateFormat = calendar.isDate(by, inSameDayAs: now) ? "h:mm a" : "EEE h:mm a"
        return format.string(from: by)
    }

    /// The time an expiring step has left, "42m left", rounded as the stage hook's `left` rounds the name's countdown.
    public static func left(_ by: Date, now: Date) -> String {
        var minutes = max(1, Int((by.timeIntervalSince(now) / 60).rounded(.up)))
        if 10 < minutes, minutes < 60 { minutes = (minutes + 4) / 5 * 5 }
        if minutes < 60 { return "\(minutes)m left" }
        let tenths = (minutes + 5) / 6
        return (tenths % 10 == 0 ? "\(tenths / 10)" : "\(tenths / 10).\(tenths % 10)") + "h left"
    }
}

/// Where a queued toast goes along its display's top edge.
nonisolated public enum ToastSpot {
    /// Between the toast and the urgent card, or the display's edge.
    public static let margin: CGFloat = 16

    /// The toast's left edge: in the middle, or beside the urgent card where the middle would touch it. nil when there's
    /// no room beside it. `card` is the card's frame, nil while none shows.
    public static func left(width: CGFloat, height: CGFloat, top: CGFloat, screen: CGRect, card: CGRect?) -> CGFloat? {
        let middle = screen.midX - width / 2
        guard let card, card.insetBy(dx: -margin, dy: -margin)
            .intersects(CGRect(x: middle, y: top - height, width: width, height: height)) else { return middle }
        if card.minX - margin - width >= screen.minX + margin { return card.minX - margin - width }
        return card.maxX + margin + width <= screen.maxX - margin ? card.maxX + margin : nil
    }
}

/// Whether the board's word on a workspace can be trusted at a press.
nonisolated public enum ActReading: Equatable, Sendable {
    /// Its Mac was heard from just now.
    case current
    /// Its Mac didn't answer. `since` is when it last did, nil when it hasn't since the launcher started.
    case silent(since: Date?)
}
