import Foundation

/// One event of a marked workspace, as the stage hook sends it into the daily Mac's inbox
/// (`hooks/session-stage.py`'s `notice_of` and `send_notice`). Read from the body, never the file name: ids contain dashes. v2 adds the facts as they stood at the
/// event (`mine_at`, `blocked`, `chap`); a v1 body still decodes, without them.
nonisolated public struct Notice: Decodable, Sendable, Equatable {
    public enum Kind: String, Sendable, Codable { case stop, failed, submit, blocked, resume }

    public var ws: String
    public var hostId: String
    public var kind: Kind
    /// The event's own stamp, Unix seconds, its Mac's clock: the number the hook later saves as `said_at`.
    public var at: Date
    public var terminal: String?
    /// The hook's cached mark when it sent this.
    public var level: Priority?
    /// The hook's base name: no mark, stage icon or clock.
    public var name: String?
    /// stop and failed: the stage word the stop files under ("quick", "review", "running", …).
    public var stage: String?
    /// stop, failed and blocked: the ask.
    public var line: String?
    /// submit: whether it was your own prompt.
    public var mine: Bool?
    /// v2: `<ws>.mine`'s time, your last own prompt, when the notice was built.
    public var mineAt: Date?
    /// v2: whether a dialog was open (true for blocked, false for resume).
    public var blocked: Bool?
    /// v2 submit: the Inbox's auto-advance, which answers the question without being yours.
    public var chap: Bool?
    /// The mark's deadline; nil when it has none, or from a hook that predates deadlines.
    public var due: Date?
    /// Whether the notice says anything about the deadline: one from a hook that predates them doesn't.
    public var dueKnown = true
    /// Whose mark it is when it isn't yours: "self", "dialog", "failed", or an expiring step's "step" and "renewed".
    public var auto: String?
    /// The expiring step's label.
    public var step: String?

    public init(ws: String, hostId: String, kind: Kind, at: Date, terminal: String? = nil, level: Priority? = .urgent,
                name: String? = nil, stage: String? = nil, line: String? = nil, mine: Bool? = nil, mineAt: Date? = nil,
                blocked: Bool? = nil, chap: Bool? = nil, due: Date? = nil, auto: String? = nil, step: String? = nil) {
        self.auto = auto
        self.step = step
        self.ws = ws
        self.hostId = hostId
        self.kind = kind
        self.at = at
        self.terminal = terminal
        self.level = level
        self.name = name
        self.stage = stage
        self.line = line
        self.mine = mine
        self.mineAt = mineAt
        self.blocked = blocked
        self.chap = chap
        self.due = due
    }

    enum CodingKeys: String, CodingKey {
        case ws, kind, at, terminal, level, name, stage, line, mine, blocked, chap, due, auto
        case hostId = "host_id"
        case mineAt = "mine_at"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ws = try c.decode(String.self, forKey: .ws)
        hostId = try c.decode(String.self, forKey: .hostId)
        kind = try c.decode(Kind.self, forKey: .kind)
        at = Date(timeIntervalSince1970: try c.decode(Double.self, forKey: .at))
        guard !ws.isEmpty, !hostId.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .ws, in: c, debugDescription: "empty id")
        }
        func text(_ key: CodingKeys) -> String? { (try? c.decodeIfPresent(String.self, forKey: key)).flatMap { $0 } }
        func flag(_ key: CodingKeys) -> Bool? { (try? c.decodeIfPresent(Bool.self, forKey: key)).flatMap { $0 } }
        terminal = text(.terminal)
        level = text(.level).flatMap(Priority.init(rawValue:))
        name = text(.name)
        stage = text(.stage)?.lowercased()
        line = text(.line)
        mine = flag(.mine)
        mineAt = (try? c.decodeIfPresent(Double.self, forKey: .mineAt)).flatMap { $0 }.map(Date.init(timeIntervalSince1970:))
        blocked = flag(.blocked)
        chap = flag(.chap)
        due = MarkDue.by(in: c, .due)
        dueKnown = c.contains(.due)
        auto = text(.auto)
        step = MarkDue.step(in: c, .due, auto: auto)
    }
}

/// A mark's `due` as the hook writes it: {"by": <Unix seconds>, "cost": "<words>"} or null.
private nonisolated struct MarkDue: Decodable {
    var by: Double
    var cost: String?

    /// What an expiring step asks of you, which is its `cost`; nil for any other mark.
    static func step<Key>(in c: KeyedDecodingContainer<Key>, _ key: Key, auto: String?) -> String? {
        guard auto.flatMap(UrgentBoard.Wait.Step.init(rawValue:)) != nil else { return nil }
        return (try? c.decodeIfPresent(MarkDue.self, forKey: key)).flatMap { $0 }?.cost
    }

    static func by<Key>(in c: KeyedDecodingContainer<Key>, _ key: Key) -> Date? {
        (try? c.decodeIfPresent(MarkDue.self, forKey: key)).flatMap { $0 }.map { Date(timeIntervalSince1970: $0.by) }
    }
}

/// Decodes anything, to step past an element that didn't decode.
private nonisolated struct Skip: Decodable {
    init(from decoder: any Decoder) throws {}
}

/// `session-stage.py facts` on one Mac: the hook's facts for each marked workspace (and each id asked for), read from
/// its state files. Every time is that Mac's clock; `at` was taken before any file was read.
nonisolated public struct HookFacts: Decodable, Sendable, Equatable {
    public struct Row: Decodable, Sendable, Equatable {
        public var ws: String
        /// The hook's cached mark.
        public var priority: Priority?
        /// The newest stop, failed turn or submit the hook applied.
        public var saidAt: Date?
        /// stop, failed or submit; nil otherwise.
        public var kind: Notice.Kind?
        /// The stage word the hook filed it under, lowercased.
        public var stage: String?
        public var line: String?
        /// `<ws>.mine`'s time: your last own prompt.
        public var mine: Date?
        /// Whether a dialog is open; nil when the marker couldn't be read.
        public var blocked: Bool?
        public var name: String?
        /// The workspace's prepared action as the hook keeps it, which only the prepared actions' own code reads.
        var record: [String: JSONValue]?
        /// The row had an `act` field, null or not: a hook that predates prepared actions sends none, and its read
        /// ends no record (`HookFacts.knowsActs`).
        public var actKnown: Bool
        /// The mark's deadline, as a notice carries it.
        public var due: Date?
        /// Whether the row says anything about it, as `Notice.dueKnown`.
        public var dueKnown = true
        /// Whose mark it is, and the expiring step's label, as `Notice.auto` and `Notice.step`.
        public var auto: String?
        public var step: String?

        public init(ws: String, priority: Priority? = .urgent, saidAt: Date? = nil, kind: Notice.Kind? = nil,
                    stage: String? = nil, line: String? = nil, mine: Date? = nil, blocked: Bool? = false, name: String? = nil,
                    actKnown: Bool = true, due: Date? = nil, auto: String? = nil, step: String? = nil) {
            self.auto = auto
            self.step = step
            self.due = due
            self.actKnown = actKnown
            self.ws = ws
            self.priority = priority
            self.saidAt = saidAt
            self.kind = kind
            self.stage = stage
            self.line = line
            self.mine = mine
            self.blocked = blocked
            self.name = name
        }

        enum CodingKeys: String, CodingKey {
            case ws, priority, kind, stage, line, mine, blocked, name, act, due, auto
            case saidAt = "said_at"
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            ws = try c.decode(String.self, forKey: .ws)
            guard !ws.isEmpty else { throw DecodingError.dataCorruptedError(forKey: .ws, in: c, debugDescription: "empty id") }
            func text(_ key: CodingKeys) -> String? { (try? c.decodeIfPresent(String.self, forKey: key)).flatMap { $0 } }
            func time(_ key: CodingKeys) -> Date? {
                (try? c.decodeIfPresent(Double.self, forKey: key)).flatMap { $0 }.map(Date.init(timeIntervalSince1970:))
            }
            priority = text(.priority).flatMap(Priority.init(rawValue:))
            saidAt = time(.saidAt)
            kind = text(.kind).flatMap(Notice.Kind.init(rawValue:)).flatMap { [.stop, .failed, .submit].contains($0) ? $0 : nil }
            stage = text(.stage)?.lowercased()
            line = text(.line)
            mine = time(.mine)
            blocked = (try? c.decodeIfPresent(Bool.self, forKey: .blocked)).flatMap { $0 }
            name = text(.name)
            actKnown = c.contains(.act)
            record = (try? c.decodeIfPresent([String: JSONValue].self, forKey: .act)).flatMap { $0 }
            due = MarkDue.by(in: c, .due)
            dueKnown = c.contains(.due)
            auto = text(.auto)
            step = MarkDue.step(in: c, .due, auto: auto)
        }
    }

    public var at: Date
    public var rows: [Row]

    /// The hook says it lists every workspace with a prepared action (`"acts": true`), or nil from a hook too old to.
    public var acts: Bool?

    /// Every workspace with a prepared action is in the read, so one it leaves out has none: the hook says so, or
    /// every row carries the field. An empty read from a hook that doesn't say knows nothing.
    public var knowsActs: Bool { acts ?? (!rows.isEmpty && rows.allSatisfy(\.actKnown)) }

    public init(at: Date, rows: [Row], acts: Bool? = nil) {
        self.at = at
        self.rows = rows
        self.acts = acts
    }

    enum CodingKeys: String, CodingKey { case at, rows, acts }

    /// Rows decode one by one: a bad row drops alone.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        at = Date(timeIntervalSince1970: try c.decode(Double.self, forKey: .at))
        var list = try c.nestedUnkeyedContainer(forKey: .rows)
        var rows: [Row] = []
        while !list.isAtEnd {
            if let row = try? list.decode(Row.self) { rows.append(row) } else { _ = try list.decode(Skip.self) }
        }
        self.rows = rows
        acts = (try? c.decodeIfPresent(Bool.self, forKey: .acts)).flatMap { $0 }
    }
}

