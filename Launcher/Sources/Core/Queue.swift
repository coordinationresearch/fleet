import Foundation

/// A workspace's stage, as session-stage files it: a sidebar folder ("✋ quick") for the foldered
/// projects, or an icon before the name ("✋ Bug triage") for the rest and for pinned workspaces.
nonisolated public enum Stage: String, Sendable, Hashable, CaseIterable, Codable {
    case quick, review, grill, peek, running, scheduled, done, later

    public static let icons: [String: Stage] = [
        "✋": .quick, "👀": .review, "🔥": .grill, "🔍": .peek, "🏃": .running, "⚙️": .running, "✅": .done, "💤": .later,
        // Scheduled takes in ⏸ Standby too.
        "🕒": .scheduled, "⏸": .scheduled,
    ]
    /// The folders that count only by their whole name: "🕒 Ideas" is a folder of your own.
    static let exact: [String: String] = ["🕒": "scheduled", "⏸": "standby"]

    public var icon: String {
        switch self {
        case .quick: "✋"
        case .review: "👀"
        case .grill: "🔥"
        case .peek: "🔍"
        case .running: "🏃"
        case .scheduled: "🕒"
        case .done: "✅"
        case .later: "💤"
        }
    }

    /// Whether it waits on the user.
    public var asks: Bool { self == .quick || self == .review || self == .grill }

    /// The folder's icon, else the icon the name starts with after any priority mark, else nil.
    public static func of(tags: String?, name: String) -> Stage? {
        let words = (tags ?? "").split(separator: " ").map { String($0) }
        if let first = words.first, let stage = icons[first], exact[first].map({ words.dropFirst().joined(separator: " ").lowercased() == $0 }) ?? true { return stage }
        let name = Priority.of(name: name).rest
        for (icon, stage) in icons where name.hasPrefix(icon) { return stage }
        return nil
    }
}

/// A pinned workspace's priority, set by a mark before its name: "🚨 👀 Draft post" is urgent, "⭐ ✋ Y" is important.
/// No mark is plain. Important was called high once, and
/// `high` stays the raw value: the hook's command and facts, status.json, the board and the response log all store it.
nonisolated public enum Priority: String, Sendable, Hashable, CaseIterable, Codable {
    case urgent, high

    public var mark: String {
        switch self {
        case .urgent: "🚨"
        case .high: "⭐"
        }
    }

    /// What every app draws for it, never the emoji: a "!" in a red circle or a yellow star. The emoji stays in the name, where typing it sets the mark, and in plain text.
    public var symbol: String {
        switch self {
        case .urgent: "exclamationmark.circle.fill"
        case .high: "star.fill"
        }
    }

    /// The word the user reads. Never stored or sent: that's the raw value.
    public var label: String {
        switch self {
        case .urgent: "urgent"
        case .high: "important"
        }
    }

    /// The word the stage hook's `priority` command takes; nil, no mark, is "normal".
    public static func word(_ level: Priority?) -> String { level?.rawValue ?? "normal" }

    /// The mark the name starts with and the name after it. The mark is 🚨 or ⭐, an optional U+FE0F, then a space,
    /// and counts only when an emoji follows (`emoji`), so "🚨 Alarm fix" and "🚨 東京" keep their 🚨. Compares Unicode
    /// scalars, since "⭐️" with U+FE0F is one Character that isn't "⭐".
    public static func of(name: String) -> (level: Priority?, rest: String) {
        let scalars = Array(name.unicodeScalars)
        for level in allCases {
            guard let mark = level.mark.unicodeScalars.first, scalars.first == mark else { continue }
            var i = 1
            if scalars.count > i, scalars[i].value == 0xFE0F { i += 1 }
            guard scalars.count > i + 1, scalars[i] == " ", emoji(scalars[i + 1]) else { return (nil, name) }
            var rest = String.UnicodeScalarView()
            rest.append(contentsOf: scalars[(i + 1)...])
            return (level, String(rest))
        }
        return (nil, name)
    }

    /// The contract's emoji test for the character after a mark: arrows through the misc symbols (U+2190...U+2BFF),
    /// or U+1F000 and up. CJK, Latin and other letters aren't emoji, so "🚨 東京" has no mark.
    static func emoji(_ scalar: Unicode.Scalar) -> Bool {
        (0x2190...0x2BFF).contains(scalar.value) || scalar.value >= 0x1F000
    }
}

