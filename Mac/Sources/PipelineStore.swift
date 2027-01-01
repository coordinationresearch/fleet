import Foundation
import Observation

/// One reading of fleet.py (cloudboard/fleet.py): merges per hour in each project with "lands", the land queue, agents
/// by place, each Mac's load, the cloud sessions, and the tools this Mac lacks.
struct PipelineReading: Codable, Equatable {
    struct Merges: Codable, Equatable {
        var hours: [Int]
        var last_hour: [Int]
        /// Each PR merge's Unix time over the last 24 hours; nil from a fleet.py older than 2026-11-26.
        var merged_at: [Double]?
        var stale: Bool?
        /// For Other: each project with its commits in the last 24 hours.
        var repos: [String: Int]?
        /// For Other: each project's commit times; nil from a fleet.py older than 2026-11-26.
        var by_repo: [String: [Double]]?
    }
    struct Batch: Codable, Equatable {
        var lead: Int?
        var prs: [Int]
        var step: String
        var age_min: Int
    }
    struct Waiting: Codable, Equatable {
        var pr: Int
        var branch: String
        var age_min: Int
    }
    struct Queue: Codable, Equatable {
        var stopped: Bool
        var batch: Batch?
        var waiting: [Waiting]
        /// The Mac the queue lands on when it didn't answer: with no batch read, what's landing is unknown.
        var missing: [String]? = nil
    }
    struct Agent: Codable, Equatable {
        var name: String
        var project: String
        var state: String?
    }
    struct Agents: Codable, Equatable {
        var working: [Agent]
        var waiting: [Agent]
        var idle: Int
    }
    struct Load: Codable, Equatable {
        var per_core: Double?
        var cores: Int?
        var free_gb: Double?
        var swap_gb: Double?
    }
    struct Cloud: Codable, Equatable, Identifiable {
        var repo: String
        var slug: String
        var state: String
        var flag: String
        /// Running in the cloud now as Live counts it: a check under way, or a build that hasn't pushed, for up
        /// to 3 hours even once it reads stuck. Readings from before 2026-11-25 lack it.
        var building: Bool?
        var age: Int?
        var account: String
        var url: String
        var pr_url: String
        var branch: String?
        var started: String?
        var pushed: String?
        var title: String?
        var summary: String?
        var id: String { repo + slug }
        var link: URL? { URL(string: pr_url.isEmpty ? url : pr_url) }
    }

    var at: String
    var merges: [String: Merges]
    var queue: Queue
    var agents: [String: Agents?]
    var load: [String: Load]
    var cloud: [Cloud]
    /// The tools this Mac lacks ("gh", "ParaDev"), whose readings fleet.py left out; nil from a fleet.py older than
    /// 2026-12-18.
    var absent: [String]? = nil

    /// Whether this Mac has `tool`, as fleet.py found it.
    func has(_ tool: String) -> Bool { !(absent ?? []).contains(tool) }

    /// Merges per hour, oldest first: both repos' PRs and every other project's lands (Other), as the chart stacks
    /// them; the last slot is the last 60 minutes.
    var hours: [Int] {
        let all = merges.values.map(\.hours)
        guard let n = all.map(\.count).max() else { return [] }
        return (0..<n).map { i in all.reduce(0) { $0 + ($1.indices.contains(i) ? $1[i] : 0) } }
    }
    /// Nil while GitHub doesn't answer for one of the projects: its merges since the last read aren't known.
    var lastHour: Int? { merges.values.contains { $0.stale == true } ? nil : hours.last ?? 0 }
    /// What the menu bar item says aloud, where it draws a dash for an unknown count.
    var landsSpoken: String { lastHour.map { "\($0) landed in the last hour, \(dayTotal) in 24 hours." } ?? "Lands in the last hour: unknown." }

    /// PR merges and lands in the last `seconds` (24 hours at most): from merge times when fleet.py sends them,
    /// else from whole hours, and nil under an hour without merge times.
    func merged(within seconds: TimeInterval, now: Date = .now) -> Int? {
        let prs = merges.values
        if prs.allSatisfy({ $0.merged_at != nil }) {
            let since = now.timeIntervalSince1970 - seconds
            return prs.reduce(0) { $0 + ($1.merged_at ?? []).filter { $0 > since }.count }
        }
        return seconds < 3600 ? nil : hours.suffix(Int(seconds / 3600)).reduce(0, +)
    }

    /// One repo's PR merges in the last `seconds`, from its merge times; nil without them.
    func merged(_ repo: String, within seconds: TimeInterval, now: Date = .now) -> Int? {
        let since = now.timeIntervalSince1970 - seconds
        return merges[repo]?.merged_at.map { $0.filter { $0 > since }.count }
    }