/// Which marked workspaces wait on the user, since when and on what. Per workspace it keeps the hook's own facts, each
/// with the time its Mac's clock gave it: your last prompt, the Inbox's last answer, a short history of the turn's
/// stops, wakes and filed stages, and the dialog's newest open and close.
/// Notices and the 60 s facts read feed the same facts, and the wait is replayed from them in their own time
/// order, so a late, repeated or stale one never moves a newer one back and any arrival order gives the same wait. The
/// launcher's `ws list` gives only what you set by hand: the mark, Later, whether the workspace still exists, and the
/// display name. Saved whole (`UrgentIntake`).
///
/// The Inbox has the same rule: a wait runs from one end to the next. Your own prompt, your dialog closing,
/// the Inbox's answer and a stage that doesn't wait end it, and a new one needs a stop said after that end or a dialog
/// opened after it.
nonisolated public struct UrgentBoard: Sendable {
    public struct Key: Hashable, Sendable, Comparable, Codable {
        public var host: String
        public var ws: String
        public init(host: String, ws: String) {
            self.host = host
            self.ws = ws
        }
        public static func < (a: Key, b: Key) -> Bool { (a.host, a.ws) < (b.host, b.ws) }
    }

    /// An open wait. Its id for "once per wait" is (key, since).
    public struct Wait: Equatable, Sendable {
        public var key: Key
        public var level: Priority
        /// When it started waiting, from the hook's own stamps: the asking stop, else the dialog.
        public var since: Date
        public var ask: String
        /// The name without the mark and stage icon.
        public var name: String
        public var terminal: String?
        /// When the mark's deadline falls.
        public var due: Date?
        /// The session is Done, with no dialog open.
        public var done: Bool
        /// It waits because its turn stopped on an error, so `ask` is that and not a question.
        public var failed: Bool
        /// The mark is an expiring step's: `due` is when the step runs out, and the mark ends then.
        public var step: Step?

        /// An expiring step, and whether a session only set it up again after it ran out. That one shows its mark and gets no
        /// card.
        public enum Step: String, Sendable { case step, renewed }

        public init(key: Key, level: Priority, since: Date, ask: String, name: String, terminal: String? = nil, due: Date? = nil,
                    done: Bool = false, failed: Bool = false, step: Step? = nil) {
            self.step = step
            self.key = key
            self.level = level
            self.since = since
            self.ask = ask
            self.name = name
            self.terminal = terminal
            self.due = due
            self.done = done
            self.failed = failed
        }
    }

    /// Two stamps of one event read two ways (a notice's `at` and a file's mtime) differ by less than this.
    public static let sameStamp: TimeInterval = 0.5
    /// How long a list showing Later after your prompt reached this Mac still counts that prompt: the hook renames 5 s
    /// or more after an event, and a rename can be slow.
    public static let laterLead: TimeInterval = 90
    /// Stage words a stop files under that don't wait on you. Peek counts down like Running (the hook's `RUNS`). Any
    /// other word waits, unknown ones too.
    static let busy: Set<String> = ["running", "scheduled", "standby", "peek", "later", "parked"]
    /// The turn's steps kept since your last prompt or the Inbox's answer: a few minutes of a background run's stops.
    static let stepLimit = 32
    /// The hook cuts a stop's line to this many code points (`ASK_MAX` in session-stage.py).
    static let askMax = 140
    /// What a dialog asks, cut this short after "Approve <tool>: " (the hook's `DIALOG_MAX`).
    static let dialogMax = 80

    /// One fact of the turn since your last prompt or the Inbox's answer.
    struct Step: Codable, Equatable {
        enum Kind: String, Codable { case ask, woke, filed }
        var kind: Kind
        var at: Date
        /// ask: the stage word the notice filed it under, nil from a facts row (its `filed` step says it) or when a
        /// dialog was open, whose Quick says nothing about the turn. filed: the hook's word on the event of this stamp.
        var stage: String?
        /// ask: the question.
        var line: String?
        /// ask: the turn failed. Nil for a stop, and in an older board.
        var failed: Bool?
        /// filed: the facts read that said it; a newer read's word wins.
        var read: Date?

        /// Among steps of one stamp: a wake first, the hook's filed word last.
        var rank: Int {
            switch kind {
            case .woke: 0
            case .ask: 1
            case .filed: 2
            }
        }
    }

    /// The dialog: its newest open and close as events (the blocked and resume notices) and as observations (any other
    /// notice's `blocked`, a facts row's marker). It is open while an open is newer than every close.
    struct Dialog: Codable, Equatable {
        /// The newest blocked notice and its ask.
        var opened: Date?
        var line: String?
        /// The newest resume.
        var closed: Date?
        /// The newest notice or facts read that found it open, or closed.
        var seenOpen: Date?
        var seenClosed: Date?
        /// The earliest one that found it open after the close it then knew: a dialog open through many reads is seen
        /// open since its first.
        var seenOpenFirst: Date?

        var lastClose: Date { max(closed ?? .distantPast, seenClosed ?? .distantPast) }
        var isOpen: Bool { max(opened ?? .distantPast, seenOpen ?? .distantPast) > lastClose }
        /// When the open dialog began: the earliest sign of it after the last close. A close learned late between two
        /// open observations leaves the newer one.
        var since: Date? {
            guard isOpen else { return nil }
            let seen = seenOpenFirst.flatMap { $0 > lastClose ? $0 : nil } ?? seenOpen
            return [opened, seen].compactMap { $0 }.filter { $0 > lastClose }.min()
        }

        mutating func see(open at: Date) {
            if at > lastClose, seenOpenFirst.map({ $0 <= lastClose || at < $0 }) ?? true { seenOpenFirst = at }
            seenOpen = max(seenOpen ?? at, at)
        }
        /// The newest blocked notice's ask, while that dialog is the open one.
        var ask: String? { (opened ?? .distantPast) > lastClose ? line : nil }
    }

    struct Listed: Codable, Equatable {
        var name: String
        var level: Priority?
        var later: Bool
        /// When the list's read started, this Mac's clock.
        var started: Date
        /// The start of the first list in this run of lists that showed Later.
        var parkedSince: Date?
    }

    struct Open: Codable, Equatable {
        var since: Date
        /// This Mac's clock.
        var opened: Date
        /// A list of its Mac that started after it opened showed it marked.
        var confirmed: Bool
    }

    /// The turn as its steps replay: its stage word, when its current asking run began (nil when it doesn't ask), and
    /// its newest stop.
    struct Turn: Codable, Equatable {
        var stage = "running"
        var since: Date?
        var asked: Step?
        /// A wake came while it waited, and no stop since.
        var woken: Bool?

        /// Plays `steps` on from this state. A stop whose word waits starts an asking run, or goes on with one; a wake
        /// ends a Done (it alerts again at its next stop) but leaves a Quick, Grill or Review waiting on the question it
        /// asked, until a stop after the wake asks something else (or a recovered API error's new question
        /// would keep a wait whose card you've already seen twice); the hook's filed word is its last word on its stamp.
        func replay(_ steps: some Sequence<Step>) -> Turn {
            var t = self
            for step in steps {
                switch step.kind {
                case .ask:
                    if let word = step.stage { t.stage = word }
                    let new = t.woken == true && Self.differ(t.asked?.line, step.line)
                    t.asked = step
                    t.woken = nil
                    if UrgentBoard.busy.contains(t.stage) {
                        t.since = nil
                    } else if t.since == nil || new {
                        t.since = step.at
                    }
                case .woke:
                    if t.stage == "done" {
                        t.stage = "running"
                        t.since = nil
                    } else if t.since != nil {
                        t.woken = true
                    }
                case .filed:
                    t.stage = step.stage ?? t.stage
                    if UrgentBoard.busy.contains(t.stage) {
                        t.since = nil
                    } else if t.since == nil, t.asked != nil {
                        t.since = step.at
                    }
                }
            }
            return t
        }

        /// Two stops' lines ask different things: both known, not equal, and the shorter not the other cut at the
        /// hook's `askMax` (a facts row's line is).
        static func differ(_ a: String?, _ b: String?) -> Bool {
            guard let a, let b, !a.isEmpty, !b.isEmpty, a != b else { return false }
            let (short, long) = a.unicodeScalars.count <= b.unicodeScalars.count ? (a, b) : (b, a)
            return !(short.unicodeScalars.count >= UrgentBoard.askMax && long.hasPrefix(short))
        }
    }

    /// The steps trimmed off the front of a long turn (`stepLimit`), from the first to the last one's stamp, kept as
    /// their replay so the current run keeps its start.
    struct Fold: Codable, Equatable {
        var turn: Turn
        var from: Date
        var to: Date
    }

    struct Entry: Codable, Equatable {
        // The hook's facts, on the workspace's Mac's clock.
        var mine: Date?
        /// The Inbox's newest answer.
        var answered: Date?
        /// The turn's stops, wakes and filed words since `mine` or `answered`, in time order, after `fold`.
        var steps: [Step] = []
        var fold: Fold?
        var dialog = Dialog()
        // This Mac's clock.
        /// When the board learned the current `mine`.
        var mineSeen: Date?
        var listed: Listed?
        /// Lists of its Mac in a row without it, or with it unmarked.
        var absent = 0
        /// The newest notice's terminal, and that notice's `at`: a late notice from a replaced terminal doesn't move it.
        var terminal: String?
        var terminalAt: Date?
        /// The mark's deadline and whose mark it is, and the stamp of the newest notice or facts read, which says both.
        var due: Date?
        var auto: String?
        var step: String?
        var dueAt: Date?
        var wait: Open?
        /// The `since` whose alert was shown or seen.
        var notified: Date?
        /// When it was, this Mac's clock. Nil for one from an older board, which gets no second.
        var notifiedAt: Date?
        /// When that wait's second one was shown or seen, this Mac's clock.
        var again: Date?

        /// Your prompt (counted `sameStamp` before its stamp, so a stop of the same moment comes after it) or
        /// the Inbox's answer: the turn runs, and every step before it is answered.
        var ran: Date {
            max(mine.map { $0.addingTimeInterval(-UrgentBoard.sameStamp) } ?? .distantPast, answered ?? .distantPast)
        }

        /// The steps since `ran` replayed in their own order, on from the fold's.
        var turn: Turn { (fold?.turn ?? Turn()).replay(steps.lazy.filter { $0.at >= ran }) }

        mutating func learn(mine new: Date?, now: Date) {
            guard let new, new > (mine ?? .distantPast) else { return }
            mine = new
            mineSeen = now
            prune()
        }

        mutating func learn(due new: Date?, auto whose: String?, step label: String?, at: Date) {
            guard at >= (dueAt ?? .distantPast) else { return }
            due = new
            auto = whose
            step = label
            dueAt = at
        }

        mutating func learn(answered new: Date) {
            guard new > (answered ?? .distantPast) else { return }
            answered = new
            prune()
        }

        /// Adds a step, or merges it into the one of its kind and stamp: an ask keeps the longer line (a row's is cut)
        /// and the notice's stage word; a filed word goes to the newer read.
        mutating func add(_ step: Step) {
            guard step.at >= ran, step.at >= (fold?.to ?? .distantPast) else { return }
            if let i = steps.firstIndex(where: { $0.kind == step.kind && $0.at == step.at }) {
                var old = steps[i]
                switch step.kind {
                case .ask:
                    if (step.line ?? "").count > (old.line ?? "").count { old.line = step.line }
                    old.stage = old.stage ?? step.stage
                    old.failed = old.failed ?? step.failed
                case .filed:
                    if (step.read ?? .distantPast) > (old.read ?? .distantPast), step.stage != old.stage { old = step }
                case .woke:
                    break
                }
                steps[i] = old
            } else {
                steps.append(step)
                steps.sort { ($0.at, $0.rank) < ($1.at, $1.rank) }
            }
            prune()
        }

        /// Drops what your prompt or the Inbox's answer answered (the whole fold when it began before them), and folds
        /// the oldest steps past `stepLimit` into `fold`.
        private mutating func prune() {
            let ran = ran
            steps.removeAll { $0.at < ran }
            if let f = fold, f.from < ran { fold = nil }
            guard steps.count > UrgentBoard.stepLimit else { return }
            let cut = steps.prefix(steps.count - UrgentBoard.stepLimit)
            fold = Fold(turn: (fold?.turn ?? Turn()).replay(cut), from: fold?.from ?? cut.first!.at, to: cut.last!.at)
            steps.removeFirst(cut.count)
        }
    }

    private(set) var entries: [Key: Entry] = [:]
    /// The Macs with at least one successful list since launch. Not saved.
    public private(set) var listedHosts: Set<String> = []
    /// The workspaces the newest list of their Mac in this run showed marked: only these are owed an alert.
    /// Not saved.
    private(set) var shown: Set<Key> = []
    /// Each Mac's newest successful list's start, this Mac's clock.
    public private(set) var listedAt: [String: Date] = [:]
    /// Each Mac's newest successful facts read's start, this Mac's clock.
    public private(set) var factsAt: [String: Date] = [:]

    public init() {}

    /// Every open wait, the longest first, leaving out one of a Mac not listed in this run unless a list of its Mac
    /// confirmed it (before a restart, too).
    public var waits: [Wait] {
        entries.compactMap { key, e -> Wait? in
            guard let open = e.wait, open.confirmed || listedHosts.contains(key.host) else { return nil }
            return Self.wait(key, e)
        }.sorted { ($0.since, $0.key) < ($1.since, $1.key) }
    }

    /// When the next step runs out, which changes the status file with no read or notice.
    public func nextExpiry(after now: Date) -> Date? { waits.filter { $0.step != nil }.compactMap(\.due).filter { $0 > now }.min() }

    /// The workspace's open wait, confirmed or not.
    public func wait(_ key: Key) -> Wait? { entries[key].flatMap { Self.wait(key, $0) } }

    static func wait(_ key: Key, _ e: Entry) -> Wait? {
        guard let open = e.wait, let listed = e.listed, let level = listed.level else { return nil }
        let turn = e.turn
        let line = e.dialog.isOpen ? (e.dialog.ask ?? "Approval needed") : turn.asked?.line
        let ask = line.flatMap { $0.isEmpty ? nil : $0 } ?? turn.stage.capitalized
        let step = level == .urgent ? e.auto.flatMap(Wait.Step.init(rawValue:)) : nil
        // The step's own words say what you do. The turn's last line may be about anything else it said.
        return Wait(key: key, level: level, since: open.since, ask: step == nil ? ask : e.step ?? ask, name: listed.name, terminal: e.terminal,
                    due: e.due, done: turn.stage == "done" && !e.dialog.isOpen,
                    failed: turn.asked?.failed == true && !e.dialog.isOpen, step: step)
    }

    /// What a notice did, so the launcher can read the names again: it opened a wait, or the launcher's name for the
    /// workspace has another mark than the hook's (a mark set a moment ago, before the last list), or none yet.
    public struct Applied: Equatable, Sendable {
        public var opened: Bool
        public var levelDiffers: Bool
    }

    /// Adds a notice that reached this Mac at `now` (its own `at` when nil). One already applied changes nothing.
    @discardableResult
    public mutating func apply(_ notice: Notice, now: Date? = nil) -> Applied {
        let key = Key(host: notice.hostId, ws: notice.ws)
        let now = now ?? notice.at
        var e = entries[key] ?? Entry()
        let before = e.wait?.since
        let at = notice.at
        e.learn(mine: notice.mineAt ?? (notice.kind == .submit && notice.mine == true ? at : nil), now: now)
        if notice.dueKnown { e.learn(due: notice.due, auto: notice.auto, step: notice.step, at: at) }

        // The dialog: its own notices are events, any other notice's `blocked` an observation.
        switch notice.kind {
        case .blocked:
            if at > (e.dialog.opened ?? .distantPast) {
                e.dialog.opened = at
                e.dialog.line = notice.line
            } else if at == e.dialog.opened, e.dialog.line == nil {
                e.dialog.line = notice.line
            }
        case .resume:
            e.dialog.closed = max(e.dialog.closed ?? at, at)
        default:
            // A v1 prompt of yours closed it.
            switch notice.blocked ?? (notice.kind == .submit && notice.mine == true ? false : nil) {
            case true?: e.dialog.see(open: at)
            case false?: e.dialog.seenClosed = max(e.dialog.seenClosed ?? at, at)
            case nil: break
            }
        }

        // The turn.
        switch notice.kind {
        case .stop, .failed:
            // Behind an open dialog the hook's word is the dialog's Quick, not the turn's.
            e.add(Step(kind: .ask, at: at, stage: notice.blocked == true ? nil : (notice.stage ?? "quick"), line: notice.line,
                       failed: notice.kind == .failed ? true : nil))
        case .submit where notice.mine == true:
            break  // `mine` above.
        case .submit where notice.chap == true:
            e.learn(answered: at)
        case .submit:
            e.add(Step(kind: .woke, at: at))
        case .blocked, .resume:
            break
        }
        if let terminal = notice.terminal, !terminal.isEmpty, at >= (e.terminalAt ?? .distantPast) {
            e.terminal = terminal
            e.terminalAt = at
        }
        resolve(&e, now: now)
        entries[key] = e
        let named = e.listed?.level
        return Applied(opened: e.wait != nil && e.wait?.since != before, levelDiffers: named != notice.level)
    }

    /// One Mac's read: its facts first, then its list, both from the read's start on this Mac's clock, so a wait the
    /// read finds opens at `started` and the same list confirms it. Either may be nil (failed, or a list dropped for a
    /// local edit).
    public mutating func apply(host: String, list: [Workspace]?, facts: HookFacts?, started: Date) {
        if let facts { apply(facts: facts, host: host, now: started) }
        if let list { apply(list: list, host: host, started: started) }
    }

    /// One `session-stage.py facts` read of a Mac, started at `now`.
    public mutating func apply(facts: HookFacts, host: String, now: Date) {
        factsAt[host] = max(factsAt[host] ?? now, now)
        for row in facts.rows {
            let key = Key(host: host, ws: row.ws)
            guard entries[key] != nil || row.priority != nil else { continue }
            var e = entries[key] ?? Entry()
            e.learn(mine: row.mine, now: now)
            // The step's over and its 🚨 with it. Until a list says so too, the old name's 🚨 would read as a mark of yours.
            // A list read since these facts knows better: a 🚨 in it may be one you just set.
            if Wait.Step(rawValue: e.auto ?? "") != nil, row.auto == nil, row.priority == nil, facts.at >= (e.dueAt ?? .distantPast),
               now >= (e.listed?.started ?? .distantPast) {
                e.listed?.level = nil
                shown.remove(key)
            }
            if row.dueKnown { e.learn(due: row.due, auto: row.auto, step: row.step, at: facts.at) }
            switch row.blocked {
            case true?: e.dialog.see(open: facts.at)
            case false?: e.dialog.seenClosed = max(e.dialog.seenClosed ?? facts.at, facts.at)
            case nil: break
            }
            if let said = row.saidAt {
                if row.kind == .stop || row.kind == .failed {
                    e.add(Step(kind: .ask, at: said, line: row.line, failed: row.kind == .failed ? true : nil))
                }
                // A row with a dialog open says Quick for the dialog, so it says nothing about the turn.
                if row.blocked == false, let stage = row.stage { e.add(Step(kind: .filed, at: said, stage: stage, read: facts.at)) }
            }
            resolve(&e, now: now)
            entries[key] = e
        }
    }

    /// One successful `ws list` of a Mac, whose read started at `started` on this Mac's clock. A Mac whose read failed
    /// sends nothing and keeps its rows. The list writes no turn or dialog fact.
    public mutating func apply(list: [Workspace], host: String, started: Date) {
        listedHosts.insert(host)
        listedAt[host] = max(listedAt[host] ?? started, started)
        var seen = Set<String>()
        for ws in list where !ws.archived {
            let key = Key(host: host, ws: ws.id)
            let (level, _) = Priority.of(name: ws.name)
            guard level != nil || entries[key] != nil else { continue }
            seen.insert(ws.id)
            var e = entries[key] ?? Entry()
            if let old = e.listed, old.started > started { continue }
            let later = Stage.of(tags: ws.tags, name: ws.name) == .later
            let parkedSince = later ? (e.listed?.later == true ? (e.listed?.parkedSince ?? e.listed?.started) : started) : nil
            e.listed = Listed(name: Self.display(ws.name), level: level, later: later, started: started, parkedSince: parkedSince)
            e.absent = level == nil ? e.absent + 1 : 0
            if level == nil { shown.remove(key) } else { shown.insert(key) }
            if e.absent >= 2 {
                entries[key] = nil
                continue
            }
            resolve(&e, now: started)
            if level != nil, var open = e.wait, open.opened <= started {
                open.confirmed = true
                e.wait = open
            }
            entries[key] = e
        }
        for key in entries.keys where key.host == host && !seen.contains(key.ws) {
            shown.remove(key)
            entries[key]!.absent += 1
            if entries[key]!.absent >= 2 { entries[key] = nil }
        }
    }

    /// Later in the list means no wait, at once. Only your prompt takes a workspace out of Later: one the board learned
    /// after the parked run of lists began counts until a list `laterLead` later, which has had time to show the move.
    static func parked(_ e: Entry) -> Bool {
        guard let listed = e.listed, listed.later else { return false }
        if let mine = e.mineSeen, mine > (listed.parkedSince ?? listed.started),
           listed.started.timeIntervalSince(mine) < laterLead { return false }
        return true
    }

    /// The only writer of `wait`. The facts replay to when the current wait began: the turn's asking run, or the open
    /// dialog, whichever is older. An open wait that began then or later goes on (moving earlier when a late fact shows
    /// it began earlier: still the one you were told about). One that began earlier ended at a prompt, answer, close or
    /// stage between, so the current start is a new wait, owed its own alert.
    private func resolve(_ e: inout Entry, now: Date) {
        let start = min(e.turn.since ?? .distantFuture, e.dialog.since ?? .distantFuture)
        guard e.listed?.level != nil, !Self.parked(e), start != .distantFuture else {
            e.wait = nil
            return
        }
        if var open = e.wait, start <= open.since {
            if start < open.since {
                if e.notified == open.since { e.notified = start }
                open.since = start
                e.wait = open
            }
        } else {
            e.wait = Open(since: start, opened: now, confirmed: false)
        }
    }

    /// Whether the open wait of `key` (the one from `since`, when given) still owes its alert: open,
    /// confirmed by a list of its Mac, shown marked by that Mac's newest list in this run (a saved confirmation predates
    /// a park, unmark, archive or delete made while the launcher was down), High, and not sent or seen for this wait.
    public func owesNotification(_ key: Key, since: Date? = nil) -> Bool {
        guard let e = entries[key], let open = e.wait, open.confirmed, shown.contains(key),
              e.listed?.level == .high else { return false }
        if let since, open.since != since { return false }
        return e.notified != open.since
    }

    /// Whether the open wait from `since` owes its second alert: `after` its first was shown or seen, once.
    /// `read` is when the full read of its Mac that just arrived began, nil when none did: only such a read, begun since
    /// that time came, says it still waits. One read earlier may miss an answer you gave since, on another Mac while this
    /// one slept or while reads failed.
    public func owesAgain(_ key: Key, since: Date, after: TimeInterval, read: Date?) -> Bool {
        guard let e = entries[key], let open = e.wait, open.confirmed, shown.contains(key), e.listed?.level == .high,
              open.since == since, e.notified == since, e.again == nil, let first = e.notifiedAt, let read else { return false }
        return read >= first.addingTimeInterval(after)
    }

    /// The alert for the wait from `since` was drawn at `at`, or you were in the workspace. Only that wait takes it, also when a
    /// late notice has moved its start earlier: one that has ended writes nothing.
    public mutating func notified(_ key: Key, since: Date, at: Date) {
        guard let open = entries[key]?.wait, open.since <= since else { return }
        entries[key]!.notified = open.since
        entries[key]!.notifiedAt = at
        entries[key]!.again = nil
    }

    /// The same for its second one.
    public mutating func notifiedAgain(_ key: Key, since: Date, at: Date) {
        guard let e = entries[key], let open = e.wait, open.since <= since, e.notified == open.since else { return }
        entries[key]!.again = at
    }

    /// An alert of the wait from `since` lost its place before its time was up: it's owed again, as its first or its second.
    public mutating func recalled(_ key: Key, since: Date, again: Bool) {
        guard let e = entries[key], let open = e.wait, open.since <= since, e.notified == open.since else { return }
        if again {
            entries[key]!.again = nil
        } else {
            entries[key]!.notified = nil
            entries[key]!.notifiedAt = nil
        }
    }

    /// The name without the priority mark and the stage icon, as the queue's row shows it.
    public static func display(_ name: String) -> String {
        let rest = Priority.of(name: name).rest
        for icon in Stage.icons.keys where rest.hasPrefix(icon + " ") {
            return String(rest.dropFirst(icon.count)).trimmingCharacters(in: .whitespaces)
        }
        return rest
    }

    /// `status.json`: `{v: 2, at, hosts: [{host_id, read_at}], urgent:
    /// [{ws, host_id, name, since}], high: […]}`, times as Unix seconds, the longest wait first. `hosts` has every Mac
    /// in hosts.json; `read_at` is the older of its newest successful list and facts read, null until both have
    /// succeeded. A step that ran out by `now` has no row, also while its Mac can't say so. `done` is there, and true, only on a session that is Done. A Mac that can't be read keeps its rows, and its `read_at` stops.
    public func status(at: Date, hosts: [String], now: Date = .distantPast) -> Data {
        func rows(_ level: Priority) -> [[String: Any]] {
            waits.filter { $0.level == level && !($0.step != nil && $0.due.map { $0 <= now } == true) }.map {
                var row: [String: Any] = ["ws": $0.key.ws, "host_id": $0.key.host, "name": $0.name,
                                          "since": $0.since.timeIntervalSince1970]
                if $0.done { row["done"] = true }
                return row
            }
        }
        let macs: [[String: Any]] = hosts.map { host in
            let read = listedAt[host].flatMap { list in factsAt[host].map { min(list, $0) } }
            return ["host_id": host, "read_at": read.map { $0.timeIntervalSince1970 as Any } ?? NSNull()]
        }
        let object: [String: Any] = ["v": 2, "at": at.timeIntervalSince1970, "hosts": macs, "urgent": rows(.urgent),
                                     "high": rows(.high)]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }
}

