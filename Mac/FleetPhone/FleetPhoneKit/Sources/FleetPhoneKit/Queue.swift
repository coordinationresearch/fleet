import Foundation

public struct Queue: Equatable, Sendable {
    public var onePress: [InboxItem]
    public var lookFirst: [InboxItem]
    public var yourWords: [InboxItem]
    public var answeredToday: Int
    public var oldMacs: [OldMac]
    var spaces: [String: WorkspaceRow]

    public struct OldMac: Equatable, Sendable {
        public var host: String
        public var readAt: Date?
    }

    public init(onePress: [InboxItem] = [], lookFirst: [InboxItem] = [], yourWords: [InboxItem] = [], answeredToday: Int = 0,
                oldMacs: [OldMac] = []) {
        self.onePress = onePress
        self.lookFirst = lookFirst
        self.yourWords = yourWords
        self.answeredToday = answeredToday
        self.oldMacs = oldMacs
        self.spaces = [:]
    }

    public init(_ status: Status, now: Date? = nil, calendar: Calendar = .current) {
        let start = Tally.tonight(at: now ?? status.at ?? Date(), calendar: calendar)
        let logged = status.log.filter { entry in
            guard (entry.kind ?? "question") == "question", entry.decision == "answered" else { return false }
            guard let at = entry.at else { return true }
            return at >= start
        }
        var ids = Set(logged.compactMap(\.id))
        let unnamed = logged.filter { $0.id == nil }.count
        ids.formUnion(status.questions.filter { $0.decision == "answered" }.map(\.id))
        answeredToday = ids.count + unnamed

        guard let rows = status.workspaces else {
            (onePress, lookFirst, yourWords) = Queue.groups(status.waiting.map { InboxItem(question: $0) })
            oldMacs = []
            spaces = [:]
            return
        }
        var byQuestion: [String: WorkspaceRow] = [:]
        for row in rows { if let q = row.question { byQuestion[q] = byQuestion[q] ?? row } }
        var byIDs: [String: WorkspaceRow] = [:]
        for row in rows { byIDs[Queue.key(row.hostID, row.id)] = byIDs[Queue.key(row.hostID, row.id)] ?? row }
        var found: [String: WorkspaceRow] = [:]
        for q in status.questions {
            if let row = byQuestion[q.id] ?? q.ws.flatMap({ byIDs[Queue.key(q.hostID, $0)] }) { found[q.id] = row }
        }
        spaces = found
        let shown = Set(found.values.map { Queue.key($0.hostID, $0.id) })
        let unread = rows.filter { $0.isWaiting && !shown.contains(Queue.key($0.hostID, $0.id)) }
        (onePress, lookFirst, yourWords) = Queue.groups(
            status.waiting.map { InboxItem(question: $0, row: found[$0.id]) } + unread.map { InboxItem(row: $0) })
        let reference = now ?? status.at ?? Date()
        var newest: [String: Date] = [:]
        for row in rows { if let at = row.readAt { newest[row.host ?? "A Mac"] = max(newest[row.host ?? "A Mac"] ?? at, at) } }
        var old: [OldMac] = []
        for row in rows {
            let host = row.host ?? "A Mac"
            let late = newest[host].map { reference.timeIntervalSince($0) > Queue.oldAfter } ?? false
            if (row.old || late), !old.contains(where: { $0.host == host }) {
                old.append(OldMac(host: host, readAt: newest[host] ?? row.readAt))
            }
        }
        oldMacs = old
    }

    public init(_ status: Status, hiding hidden: Set<String>, now: Date? = nil, calendar: Calendar = .current) {
        self.init(status, now: now, calendar: calendar)
        guard !hidden.isEmpty else { return }
        onePress.removeAll { hidden.contains($0.id) }
        lookFirst.removeAll { hidden.contains($0.id) }
        yourWords.removeAll { hidden.contains($0.id) }
    }

    public static let oldAfter: TimeInterval = 5 * 60

    public func oldLines(now: Date) -> [OldLine] {
        let each = oldMacs.map { mac in
            OldLine(text: "\(mac.host) · " + (mac.readAt.map { Freshness.old(now.timeIntervalSince($0)) } ?? "old"),
                    spoken: "\(mac.host)'s sessions are from its last read" + (mac.readAt.map { " at \($0.formatted(date: .omitted, time: .shortened))" } ?? ""))
        }
        guard each.count > 2 else { return each }
        let ages = oldMacs.compactMap(\.readAt).map { now.timeIntervalSince($0) }
        let age = ages.count == each.count ? ages.max().map { "oldest " + Freshness.span($0) } : nil
        return [OldLine(text: "\(each.count) Macs · " + (age ?? "old"), spoken: each.map(\.spoken).joined(separator: ". "))]
    }

    public struct OldLine: Equatable, Sendable {
        public var text: String
        public var spoken: String
    }

    static func key(_ host: String?, _ id: String) -> String { (host ?? "") + "/" + id }

    static func groups(_ all: [InboxItem]) -> ([InboxItem], [InboxItem], [InboxItem]) {
        let take = all.filter { $0.actions.contains(.take) }
        let look = all.filter { !$0.actions.contains(.take) && $0.stage == "review" }
        let words = all.filter { !$0.actions.contains(.take) && $0.stage != "review" }
        return (ordered(take, sureFirst: true), ordered(look, sureFirst: false), ordered(words, sureFirst: false))
    }

