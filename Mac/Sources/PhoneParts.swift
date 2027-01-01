// What a paired iPhone is sent, made from the stores this Mac's own popovers show. Not in the private app's Release build:
// see PhoneLink/PhoneListener.swift, which only ever gets the finished bytes.
#if DEBUG || FLEET_PUBLIC
import Foundation

/// The `hello` part: which Mac this is, where it answers now, and what it found to read.
struct HelloPart: Codable, Equatable, Sendable {
    /// Fleet's version, such as "0.7.1".
    var fleet: String
    var mac: String
    /// Its `.local` name and the addresses a phone can reach, for a phone that paired on another network.
    var addresses: [String]
    var tools: Tools

    /// A section with nothing in it says which of these is missing.
    struct Tools: Codable, Equatable, Sendable {
        var codexbar: Bool
        /// What reads the Macs: the collector with its list of Macs, or the one inside Fleet that reads this Mac.
        var collector: Bool
        var paradev: Bool
        /// Fleet's stage hook for Claude Code, which says what each session waits on.
        var stageHook: Bool
        var gh: Bool

        enum CodingKeys: String, CodingKey { case codexbar, collector, paradev, stageHook = "stage_hook", gh }
    }
}

#if os(macOS)
import Observation
import SystemConfiguration

/// Every part's state at one moment. A part whose store hasn't read yet is nil, and isn't sent.
struct PhoneStates: Equatable, Sendable {
    var hello: HelloPart
    var waiting: WaitingPart?
    var waitingAt: Date?
    var waitingFailed = false
    var glance: Glance
    var macs: MacsStore.State
    var macsHistory: MacsStore.History
    /// Nil on a Mac without a battery.
    var battery: BatteryStore.State?
    var quotas: QuotasStore.State
    var pipeline: PipelineStore.State
    var pipelineHistory: PipelineStore.HistoryState
    /// The Macs the Pipeline item counts sessions on.
    var hosts: [Host]

    /// What `part` would send, with its time; nil until its store has read.
    func job(_ part: PhonePart, now: Date) -> Feed.Job? {
        func job(_ at: Double?, _ problem: String? = nil, _ states: [any Encodable & Sendable]) -> Feed.Job? {
            guard let at, at.isFinite else { return nil }
            return Feed.Job(part: part.rawValue, at: at, problem: problem.map { PhoneClean.error($0) }, states: states)
        }
        switch part {
        case .hello:
            return job(now.timeIntervalSince1970, nil, [hello])
        case .waiting:
            return waiting.flatMap {
                let (list, left) = PhoneClean.waiting($0).fitting()
                let problems = [waitingFailed ? "blockers.py didn't answer: Workspaces is the last read" : nil,
                                left > 0 ? "The list is too long to send whole, and \(left.formatted()) sessions aren't in it" : nil].compactMap { $0 }
                return job(waitingAt?.timeIntervalSince1970, problems.isEmpty ? nil : problems.joined(separator: "; "), [list])
            }
        case .glance:
            return job(glance.at, nil, [PhoneClean.glance(glance)])
        case .macs:
            return job(macs.updatedAt?.timeIntervalSince1970, macs.problem, [PhoneClean.macs(macs)])
        case .macsHistory:
            let problems = macsHistory.longProblems.sorted { $0.key < $1.key }.map(\.value)
            return job(macsHistory.longAt.values.max()?.timeIntervalSince1970, problems.isEmpty ? nil : problems.joined(separator: "; "),
                       [PhoneClean.macsHistory(macsHistory)])
        case .daily:
            guard let battery else { return nil }
            let daily = Feed.Daily(battery: PhoneClean.battery(battery)).bounded()
            return job(battery.updatedAt?.timeIntervalSince1970, nil, [daily, daily.trimmed()])
        case .quotas:
            let (at, problem) = Feed.quotas(quotas), state = PhoneClean.quotas(quotas).bounded(now: now)
            return job(at, problem, [state, state.trimmed()])
        case .pipeline:
            let (at, problem) = Feed.pipeline(pipeline, hosts: hosts, now: now), state = PhoneClean.pipeline(pipeline).bounded()
            return job(at, problem, [state, state.trimmed()])
        case .pipelineHistory:
            let (at, problem) = Feed.pipelineHistory(pipelineHistory, hosts: hosts.filter { !$0.ssh.isEmpty })
            let state = PhoneClean.pipelineHistory(pipelineHistory).bounded(now: now)
            return job(at, problem, [state, state.trimmed(now: now)])
        }
    }