/// `board.json`: `{"v": 2, "entries": [{"key", "entry"}], "listedAt", "factsAt"}`. Entries decode one by one, so a
/// bad one drops alone; a top level of another shape throws.
extension UrgentBoard: Codable {
    private struct Saved: Codable {
        var key: Key
        var entry: Entry
    }

    enum CodingKeys: String, CodingKey { case v, entries, listedAt, factsAt }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard try c.decode(Int.self, forKey: .v) == 2 else {
            throw DecodingError.dataCorruptedError(forKey: .v, in: c, debugDescription: "not board v2")
        }
        var list = try c.nestedUnkeyedContainer(forKey: .entries)
        while !list.isAtEnd {
            if let saved = try? list.decode(Saved.self) { entries[saved.key] = saved.entry } else { _ = try list.decode(Skip.self) }
        }
        listedAt = (try? c.decodeIfPresent([String: Date].self, forKey: .listedAt)).flatMap { $0 } ?? [:]
        factsAt = (try? c.decodeIfPresent([String: Date].self, forKey: .factsAt)).flatMap { $0 } ?? [:]
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(2, forKey: .v)
        try c.encode(entries.sorted { $0.key < $1.key }.map { Saved(key: $0.key, entry: $0.value) }, forKey: .entries)
        try c.encode(listedAt, forKey: .listedAt)
        try c.encode(factsAt, forKey: .factsAt)
    }
}