    /// One repo's merges in `count` slots of `size` seconds ending now, oldest first; nil without merge times.
    func slots(_ repo: String, size: TimeInterval, count: Int, now: Date = .now) -> [Int]? {
        merges[repo]?.merged_at.map { Self.slots($0, size: size, count: count, now: now) }
    }

    static func slots(_ stamps: [Double], size: TimeInterval, count: Int, now: Date = .now) -> [Int] {
        var out = Array(repeating: 0, count: count)
        for t in stamps {
            let i = count - 1 - Int((now.timeIntervalSince1970 - t) / size)
            if out.indices.contains(i) { out[i] += 1 }
        }
        return out
    }
    var dayTotal: Int { hours.reduce(0, +) }
    func hours(_ repo: String) -> [Int] { merges[repo]?.hours ?? [] }

    var building: [Cloud] { cloud.filter { $0.flag == "working" } }
    /// Cloud sessions running now, which Live's cloud band and the header's session count use.
    var running: [Cloud] { cloud.filter { $0.building ?? ($0.flag == "working") } }
    var toLand: [Cloud] { cloud.filter { $0.flag == "review" } }
    var stuck: [Cloud] { cloud.filter { $0.flag == "look" } }
    func place(_ name: String) -> Agents? { agents[name] ?? nil }
    var working: Int { agents.values.reduce(0) { $0 + ($1?.working.count ?? 0) } }
    /// Something a person should look at: the queue stopped or a cloud session stuck.
    var alarm: Bool { queue.stopped || !stuck.isEmpty }

    /// The batch's step in a word or two: typing, tc, merge, setup, iPhone tests (some merged, the rest wait on them), check.
    static func step(_ s: String) -> String {
        for (word, short) in [("typing", "typing"), ("typecheck", "tc"), ("merging", "merge"), ("setup", "setup"), ("iPhone", "iPhone tests"), ("check", "check")]
        where s.contains(word) { return short }
        return s.split(separator: " ").first.map(String.init) ?? "?"
    }
}

/// Reads fleet.py every 2 minutes in the background. A failed read keeps the
/// last good one.
@MainActor
@Observable
final class PipelineStore {
    private(set) var reading: PipelineReading?
    private(set) var updatedAt: Date?
    private(set) var refreshing = false
    private(set) var problem: String?
    /// Merges per hour over 90 days, for the merge chart's longer ranges; read every 10 minutes. A failed read keeps
    /// the last one and its time, as blockers does.
    private(set) var history: MergeHistory?
    private(set) var historyAt: Date?
    private(set) var historyFailed = false
    /// How long changes take to land, by stage (flow.py), read with the merge history, kept the same way.
    private(set) var flow: FlowReading?
    private(set) var flowAt: Date?
    private(set) var flowFailed = false
    /// What held the sessions up (blockers.py), read with the merge history. A failed read keeps the last one and
    /// its time, so the popover shows its age.
    private(set) var blockers: BlockersReading?
    private(set) var blockersAt: Date?
    private(set) var blockersFailed = false
    /// Sessions waiting on him now, read with each refresh. A read that didn't happen keeps the last one until its
    /// `until`, then the item and the popover show it as unknown; one where blockers.py named a Mac it couldn't count
    /// shows unknown at once, since the script already held that Mac as long as it should.
    private(set) var waiting: WaitingNow?
    /// The Macs the last read couldn't count, for the popover; empty after a good read.
    private(set) var waitingUnread: [String] = []
    /// Every workspace on each Mac, from the waiting count's read, and when it came (the popover's Workspaces).
    private(set) var workspaces: [WaitingNow.MacWorkspaces]?
    private(set) var workspacesAt: Date?
    #if DEBUG || FLEET_PUBLIC
    /// Whether the last read had no lists. Only a paired iPhone is told (PhoneParts.swift).
    private(set) var workspacesFailed = false
    #endif
    /// The waiting reading while it's fresh, for the menu bar item.
    var waitingNow: WaitingNow? { waiting?.fresh() == true ? waiting : nil }
    /// What the popover shows beside it; nil where nothing has tried to read the count (the phone, an invented sample),
    /// which shows the blockers reading's.
    var waitingRead: WaitingNow.Read? {
        if let waitingNow { return .now(waitingNow) }
        return waiting == nil && waitingUnread.isEmpty ? nil : .unknown(waitingUnread)
    }
    /// Sessions started on every Mac, by hour over 7 days and by day over 26 weeks, from starts.py on each Mac;
    /// read at start and when the popover opens, at most every 2 minutes. A read no Mac answered keeps the last one.
    private(set) var sessions: SessionHours?
    private(set) var sessionDays: SessionDays?
    /// Every start behind those, for the hover's day detail.
    private(set) var starts: [SessionStart] = []
    /// When the last read any Mac answered ran, which Macs (hosts.json names) answered it, and whether the read after
    /// it got no answer at all.
    private(set) var sessionsAt: Date?
    private(set) var sessionMacs: [String] = []
    private(set) var sessionsFailed = false
    /// What that read left out of Codex's sessions.
    private(set) var sessionsCodex: CodexStarts?
    @ObservationIgnored private var sessionsReadAt: Date?
    /// Agents at work and spend, minute by minute, on every Mac; read every 30 seconds.
    let live = LiveStore()
    private var timer: Timer?
    private var historyTimer: Timer?
    /// Every fleet.py reading, forever, in Archive.pipeline.
    @ObservationIgnored private let log: ReadingLog? = Archive.records ? ReadingLog(Archive.pipeline, every: 0) : nil