    static func ordered(_ items: [InboxItem], sureFirst: Bool) -> [InboxItem] {
        items.enumerated().sorted { a, b in
            let (x, y) = (a.element, b.element)
            if sureFirst, x.isSure != y.isSure { return x.isSure }
            switch (x.score, y.score) {
            case let (s?, t?) where s != t: return s > t
            case (_?, nil): return true
            case (nil, _?): return false
            default: break
            }
            switch (x.since, y.since) {
            case let (s?, t?) where s != t: return s < t
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.offset < b.offset
            }
        }.map(\.element)
    }

    public var isEmpty: Bool { onePress.isEmpty && lookFirst.isEmpty && yourWords.isEmpty }

    public func current(_ item: InboxItem) -> InboxItem? {
        guard let found = (onePress + lookFirst + yourWords).first(where: { $0.id == item.id }) else { return nil }
        return found
    }

    public func waiting(in ws: String, asking question: Question?) -> InboxItem? {
        let all = onePress + lookFirst + yourWords
        if let question { return all.first { $0.question?.id == question.id } }
        return all.first { $0.question == nil && $0.row?.id == ws }
    }

    public func currentPage(_ item: InboxItem, shown: String? = nil) -> InboxItem? {
        guard let found = current(item), let now = found.pageSlug, now == item.pageSlug || now == shown else { return nil }
        return found
    }


    public func workspace(for question: Question) -> WorkspaceRow? { spaces[question.id] }

    public func links(for item: InboxItem) -> RowLinks {
        if let question = item.question { return links(for: question) }
        guard let row = item.row else { return RowLinks() }
        var links = row.links
        if links.screen == nil { links.screen = AppLink.screen(row.host) }
        return links
    }

    public func links(for question: Question) -> RowLinks {
        if let row = spaces[question.id] {
            var links = row.links
            if links.screen == nil { links.screen = AppLink.screen(question.host) }
            return links
        }
        return RowLinks(session: AppLink.session(question.ws), screen: AppLink.screen(question.host))
    }
}

public struct InboxItem: Equatable, Sendable, Identifiable {
    public var question: Question?
    public var row: WorkspaceRow?

    public init(question: Question? = nil, row: WorkspaceRow? = nil) {
        self.question = question
        self.row = row
    }

    public var id: String { question?.id ?? "ws/" + Queue.key(row?.hostID, row?.id ?? "") }

    public var name: String {
        for n in [row?.name, question?.workspace] {
            if let n = n?.trimmingCharacters(in: .whitespaces), !n.isEmpty { return n }
        }
        return "A session"
    }

    public var host: String? { question?.host ?? row?.host }
    public var stage: String? { question?.stage ?? row?.stage }
    public var ask: String? { question?.ask ?? row?.line }
    public var isHeld: Bool { question?.isHeld ?? false }
    public var isSure: Bool { question?.isSure ?? false }
    public var score: Double? { question?.score.flatMap { $0.isFinite ? $0 : nil } }
    public var actions: [Action] { question?.actions ?? [] }

    public static let changedLine = "This question changed or was answered. Close this to see what waits now."
    public static let pageChangedLine = "This question has a newer page. Close this and open it again."
    public static let pageLoadingLine = "The page is still loading."
    public static let pageUncheckedLine = "Couldn't check this is still the newest page. Try again."
    public static let noReplyLine = "Reply isn't offered for this question now. Your words stay here to copy."

    public var offersReply: Bool { question != nil && actions.contains(.reply) }

    public var pageSlug: String? {
        guard let s = row?.stage ?? stage, WorkspaceRow.pageStages.contains(s), let slug = row?.page?.slug, !slug.isEmpty
        else { return nil }
        return slug
    }

    public var since: Date? { row?.waitSince ?? question?.waitingSince ?? row?.waitingSince }

    public var session: SessionTarget? { SessionTarget(ws: row?.id ?? question?.ws, name: name, host: host) }

    public func facts(now: Date) -> String {
        let age = since.flatMap { Age.text(now.timeIntervalSince($0)) }
        return [host, stage == "grill" ? "Grill" : nil, isHeld ? "Held" : nil, age]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

public enum Age {
    static let steps = [1, 2, 3, 4, 5, 10, 15, 20, 30, 45]

    public static func text(_ seconds: TimeInterval) -> String? {
        guard seconds.isFinite, seconds >= 60, seconds / 60 < Double(Int.max / 2) else { return nil }
        let minutes = Int(seconds / 60)
        if minutes < 60 { return steps.last { $0 <= minutes }.map { "\($0)m" } }
        return minutes < 1440 ? "\(hours(Double(minutes)))h" : "\(minutes / 1440)d"
    }

    public static func hours(_ minutes: Double, _ rule: FloatingPointRoundingRule = .down) -> String {
        let tenths = (minutes / 6).rounded(rule)
        return tenths < 100 ? String(format: "%g", tenths / 10) : "\(Int((minutes / 60).rounded(rule)))"
    }
}