    /// Whether `part` would send the same as it did from `old`.
    func same(_ part: PhonePart, as old: PhoneStates) -> Bool {
        switch part {
        case .hello: hello == old.hello
        case .waiting: waiting == old.waiting && waitingAt == old.waitingAt && waitingFailed == old.waitingFailed
        case .glance: glance == old.glance
        case .macs: macs == old.macs
        case .macsHistory: macsHistory == old.macsHistory
        case .daily: battery == old.battery
        case .quotas: quotas == old.quotas
        case .pipeline: pipeline == old.pipeline && hosts == old.hosts
        case .pipelineHistory: pipelineHistory == old.pipelineHistory && hosts == old.hosts
        }
    }
}

/// The readings, kept up to date with the states they came from.
struct PhoneParts: Sendable {
    private(set) var readings = PhoneReadings()
    private var from: PhoneStates?
    /// What each part last sent, in case its next reading is too big.
    private var sent: [PhonePart: Feed.Job] = [:]
    /// The names cleaned keys go by, kept so that one never changes while Fleet runs (`PhoneClean.strings`).
    private var names: [String: String] = [:]
    private static let tooBig = "The newest reading was too big to send. This is the one before it."

    /// Encodes the parts that changed. A phone asks with the time of the copy it has, so a part that changed gets a later
    /// time even when its store read no later, as when a read failed and only `problem` changed.
    mutating func take(_ states: PhoneStates, source: String, now: Date = .now) {
        for part in PhonePart.allCases {
            if let from, states.same(part, as: from), part == .hello || readings.parts[part] != nil { continue }
            guard var job = states.job(part, now: now) else { continue }
            if let last = readings.parts[part]?.at, job.at <= last { job.at = last + 0.001 }
            if send(part, job, source) { continue }
            // Left as it was, the phone would take the old reading for the newest.
            guard var last = sent[part], last.problem != Self.tooBig else { continue }
            (last.at, last.problem) = (last.at + 0.001, Self.tooBig)
            _ = send(part, last, source)
        }
        from = states
    }

    /// False when it doesn't fit.
    private mutating func send(_ part: PhonePart, _ job: Feed.Job, _ source: String) -> Bool {
        guard let data = try? Feed.encode(job, source: PhoneClean.text(source)) else { return false }
        // The waiting part's text is clean already (`waiting`), and a link needs its ids whole.
        guard readings.set(part, at: job.at, bytes: part == .waiting ? data : PhoneClean.strings(in: data, names: &names)) else { return false }
        sent[part] = job
        return true
    }
}

extension WaitingPart {
    /// The list, or as many of its rows as fit: the ones that wait for an answer first, then the rest by how soon they'd
    /// matter, in the order they came. `left` is how many it goes without.
    func fitting(_ most: Int = 900_000) -> (part: WaitingPart, left: Int) {
        func size(_ x: some Encodable) -> Int { (try? Feed.encoder().encode(x).count) ?? .max }
        guard size(self) > most else { return (self, 0) }
        var cut = self
        cut.unread = unread.prefix(50).map { String($0.prefix(100)) }
        let rows = workspaces.map { row in
            var row = row
            (row.name, row.project, row.host) = (row.name.map { String($0.prefix(200)) }, row.project.map { String($0.prefix(100)) }, String(row.host.prefix(100)))
            return row
        }
        func rank(_ stage: String?) -> Int {
            switch stage {
            case "quick", "grill", "review": 0
            case nil: 1
            case "running": 2
            case "done": 3
            default: 4
            }
        }
        var room = most - size(cut.unread)
        var kept: Set<Int> = []
        for i in rows.indices.sorted(by: { (rank(rows[$0].stage), $0) < (rank(rows[$1].stage), $1) }) {
            let bytes = size(rows[i]) + 1
            guard bytes <= room else { continue }
            room -= bytes
            kept.insert(i)
        }
        cut.workspaces = rows.indices.filter(kept.contains).map { rows[$0] }
        return (cut, rows.count - kept.count)
    }
}