/// The daily Mac's inbox: `~/.local/state/pinned-priority/inbox/`, one file per notice. Dotfiles are writes in
/// progress. Read off the main thread, a batch at a time; a file goes only once the board that holds it is saved.
nonisolated public struct UrgentInbox: Sendable {
    public static let folder = ".local/state/pinned-priority"
    /// Files read per pass.
    public static let batch = 500
    public var dir: URL
    /// Files read per pass; tests lower it.
    public var limit = UrgentInbox.batch
    /// Deletes one file. Tests swap it.
    public var removeFile: @Sendable (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }
    /// Runs before each pass reads the folder. Tests hold a drain here.
    public var beforeRead: (@Sendable () async -> Void)?

    public init(dir: URL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(UrgentInbox.folder + "/inbox")) {
        self.dir = dir
    }

    public struct Item: Sendable {
        public var file: String
        public var notice: Notice
    }

    public struct Batch: Sendable {
        public var items: [Item] = []
        /// Files that read but aren't notices: delete them.
        public var invalid: [String] = []
        /// Files that couldn't be read: leave them for the next drain.
        public var unreadable: [String] = []
        /// More files wait after this batch.
        public var more = false
    }

    /// Creates the folder, owner-only, as the hook does.
    public func prepare() {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    }

    /// Lists the folder once and reads up to `limit` finished files, deleting none. Names sort only so a run is
    /// repeatable: the board gives the same result in any order.
    public func read(limit: Int? = nil, skipping: Set<String> = []) -> Batch {
        let limit = limit ?? self.limit
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { !$0.hasPrefix(".") && !skipping.contains($0) }.sorted()
        var batch = Batch(more: names.count > limit)
        for name in names.prefix(limit) {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(name)) else {
                batch.unreadable.append(name)
                continue
            }
            if let notice = try? JSONDecoder().decode(Notice.self, from: data) {
                batch.items.append(Item(file: name, notice: notice))
            } else {
                batch.invalid.append(name)
            }
        }
        return batch
    }

    /// Deletes the files, returning the names it couldn't.
    public func remove(_ files: [String]) -> [String] {
        files.filter { name in
            do {
                try removeFile(dir.appendingPathComponent(name))
                return false
            } catch {
                return FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path)
            }
        }
    }
}