/// One of the Inbox's open questions.
/// Every field but the id is optional: an older worker sends fewer.
nonisolated public struct Ask: Decodable, Sendable, Hashable {
    public var id: String
    public var workspace: String?
    public var host: String?
    public var hostId: String?
    public var ws: String?
    /// The terminal it's asked in; nil from an older worker.
    public var terminal: String?
    public var stage: String?
    public var ask: String?
    public var recommendation: String?
    /// What the Inbox noted beside the ask, which a Decisions call reads with it.
    public var context: String?
    public var phone: Bool?
    public var decision: String?
    public var hash: String?
    public var open: Bool?
    public var work: String?
    public var size: String?
    public var gate: String?
    public var next: String?
    public var page: String?
    public var score: Double?
    public var waitingSince: Date?
    /// How likely you take the recommendation as written: "high" (90% or more), "medium" or "low".
    public var confidence: String?
    /// Whether the Inbox's own rule would take the recommendation by itself (`rule.allows`), read-only.
    public var autoOk: Bool?
    /// Whether you may take the recommendation with one press (`rule.takes`): Quick and Grill with a recommendation,
    /// Review unless it needs a look first. Nil from an older worker, which offered it on Quick alone.
    public var take: Bool?
    /// "codex" on a Codex session's question, whose presses go by an id; nil on Claude's and from an older worker.
    public var agent: String?
    /// The answer that says how a Codex question stands, yours or Fleet's; nil with none.
    public var answer: PressWord?
    /// The answers Fleet suggests, which only a Claude question has; nil with none (`Suggestions`).
    public var suggestions: Suggestions?
    /// When the scan that read this question began, in seconds. Nil from an older worker.
    public var at: Double?
    /// Just before this question's screen was read, in seconds. Nil from an older worker.
    public var seenAt: Double?

    enum CodingKeys: String, CodingKey {
        case agent, answer, suggestions, at
        case id, workspace, host, ws, stage, ask, recommendation, context, phone, decision, hash, open, work, size, gate, next, page, score
        case confidence, take, terminal
        case autoOk = "auto_ok"
        case hostId = "host_id"
        case waitingSince = "waiting_since"
        case seenAt = "seen_at"
    }

    public init(id: String, workspace: String? = nil, hostId: String? = nil, ws: String? = nil, stage: String? = nil,
                ask: String? = nil, recommendation: String? = nil, phone: Bool? = nil, hash: String? = nil,
                work: String? = nil, size: String? = nil, gate: String? = nil, next: String? = nil, page: String? = nil,
                score: Double? = nil, waitingSince: Date? = nil, confidence: String? = nil, autoOk: Bool? = nil,
                take: Bool? = nil, agent: String? = nil, answer: PressWord? = nil, terminal: String? = nil,
                suggestions: Suggestions? = nil, at: Double? = nil, seenAt: Double? = nil) {
        self.id = id
        self.seenAt = seenAt
        self.suggestions = suggestions
        self.at = at
        self.terminal = terminal
        self.agent = agent
        self.answer = answer
        self.take = take
        self.confidence = confidence
        self.autoOk = autoOk
        self.workspace = workspace
        self.hostId = hostId
        self.ws = ws
        self.stage = stage
        self.ask = ask
        self.recommendation = recommendation
        self.phone = phone
        self.hash = hash
        self.work = work
        self.size = size
        self.gate = gate
        self.next = next
        self.page = page
        self.score = score
        self.waitingSince = waitingSince
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        func text(_ key: CodingKeys) -> String? {
            guard let value = try? c.decodeIfPresent(String.self, forKey: key) else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty || trimmed == "[redacted]" ? nil : trimmed
        }
        workspace = text(.workspace)
        host = text(.host)
        hostId = text(.hostId)
        ws = text(.ws)
        terminal = text(.terminal)
        stage = text(.stage)
        ask = text(.ask)
        recommendation = text(.recommendation)
        context = text(.context)
        phone = try? c.decodeIfPresent(Bool.self, forKey: .phone)
        decision = text(.decision)
        // As it came: the Inbox compares it letter for letter, so a hash with a space is not the hash without it.
        hash = (try? c.decodeIfPresent(String.self, forKey: .hash)).flatMap { $0.isEmpty ? nil : $0 }
        open = try? c.decodeIfPresent(Bool.self, forKey: .open)
        work = text(.work)
        size = text(.size)
        gate = text(.gate)
        next = text(.next)
        page = text(.page)
        score = try? c.decodeIfPresent(Double.self, forKey: .score)
        waitingSince = (try? c.decodeIfPresent(Double.self, forKey: .waitingSince)).map(Date.init(timeIntervalSince1970:))
        confidence = text(.confidence)
        autoOk = try? c.decodeIfPresent(Bool.self, forKey: .autoOk)
        take = try? c.decodeIfPresent(Bool.self, forKey: .take)
        agent = text(.agent)
        answer = try? c.decodeIfPresent(PressWord.self, forKey: .answer)
        suggestions = try? c.decodeIfPresent(Suggestions.self, forKey: .suggestions)
        at = try? c.decodeIfPresent(Double.self, forKey: .at)
        seenAt = try? c.decodeIfPresent(Double.self, forKey: .seenAt)
    }

    public var isCodex: Bool { agent == "codex" }

    /// Your answer, or Fleet's, is on its way to Codex or may be: the row says so and offers no other.
    public var pending: PressWord? { isCodex && answer?.isOpen == true ? answer : nil }

    /// Answered, being answered, or possibly sent: no longer waiting on you.
    public var settled: Bool {
        // On a Codex question the answer's own state says it: one that was lost, or that nobody can tell of, leaves it open.
        if isCodex, let answer { return answer.isOpen || answer.state == .sent }
        return ["answered", "sending", "pressing", "uncertain"].contains(decision ?? "")
    }
}