    /// fleet.py, bundled beside merges.py and flow.py.
    static let script = Bundle.main.path(forResource: "fleet", ofType: "py") ?? "fleet.py"
    /// fleet.py's cache under its public name, so a public build beside the private one never shows the other's reading.
    static let cache = Readers.home.appendingPathComponent(".local/state/fleet/public-last.json")
    #if os(macOS)
    /// Whether ParaDev's command line is where fleet.py and blockers.py look for it.
    static var hasParadev: Bool { hasParadev(in: Readers.home) }
    /// Its folder moved from ~/.superset to ~/.paradev, and a Mac set up since has only the new one.
    nonisolated static func hasParadev(in home: URL) -> Bool {
        [".superset", ".paradev"].contains { FileManager.default.isExecutableFile(atPath: home.appendingPathComponent($0 + "/bin/paradev").path) }
    }
    #else
    static var hasParadev: Bool { true }
    #endif

    init() {
        // Show the last reading at once; fleet.py takes about 40 seconds.
        if let data = try? Data(contentsOf: Self.cache), let r = try? JSONDecoder().decode(PipelineReading.self, from: data) {
            reading = r
            updatedAt = (try? Self.cache.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
    }

    func start() {
        live.seedCloud()
        live.start()
        Task { await refresh() }
        timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
        Task { await readHistory() }
        Task { await readSessions() }
        historyTimer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.readHistory() }
        }
    }


    private var readingHistory = false

    func readHistory() async {
        guard !readingHistory else { return }
        readingHistory = true
        defer { readingHistory = false }
        async let f = FlowReading.read()
        async let b = BlockersReading.read()
        if let h = await MergeHistory.read() {
            if h != history { rolling { history = h } }
            historyAt = .now
            historyFailed = false
        } else {
            historyFailed = true
        }
        if let f = await f {
            if f != flow { rolling { flow = f } }
            flowAt = .now
            flowFailed = false
        } else {
            flowFailed = true
        }
        if let b = await b {
            if b != blockers { rolling { blockers = b } }
            blockersAt = .now
            blockersFailed = false
        } else {
            blockersFailed = true
        }
    }