/// The launcher's side of pinned priority on the daily Mac: the board, the inbox, which important (⭐) waits owe an alert,
/// and the status file. The app feeds it inbox events and each Mac's read (its `ws list` and the hook's facts). It saves the board
/// (`board.json`) whenever it changes and writes `status.json` whenever that changes and at each reconcile, so Fleet
/// can tell a stopped launcher by the file's age.
public final class UrgentIntake {
    public private(set) var board: UrgentBoard
    public let inbox: UrgentInbox
    public let state: URL
    /// hosts.json's Macs, for the status file.
    private let macs: [Mac]
    private let now: () -> Date
    /// The `portable.` dials, asked for each time they're needed.
    public var dials: () -> ReachDials = { ReachDials() }
    /// Queues a wait's alert, and takes one back (ToastQueue). It counts as told once `drew` says so.
    public var post: (ToastItem) -> Void = { _ in }
    public var takeDown: (String) -> Void = { _ in }
    /// Asked for a fresh read after a notice that opened a wait or carries another mark than the last list, and when you're
    /// back.
    public var wantsList: () -> Void = {}
    /// You sent a prompt in this workspace, at this time on its Mac's clock: from its notice, or from the minute's `facts`
    /// read, since a workspace with no mark sends no notice. It can come late, and more than once.
    public var replied: (UrgentBoard.Key, Date) -> Void = { _, _ in }
    /// For the app's log.
    public var report: (String) -> Void = { _ in }
    /// Every open wait, the longest first, each time the intake settles: when a drain empties the inbox, after a
    /// Mac's read outside a drain, and at each reconcile. The urgent card's feed.
    public var waitsChanged: ([UrgentBoard.Wait]) -> Void = { _ in }
    /// What you were told and how each wait ended, for the response log.
    private let deliveries: Deliveries
    private var lastStatus: Data?
    private var lastBoard: Data?
    private var draining: Task<Void, Never>?
    private var drainAgain = false
    /// Settles again when the next step runs out.
    private var expiry: Task<Void, Never>?
    private var forceStatus = false
    /// The alerts queued and not yet drawn, and the drawn ones whose wait is still open, by `ToastItem.id`. Memory only:
    /// after a restart the board says what's owed.
    private var posted: [String: Posted] = [:]
    /// Each Mac's last full read, list and facts: when it began and when it arrived. Memory only.
    private var fullReads: [String: (began: Date, arrived: Date)] = [:]
    /// When the last read of every Mac began, a Mac that didn't answer included.
    private var allRead = Date.distantPast
    /// When you were last back at this Mac with an alert held for you.
    private var backAt = Date.distantPast
    private var reported: Set<String> = []
    private var problems: [String] = []

    /// A second alert needs a full read of its Mac no older than this.
    public static let readKeeps: TimeInterval = 30

    private struct Posted {
        var item: ToastItem
        var wait: UrgentBoard.Wait
        var again: Bool
        var drawn = false
    }