/// A workspace's prepared action as its queue row shows it: the record id and its label.
nonisolated public struct ActMark: Equatable, Hashable, Sendable {
    public var id: String
    public var label: String

    public init(id: String, label: String) {
        self.id = id
        self.label = label
    }
}

/// A workspace's name and the tag the stage hook ends it with ("⏳ 2h", "🟢 40m · done ~7:00", "🔴 8m late"), split as
/// ParaDev Fleet's `splitTag` (fleet/utils/rowName) splits them.
nonisolated public struct TaggedName: Equatable, Sendable {
    public var label: String
    /// The tag to show: the time left or a usage limit. A bare clock at the end stays in the name, since it may be
    /// the workspace's own ("Meet at 14:30"). Nil for a wait or lateness, which
    /// the row shows once, on the right; a late run keeps its finish time here.
    public var tag: String?
    /// "8m late" or "due now", from a 🔴 tag.
    public var late: String?
    /// The hook's whole tag as written, for Jump to, whose time on the right is the last activity.
    public var whole: String?

    public init(_ name: String) {
        label = name
        guard let match = name.firstMatch(of: #/\s+(?:(🟢|🟠|🔴|⏳)\s+(\d+(?:\.\d)?[mhd](?:\d+m)?(?: late)?|due now)(?:\s+·\s+(done\s+~\d{1,2}:\d{2}))?|(⚠️ limit))$/#)
        else { return }
        label = String(name[..<match.range.lowerBound])
        whole = name[match.range].trimmingCharacters(in: .whitespaces)
        guard let dot = match.1, let span = match.2 else {
            tag = match.4.map(String.init)
            return
        }
        let finish = match.3.map(String.init)
        switch dot {
        case "⏳": break
        case "🔴": (late, tag) = (String(span), finish)
        default: tag = "\(dot) \(span)" + (finish.map { " · " + $0 } ?? "")
        }
    }
}

/// The hook's tag as a row draws it: the number without its emoji, whose meaning the tone carries, and the finish time.
/// The same words and colors as ParaDev Fleet's sidebar and the iPhone's list.
nonisolated public struct TagParts: Equatable, Sendable {
    /// Time left, its last 5 minutes (or a usage limit), past due, or anything else: a wait or a finish time.
    public enum Tone: Sendable { case onTime, soon, late, plain }

    public var text: String
    /// "done ~7:00".
    public var finish: String?
    public var tone: Tone

    public init(_ tag: String) {
        let parts = tag.components(separatedBy: " · ")
        (text, tone) = (parts[0], .plain)
        finish = parts.count > 1 ? parts[1] : nil
        for (icon, tone) in [("🟢", Tone.onTime), ("🟠", .soon), ("🔴", .late), ("⚠️", .soon)] where text.hasPrefix(icon + " ") {
            (text, self.tone) = (String(text.dropFirst(icon.count + 1)), tone)
            return
        }
        // Beside a name in Jump to, whose number on the right is the last activity, a bare "2h" wouldn't say which it is.
        if text.hasPrefix("⏳ ") { text = "waited " + text.dropFirst(2) }
    }

    /// "15m", "3m" or "limit"; nil for a wait or a finish time alone.
    public var count: String? { tone == .plain ? nil : text }

    /// "done ~7:00", which a late run's tag holds alone.
    public var finishTime: String? { finish ?? (tone == .plain && text.hasPrefix("done ") ? text : nil) }
}

/// One row of the queue: a workspace on a Mac, with the Inbox's question when it has one.
nonisolated public struct QueueItem: Sendable, Hashable, Identifiable {
    public var workspace: Workspace
    public var mac: Mac
    public var stage: Stage?
    public var question: Ask?
    public var score: Double
    /// When it started waiting: the Inbox's first sighting or the name's "⏳ 2h", else the workspace's last activity.
    public var since: Date?
    /// A Running or Scheduled workspace whose name carries the stage hook's 🔴 tag, or a Running one whose older name's clock
    /// is 10 or more minutes past.
    public var overdue: Bool
    /// When a Scheduled session wakes, by the time left in its name; nil for any other, and for one that names no time.
    public var wakes: Date? = nil
    /// Its prepared action's label, drawn as ▶; nil when it has none.
    public var action: String? = nil
    /// That action's record id, so the → menu opens the action it showed and not a newer one.
    public var actionId: String? = nil
    /// What its work is, as the Inbox sorted it; nil draws no mark.
    public var type: SessionType? = nil
    /// Not its workspace's first row: another question there.
    public var beside = false
    /// The mark before the name, read from ParaDev's name on every reading.
    public var priority: Priority? { Priority.of(name: workspace.name).level }

    /// A marked row that waits on you: any stage but Peek, Running, Scheduled or Parked. A row with no stage isn't known to.
    public var readyPriority: Priority? {
        guard question?.pending == nil, let priority, let stage, stage != .peek, stage != .running, stage != .scheduled, stage != .later else { return nil }
        return priority
    }

    /// Its Codex question and where it's asked, so the id never passes to another one. A workspace has one other row, its
    /// Claude's or one with no question, and that has the workspace's: `LauncherModel` says when its question changed.
    public var id: String { (question.map { $0.isCodex ? $0.id + "|" : "" } ?? "") + place }

    /// Its workspace, whichever of its rows this is.
    public var place: String { mac.hostId + "|" + workspace.id }

    /// The workspace alone, as Jump to lists it: one row each, whatever it asks.
    public var withoutQuestion: QueueItem {
        var item = self
        item.question = nil
        return item
    }

    /// Take rec: a question with a recommendation that the Inbox offers to take (`Ask.take`) and still lists as open.
    public var canTake: Bool {
        guard let q = question, stage?.asks == true, q.recommendation != nil, q.hash != nil, !q.settled else { return false }
        guard q.take ?? (stage == .quick) else { return false }
        return q.open ?? true
    }

    public var canReply: Bool {
        guard let q = question, q.hash != nil, !q.settled else { return false }
        return q.open ?? true
    }

    /// How safe ⌘Return is: green when the Inbox's reader rates the recommendation 90% or more likely to be what you'd
    /// say, yellow for any other recommendation you can take, red for a question that needs you. The same on every
    /// stage that offers Take rec. Nil on a row that asks
    /// nothing. `autoOk` stays out: it answers whether the Inbox may act with nobody watching, and is false on most
    /// rows.
    public var tier: Tier? {
        guard stage?.asks == true, question?.pending == nil else { return nil }
        guard canTake else { return .red }
        return question?.confidence == "high" ? .green : .yellow
    }

    /// Go: compact + build, for an ask that is "look, then compact and build".
    public var canCompactBuild: Bool { canReply && question?.gate == "compact_build" && question?.next != nil }

    /// The name without the priority mark, the stage icon and the tag session-stage puts around it, since the row shows
    /// each apart.
    public var name: String { tagged.label }

    public var tagged: TaggedName { TaggedName(UrgentBoard.display(workspace.name)) }

    /// How late an overdue run is, shown on the queue row's right in place of its age.
    public var late: String? { overdue ? tagged.late : nil }

    /// The tag less its wait or lateness, which `late` and the age show.
    public var queueTag: String? { late == nil && tagged.late != nil ? tagged.whole : tagged.tag }

    /// Its tag is the time left on a step of yours that runs out, drawn with a sand timer. The hook
    /// gives a run's last 5 minutes the same 🟠, but only a session waiting on you has a step, and a step has no finish
    /// time: a run's name can stay a moment after its folder changes.
    public var hasStepTime: Bool {
        guard stage == .quick || stage == .grill || stage == .review, let tag = tagged.whole else { return false }
        return tag.hasPrefix("🟠 ") && TagParts(tag).finish == nil
    }

    /// A session at work shows its time left or usage limit in place of its age; one waiting on you keeps its wait.
    public var showsAge: Bool {
        guard stage == .running || stage == .peek || stage == .scheduled else { return true }
        return queueTag.flatMap { TagParts($0).count } == nil
    }

    /// The chip's words: "bug · L", or the size alone on a row with a type, whose mark stands for the word. Nil when
    /// the Inbox didn't judge it.
    public var chip: String? {
        let parts = [type == nil ? question?.work : nil, question?.size].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// A question row's color: how sure the Inbox is that ⌘Return does what you'd do.
nonisolated public enum Tier: Int, Sendable, Comparable {
    case green, yellow, red
    public static func < (a: Tier, b: Tier) -> Bool { a.rawValue < b.rawValue }
}

/// Ranks every Mac's workspaces into the queue.
nonisolated public enum Queue {
    /// Impact: kind × waiting work, 1 when the Inbox didn't judge it.
    public static func impact(work: String?, size: String?) -> Double {
        let kind: Double = switch work { case "bug": 1.5; case "chore", "docs": 0.7; default: 1 }
        let waiting: Double = switch size { case "M": 2; case "L": 3; default: 1 }
        return kind * waiting
    }

    /// Where a row stands (`QueueOrder`, the phone's file too). A marked row that waits on you goes above everything
    /// else; a marked Running row keeps its group. Greens go first among the
    /// questions, so ⌘Return runs down the safe ones, then the score, so work that gates a lot stays high.
    static func place(_ item: QueueItem) -> QueueOrder {
        let level: QueueOrder.Level = if item.readyPriority != nil { .marked }
        // Answered, and waiting in Codex's queue: under every question that waits on you.
        else if item.question?.pending != nil { .peek }
        else {
            switch item.stage {
            case .quick, .review, .grill: .question
            case .peek: .peek
            case .running: item.overdue ? .late : .running
            case .scheduled: item.overdue ? .late : .scheduled
            case .done: .done
            case .later: .later
            case nil: .unstaged
            }
        }
        return QueueOrder(level, urgent: item.readyPriority == .urgent, sure: item.tier == .green, score: item.score,
                          since: level == .scheduled ? item.wakes : item.since, ids: [item.workspace.id, item.mac.hostId, item.id])
    }

    /// Every staged workspace but Parked, questions first (greens, then by score), then Peek, overdue Running,
    /// Running, Scheduled and Done; the longest wait first inside a tie, and in Scheduled the soonest to wake.
    /// `actions` is each prepared action and `types` each session's type, by row id ("hostId|ws").
    public static func rank(workspaces: [Mac: [Workspace]], questions: [Ask], now: Date,
                            actions: [String: ActMark] = [:], types: [String: SessionType] = [:]) -> [QueueItem] {
        items(workspaces: workspaces, questions: questions, now: now, actions: actions, types: types)
            .filter { $0.stage != nil && $0.stage != .later }
    }

    /// Every workspace, staged or not, in rank order, for typing a name. Two questions in one, either of them Codex's, are
    /// a row each, so an answer on its way hides no question that waits on you.
    public static func items(workspaces: [Mac: [Workspace]], questions: [Ask], now: Date,
                             actions: [String: ActMark] = [:], types: [String: SessionType] = [:]) -> [QueueItem] {
        var asks: [String: [Ask]] = [:]
        // A row the Inbox no longer lists as open (answered, or the screen moved on) shows no ask. A Codex question whose
        // answer is still on its way keeps its ask, with that answer's line.
        for q in questions where (!q.settled && q.open != false) || q.pending != nil {
            guard let host = q.hostId, let ws = q.ws else { continue }
            asks[host + "|" + ws, default: []].append(q)
        }
        var out: [QueueItem] = []
        for (mac, list) in workspaces {
            for ws in list where !ws.archived {
                let here = asks[mac.hostId + "|" + ws.id] ?? []
                let first = here.last { !$0.isCodex } ?? here.last
                let others = here.filter { $0.isCodex && $0.id != first?.id }
                for q in [first] + others {
                    let stage = Stage.of(tags: ws.tags, name: ws.name)
                        ?? q?.stage.flatMap(Stage.init(rawValue:))
                    var score = 0.0
                    if let stage, stage.asks {
                        score = q?.score ?? QueueOrder.ease(stage.rawValue, phone: q?.phone) * impact(work: q?.work, size: q?.size)
                    }
                    // A Scheduled name never had an older hook's bare clock, so a time at its end is your own ("Meet at 2:10").
                    let overdue = stage == .running && Self.overdue(name: ws.name, now: now)
                        || stage == .scheduled && Self.taggedLate(ws.name)
                    // A waiting row's terminal still prints notices (Remote Control disconnecting) that move
                    // lastActivityAt, so its wait starts where the hook's "⏳ 2h" says, else at the hook's last rename,
                    // Paradev's updatedAt. Each redraw of the tag moves updatedAt, so it comes second, and a row that
                    // doesn't wait on you goes by its agent's last event. A marked Done row waits on you too.
                    let waits = stage?.asks == true || (stage == .done && Priority.of(name: ws.name).level != nil)
                    let quiet = waits ? Self.waitStart(name: ws.name, written: ws.updated ?? now) ?? ws.updated ?? ws.activity
                        : ws.lastActivity ?? ws.activity
                    out.append(QueueItem(workspace: ws, mac: mac, stage: stage, question: q, score: score,
                                         since: waits ? Self.since(q?.waitingSince, quiet) : quiet, overdue: overdue,
                                         wakes: stage == .scheduled ? Self.wakes(name: ws.name, written: ws.updated ?? now) : nil,
                                         action: actions[mac.hostId + "|" + ws.id]?.label,
                                         actionId: actions[mac.hostId + "|" + ws.id]?.id,
                                         type: types[mac.hostId + "|" + ws.id],
                                         beside: q?.id != first?.id))
                }
            }
        }
        // Each row's place is worked out once, not at every comparison.
        return out.map { ($0, place($0)) }.sorted { $0.1 < $1.1 }.map(\.0)
    }

    /// When the wait began: the earlier of the Inbox's first sight of the question and the workspace's last activity
    /// (for a waiting row, its last rename).
    /// The Inbox's clock restarts when it's installed, and an agent waiting on you
    /// has been quiet since it asked.
    static func since(_ seen: Date?, _ activity: Date?) -> Date? {
        [seen, activity].compactMap { $0 }.min()
    }

    /// When the name's "⏳ 2h" says the wait began, counted back from when the name was written: the tag stands still
    /// until its next step, so counting from now would move the start forward. nil for any other tag. Only the forms the hook's `span` writes count,
    /// so a typed name can't give a date too far back for `age`.
    static func waitStart(name: String, written: Date) -> Date? {
        guard let match = name.firstMatch(of: #/\s⏳\s+(\d{1,4}(?:\.\d)?)([mhd])$/#), let count = Double(match.1) else { return nil }
        let unit: Double = switch match.2 { case "m": 60; case "h": 3_600; default: 86_400 }
        return written.addingTimeInterval(-count * unit)
    }

    /// When the name's "🟢 18h" or "🟠 4m" says the session wakes, counted from when the name was written.
    static func wakes(name: String, written: Date) -> Date? {
        guard let match = name.firstMatch(of: #/\s(?:🟢|🟠)\s+(\d{1,4}(?:\.\d)?)([mhd])(?:\s+·\s+done\s+~\d{1,2}:\d{2})?$/#),
              let count = Double(match.1) else { return nil }
        return written.addingTimeInterval(count * (match.2 == "m" ? 60 : match.2 == "h" ? 3_600 : 86_400))
    }

    /// The name ends in the stage hook's "🔴 8m late" or "🔴 due now".
    static func taggedLate(_ name: String) -> Bool {
        name.contains(#/\s🔴\s+(?:due now|\d+(?:\.\d)?[mhd](?:\d+m)?(?: late)?)(?:\s+·\s+done\s+~\d{1,2}:\d{2})?$/#)
    }

    /// The name ends in the stage hook's "🔴 8m late" or "🔴 due now", or in an older name's "2:10" (12-hour, no AM
    /// or PM) that passed 10 or more minutes ago, read as the nearest such time to now, as the Inbox's
    /// `questions.overdue` does.
    public static func overdue(name: String, now: Date, calendar: Calendar = .current) -> Bool {
        if taggedLate(name) { return true }
        guard let match = name.range(of: #"\s(1[0-2]|0?[1-9]):([0-5]\d)$"#, options: .regularExpression) else { return false }
        let parts = name[match].trimmingCharacters(in: .whitespaces).split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2 else { return false }
        var best: Date?
        for hour in [parts[0] % 12, parts[0] % 12 + 12] {
            guard let today = calendar.date(bySettingHour: hour, minute: parts[1], second: 0, of: now) else { continue }
            for day in -1...1 {
                guard let candidate = calendar.date(byAdding: .day, value: day, to: today) else { continue }
                if best == nil || abs(candidate.timeIntervalSince(now)) < abs(best!.timeIntervalSince(now)) { best = candidate }
            }
        }
        guard let best else { return false }
        return now.timeIntervalSince(best) >= 600
    }

    /// Whether every word typed starts a word of the name, so "bug tri" finds "✋ Bug triage" and a
    /// long prompt finds nothing.
    public static func matches(_ query: String, name: String) -> Bool {
        let words = query.lowercased().split(whereSeparator: { $0.isWhitespace })
        guard !words.isEmpty else { return false }
        let nameWords = name.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        return words.allSatisfy { word in nameWords.contains { $0.hasPrefix(word) } }
    }

    /// "12m", "3h", "2d".
    public static func age(_ date: Date?, now: Date) -> String {
        guard let date else { return "" }
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<60: return "now"
        case ..<3600: return "\(Int(seconds / 60))m"
        case ..<86400: return "\(Int(seconds / 3600))h"
        default: return "\(Int(seconds / 86400))d"
        }
    }
}

/// A press on a question, sent through the Inbox's press path on the worker.
nonisolated public struct Answer: Sendable, Equatable {
    public enum Action: String, Sendable { case take, reply, compactBuild = "compact_build" }
    public var questionId: String
    public var action: Action
    public var text: String
    /// The judged hash the row showed, so a changed screen refuses.
    public var hash: String
    public var workspace: String
    /// On a Codex question, this press's own id; nil on Claude's, whose press goes as it always did.
    public var press: String?
    /// What the row showed you, which `retry` holds the reread question to.
    public var ask: String?
    public var recommendation: String?
    /// A reply's files and the session's Mac. `Paradev.placing` puts them there and names them in the text.
    public var files: [URL] = []
    public var unchecked: [PossibleCopy] = []
    public var mac: Mac?
    /// The suggested answer a reply came from, which the Inbox holds it to.
    public var suggested: Suggestions.Pick?

    public init(questionId: String, action: Action, text: String = "", hash: String, workspace: String, press: String? = nil) {
        self.press = press
        self.questionId = questionId
        self.action = action
        self.text = text
        self.hash = hash
        self.workspace = workspace
    }

    /// `POST /act`'s body, plus the launcher's source.
    public var body: [String: String] {
        var body = ["id": questionId, "action": action.rawValue, "hash": hash, "source": "launcher"]
        if action == .reply { body["text"] = text }
        if let press { body["press"] = press }
        return body
    }

    /// The body as it's sent. `queue` says this launcher knows a queued answer from a sent one.
    var json: String {
        var body: [String: Any] = body
        if press != nil { body["queue"] = true }
        if let suggested { body["suggested"] = ["set": suggested.set, "n": suggested.n, "edited": suggested.edited] as [String: Any] }
        return String(decoding: (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
    }
}

/// Why a press on a Claude question didn't go in.
nonisolated public struct ActRefusal: Error, Equatable, Sendable {
    public var reason: String
    /// Nobody answered, or the send didn't confirm.
    public var mayHaveArrived: Bool

    public init(_ reason: String, mayHaveArrived: Bool = false) {
        self.reason = reason
        self.mayHaveArrived = mayHaveArrived
    }

    /// What you read.
    public var line: String {
        mayHaveArrived ? "May have been sent (\(reason)). Look in the session before you send it again" : reason
    }

    /// For the app's log, without the reason: the Inbox's can quote the question.
    public var outcome: String { mayHaveArrived ? "may have been sent" : "not sent" }
}

/// The stage hook's `priority` command, run on the workspace's Mac, so the hook stays the only writer of the name,
/// and its read-only `facts` command.
nonisolated public struct StageHook: Sendable {
    /// From the home folder, where both a local run and ssh's remote shell start.
    public static let script = ".claude/hooks/session-stage.py"
    /// Where Fleet's own `hooks/install.sh` puts it.
    static let fleetScript = ".claude/hooks/fleet/session-stage.py"
    public var runner: any CommandRunner
    public var here: Mac
    /// This Mac's hook, from the home folder; nil when it has none.
    var installed: @Sendable () -> String?

    public init(runner: any CommandRunner, here: Mac, installed: @escaping @Sendable () -> String? = { script }) {
        self.runner = runner
        self.here = here
        self.installed = installed
    }

    /// The first of the two that's there. Asked at each run, since the hook can be installed while the launcher runs.
    public static func find(in home: String = NSHomeDirectory()) -> String? {
        [script, fleetScript].first { FileManager.default.fileExists(atPath: home + "/" + $0) }
    }

    /// Whether this Mac has no hook to ask.
    var missing: Bool { installed() == nil }

    /// Runs one of the commands below. Without the hook nothing runs here: on a Mac without Apple's developer tools,
    /// `/usr/bin/python3` opens the prompt to install them.
    func ask(_ command: (String, [String]), on mac: Mac, timeout: TimeInterval) async -> CommandResult {
        if mac == here, missing { return CommandResult(code: 127, stderr: "the stage hook isn't installed on this Mac") }
        return await runner.run(command.0, command.1, timeout: timeout)
    }

    /// `python3 session-stage.py priority <urgent|high|normal> --workspace <id> --json`, here or over ssh, quoted as
    /// `InboxClient.command` does.
    public func command(_ level: Priority?, workspace: String, on mac: Mac) -> (String, [String]) {
        run(["priority", Priority.word(level), "--workspace", workspace, "--json"], on: mac)
    }

    func run(_ arguments: [String], on mac: Mac) -> (String, [String]) {
        guard mac != here else { return ("/usr/bin/python3", [NSHomeDirectory() + "/" + (installed() ?? Self.script)] + arguments) }
        let remote = (["/usr/bin/python3", Self.script] + arguments).map(Shell.quote).joined(separator: " ")
        return ("/usr/bin/ssh", ["-o", "BatchMode=yes", "-o", "ConnectTimeout=\(Self.connectTimeout)", mac.sshAlias, remote])
    }

    /// Over a slow link an ssh to a busy worker can take tens of seconds. With a shorter limit every read of it can fail,
    /// and then the notices the hook couldn't send are never recovered.
    public static let factsTimeout: TimeInterval = 30
    /// ssh's own bound on the connection and its banner, inside `factsTimeout`.
    static let connectTimeout = 15
    static let factsLimit = 200

    /// An id the facts command takes: 1 to 80 of `[A-Za-z0-9_-]`, as the hook's `SAFE_ID`.
    static func safe(_ id: String) -> Bool {
        (1...80).contains(id.count) && id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-") }
    }

    /// `python3 session-stage.py facts <ids…>`: the hook's facts for every marked workspace of `mac`, and for these ids.
    public func factsCommand(ids: [String], on mac: Mac) -> (String, [String]) {
        let ids = ids.filter(Self.safe).prefix(Self.factsLimit)
        return run(["facts"] + ids, on: mac)
    }

    /// The hook's facts on `mac` (Urgent.swift's `HookFacts`), nil when the run failed or printed something else: an
    /// older hook prints nothing.
    public func facts(on mac: Mac, ids: [String]) async -> HookFacts? {
        let result = await ask(factsCommand(ids: ids, on: mac), on: mac, timeout: Self.factsTimeout)
        guard result.ok else { return nil }
        return try? JSONDecoder().decode(HookFacts.self, from: result.stdout)
    }

    /// What the hook did: the name and folder it wrote, or why the mark isn't set.
    public enum Outcome: Equatable, Sendable {
        case renamed(name: String, tags: String?)
        case failed(String)
    }

    public static let timeout: TimeInterval = 90

    /// Sets the mark. Only a JSON line naming this workspace and this level counts as set: an older hook exits 0 on a
    /// command it doesn't know, having changed nothing.
    public func set(_ level: Priority?, workspace: String, on mac: Mac) async -> Outcome {
        let result = await ask(command(level, workspace: workspace, on: mac), on: mac, timeout: Self.timeout)
        if result.timedOut { return .failed("the hook on \(mac.label) didn't finish in \(Int(Self.timeout)) s") }
        guard result.ok else { return .failed(result.reason) }
        return Self.confirmation(result.output, level: level, workspace: workspace)
            ?? .failed("the hook on \(mac.label) didn't confirm it; it may predate the priority command")
    }

    /// The contract's line: `{"ws": "<id>", "priority": "urgent"|"high"|null, "name": "<name>", "tags": "<tag>"}`.
    /// The hook prints the folder it wrote or the one already there; null means none. Anything else isn't the line.
    static func confirmation(_ output: String, level: Priority?, workspace: String) -> Outcome? {
        let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard lines.count == 1, let object = try? JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any],
              object["ws"] as? String == workspace,
              let name = object["name"] as? String, !name.isEmpty else { return nil }
        switch (object["priority"], level) {
        case (let word as String, let level?) where word == level.rawValue: break
        case (is NSNull, nil): break
        default: return nil
        }
        switch object["tags"] {
        case let tags as String: return .renamed(name: name, tags: tags)
        case is NSNull: return .renamed(name: name, tags: nil)
        default: return nil
        }
    }
}

/// Runs priority changes one workspace at a time, so the last pick wins. Two calls in flight for one workspace could
/// reach the hook in either order and leave the older pick saved; a pick made while one runs waits for it, and a newer
/// pick replaces one already waiting.
public final class PriorityChanges {
    public typealias Report = @MainActor (_ level: Priority?, _ mac: Mac, _ outcome: StageHook.Outcome) async -> Void

    private let hook: StageHook
    private var running: Set<String> = []
    private var waiting: [String: (level: Priority?, mac: Mac)] = [:]

    public init(hook: StageHook) { self.hook = hook }

    /// Sets the mark and reports how each run went. While a change runs for this workspace, this one waits behind it
    /// and returns at once; the call already running runs it next.
    public func set(_ level: Priority?, workspace: String, on mac: Mac, report: @escaping Report) async {
        let key = mac.hostId + "|" + workspace
        guard !running.contains(key) else {
            waiting[key] = (level, mac)
            return
        }
        running.insert(key)
        defer { running.remove(key) }
        var next: (level: Priority?, mac: Mac)? = (level, mac)
        while let pick = next {
            let outcome = await hook.set(pick.level, workspace: workspace, on: pick.mac)
            await report(pick.level, pick.mac, outcome)
            next = waiting.removeValue(forKey: key)
        }
    }
}

/// A made-up queue for `--snapshot --queue-fixture <json>`, so a Verify page can draw rows no live Mac has:
/// `{"workspaces": [{"mac": "Shed", "id": "w1", "name": "🚨 👀 🧪 Name", "tags": "📌 Pinned", "minutes_ago": 25,
/// "question": {"id": "q1", "stage": "review", "ask": "…", "hash": "h1"}}]}`. `mac` is a hosts.json label or key,
/// else this Mac; `question` takes `Ask`'s fields, its host and workspace filled in. `type` beside
/// them is the session's type ("bug").
nonisolated public struct QueueFixture: Decodable, Sendable {
    struct Entry: Decodable, Sendable {
        var mac: String?
        var id: String
        var name: String
        var tags: String?
        var minutesAgo: Double?
        var question: Ask?
        var type: String?
        /// Your prompts and the agent's replies, a line each.
        var prompts: String?
        var said: String?

        enum CodingKeys: String, CodingKey {
            case mac, id, name, tags, question, type, prompts, said
            case minutesAgo = "minutes_ago"
        }
    }

    var workspaces: [Entry]
    /// Presses on Codex questions the launcher keeps (`KeptPress`). `workspace` may be an entry's id, whose row it's then of.
    var kept: [KeptPress]?

    /// The kept presses, each on its entry's row.
    public func presses(hosts: Hosts) -> [KeptPress] {
        (kept ?? []).map { kept in
            guard let entry = workspaces.first(where: { $0.id == kept.workspace }) else { return kept }
            let mac = hosts.all.first { $0.label == entry.mac || $0.key == entry.mac } ?? hosts.here
            var kept = kept
            (kept.row, kept.workspace) = (mac.hostId + "|" + entry.id, entry.name)
            return kept
        }
    }

    /// Each Mac's messages, as its hook would list them.
    public func texts(hosts: Hosts) -> [Mac: ThreadTexts] {
        Dictionary(grouping: workspaces) { entry in hosts.all.first { $0.answers(to: entry.mac) } ?? hosts.here }
            .mapValues { list in
                ThreadTexts(prompts: Dictionary(list.compactMap { e in e.prompts.map { (e.id, $0) } }, uniquingKeysWith: { a, _ in a }),
                            said: Dictionary(list.compactMap { e in e.said.map { (e.id, $0) } }, uniquingKeysWith: { a, _ in a }))
            }
    }

    /// The words `--snapshot` searches for, when the fixture has messages.
    public var search: String?

    /// Each Mac's workspaces, and the Inbox's questions and types, as a live reading would give them.
    public func reading(hosts: Hosts, now: Date) -> (workspaces: [Mac: [Workspace]], inbox: InboxReading) {
        var lists: [Mac: [Workspace]] = [:]
        var asks: [Ask] = [], types: [String: SessionType] = [:]
        for entry in workspaces {
            let mac = hosts.all.first { $0.answers(to: entry.mac) } ?? hosts.here
            var ws = Workspace(id: entry.id, name: entry.name, projectId: nil, tags: entry.tags)
            let at = now.addingTimeInterval(-(entry.minutesAgo ?? 5) * 60)
            ws.updated = at
            ws.lastActivity = at
            lists[mac, default: []].append(ws)
            types[mac.hostId + "|" + entry.id] = entry.type.flatMap(SessionType.init(rawValue:))
            if var q = entry.question {
                q.hostId = mac.hostId
                q.ws = entry.id
                q.workspace = q.workspace ?? entry.name
                asks.append(q)
            }
        }
        return (lists, InboxReading(questions: asks, types: types))
    }
}