    func readSessions(ifOlderThan age: TimeInterval = 0) async {
        if let at = sessionsReadAt, Date.now.timeIntervalSince(at) < age { return }
        sessionsReadAt = .now
        let cal = Calendar.current
        let thisWeek = cal.dateInterval(of: .weekOfYear, for: .now)?.start ?? cal.startOfDay(for: .now)
        guard let read = await SessionReading.read(since: cal.date(byAdding: .weekOfYear, value: -25, to: thisWeek)!) else {
            sessionsFailed = true
            return
        }
        sessionsFailed = false
        let starts = read.starts
        let h = SessionHours.from(starts, now: .now), d = SessionDays.from(starts, now: .now)
        if h != sessions || d != sessionDays || starts != self.starts { rolling { sessions = h; sessionDays = d; self.starts = starts } }
        sessionsAt = .now
        if read.macs != sessionMacs { sessionMacs = read.macs }
        if read.codex != sessionsCodex { sessionsCodex = read.codex }
    }

    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        // Shown as soon as it's read, in about 3 seconds: waiting for fleet.py left the item's dash up after each launch.
        async let waitingRead: Void = readWaiting()
        let fleet = await Readers.run("/usr/bin/env", ["python3", Self.script], timeout: 150)
        await waitingRead
        readFleet(fleet)
    }


    private func readFleet(_ fleet: Data?) {
        guard let data = fleet else {
            problem = "Couldn't run fleet.py"
            return
        }
        do {
            let r = try JSONDecoder().decode(PipelineReading.self, from: data)
            rolling { reading = r }
            live.noteCloud(r.running.count, at: .now)
            updatedAt = .now
            problem = nil
            log?.add(data)
        } catch {
            problem = "fleet.py printed something unexpected"
        }
    }


    /// Without ParaDev there's no count to read: the menu bar's pair and the popover's Workspaces stay hidden
    /// (the reading's `absent`), rather than showing it unknown.
    func readWaiting() async {
        guard Self.hasParadev else { return }
        let data = await WaitingNow.run()
        showWaiting(WaitingNow.parse(data))
        showWorkspaces(WaitingNow.lists(data))
    }

    /// A read with lists replaces the last ones and its time; one without keeps them, and the popover says how old.
    func showWorkspaces(_ macs: [WaitingNow.MacWorkspaces]?, at: Date = .now) {
        #if DEBUG || FLEET_PUBLIC
        if workspacesFailed != (macs == nil) { workspacesFailed = macs == nil }
        #endif
        guard let macs else { return }
        if macs != workspaces { workspaces = macs }
        workspacesAt = at
    }

    func showWaiting(_ read: WaitingNow.Read) {
        switch read {
        case .now(let w):
            if w != waiting { waiting = w }
            if !waitingUnread.isEmpty { waitingUnread = [] }
        case .unknown(let macs):
            if read.judged && waiting != nil { waiting = nil }
            if macs != waitingUnread { waitingUnread = macs }
        }
    }

}

extension PipelineStore {
    /// What the Pipeline popover and item read each refresh, as one value: the feed's `pipeline` part
    /// (docs/plans/fleet-iphone.md, Contracts). fleet.py's reading, Live, the land queue (backlog), Blockers
    /// (blockers) and Leverage, each dated: `updatedAt`, `live.readAt`, `backlogAt`, `blockersAt` and `leverageAt`,
    /// with a failed read's flag beside its time.
    /// A stored property in neither this, `HistoryState` nor `localOnly` fails a test.
    struct State: Codable, Equatable {
        var reading: PipelineReading?
        var updatedAt: Date?
        var problem: String?
        var blockers: BlockersReading?
        var blockersAt: Date?
        var blockersFailed: Bool
        var live: LiveStore.State
    }

    /// The slower reads, the feed's `pipeline-history` part: the merge history, Flow and Sessions, each with the time
    /// of its last good read, and for Sessions the Macs that answered it.
    struct HistoryState: Codable, Equatable {
        var history: MergeHistory?
        var historyAt: Date?
        var historyFailed: Bool
        var flow: FlowReading?
        var flowAt: Date?
        var flowFailed: Bool
        var sessions: SessionHours?
        var sessionDays: SessionDays?
        var starts: [SessionStart]
        var sessionsAt: Date?
        var sessionMacs: [String]
        var sessionsFailed: Bool
        /// Nil in a feed from before it was counted.
        var sessionsCodex: CodexStarts? = nil
    }

    /// What reads on this Mac: the timers, the archive, the guards and clocks on each read, and the waiting count.
    static let localOnly: Set<String> = [
        "refreshing", "sessionsReadAt", "timer", "historyTimer", "log", "readingHistory",
        "waiting", "waitingUnread", "workspaces", "workspacesAt", "workspacesFailed",
    ]

    var state: State {
        State(reading: reading, updatedAt: updatedAt, problem: problem, blockers: blockers, blockersAt: blockersAt,
              blockersFailed: blockersFailed, live: live.state)
    }

    var historyState: HistoryState {
        HistoryState(history: history, historyAt: historyAt, historyFailed: historyFailed, flow: flow, flowAt: flowAt,
                     flowFailed: flowFailed, sessions: sessions, sessionDays: sessionDays, starts: starts, sessionsAt: sessionsAt,
                     sessionMacs: sessionMacs, sessionsFailed: sessionsFailed, sessionsCodex: sessionsCodex)
    }

    /// Shows a reading taken elsewhere. It runs nothing and archives nothing.
    func apply(_ s: State) {
        if s.reading != reading { rolling { reading = s.reading } }
        updatedAt = s.updatedAt
        problem = s.problem
        if s.blockers != blockers { rolling { blockers = s.blockers } }
        blockersAt = s.blockersAt
        blockersFailed = s.blockersFailed
        live.apply(s.live)
    }