    public init(macs: [Mac] = [],
                state: URL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(UrgentInbox.folder),
                inbox: UrgentInbox? = nil, now: @escaping () -> Date = Date.init) {
        self.macs = macs
        self.state = state
        self.now = now
        self.inbox = inbox ?? UrgentInbox(dir: state.appendingPathComponent("inbox"))
        deliveries = Deliveries(state: state)
        let file = state.appendingPathComponent("board.json")
        board = UrgentBoard()
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let data = try Data(contentsOf: file)
            board = try JSONDecoder().decode(UrgentBoard.self, from: data)
            lastBoard = data
        } catch {
            // Each wait's id comes again from the hook's facts, so starting empty costs one repeat alert per
            // open important wait, and the status file says which Macs aren't read yet.
            let aside = state.appendingPathComponent("board.json.bad-\(Int(now().timeIntervalSince1970))")
            let moved = (try? FileManager.default.moveItem(at: file, to: aside)) != nil
            problems.append("Couldn't read board.json (\(error.localizedDescription)); "
                            + (moved ? "moved it to \(aside.lastPathComponent)" : "couldn't move it aside") + " and started empty")
        }
    }

    /// Only the daily Mac takes notices (hosts.json's role).
    public static func runs(on hosts: Hosts) -> Bool { hosts.here.role == "daily" }

    /// Applies every notice waiting in the inbox: the watcher's event, a reconcile, and leftovers at launch. Each pass
    /// lists the folder once off the main thread, applies its notices here, saves the board, then deletes their files.
    /// A call while a drain runs has it look once more. Once the inbox is empty it settles.
    @discardableResult
    public func drain() -> Task<Void, Never> {
        if let draining {
            drainAgain = true
            return draining
        }
        let task = Task { await self.drainPasses() }
        draining = task
        return task
    }

    private func drainPasses() async {
        for problem in problems { report(problem) }
        problems = []
        var skip = Set<String>()
        var saved = true
        repeat {
            drainAgain = false
            while true {
                if let hold = inbox.beforeRead { await hold() }
                let inbox = inbox, skipping = skip
                let batch = await Task.detached { inbox.read(skipping: skipping) }.value
                for name in batch.unreadable where reported.insert(name).inserted {
                    report("Couldn't read the notice \(name); it stays for the next drain")
                }
                skip.formUnion(batch.unreadable)
                for name in batch.invalid { report("Dropped a file that isn't a notice: \(name)") }
                var ask = false
                let at = now()
                for item in batch.items {
                    let notice = item.notice
                    let applied = board.apply(notice, now: at)
                    report("Notice \(notice.kind.rawValue)\(notice.stage.map { " " + $0 } ?? "") for \(notice.ws.prefix(8)) on \(notice.hostId.prefix(8))")
                    ask = ask || applied.opened || applied.levelDiffers
                    if notice.kind == .submit, notice.mine == true { replied(.init(host: notice.hostId, ws: notice.ws), notice.at) }
                }
                // Only once the board holding them is on disk: a file deleted first is a notice an install can lose.
                guard batch.items.isEmpty || saveBoard() else {
                    report("Couldn't save the board; the notices stay in the inbox")
                    saved = false
                    break
                }
                let done = batch.items.map(\.file) + batch.invalid
                if !done.isEmpty {
                    let stuck = await Task.detached { inbox.remove(done) }.value
                    for name in stuck where reported.insert(name).inserted {
                        report("Couldn't delete the notice \(name); skipping it until the next drain")
                    }
                    skip.formUnion(stuck)
                }
                if ask { wantsList() }
                if !batch.more { break }
            }
        } while drainAgain && saved
        draining = nil
        if saved { settle() }
    }

    /// One Mac's read: its `ws list` and the hook's facts, either nil when it failed (or the list was dropped for a
    /// local edit), started at `started`. Settles now, or at the end of the drain that's running.
    public func read(_ mac: Mac, list: [Workspace]?, facts: HookFacts?, started: Date) {
        board.apply(host: mac.hostId, list: list, facts: facts, started: started)
        if list != nil, facts != nil { fullReads[mac.hostId] = (started, now()) }
        for row in facts?.rows ?? [] { if let mine = row.mine { replied(.init(host: mac.hostId, ws: row.ws), mine) } }
        if draining == nil { settle() }
    }

    /// The reconcile's end: any notice the watcher missed, then the status file again whether or not anything changed.
    /// `began` is when the last read that tried every Mac began.
    @discardableResult
    public func reconciled(began: Date? = nil) -> Task<Void, Never> {
        forceStatus = true
        if let began { allRead = max(allRead, began) }
        return drain()
    }

    /// The card drew these urgent rows.
    public func carded(_ waits: [UrgentBoard.Wait]) {
        told(waits, channel: "card")
    }

    /// Logs each wait you were told of, unless it ended meanwhile: nothing you did answers that one. A late notice can move
    /// the wait's start earlier: it's the same wait, logged at its start now, at the level you were shown.
    private func told(_ waits: [UrgentBoard.Wait], channel: String) {
        for wait in waits {
            guard let current = board.wait(wait.key), current.since <= wait.since,
                  case .open(_, let dialog) = board.fate(of: wait.key, since: wait.since) else { continue }
            var shown = wait
            shown.since = current.since
            deliveries.sent(shown, channel: channel, dialog: dialog, at: now())
        }
    }

    /// Saves the board, writes the status file when it changed, feeds the card, and queues the alerts owed.
    private func settle() {
        let force = forceStatus, at = now()
        forceStatus = false
        _ = saveBoard()
        let hosts = macs.map(\.hostId)
        // `at` moves every call, so compare without it.
        let body = board.status(at: .distantPast, hosts: hosts, now: at)
        if force || body != lastStatus {
            lastStatus = body
            write(board.status(at: at, hosts: hosts, now: at), to: "status.json")
        }
        deliveries.settle(board, now: now())
        waitsChanged(board.waits)
        offer()
        armExpiry(after: at)
    }

    /// `settled` is when the status file was made, so a step that ran out since still gets its turn.
    private func armExpiry(after settled: Date) {
        expiry?.cancel()
        expiry = board.nextExpiry(after: settled).map { at in
            let left = max(at.timeIntervalSince(now()), 0) + 0.05
            return Task { [weak self] in
                try? await Task.sleep(for: .seconds(left))
                // A drain that's running settles at its end.
                guard !Task.isCancelled, let self, self.draining == nil else { return }
                self.settle()
            }
        }
    }

    /// Writes `board.json` when it changed. False when the write failed.
    private func saveBoard() -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(board) else { return false }
        if data == lastBoard { return true }
        guard write(data, to: "board.json") else { return false }
        lastBoard = data
        return true
    }

    /// Queues each alert that's owed now, and takes back the ones that aren't, a drawn one once its wait has ended or
    /// become a Done that shows none.
    private func offer() {
        let dials = dials(), owed = owed(dials)
        for (id, old) in posted where owed[id] == nil && !(old.drawn && stays(old.wait, dials)) {
            posted[id] = nil
            takeDown(id)
        }
        for new in owed.values.sorted(by: { ($0.wait.since, $0.wait.key) < ($1.wait.since, $1.wait.key) })
            where posted[new.item.id]?.item != new.item {
            posted[new.item.id] = new
            post(new.item)
        }
    }

    /// The important waits that owe their alert, or their second. When you're just back it owes none until each of their
    /// Macs was read since: you may have answered elsewhere, and one alert then lists them all. A Mac that can't be read
    /// holds them only until the read of every Mac ends.
    private func owed(_ dials: ReachDials) -> [String: Posted] {
        let now = now()
        func unread(_ wait: UrgentBoard.Wait) -> Bool {
            max(fullReads[wait.key.host]?.began ?? .distantPast, allRead) < backAt
        }
        var owed: [String: Posted] = [:]
        for wait in board.waits where Self.alerts(wait, dials) {
            let first = board.owesNotification(wait.key, since: wait.since)
            func second(_ read: Date?) -> Bool {
                dials.againAfter.map { board.owesAgain(wait.key, since: wait.since, after: $0, read: read) } ?? false
            }
            guard first || second(now) else { continue }
            if unread(wait) { return [:] }
            let read = fullReads[wait.key.host].flatMap { now.timeIntervalSince($0.arrived) <= Self.readKeeps && $0.began >= backAt ? $0.began : nil }
            guard first || second(read) else { continue }
            let item = ToastItem(wait: wait, again: !first, sound: dials.sound, now: now)
            owed[item.id] = Posted(item: item, wait: wait, again: !first)
        }
        return owed
    }

    /// An important session that is Done shows none unless `portable.important_done` is on. Its
    /// wait stays on the board, so the queue lists it, and it still owes its alert if it asks after all. None shows one
    /// while `portable.card` is off, and each still owes it once that's on again.
    private static func alerts(_ wait: UrgentBoard.Wait, _ dials: ReachDials) -> Bool {
        dials.card && wait.level == .high && (!wait.done || dials.importantDone)
    }

    /// Whether the alert of `wait` that's up may stay.
    private func stays(_ wait: UrgentBoard.Wait, _ dials: ReachDials) -> Bool {
        guard let current = board.wait(wait.key), Self.alerts(current, dials),
              case .open = board.fate(of: wait.key, since: wait.since) else { return false }
        return true
    }

    /// Before a queued alert is drawn: a prompt already in the inbox ends its wait first.
    public func recheck() async {
        await drain().value
        offer()
    }

    /// You're back at this Mac, and alerts were held for you.
    public func returned() {
        backAt = now()
        offer()
        wantsList()
    }

    /// These alerts were drawn: each wait is told.
    public func drew(_ items: [ToastItem]) {
        let shown = items.compactMap { posted[$0.id] }
        for one in shown {
            settled(one)
            posted[one.item.id]?.drawn = true
        }
        _ = saveBoard()
        for one in shown {
            told([one.wait], channel: one.again ? Deliveries.second : "banner")
            report("Important alert\(one.again ? " again" : "") for \(one.wait.key.ws.prefix(8)): shown")
        }
    }

    /// These alerts were drawn, and urgent rows took their places: they wait in the queue again, and are owed again after
    /// a restart. It queues nothing itself, since the queue holds them.
    public func recalled(_ items: [ToastItem]) {
        for item in items {
            guard let one = posted[item.id] else { continue }
            posted[item.id]!.drawn = false
            board.recalled(one.wait.key, since: one.wait.since, again: one.again)
            report("Important alert\(one.again ? " again" : "") for \(one.wait.key.ws.prefix(8)): lost its row, waits for the next turn")
        }
        _ = saveBoard()
    }

    /// You're in these waits' workspaces, so they need no alert.
    public func seen(_ items: [ToastItem]) {
        for item in items {
            guard let one = posted.removeValue(forKey: item.id) else { continue }
            settled(one)
            report("Important alert\(one.again ? " again" : "") for \(one.wait.key.ws.prefix(8)): not needed, the user is there")
        }
        _ = saveBoard()
    }

    /// Only that wait's: one that ended meanwhile takes nothing (UrgentBoard.notified).
    private func settled(_ one: Posted) {
        if one.again {
            board.notifiedAgain(one.wait.key, since: one.wait.since, at: now())
        } else {
            board.notified(one.wait.key, since: one.wait.since, at: now())
        }
    }

    /// Whole, owner-only: a temp file, then a rename.
    @discardableResult
    private func write(_ data: Data, to name: String) -> Bool {
        try? FileManager.default.createDirectory(at: state, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let target = state.appendingPathComponent(name)
        let temp = state.appendingPathComponent("." + name + ".tmp")
        guard FileManager.default.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
        if rename(temp.path, target.path) != 0 {
            try? FileManager.default.removeItem(at: temp)
            return false
        }
        return true
    }
}