/// Keeps what a popover never shows out of what a phone is sent: a folder, what a program was started with, a web address,
/// an email address, a password or key, and an error's own text from the first of those on.
enum PhoneClean {
    // MARK: text

    private static func regex(_ pattern: String) -> NSRegularExpression {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern)
    }

    private static let links = regex(#"(?i)\b[a-z][a-z0-9+.-]*://[^\s"'<>]+"#)
    /// A name before an @ stays, since an account with no other name goes by it. "react@18.2.0" is a version.
    private static let emails = regex(#"([^\s@<>"'(,;:=]+)@(?!\d+(?:\.\d+){0,2}(?![\w.-]))[A-Za-z0-9][A-Za-z0-9-]*(?:(?:\.[A-Za-z0-9-]+)+|…|$)"#)
    /// From `/` or `~/` at the start of a word, two names deep or more, so "/review" stays. A folder's name may have spaces.
    private static let folders = regex(#"(?<![^\s"'`(\[{<=:,;|])(?:~[^\s/]*/[^\s"'`<>|;,)\]]*|/[^\s/"'`<>|;,)\]]+/[^\s"'`<>|;,)\]]*)(?: (?:[^\s/"'`<>|;,:]+ ){0,2}[^\s/"'`<>|;,:]+/[^\s"'`<>|;,)\]]*)*"#)
    /// What a secret is set to: in quotes of any kind, even ones that never close, or one word of `least` letters or more.
    private static func value(_ least: Int) -> String {
        #"(?:\\+"[^"]*"?|"(?:\\.|[^"\\])+"?|'[^']+'?|“[^”]+”?|[^\s"'“,;]{"# + "\(least)" + #",})"#
    }
    private static let secrets = [
        regex(#"\b(?:sk-|rk_|pk_|sk_|gh[pousr]_|github_pat_|glpat-|npm_|xox[a-z]-|AKIA|AIza|eyJ)[A-Za-z0-9_.-]{6,}"#),
        regex(#"(?i)\bbearer\s+[^\s"']{6,}"#),
        regex(#"(?i)(?<![a-z])(?:[a-z0-9]+[-_])*(?:token|secret|password|passwd|api[-_ ]?key|authorization)\\*["']?\s*[:=]\s*(?:(?:basic|bearer|token)\s+)?"# + value(4)),
        regex(#"(?i)--[a-z-]*(?:token|secret|password|key)[a-z-]*[ =]"# + value(1)),
        // STRIPE_KEY=…, AWS_SECRET_ACCESS_KEY=…
        regex(#"\b[A-Z][A-Z0-9_]*_(?:KEY|PASS|PWD)\s*[:=]\s*"# + value(4)),
        // A long run of letters and digits, as keys are, also after "whsec_". Ids have dashes in them.
        regex(#"(?<![A-Za-z0-9+])(?=[A-Za-z+]*[0-9])(?=[0-9+]*[A-Za-z])[A-Za-z0-9+]{32,}(?![A-Za-z0-9+])"#),
    ]
    /// In an error only: a folder that isn't from the top, such as "logs/today.json".
    private static let relative = regex(#"[^\s/"'`(]+/(?:[^\s/]+/)+\S*|[^\s/"'`(]+/[^\s/]+\.[A-Za-z0-9]{1,6}\b"#)

    /// In an error only: the name ssh signs in with, in "sam@studio: Permission denied".
    private static let login = regex(#"[^\s@<>"'(,;:=]+@(?=[A-Za-z0-9-]+:)"#)

    private static func replace(_ r: NSRegularExpression, in s: String, with new: String = "…") -> String {
        r.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: new)
    }

    /// The text with each of those as "…".
    static func text(_ s: String) -> String {
        var s = replace(links, in: s)
        for r in secrets { s = replace(r, in: s) }
        return replace(folders, in: replace(emails, in: s, with: "$1@…"))
    }

    /// An error's text, up to the first of those in each of its sentences.
    static func error(_ s: String) -> String {
        replace(login, in: s, with: "").components(separatedBy: "; ").map { part in
            let whole = NSRange(part.startIndex..., in: part)
            let first = ([links, emails, folders, relative] + secrets).compactMap { $0.firstMatch(in: part, range: whole)?.range.location }.min()
            guard let first, let range = Range(NSRange(location: 0, length: first), in: part) else { return part }
            return part[range].trimmingCharacters(in: CharacterSet(charactersIn: " \"'`([{<:=")) + "…"
        }.joined(separator: "; ")
    }

    /// The program in a command line, without what it was started with: "npm" of "npm run dev".
    static func program(_ command: String) -> String {
        let words = command.split(whereSeparator: \.isWhitespace)
        let first = words.first { word in !(word.contains("=") && !word.hasPrefix("/")) }
        return first.flatMap { $0.split(separator: "/").last }.map(String.init) ?? "a program"
    }

    /// The same JSON with every string in it passed through `text`, keys too, so a field nobody thought of is clean as well.
    ///
    /// Keys that would read the same after it get a number, "sam@…" and "sam@… 2", or a reader would keep only one of them.
    /// `names` has each one's, by what it was, and a name once given is never changed or given again. So a key is the same in
    /// every part and every reading, and a string elsewhere that says it still finds its entry.
    static func strings(in json: Data, names: inout [String: String]) -> Data {
        let bytes = [UInt8](json)
        var i = 0, found: [(range: Range<Int>, old: String, new: String)] = [], keys: Set<String> = []
        var seen: [Data: (old: String, new: String)?] = [:]
        while i < bytes.count {
            guard bytes[i] == UInt8(ascii: "\"") else { i += 1; continue }
            let start = i
            var suspect = false
            i += 1
            while i < bytes.count, bytes[i] != UInt8(ascii: "\"") {
                if short.contains(bytes[i]) { suspect = true }
                i += bytes[i] == UInt8(ascii: "\\") && bytes[i + 1] != UInt8(ascii: "/") ? 2 : 1
            }
            i += 1
            // With none of `short` in it, the shortest thing `text` takes out is 9 letters long. These two are its quotes.
            guard i <= bytes.count, suspect || i - start >= 9 + 2 else { continue }
            let literal = Data(bytes[start..<i])
            if seen[literal] == nil {
                seen[literal] = .some((try? JSONDecoder().decode(String.self, from: literal)).map { ($0, text($0)) })
            }
            // `text` leaves a "…" wherever it takes something out. A key that came with one counts too, as it could be taken for
            // a cleaned one.
            guard let (old, new) = seen[literal] ?? nil, new.contains("…") else { continue }
            if bytes[i...].first(where: { !spaces.contains($0) }) == UInt8(ascii: ":") { keys.insert(old) }
            found.append((start..<i, old, new))
        }
        var taken = Set(names.values)
        for old in keys.sorted() where names[old] == nil {
            let clean = text(old)
            var name = clean, n = 2
            while !taken.insert(name).inserted { (name, n) = ("\(clean) \(n)", n + 1) }
            names[old] = name
        }
        var out = Data(capacity: bytes.count), copied = 0
        for (range, old, new) in found {
            guard let clean = try? JSONEncoder().encode(names[old] ?? new) else { continue }
            out.append(contentsOf: bytes[copied..<range.lowerBound])
            out.append(clean)
            copied = range.upperBound
        }
        out.append(contentsOf: bytes[copied...])
        return out
    }

    /// What a string shorter than 9 letters has in it when `text` would take something out ("/a/b", "a@b.co", "--key=x") or
    /// when it has a "…" already.
    private static let short = Set("/@-=:…".utf8)
    private static let spaces = Set(" \n\r\t".utf8)

    // MARK: each part

    private static func edit<T>(_ x: inout T?, _ change: (inout T) -> Void) {
        guard var value = x else { return }
        change(&value)
        x = value
    }

    private static func each<T>(_ list: inout [T], _ change: (inout T) -> Void) { for i in list.indices { change(&list[i]) } }

    private static func error(_ s: inout String?) { s = s.map { error($0) } }

    /// Every text in it but the ids, which open a session on the phone and hold only letters, digits, "-" and "_".
    static func waiting(_ w: WaitingPart) -> WaitingPart {
        var w = w
        each(&w.workspaces) {
            $0.name = $0.name.map { text($0) }
            $0.project = $0.project.map { text($0) }
            $0.host = text($0.host)
            $0.stage = $0.stage.map { text($0) }
            $0.priority = $0.priority.map { text($0) }
            if let id = $0.projectID, !WaitingNow.Workspace.linkable(id) { $0.projectID = nil }
        }
        w.unread = w.unread.map { text($0) }
        return w
    }

    static func glance(_ g: Glance) -> Glance {
        var g = g
        edit(&g.quotas) { error(&$0.problem) }
        edit(&g.pipeline) { error(&$0.problem) }
        edit(&g.macs) { m in
            error(&m.problem)
            each(&m.macs) { $0.tailscale = nil }
        }
        edit(&g.battery) { b in
            error(&b.problem)
        }
        return g
    }

    static func macs(_ s: MacsStore.State) -> MacsStore.State {
        var s = s
        error(&s.problem)
        s.screenFailures = s.screenFailures.mapValues { error($0) }
        edit(&s.reading) { r in
            each(&r.macs, mac)
            r.quiet = r.quiet?.mapValues { q in
                var q = q
                error(&q.why)
                edit(&q.entry, mac)
                return q
            }
            r.menu = nil
            error(&r.error)
        }
        return s
    }

    /// One Mac, without what only its own buttons need: how another Mac signs in to it, its install commands, and the
    /// processes and simulators it could stop.
    private static func mac(_ m: inout MacsReading.Mac) {
        (m.host, m.ssh, m.fan_install, m.power_install) = (nil, nil, nil, nil)
        error(&m.error)
        error(&m.stale_error)
        error(&m.readings_error)
        edit(&m.readings) { r in
            edit(&r.network) { n in
                edit(&n.wifi) { error(&$0.error) }
                edit(&n.speedtest) { error(&$0.error) }
            }
        }
        edit(&m.heavy) { each(&$0) { $0.cmd = program($0.cmd) } }
        edit(&m.untracked) { each(&$0) { $0.cmd = program($0.cmd) } }
        edit(&m.placements) { p in edit(&p.linux_here) { each(&$0) { $0.cmd = program($0.cmd) } } }
        edit(&m.groups) { each(&$0) { $0.stop = nil } }
        // The list tells them apart by this, so each keeps a number in its place.
        edit(&m.sims) { sims in for i in sims.indices { sims[i].udid = "\(i)" } }
        edit(&m.disk_guard) { $0.problems = $0.problems?.map { error($0) } }
        edit(&m.memguard) { g in edit(&g.kills) { each(&$0) { $0.text = error($0.text) } } }
        edit(&m.health) { h in
            h.repairs = h.repairs?.map { error($0) }
            edit(&h.checks) { checks in
                each(&checks) { c in
                    error(&c.detail)
                    edit(&c.alerts) { each(&$0) { ($0.title, $0.body) = (error($0.title), error($0.body)) } }
                    edit(&c.medic) { m in
                        error(&m.text)
                        m.ws = nil
                    }
                }
            }
        }
    }

    static func macsHistory(_ h: MacsStore.History) -> MacsStore.History {
        var h = h
        h.longProblems = h.longProblems.mapValues { error($0) }
        return h
    }

    static func battery(_ s: BatteryStore.State) -> BatteryStore.State {
        var s = s
        edit(&s.saver) { $0.why = error($0.why) }
        edit(&s.awake) { $0.warnings = $0.warnings.map { error($0) } }
        return s
    }

    static func quotas(_ s: QuotasStore.State) -> QuotasStore.State {
        var s = s
        func sub(_ x: inout Sub) { edit(&x.loginTroubles) { each(&$0) { error(&$0.why) } } }
        each(&s.claude, sub)
        each(&s.others, sub)
        each(&s.fleet.subs, sub)
        error(&s.problem)
        return s
    }

    static func pipeline(_ s: PipelineStore.State) -> PipelineStore.State {
        var s = s
        error(&s.problem)
        edit(&s.reading) { r in
            each(&r.cloud) { ($0.url, $0.pr_url, $0.account, $0.branch, $0.summary) = ("", "", "", nil, nil) }
            each(&r.queue.waiting) { $0.branch = "" }
        }
        edit(&s.blockers) { b in
            b.missing = b.missing.map { error($0) }
        }
        edit(&s.live.series) { l in edit(&l.modelDrift) { each(&$0) { $0.error = error($0.error) } } }
        return s
    }

    static func pipelineHistory(_ s: PipelineStore.HistoryState) -> PipelineStore.HistoryState {
        var s = s
        edit(&s.history) { $0.missing = $0.missing.map { error($0) } }
        edit(&s.flow) { $0.missing = $0.missing.map { error($0) } }
        edit(&s.sessionsCodex) { $0.errors = $0.errors.mapValues { error($0) } }
        return s
    }
}

/// Watches the stores and hands the listener new readings when one changes. While an iPhone is paired it also has the
/// stores read, on a clock, what they otherwise read only for an open popover. Nothing an iPhone asks for starts a read.
@MainActor
final class PhoneSender {
    private let usage: QuotasStore
    private let pipeline: PipelineStore
    private let macs: MacsStore
    private let battery: BatteryStore?
    private let send: @Sendable (PhoneReadings) async -> Void
    private var parts = PhoneParts()
    private var watching: Task<Void, Never>?
    private var sending = false
    private var changed: AsyncStream<Void>.Continuation?
    /// The dry line projects every account's week, so it's worked out again only when its reading or the minute changes.
    private var quotasItem: (key: String, item: Glance.Quotas)?
    private let reads: [Read]
    private var clocks: [Task<Void, Never>] = []

    /// A read on a clock: `first` seconds after an iPhone pairs or Fleet starts, then `every` so many.
    struct Read {
        var every: Double
        var first: Double
        var run: @MainActor () async -> Void
    }

    /// Tests pass their own `reads`, since these run scripts and reach other Macs.
    init(usage: QuotasStore, pipeline: PipelineStore, macs: MacsStore, battery: BatteryStore?, reads: [Read]? = nil,
         send: @escaping @Sendable (PhoneReadings) async -> Void) {
        self.usage = usage
        self.pipeline = pipeline
        self.macs = macs
        self.battery = battery
        self.send = send
        self.reads = reads ?? Self.reads(pipeline: pipeline, macs: macs, battery: battery)
    }

    /// What the popovers read when they open, at most this often. Each store also skips a read that comes too soon.
    static func reads(pipeline: PipelineStore, macs: MacsStore, battery: BatteryStore?) -> [Read] {
        var all = [
            Read(every: 300, first: 30) { for mac in macs.reading?.macs ?? [] where mac.reachable { await macs.readLong(mac) } },
            Read(every: 600, first: 45) { await pipeline.readSessions(ifOlderThan: 590) },
        ]
        if let battery {
            all.append(Read(every: 1800, first: 60) {
                battery.readWeek()
                battery.readDays()
            })
        }
        return all
    }

    /// Whether an iPhone is paired, which the reads on a clock wait for.
    var paired: Bool {
        get { !clocks.isEmpty }
        set {
            guard newValue != paired else { return }
            clocks.forEach { $0.cancel() }
            clocks = newValue ? reads.map { read in
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(read.first))
                    while !Task.isCancelled, self != nil {
                        await read.run()
                        try? await Task.sleep(for: .seconds(read.every))
                    }
                }
            } : []
        }
    }

    /// On while the listener is, so with no iPhone paired nothing is encoded.
    var on: Bool {
        get { watching != nil }
        set {
            guard newValue != on else { return }
            watching?.cancel()
            watching = nil
            changed = nil
            guard newValue else { return }
            let (changes, changed) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
            self.changed = changed
            watching = Task { [weak self] in
                await self?.update()
                for await _ in changes {
                    // One read changes many properties, one after another.
                    try? await Task.sleep(for: .seconds(1))
                    if Task.isCancelled { return }
                    await self?.update()
                }
            }
        }
    }

    /// This Mac's name, as the phone will show it.
    var name: String { Self.name(macs.reading) }

    /// Its addresses changed, which no store says.
    func moved() { changed?.yield() }

    /// Makes what changed and hands it over.
    func update(now: Date = .now) async {
        guard !sending else { changed?.yield(); return }
        sending = true
        defer { sending = false }
        let states = withObservationTracking { self.states(now: now) } onChange: { [changed] in changed?.yield() }
        let before = parts, source = states.hello.mac
        parts = await Task.detached(priority: .utility) {
            var parts = before
            parts.take(states, source: source, now: now)
            return parts
        }.value
        await send(parts.readings)
    }

    func states(now: Date = .now) -> PhoneStates {
        let reading = macs.reading, hosts = Self.hosts(reading)
        let key = "\(usage.version)|\(usage.updatedAt?.timeIntervalSince1970 ?? 0)|\(usage.problem ?? "")|\(usage.pickedMinutes)|\(Int(now.timeIntervalSince1970 / 60))"
        if quotasItem?.key != key { quotasItem = (key, Glance.quotas(usage, now: now)) }
        let p = pipeline.state, name = Self.name(reading)
        let glance = Glance(quotas: quotasItem?.item,
                            pipeline: Glance.pipeline(p.reading, macs: p.live.series?.macs, liveAt: p.live.readAt, hosts: hosts, at: p.updatedAt,
                                                      problem: p.problem, now: now),
                            macs: Glance.macs(reading, hosts: hosts, at: macs.updatedAt, problem: macs.problem, now: now),
                            battery: battery.map { Glance.battery($0, mac: name) })
        return PhoneStates(hello: hello(name), waiting: pipeline.workspaces.map { WaitingPart($0) }, waitingAt: pipeline.workspacesAt,
                           waitingFailed: pipeline.workspacesFailed, glance: glance,
                           macs: macs.state, macsHistory: macs.history, battery: battery?.state, quotas: usage.state, pipeline: p,
                           pipelineHistory: pipeline.historyState, hosts: hosts)
    }

    private func hello(_ name: String) -> HelloPart {
        let gh = pipeline.reading?.has("gh") ?? ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"].contains(where: FileManager.default.isExecutableFile(atPath:))
        let hook = Readers.home.appendingPathComponent(".claude/hooks/fleet/session-stage.py").path
        return HelloPart(fleet: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
                         mac: name, addresses: PhoneAddresses.here(),
                         tools: .init(codexbar: Readers.hasCodexbar, collector: macs.reading != nil || MacsCollector.current() != nil,
                                      paradev: PipelineStore.hasParadev, stageHook: FileManager.default.fileExists(atPath: hook), gh: gh))
    }

    /// This Mac's name as its popovers show it, else the one in System Settings.
    static func name(_ reading: MacsReading?) -> String {
        reading?.macs.first { $0.here == true }?.name ?? Host.this(Host.all())?.name ?? SCDynamicStoreCopyComputerName(nil, nil) as String?
            ?? Host.localNames.first ?? "Mac"
    }

    /// The Macs in the list someone set up, or the one Fleet reads with no list, whose sessions are all this Mac's.
    private static func hosts(_ reading: MacsReading?) -> [Host] {
        let all = Host.all()
        guard all.isEmpty else { return all }
        return (reading?.macs ?? []).filter { $0.alone == true }.map { Host(key: $0.key, name: $0.name, ssh: "", role: $0.role ?? "daily", hostnames: [""], color: $0.color) }
    }
}
#endif
#endif