    func apply(_ h: HistoryState) {
        if h.history != history { rolling { history = h.history } }
        historyAt = h.historyAt
        historyFailed = h.historyFailed
        if h.flow != flow { rolling { flow = h.flow } }
        flowAt = h.flowAt
        flowFailed = h.flowFailed
        if h.sessions != sessions || h.sessionDays != sessionDays || h.starts != starts {
            rolling {
                sessions = h.sessions
                sessionDays = h.sessionDays
                starts = h.starts
            }
        }
        sessionsAt = h.sessionsAt
        if h.sessionMacs != sessionMacs { sessionMacs = h.sessionMacs }
        sessionsFailed = h.sessionsFailed
        if h.sessionsCodex != sessionsCodex { sessionsCodex = h.sessionsCodex }
    }

}

extension PipelineStore.HistoryState {
    private enum Keys: String, CodingKey {
        case history, historyAt, historyFailed, flow, flowAt, flowFailed, sessions, sessionDays, starts, sessionsAt, sessionMacs,
             sessionsFailed, sessionsCodex
    }

    /// `starts` as counts: a week holds 10,000 or more starts, each 40 bytes as an object, and starts.py dates them to
    /// the hour. So the Macs' names are listed once and each start time, kind and Mac is one row of
    /// [epoch seconds, kind, the Mac's place in `macs`, how many].
    private struct Counted: Codable {
        var macs: [String]
        var rows: [[Int]]
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        history = try c.decodeIfPresent(MergeHistory.self, forKey: .history)
        historyAt = try c.decodeIfPresent(Date.self, forKey: .historyAt)
        historyFailed = try c.decode(Bool.self, forKey: .historyFailed)
        flow = try c.decodeIfPresent(FlowReading.self, forKey: .flow)
        flowAt = try c.decodeIfPresent(Date.self, forKey: .flowAt)
        flowFailed = try c.decode(Bool.self, forKey: .flowFailed)
        sessions = try c.decodeIfPresent(SessionHours.self, forKey: .sessions)
        sessionDays = try c.decodeIfPresent(SessionDays.self, forKey: .sessionDays)
        sessionsAt = try c.decodeIfPresent(Date.self, forKey: .sessionsAt)
        sessionMacs = try c.decode([String].self, forKey: .sessionMacs)
        sessionsFailed = try c.decode(Bool.self, forKey: .sessionsFailed)
        sessionsCodex = try c.decodeIfPresent(CodexStarts.self, forKey: .sessionsCodex)
        let counted = try c.decode(Counted.self, forKey: .starts)
        var starts: [SessionStart] = []
        for row in counted.rows {
            guard row.count == 4, let kind = SessionKind(rawValue: row[1]), counted.macs.indices.contains(row[2]), (1...1_000_000).contains(row[3])
            else { throw DecodingError.dataCorruptedError(forKey: .starts, in: c, debugDescription: "a start row isn't [time, kind, Mac, count]") }
            let start = SessionStart(at: Date(timeIntervalSince1970: Double(row[0])), kind: kind, mac: counted.macs[row[2]])
            starts.append(contentsOf: repeatElement(start, count: row[3]))
        }
        self.starts = SessionStart.canonical(starts)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encodeIfPresent(history, forKey: .history)
        try c.encodeIfPresent(historyAt, forKey: .historyAt)
        try c.encode(historyFailed, forKey: .historyFailed)
        try c.encodeIfPresent(flow, forKey: .flow)
        try c.encodeIfPresent(flowAt, forKey: .flowAt)
        try c.encode(flowFailed, forKey: .flowFailed)
        try c.encodeIfPresent(sessions, forKey: .sessions)
        try c.encodeIfPresent(sessionDays, forKey: .sessionDays)
        try c.encodeIfPresent(sessionsAt, forKey: .sessionsAt)
        try c.encode(sessionMacs, forKey: .sessionMacs)
        try c.encode(sessionsFailed, forKey: .sessionsFailed)
        try c.encodeIfPresent(sessionsCodex, forKey: .sessionsCodex)
        var macs: [String] = [], place: [String: Int] = [:], rows: [[Int]] = []
        for s in SessionStart.canonical(starts) {
            let mac: Int
            if let i = place[s.mac] {
                mac = i
            } else {
                mac = macs.count
                place[s.mac] = mac
                macs.append(s.mac)
            }
            let key = [Int(s.at.timeIntervalSince1970), s.kind.rawValue, mac]
            if let last = rows.last, Array(last.prefix(3)) == key { rows[rows.count - 1][3] += 1 } else { rows.append(key + [1]) }
        }
        try c.encode(Counted(macs: macs, rows: rows), forKey: .starts)
    }
}