/// The card's state: which of the board's urgent waits it shows, which ones you have seen,
/// and the auto-jump countdown. The important waits whose turn it is (ToastQueue) have rows under the urgent ones;
/// they never count down, and the queue takes them off after a few seconds. The board stays the one
/// place a wait lives; this keeps only what's shown and what you saw. Pure: the app passes the time, the input idle time
/// and whether ParaDev is in front.
nonisolated public struct UrgentCard: Sendable {
    public typealias Wait = UrgentBoard.Wait
    public typealias Key = UrgentBoard.Key

    /// A wait seen once comes back after this long if it's still open.
    public static let comeBack: TimeInterval = 600
    /// No key or trackpad input and no dictation for this long, with ParaDev in front, starts the countdown.
    public static let idleBeforeJump: TimeInterval = 5
    public static let countdown: TimeInterval = 3
    /// Rows the card draws before "and N more", and one more for an important wait that four urgent ones would hide.
    public static let shownRows = 4
    /// What you saw of a workspace the board doesn't list now is kept this long: the board leaves out a Mac's
    /// unconfirmed waits until its first list after a restart, and a wait back from that is still the one you saw.
    public static let keepUnlisted: TimeInterval = 86_400

    /// You saw this wait: dismissed it, jumped to it, clicked it, or were in its workspace. `times` counts the times you
    /// saw it while it was on the card: once brings it back after `comeBack`, twice hides it until a new wait.
    ///
    /// A workspace's wait is the same wait while its `since` stays or moves earlier: the board moves an open wait's
    /// `since` back when a late notice shows it began earlier. Only a later `since` is a new wait, since a new one opens
    /// on a stop after your prompt ended the last.
    struct Seen: Equatable, Sendable, Codable {
        var since: Date
        var at: Date
        var times: Int
    }

    private(set) var seen: [Key: Seen] = [:]
    /// `portable.card`, as of the last update. Off, the card has no rows, so no sound and no countdown, and a wait
    /// counts as seen only once you open it: one still open when the card is on again shows then. ⌃⌥L still finds the
    /// urgent waits.
    private var on = true
    /// The board's urgent waits, the longest first.
    public private(set) var urgent: [Wait] = []
    /// The card's urgent rows, the longest wait first.
    public private(set) var rows: [Wait] = []
    /// The card's important rows, under the urgent ones, in the queue's order.
    public private(set) var important: [Wait] = []
    /// When the last row left, so a press meant for it opens nothing else, and whether there was one (`stamp`).
    private var leftAt: Date?
    private var hadRows = false
    /// How long the leaving card can still take a press.
    public static let leaving: TimeInterval = 0.3
    /// Every row, in the card's order. Empty means no card. One raised to urgent has only its urgent row.
    public var all: [Wait] {
        let raised = Set(rows.map(\.key))
        return rows + important.filter { !raised.contains($0.key) }
    }
    /// The countdown may start: set when the card appears, cleared once it runs or you cancel it.
    public private(set) var armed = false
    public private(set) var countdownStarted: Date?
    /// The wait the countdown runs for: it opens only that one, so a wait that leaves the top row or ends takes its
    /// countdown with it.
    private var countingFor: Wait?
    /// When a poll last saw you dictating.
    private var dictatedAt: Date?
    /// Waits whose open has started and not yet finished: they stay on the card until it succeeds, and ⌃⌥L skips them.
    public private(set) var opening: Set<Key> = []
    /// The Fleet whose Pipeline popover is open where the card hangs, by pid: the card gives it the place.
    public private(set) var popover: Int32?
    /// How many of that Fleet's popover closes this has taken.
    private var closes: (pid: Int32, count: Int)?
    /// Whether the card is on screen: it has rows, and no popover has its place.
    public var shows: Bool { !all.isEmpty && popover == nil }
    /// How many important waits have a row beside the urgent ones: the queue gives a turn to no more than these.
    public var importantRoom: Int { max(1, Self.shownRows - rows.count) }
    /// The rows it draws, and how many more it has.
    public var drawn: (rows: [Wait], more: Int) {
        let all = all, urgent = all.filter { $0.level == .urgent }.prefix(Self.shownRows)
        let shown = urgent + all.filter { $0.level != .urgent }.prefix(importantRoom)
        return (Array(shown), all.count - shown.count)
    }

    public init() {}

    /// What you saw, as the app saves it (`card.json`), so a restart or install neither brings back a card you dismissed
    /// nor plays its sound again.
    public var saved: Data { (try? JSONEncoder().encode(seen.map { SavedSeen(key: $0.key, seen: $0.value) }.sorted { $0.key < $1.key })) ?? Data() }

    /// Starts from a saved `saved`; anything unreadable starts empty, which at worst shows the card once more.
    public init(saved: Data?) {
        guard let saved, let list = try? JSONDecoder().decode([SavedSeen].self, from: saved) else { return }
        seen = Dictionary(list.map { ($0.key, $0.seen) }, uniquingKeysWith: { a, b in a.at > b.at ? a : b })
    }

    private struct SavedSeen: Codable {
        var key: Key
        var seen: Seen
    }

    public struct Change: Equatable, Sendable {
        /// A wait joined the card or came back: one sound.
        public var sound: Bool
        /// The card went from no rows to some.
        public var appeared: Bool
    }

    /// Takes the board's waits and the workspace you're in, nil when that's unknown or you aren't in ParaDev. Being in a
    /// waiting workspace counts as seeing it. `on` is the `portable.card` dial.
    @discardableResult
    public mutating func update(_ waits: [Wait], active: String?, on: Bool = true, now: Date) -> Change {
        self.on = on
        if !on { important = [] }
        urgent = waits.filter { $0.level == .urgent && Self.shows($0, now: now) }.sorted { ($0.since, $0.key) < ($1.since, $1.key) }
        let open = Dictionary(urgent.map { ($0.key, $0.since) }, uniquingKeysWith: min)
        seen = seen.reduce(into: [:]) { kept, entry in
            var s = entry.value
            if let since = open[entry.key] {
                guard since <= s.since else { return }  // A new wait.
                s.since = since
            } else if now.timeIntervalSince(s.at) >= Self.keepUnlisted {
                return
            }
            kept[entry.key] = s
        }
        if on, let active {
            for wait in urgent where wait.key.ws == active { see(wait, now: now) }
            important.removeAll { $0.key.ws == active }
        }
        // One raised to urgent has its urgent row.
        important.removeAll { open[$0.key] != nil }
        return settle(now: now)
    }

    /// Whether an urgent wait gets a row. A step set up again after it ran out never does, and any step's row goes at its
    /// time by this Mac's clock, also when its own Mac sleeps and can't say so.
    static func shows(_ wait: Wait, now: Date) -> Bool {
        guard let step = wait.step else { return true }
        return step != .renewed && now < wait.due ?? .distantFuture
    }

    /// When the first step on the card runs out, for the app's timer.
    public var nextExpiry: Date? { rows.filter { $0.step != nil }.compactMap(\.due).min() }

    /// The important waits whose turn it is, and none once it's over. The queue decides both.
    public mutating func show(important waits: [Wait], now: Date) {
        important = waits
        stamp(now: now)
    }

    /// ⌃⌥⌫. The key's registration follows the card's renders, so it can still be held just after the launcher's
    /// panel opens: then it does nothing. False when it didn't dismiss.
    @discardableResult
    public mutating func dismissKey(launcherOpen: Bool, now: Date) -> Bool {
        guard !launcherOpen else { return false }
        dismiss(now: now)
        return true
    }

    /// ⌃⌥⌫: hides every row. Each urgent one comes back once after `comeBack` if it still waits. An important one's
    /// second turn is the board's (`owesAgain`).
    public mutating func dismiss(now: Date) {
        for wait in rows { see(wait, now: now) }
        important = []
        settle(now: now)
    }

    /// What Fleet wrote about its Pipeline popover as the launcher starts: the closes until then are old news.
    public mutating func popoverAtStart(_ item: PipelineItemFrame?) {
        guard let item else { return }
        closes = (item.pid, item.popoverCloses)
        if item.popoverOpen { popover = item.pid }
    }

    /// Takes what Fleet wrote about its Pipeline popover, nil when no running Fleet wrote it. As the popover opens, the
    /// card steps aside, and its countdown with it; nothing counts as seen yet, so the popover still lists the waits. As
    /// you close it, the same as ⌃⌥⌫, also for a wait that joined while it was open. It goes by the count of closes, so
    /// a popover opened and closed between two reads still dismisses. False when nothing changed.
    public mutating func popover(_ item: PipelineItemFrame?, now: Date) -> Bool {
        guard let item else { return false }
        let closed = item.popoverCloses > (closes?.pid == item.pid ? closes?.count ?? 0 : 0)
        let opened = item.popoverOpen && (closed || popover != item.pid)
        guard closed || opened else { return false }
        closes = (item.pid, item.popoverCloses)
        if closed {
            popover = nil
            dismiss(now: now)
        }
        if opened {
            popover = item.pid
            armed = false
            countdownStarted = nil
            countingFor = nil
        }
        return true
    }

    /// An app quit. When it's the Fleet whose popover was open, you didn't close it: the card appears again, and may count
    /// down again. False when it's another app.
    public mutating func quit(_ pid: Int32) -> Bool {
        guard popover == pid else { return false }
        popover = nil
        armed = !rows.isEmpty
        return true
    }

    /// ⌃⌥L: the top row that's drawn, an urgent one before an important one, else the hidden urgent wait you saw longest ago (the
    /// longest wait among those), so a second press goes to the next one. Skips a wait already opening. Nil when no
    /// urgent waits. It counts as seen once the open succeeds (`opened`). Nothing while the last row leaves:
    /// you pressed for that one.
    public mutating func jump(now: Date) -> Wait? {
        if leaves(at: now) { return nil }
        let candidates = urgent.filter { !opening.contains($0.key) }
        let hidden = candidates.min { (seen[$0.key]?.at ?? .distantPast, $0.since) < (seen[$1.key]?.at ?? .distantPast, $1.since) }
        guard let wait = drawn.rows.first(where: { !opening.contains($0.key) }) ?? hidden else { return nil }
        opening.insert(wait.key)
        return wait
    }

    /// The last row is still fading out, also when another has come since.
    public func leaves(at now: Date) -> Bool {
        guard let left = leftAt else { return false }
        return (0..<Self.leaving).contains(now.timeIntervalSince(left))
    }

    /// What a press of ⌃⌥L opens.
    public enum KeyTarget: Equatable, Sendable {
        case wait(Wait)
        /// The toast that's up, as a click on it does.
        case toast
    }

    /// ⌃⌥L is the toast's while the card has no rows, also not behind Fleet's popover, and none is fading out: the key
    /// and the toast's hint both ask this.
    public func keyIsToasts(at now: Date) -> Bool { all.isEmpty && !leaves(at: now) }

    /// ⌃⌥L, with `toast` when one that opens a session is up: the card's top row, else the toast, else what `jump(now:)`
    /// finds among the hidden urgent waits. Nothing while the last row leaves.
    public mutating func press(toast: Bool, now: Date) -> KeyTarget? {
        if keyIsToasts(at: now), toast { return .toast }
        return jump(now: now).map(KeyTarget.wait)
    }

    /// The hint such a toast draws: only while ⌃⌥L would open it, so not when another app holds the key.
    public func toastHint(keyHeld: Bool, now: Date) -> KeyHint? {
        keyHeld && keyIsToasts(at: now) ? KeyHint("⌃⌥L", "open") : nil
    }

    /// A click on a row starts opening it. False when that workspace is already opening: the click does nothing.
    public mutating func willOpen(_ key: Key) -> Bool {
        opening.insert(key).inserted
    }

    /// A click, a jump or the countdown's open of `opened` succeeded: counts as seeing that wait. A newer wait on the
    /// same workspace, begun while the open ran, isn't the one you opened, so it stays on the card.
    @discardableResult
    public mutating func opened(_ opened: Wait, now: Date) -> Change {
        opening.remove(opened.key)
        if let wait = urgent.first(where: { $0.key == opened.key }), wait.since <= opened.since { see(wait, now: now) }
        important.removeAll { $0.key == opened.key && $0.since <= opened.since }
        return settle(now: now)
    }

    /// The open failed: the row stays on the card, and its come-back stands.
    public mutating func openFailed(_ key: Key) {
        opening.remove(key)
    }

    public enum Tick: Equatable, Sendable {
        case none
        /// Counting down, with the seconds left.
        case counting(TimeInterval)
        case cancelled
        /// The countdown ran out: open this wait.
        case jump(Wait)
    }

    /// The poll while the card shows. With ParaDev in front and no input for 5 s, a 3 s countdown opens the top row.
    /// Any input, or leaving ParaDev, cancels it and the card stays; it counts down again only when the card next
    /// appears. The countdown belongs to the wait it started on: if that wait leaves the top row or ends, the new top
    /// row gets its own full countdown, while the conditions still hold. A top row already opening (a click or ⌃⌥L)
    /// gets no countdown.
    ///
    /// Dictating counts as input the whole time you talk. While `heard` is unknown (nil) no
    /// countdown starts or goes on, since a jump then could take you out of the session you're talking to. Once it's known
    /// again, a new one may start. The countdown's end opens the row only on an answer asked for after it (`due`), so one
    /// from before you began to talk never does.
    public mutating func tick(frontmost: Bool, idle: TimeInterval, heard: Dictation.Answer?, now: Date) -> Tick {
        if heard?.dictating == true { dictatedAt = now }
        let idle = min(idle, dictatedAt.map { now.timeIntervalSince($0) } ?? .infinity)
        guard let top = rows.first else {
            countdownStarted = nil
            countingFor = nil
            return .none
        }
        var restarted = false
        if let start = countdownStarted {
            // Input after the countdown started, however late the poll that sees it: the last input against the start.
            if !frontmost || now.addingTimeInterval(-idle) > start {
                countdownStarted = nil
                countingFor = nil
                armed = false
                return .cancelled
            }
            if let heard, let counting = countingFor, counting.key == top.key, top.since <= counting.since, !opening.contains(top.key) {
                let elapsed = now.timeIntervalSince(start)
                guard elapsed >= Self.countdown, heard.asked >= start.addingTimeInterval(Self.countdown) else {
                    return .counting(max(0, Self.countdown - elapsed))
                }
                countdownStarted = nil
                countingFor = nil
                armed = false
                // It counts as seen once the open succeeds (`opened`).
                opening.insert(top.key)
                return .jump(top)
            }
            countdownStarted = nil
            countingFor = nil
            restarted = true
        }
        guard armed, frontmost, heard != nil, idle >= Self.idleBeforeJump, !opening.contains(top.key) else { return restarted ? .cancelled : .none }
        countdownStarted = now
        countingFor = top
        return .counting(Self.countdown)
    }

    /// The countdown has run out, and only an answer about dictation asked for since then is missing.
    public func due(at now: Date) -> Bool {
        countdownStarted.map { now.timeIntervalSince($0) >= Self.countdown } ?? false
    }

    /// When the next hidden wait comes back, for the app's timer.
    public var nextComeBack: Date? {
        guard on else { return nil }
        let shown = Set(rows.map(\.key))
        return urgent.compactMap { wait -> Date? in
            guard !shown.contains(wait.key), let s = seen[wait.key], s.times == 1 else { return nil }
            return s.at.addingTimeInterval(Self.comeBack)
        }.min()
    }

    private mutating func see(_ wait: Wait, now: Date) {
        let onCard = rows.contains { $0.key == wait.key }
        if var s = seen[wait.key], wait.since <= s.since {
            if onCard { s.times += 1 }
            s.since = wait.since
            s.at = now
            seen[wait.key] = s
        } else {
            seen[wait.key] = Seen(since: wait.since, at: now, times: 1)
        }
    }

    private func visible(_ wait: Wait, now: Date) -> Bool {
        guard let s = seen[wait.key], wait.since <= s.since else { return true }
        return s.times == 1 && now.timeIntervalSince(s.at) >= Self.comeBack
    }

    @discardableResult
    private mutating func settle(now: Date) -> Change {
        let old = Dictionary(rows.map { ($0.key, $0.since) }, uniquingKeysWith: min)
        let new = on ? urgent.filter { visible($0, now: now) } : []
        // A row already on the card whose `since` moved earlier is the same wait: no second sound.
        let joined = new.contains { wait in old[wait.key].map { wait.since > $0 } ?? true }
        let appeared = old.isEmpty && !new.isEmpty
        rows = new
        if appeared { armed = true }
        if new.isEmpty {
            armed = false
            countdownStarted = nil
            countingFor = nil
        }
        stamp(now: now)
        return Change(sound: joined, appeared: appeared)
    }

    /// Runs after every change of the rows.
    private mutating func stamp(now: Date) {
        if hadRows, all.isEmpty { leftAt = now }
        hadRows = !all.isEmpty
    }
}

/// A value read from one window of one app, kept only while that window is still the focused one: ActiveWorkspace's
/// web area, so a poll reads one attribute instead of walking the tree. Another window, another process, or no window
/// drops it, so a background window's page never stands in for the one on screen.
nonisolated public struct WindowCache<Window: Equatable, Value> {
    private var entry: (pid: Int32, window: Window, value: Value)?

    public init() {}

    public mutating func value(pid: Int32, window: Window?) -> Value? {
        guard let entry, entry.pid == pid, let window, entry.window == window else {
            self.entry = nil
            return nil
        }
        return entry.value
    }

    public mutating func keep(_ value: Value, pid: Int32, window: Window) {
        entry = (pid, window, value)
    }

    public mutating func drop() {
        entry = nil
    }
}

/// Asks each process once for something that needs only one success, such as ActiveWorkspace asking Electron to
/// build its tree. A process counts as asked only once the call succeeded; after a failure (Electron busy or still
/// starting) it's asked again, no more often than every `retryGap`.
nonisolated public struct AskOnce<ID: Hashable> {
    public static var retryGap: TimeInterval { 30 }
    private var done: Set<ID> = []
    private var failed: [ID: Date] = [:]

    public init() {}

    public func due(_ id: ID, now: Date) -> Bool {
        !done.contains(id) && (failed[id].map { now.timeIntervalSince($0) >= Self.retryGap } ?? true)
    }

    public mutating func asked(_ id: ID, ok: Bool, now: Date) {
        if ok {
            done.insert(id)
            failed[id] = nil
        } else {
            failed[id] = now
        }
    }
}

/// The search for ParaDev's web area in its window's accessibility tree, nearest first. It stops at a limit, so a
/// changed window layout costs a bounded read.
nonisolated public enum WindowWalk {
    /// The web area sits 7 levels down, the 14th node, behind nested empty groups. Tools
    /// that print a tree often leave those groups out, and show it at level 2.
    static var maxDepth: Int { 20 }
    static var maxNodes: Int { 80 }

    public enum Step<Found> {
        case found(Found)
        /// Not here, and not inside it either.
        case skip
        case goOn
    }

    public static func first<Node, Found>(from root: Node, children: (Node) -> [Node], look: (Node) -> Step<Found>) -> Found? {
        var queue = [(node: root, depth: 0)]
        var next = 0
        while next < queue.count, next < maxNodes {
            let (node, depth) = queue[next]
            next += 1
            switch look(node) {
            case .found(let found): return found
            case .skip: continue
            case .goOn: if depth < maxDepth { queue += children(node).map { ($0, depth + 1) } }
            }
        }
        return nil
    }
}

/// The workspace in ParaDev's page URL, which ends `#/workspace/<id>`. The app reads the URL through
/// Accessibility (ActiveWorkspace.swift).
nonisolated public enum WorkspaceURL {
    public static func id(_ url: String) -> String? {
        guard let hash = url.firstIndex(of: "#") else { return nil }
        let parts = url[url.index(after: hash)...].split(separator: "/")
        guard let at = parts.firstIndex(of: "workspace"), parts.indices.contains(at + 1) else { return nil }
        let id = parts[at + 1].prefix { $0 != "?" && $0 != "#" }
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return nil }
        return String(id)
    }
}

/// What ParaDev's window shows, or that nobody could say.
nonisolated public enum WorkspaceLook: Equatable, Sendable {
    case workspace(String)
    /// ParaDev's page was read and has no workspace, such as its settings.
    case noWorkspace
    /// ParaDev isn't in front, or its window didn't answer.
    case unread

    public var id: String? {
        if case .workspace(let id) = self { id } else { nil }
    }
}

/// Made-up urgent waits for `--snapshot <dir> --urgent-fixture <json>`, so a Verify page can draw the card offscreen:
/// `{"urgent": [{"id": "w1", "name": "🧪 Kiln check", "ask": "Quick: ship the fix?", "minutes_ago": 12, "mac": "Shed",
/// "by": "17:00"}], "important": […]}`. `mac` is a hosts.json label or key, else this Mac. `by` is a deadline today, and
/// `left` in its place the minutes until an expiring step runs out, whose label `ask` is.
/// `important` has the same rows, for the card's ⭐ rows, and `ping` one of them, for a ping's toast.
nonisolated public struct UrgentFixture: Decodable, Sendable {
    struct Entry: Decodable, Sendable {
        var id: String
        var name: String
        var ask: String
        var minutesAgo: Double?
        var mac: String?
        var by: String?
        var failed: Bool?
        var left: Double?

        enum CodingKeys: String, CodingKey {
            case id, name, ask, mac, by, failed, left
            case minutesAgo = "minutes_ago"
        }
    }

    var urgent: [Entry]
    var important: [Entry]?
    /// A step's ping, whose `ask` is the step's label.
    var ping: Entry?

    /// The urgent waits as the board would hold them, the longest first.
    public func waits(hosts: Hosts, now: Date) -> [UrgentBoard.Wait] { waits(urgent, .urgent, hosts, now) }

    /// The important ones.
    public func important(hosts: Hosts, now: Date) -> [UrgentBoard.Wait] { waits(important ?? [], .high, hosts, now) }

    private func waits(_ entries: [Entry], _ level: Priority, _ hosts: Hosts, _ now: Date) -> [UrgentBoard.Wait] {
        entries.map { entry in
            let mac = hosts.all.first { $0.answers(to: entry.mac) } ?? hosts.here
            let clock = (entry.by ?? "").split(separator: ":").compactMap { Int($0) }
            let due = clock.count == 2 ? Calendar.current.date(bySettingHour: clock[0], minute: clock[1], second: 0, of: now) : nil
            return UrgentBoard.Wait(key: .init(host: mac.hostId, ws: entry.id), level: level,
                                    since: now.addingTimeInterval(-(entry.minutesAgo ?? 5) * 60), ask: entry.ask,
                                    name: entry.name, due: entry.left.map { now.addingTimeInterval($0 * 60) } ?? due,
                                    failed: entry.failed ?? false, step: entry.left == nil ? nil : .step)
        }.sorted { ($0.since, $0.key) < ($1.since, $1.key) }
    }
}
