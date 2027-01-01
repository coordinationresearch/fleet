import Foundation

/// Reads the tools and files Quotas is built on. CodexBar and cswap do the
/// signing in and fetching; Quotas only reads what they print.
enum Readers {
    #if os(macOS)
    static let home = FileManager.default.homeDirectoryForCurrentUser
    #else
    static let home = URL(fileURLWithPath: NSHomeDirectory())
    #endif
    /// FLEET_CODEXBAR points somewhere else, such as the made-up one the release's screenshots read.
    static var codexbar: String {
        ProcessInfo.processInfo.environment["FLEET_CODEXBAR"]
            ?? tool(["/opt/homebrew/bin/codexbar", "/usr/local/bin/codexbar", "/Applications/CodexBar.app/Contents/Helpers/CodexBarCLI"])
    }
    static var cswap: String { tool([home.appendingPathComponent(".local/bin/cswap").path, "/opt/homebrew/bin/cswap", "/usr/local/bin/cswap"]) }
    /// Whether each is installed. claude-swap is only for several Claude accounts; CodexBar reads one by itself.
    static var hasCodexbar: Bool { FileManager.default.isExecutableFile(atPath: codexbar) }
    static var hasCswap: Bool { FileManager.default.isExecutableFile(atPath: cswap) }

    /// The first of these paths that's there to run, else the first.
    private static func tool(_ paths: [String]) -> String {
        paths.first { FileManager.default.isExecutableFile(atPath: $0) } ?? paths[0]
    }
    static let codexbarHistory = home.appendingPathComponent("Library/Application Support/com.steipete.codexbar/history")
    /// mac-load's folder, relative to home, where macload/install.sh puts the collector, the sampler and its logs.
    static let macLoadPath = ".local/share/fleet/mac-load"
    static let macLoadInstalled = home.appendingPathComponent(macLoadPath)
    static let macLoad = home.appendingPathComponent(macLoadPath)

    /// Where /usr/bin/python3 finds the real Python: the chosen developer folder, Xcode, or the command line tools.
    static let developerFolders = ["/var/db/xcode_select_link", "/Applications/Xcode.app/Contents/Developer", "/Library/Developer/CommandLineTools"]

    /// Whether /usr/bin/python3 works. On a Mac with no developer tools it's a stub that opens macOS's installer each time it runs.
    static func pythonReady(in folders: [String] = developerFolders) -> Bool { python(in: folders) != nil }

    /// The real Python behind /usr/bin/python3, or nil without developer tools. It only looks at files, so asking never
    /// opens the installer.
    static func python(in folders: [String] = developerFolders) -> String? {
        folders.map { $0 + "/usr/bin/python3" }.first(where: FileManager.default.isExecutableFile(atPath:))
    }

    /// Runs a command and returns its stdout, or nil if it fails or runs past `timeout`. iOS runs no commands, so
    /// there it's always nil. `environment` sets variables for this command alone, and a nil value removes one.
    static func run(_ path: String, _ args: [String], timeout: TimeInterval = 120, environment: [String: String?] = [:]) async -> Data? {
        guard case .output(let data) = await capture(path, args, timeout: timeout, environment: environment) else { return nil }
        return data
    }

    /// What a command came to: what it printed, a failure (it didn't start, exited with an error or printed nothing), or
    /// why it was stopped.
    enum Captured: Equatable, Sendable {
        case output(Data), failed, timedOut, tooBig
    }

    /// Whether a command is one of the readers' Python scripts, or names the Desktop: what `capture` refuses under XCTest.
    /// A worker's test build is ad hoc signed, so macOS asks about the Desktop again for each build, and that prompt
    /// keeps new sessions off the Mac while it's up (Forge, about 3 hours on 2026-12-19).
    static func readsTheOwnersFiles(_ path: String, _ args: [String]) -> Bool {
        ([path] + args).contains { $0.range(of: #"\bpython3\b|\bDesktop\b"#, options: .regularExpression) != nil }
    }

    /// Runs a command as `run` does and says why when there's no output. It always comes back: past `timeout`, or past
    /// `limit` bytes, the command gets SIGTERM, then SIGKILL `grace` seconds later, and nothing more is read, so neither a
    /// command that ignores SIGTERM nor a child of its own that still holds stdout keeps the caller waiting.
    static func capture(_ path: String, _ args: [String], timeout: TimeInterval = 120, limit: Int = .max,
                        grace: TimeInterval = 5, environment: [String: String?] = [:]) async -> Captured {
        #if os(macOS)
        if Archive.testing, readsTheOwnersFiles(path, args) { return .failed }
        if path == "/usr/bin/python3", !pythonReady() { return .failed }
        return await Task.detached { wait(path, args, timeout: timeout, limit: limit, grace: grace, environment: environment) }.value
        #else
        return .failed
        #endif
    }

    #if os(macOS)
    private static func wait(_ path: String, _ args: [String], timeout: TimeInterval, limit: Int, grace: TimeInterval,
                             environment: [String: String?]) -> Captured {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(home.path)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        for (name, value) in environment { env[name] = value }
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        do { try p.run() } catch { return .failed }
        defer { try? out.fileHandleForReading.close() }
        // This clock stops while the Mac sleeps, so a nap mid-call doesn't use up its time.
        let deadline = DispatchTime.now() + timeout
        let (data, stopped) = read(out.fileHandleForReading.fileDescriptor, until: deadline, limit: limit)
        if stopped == nil, exited.wait(timeout: deadline) == .success {
            return p.terminationStatus == 0 && !data.isEmpty ? .output(data) : .failed
        }
        if p.isRunning { p.terminate() }
        if exited.wait(timeout: .now() + grace) == .timedOut {
            kill(p.processIdentifier, SIGKILL)
            // Only a process stuck in the kernel outlives that; Process still reaps it whenever it goes.
            _ = exited.wait(timeout: .now() + grace)
        }
        return stopped ?? .timedOut
    }

    /// The pipe's bytes to its end, or what was read and why it stopped: `deadline` passed, or more than `limit` came.
    private static func read(_ fd: Int32, until deadline: DispatchTime, limit: Int) -> (Data, Captured?) {
        var data = Data(), buf = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let now = DispatchTime.now()
            guard now < deadline else { return (data, .timedOut) }
            let ms = (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000 + 1
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, Int32(clamping: ms))
            if ready == 0 || (ready < 0 && (errno == EINTR || errno == EAGAIN)) { continue }
            guard ready > 0 else { return (data, nil) }
            let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n < 0, errno == EINTR || errno == EAGAIN { continue }
            guard n > 0 else { return (data, nil) }
            data.append(contentsOf: buf[0..<n])
            if data.count > limit { return (data, .tooBig) }
        }
    }
    #endif

    /// Every Claude account claude-swap holds. Without claude-swap, or with no account in it, the one CodexBar reads.
    static func claude(now: Date, on: Set<Sub.Kind>) async -> [Sub]? {
        if hasCswap {
            guard let data = await run(cswap, ["list", "--json"]), let subs = try? Parse.claudeSubs(cswap: data, now: now) else { return nil }
            if !subs.isEmpty { return subs }
        }
        return await provider(.claude, now: now, on: on).map { [$0] }
    }

    /// The services turned on in CodexBar's settings. Asking it for one that's off makes it look through browsers for
    /// a sign-in. All three when this CodexBar can't say.
    static func servicesOn() async -> Set<Sub.Kind> {
        guard let data = await run(codexbar, ["config", "providers", "--json"], timeout: 20) else { return Set(Sub.Kind.allCases) }
        return Parse.servicesOn(data)
    }

    static func provider(_ kind: Sub.Kind, now: Date, on: Set<Sub.Kind>) async -> Sub? {
        let environment: [String: String?] = [:]
        guard on.contains(kind),
              let data = await run(codexbar, ["usage", "--json", "--provider", kind.rawValue], environment: environment) else { return nil }
        return try? Parse.providerSub(data, kind: kind, now: now)
    }


    static func spend(days: Int) async -> [String: (claude: Double, codex: Double)]? {
        guard let data = await run(codexbar, ["cost", "--json", "--provider", "both", "--days", "\(days)"], timeout: 1200) else { return nil }
        return try? Parse.spend(data)
    }

    /// Runs a bundled Python script here and, sent along with the SSH command, on every other Mac in
    /// hosts.json, so the other Macs need nothing installed. Returns the output of each Mac that answered,
    /// this Mac first, then the others in hosts.json's order.
    static func onEveryMac(_ script: String, args: [String] = [], timeout: TimeInterval = 60) async -> [Data] {
        // capture refuses Python under XCTest; this comes before the read of the script itself.
        if Archive.testing { return [] }
        let others = Host.others(Host.all())
        let code = (try? Data(contentsOf: URL(fileURLWithPath: script)))?.base64EncodedString() ?? ""
        let tail = args.map { " " + $0 }.joined()
        let got = await withTaskGroup(of: (Int, Data?).self) { group in
            group.addTask { (0, await run("/usr/bin/python3", [script] + args, timeout: timeout)) }
            for (i, host) in others.enumerated() {
                group.addTask {
                    let cmd = "/usr/bin/python3 -c \"import base64;exec(base64.b64decode('\(code)'))\"" + tail
                    return (i + 1, await run("/usr/bin/ssh", ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", host.ssh, cmd], timeout: timeout))
                }
            }
            var out: [(Int, Data?)] = []
            for await r in group { out.append(r) }
            return out
        }
        return got.sorted { $0.0 < $1.0 }.compactMap(\.1)
    }

    @MainActor private static var seriesCache: [Sub.Kind: (modified: Date, series: [[Need.Sample]])] = [:]

    /// CodexBar's weekly series for one provider, decoded once per change to its
    /// file. Decoding the 1.4 MB Claude file on every lookup held the main thread
    /// for seconds each refresh, which delayed the hot keys.
    @MainActor static func codexbarSeries(_ kind: Sub.Kind) -> [[Need.Sample]] {
        let url = codexbarHistory.appendingPathComponent("\(kind.rawValue).json")
        guard let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { return [] }
        if let hit = seriesCache[kind], hit.modified == modified { return hit.series }
        let series = (try? Data(contentsOf: url)).map(Parse.weeklySeries) ?? []
        seriesCache[kind] = (modified, series)
        return series
    }
}

/// Quotas' own record of each sub's weekly usage, one line per refresh, so
/// every sub gets a real curve, including the Claude accounts CodexBar
/// doesn't track and Devin.
@MainActor
final class HistoryStore {
    /// `resets` holds each sub's weekly reset, so a sample can be matched to its window later.
    typealias Reading = (at: Date, used: [String: Double], resets: [String: Date])
    private struct Line: Codable { var at: Date; var used: [String: Double]; var resets: [String: Date]?; var balances: [String: Double]? }
    private let url: URL
    private let codexbar: (Sub.Kind) -> [[Need.Sample]]
    private var lines: [Line] = []
    /// The Claude subs `lines` were last filed under, each with its reset's 10 minutes of the week, or -1 with none.
    private var filed: [String: Int] = [:]
    /// Other Macs' lines from while this one slept, kept in a cache and read only for `QuotasHistory`: everything else
    /// here answers from this Mac's own readings.
    private var fill: [Line] = []
    private var fillURL: URL?

    convenience init() {
        // Kept forever with your other usage archives, not in Application Support.
        try? FileManager.default.createDirectory(at: Archive.aiUsage, withIntermediateDirectories: true)
        let url = Archive.aiUsage.appendingPathComponent("quotas-history.jsonl")
        self.init(url: url, codexbar: { Readers.codexbarSeries($0) })
        guard !Archive.testing else { return }
        let cache = Readers.home.appendingPathComponent("Library/Caches/fleet/quotas-history-fill.jsonl")
        fillURL = cache
        fill = (try? String(contentsOf: cache, encoding: .utf8)).map(Self.parse) ?? []
    }

    init(url: URL, codexbar: @escaping (Sub.Kind) -> [[Need.Sample]]) {
        self.url = url
        self.codexbar = codexbar
        lines = (try? String(contentsOf: url, encoding: .utf8)).map(Self.parse) ?? []
    }

    private nonisolated static func parse(_ text: String) -> [Line] {
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return text.split(separator: "\n").compactMap { try? dec.decode(Line.self, from: Data($0.utf8)) }
    }

    /// Another Mac's history file, as `readings` gives this one's.
    nonisolated static func readings(in text: String, since: Date) -> [Reading] {
        parse(text).filter { $0.at >= since }.map { ($0.at, $0.used, $0.resets ?? [:]) }
    }


    /// The readings that fall in `gaps`, each gap's from the one Mac that read most in it: two Macs' readings are minutes
    /// out of order, and one read after the other's could look like a fall.
    nonisolated static func filling(_ gaps: [DateInterval], from far: [String: [Reading]]) -> [Reading] {
        gaps.flatMap { gap in
            far.sorted { $0.key < $1.key }.map { $0.value.filter { $0.at > gap.start && $0.at < gap.end } }
                .max { $0.count < $1.count } ?? []
        }
    }

    /// Keeps other Macs' readings for `QuotasHistory`, each once.
    func keep(fill readings: [Reading]) {
        let have = Set(fill.map(\.at))
        let new = readings.filter { !have.contains($0.at) }.map { Line(at: $0.at, used: $0.used, resets: $0.resets, balances: nil) }
        guard !new.isEmpty else { return }
        fill += new
        filed = [:]
        guard let fillURL else { return }
        try? FileManager.default.createDirectory(at: fillURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        for line in new { if let data = try? enc.encode(line) { Archive.append(data, to: fillURL) } }
    }

    /// The other Macs' readings kept for this one's gaps, under the names its accounts have now.
    var filled: [Reading] { fill.map { ($0.at, $0.used, $0.resets ?? [:]) } }

    /// Codex's credit balance at each reading that had one.
    var codexBalances: [QuotasHistory.Balance] {
        lines.compactMap { l in
            l.balances?.filter { $0.key.hasPrefix("codex:") }.min { $0.key < $1.key }.map { QuotasHistory.Balance(at: l.at, left: $0.value) }
        }
    }

    /// What a sub's balance fell by since `since`, top-ups left out, and when its
    /// readings start, so a window the history doesn't cover yet can say so.
    func balanceSpent(_ sub: Sub, since: Date) -> (spent: Double, from: Date)? {
        let readings = lines.compactMap { l in l.balances?[sub.id].map { (l.at, $0) } }
        guard let first = readings.first else { return nil }
        var spent = 0.0
        for (a, b) in zip(readings, readings.dropFirst()) where b.0 > since && b.1 < a.1 { spent += a.1 - b.1 }
        return (spent, first.0)
    }

    /// Whether any reading recorded a balance for this sub.
    func hadBalance(_ sub: Sub) -> Bool { lines.reversed().contains { $0.balances?[sub.id] != nil } }

    /// Adds a sample, at most one per 10 minutes, and keeps every one.
    /// A line holds only the subs read this refresh, so a failed read leaves its ids out. So is an account cswap lists with
    /// a reading it couldn't renew: at now, it would say nothing was used, then put the whole gap's use on one reading.
    /// Its reset stays, which says the account was there, so another with the same reset time is never taken for it renamed.
    func record(_ subs: [Sub], at now: Date) {
        // A line without Claude says nothing about its names; filing against none would only redo the pass next time.
        if subs.contains(where: { $0.kind == .claude }) { fileUnderTodaysNames(subs) }
        if let last = lines.last, now.timeIntervalSince(last.at) < 600 { return }
        let read = subs.filter { $0.readAt.map { now.timeIntervalSince($0) <= Sub.oldRead } ?? true }
        guard !read.isEmpty else { return }
        let line = Line(at: now, used: Dictionary(read.map { ($0.id, $0.weekUsed) }, uniquingKeysWith: { a, _ in a }),
                        resets: Dictionary(subs.compactMap { s in s.weekReset.map { (s.id, $0) } }, uniquingKeysWith: { a, _ in a }),
                        balances: Dictionary(read.compactMap { s in s.balance.map { (s.id, $0) } }, uniquingKeysWith: { a, _ in a }))
        lines.append(line)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(line) { Archive.append(data, to: url) }
    }

    /// Files each Claude sample under the name its account has now. Samples are keyed by cswap's name for the account,
    /// so a rename left its history under the old one. An account's week resets at the same
    /// weekday and minute for good, so that says whose sample it is. A sample moves when its name is no account's now,
    /// or is one whose week resets at another time, and one account resets at the sample's time, and no reading ever
    /// held both names at that time, which would make them two accounts. An account with no reset this read keeps its
    /// samples, and a sample nothing moves to keeps a name of its own. Only the copy in memory changes: the file keeps
    /// what was read.
    private func fileUnderTodaysNames(_ subs: [Sub]) {
        let claude = subs.filter { $0.kind == .claude }
        let current = Set(claude.map(\.id))
        let today = claude.compactMap { s in s.weekReset.map { (id: s.id, at: Self.inWeek($0)) } }
        let now = Dictionary(today.map { ($0.id, $0.at) }, uniquingKeysWith: { a, _ in a })
        let key = Dictionary(claude.map { ($0.id, now[$0.id].map { Int($0 / 600) } ?? -1) }, uniquingKeysWith: { a, _ in a })
        guard key != filed else { return }
        filed = key
        // Names some reading held at one reset time: two accounts, never one renamed.
        var together = Set<String>()
        for l in lines {
            let at = (l.resets ?? [:]).filter { $0.key.hasPrefix("claude:") }.map { (id: $0.key, at: Self.inWeek($0.value)) }
            for a in at { for b in at where a.id != b.id && Self.near(a.at, b.at) { together.insert(a.id + "|" + b.id) } }
        }
        func file(_ lines: inout [Line]) { for i in lines.indices {
            guard let resets = lines[i].resets else { continue }
            var names: [String: String] = [:]
            for (id, reset) in resets where id.hasPrefix("claude:") {
                let at = Self.inWeek(reset)
                if current.contains(id) && (now[id].map { Self.near($0, at) } ?? true) { continue }
                let same = today.filter { t in Self.near(t.at, at) && !together.contains(id + "|" + t.id) }
                if same.count == 1 { names[id] = same[0].id }
            }
            guard !names.isEmpty, Set(names.values).count == names.count else { continue }
            lines[i].used = Self.renamed(lines[i].used, names, resets)
            lines[i].resets = Self.renamed(resets, names, resets)
        } }
        file(&lines)
        file(&fill)
    }

    /// `values` with the keys in `names` changed. A value already under a new name that doesn't move itself was
    /// another account's: it keeps a name of its own, with its reset's time in the week.
    private static func renamed<V>(_ values: [String: V], _ names: [String: String], _ resets: [String: Date]) -> [String: V] {
        var out = values.filter { names[$0.key] == nil }
        for new in names.values where names[new] == nil {
            if let there = values[new] { out["\(new)@\(resets[new].map { Int(inWeek($0)) } ?? 0)"] = there }
        }
        for (old, new) in names { out[new] = values[old] }
        return out
    }

    /// Seconds into the week a reset falls at.
    nonisolated static func inWeek(_ reset: Date) -> Double { reset.timeIntervalSince1970.truncatingRemainder(dividingBy: Sub.week) }

    /// Whether two times in the week are one reset's, readings of which differ by up to a minute.
    nonisolated static func near(_ a: Double, _ b: Double) -> Bool {
        let d = abs(a - b)
        return min(d, Sub.week - d) < 300
    }

    /// How many subs of this kind the samples hold over the 24 hours up to the newest that has any, within the last 30
    /// days. A line holds only the subs read that refresh, so the newest alone would miss an account whose read failed.
    /// Zero means the service isn't in use here, so a read that fails isn't a problem to report.
    func known(_ kind: Sub.Kind, now: Date) -> Int {
        let prefix = "\(kind.rawValue):", since = now.addingTimeInterval(-30 * 86_400)
        var ids = Set<String>(), newest: Date?
        for l in lines.reversed() {
            if l.at < since { break }
            if let newest, l.at < newest.addingTimeInterval(-86_400) { break }
            let mine = l.used.keys.filter { $0.hasPrefix(prefix) }
            if mine.isEmpty { continue }
            if newest == nil { newest = l.at }
            ids.formUnion(mine)
        }
        return ids.count
    }

    /// Whether a sample of the last 30 days holds this exact sub id: one account of a kind, where `known` counts them all.
    func holds(_ id: String, now: Date) -> Bool {
        lines.reversed().prefix { $0.at >= now.addingTimeInterval(-30 * 86_400) }.contains { $0.used[id] != nil }
    }

    /// Every sample taken since `since`: each sub's weekly percent used and, when saved, its reset.
    /// When each sample was taken: every 10 minutes while this Mac is awake.
    var times: [Date] { lines.map(\.at) }

    func readings(since: Date) -> [Reading] {
        lines.filter { $0.at >= since }.map { ($0.at, $0.used, $0.resets ?? [:]) }
    }

    /// Every weekly sample of one provider (Claude or Codex), from Quotas' lines that saved a reset and from CodexBar's file.
    func weeklySamples(_ kind: Sub.Kind) -> [Need.Sample] {
        var out: [Need.Sample] = []
        for l in lines {
            for (id, reset) in l.resets ?? [:] where id.hasPrefix("\(kind.rawValue):") {
                if let used = l.used[id] { out.append(Need.Sample(reset: reset, point: UsagePoint(at: l.at, used: used))) }
            }
        }
        out += codexbar(kind).flatMap { $0 }
        return out
    }

    /// Points each of `subs` used in the last `minutes`, for the ones that used any: Codex's and Devin's, which cswap's log
    /// doesn't hold. `readAt` says when a sub's own numbers were read, as a failed read keeps the last ones. Each rise
    /// between two readings is spread evenly over the time between them, so what a gap hides counts only for its part inside
    /// the window. A new week counts from its start, and one that restarted under the same reset time from the fall
    /// (`restarts`); any smaller fall is a reading that dipped.
    func used(_ subs: [Sub], minutes: Int, now: Date, readAt: (Sub) -> Date? = { _ in nil }) -> [String: Double] {
        let since = now.addingTimeInterval(-Double(minutes) * 60)
        // The readings in the window and the ones up to a day before it, for the last before it that has each sub.
        let near = lines.filter { $0.at > since.addingTimeInterval(-86_400) && $0.at <= now }
        return subs.reduce(into: [:]) { out, sub in
            var read = near.compactMap { l in l.used[sub.id].map { (at: l.at, used: $0, reset: l.resets?[sub.id]) } }
            // The sub's latest numbers, which `record` may have left out: it keeps one line per 10 minutes.
            let latest = readAt(sub) ?? now
            if let last = read.last, latest > last.at { read.append((latest, sub.weekUsed, sub.weekReset)) }
            var points = 0.0, high = read.first?.used ?? 0
            for i in read.indices.dropFirst() {
                let a = read[i - 1], b = read[i]
                var from = a.at, rise = max(0, b.used - high)
                if let reset = b.reset, a.reset.map({ !Need.sameWindow($0, reset) }) ?? true,
                   case let start = reset.addingTimeInterval(-Sub.week), start > a.at, start < b.at {
                    (from, rise, high) = (start, b.used, b.used)
                } else if Self.restarts(from: high, to: b.used, next: i + 1 < read.count ? read[i + 1].used : nil) {
                    (rise, high) = (b.used, b.used)
                } else {
                    high = max(high, b.used)
                }
                if b.at > since { points += rise * b.at.timeIntervalSince(max(from, since)) / b.at.timeIntervalSince(from) }
            }
            if points > 0.05 { out[sub.id] = points }
        }
    }

    /// The sub's usage inside its current weekly window, from Quotas' samples
    /// and CodexBar's, ending at today's reading.
    func curve(for sub: Sub, now: Date) -> [UsagePoint] {
        guard let reset = sub.weekReset else { return [] }
        return samples(for: sub, windowReset: reset, now: now)
    }

    /// Points the sub used since `cut`: the current window's growth since then,
    /// plus the end of the previous window when `cut` falls inside it.
    func consumed(_ sub: Sub, since cut: Date, now: Date) -> Double {
        guard let start = sub.windowStart else { return 0 }
        // What a free reset gave back after the cut was used too.
        func back(_ curve: [UsagePoint]) -> Double {
            zip(curve, curve.dropFirst()).reduce(0) { $0 + ($1.1.at > cut ? max(0, $1.0.used - $1.1.used) : 0) }
        }
        let current = curve(for: sub, now: now)
        var total = sub.weekUsed - Self.value(current, at: max(cut, start)) + back(current)
        if cut < start {
            let previous = samples(for: sub, windowReset: start, now: now)
            if previous.count > 1, let last = previous.last {
                total += last.used - Self.value(previous, at: cut) + back(previous)
            }
        }
        return max(0, total)
    }

    private func samples(for sub: Sub, windowReset reset: Date, now: Date) -> [UsagePoint] {
        let start = reset.addingTimeInterval(-Sub.week)
        var points = lines.compactMap { l -> UsagePoint? in
            guard l.at >= start, l.at < reset, let used = l.used[sub.id] else { return nil }
            // Another window, or another account that had this name.
            if let r = l.resets?[sub.id], !Need.sameWindow(r, reset) { return nil }
            return UsagePoint(at: l.at, used: used)
        }
        // CodexBar's app reads one Codex account, the one in ~/.codex, so its file holds no other Codex account's week.
        if sub.kind == .claude || (sub.kind == .codex && sub.name == Sub.Kind.codex.rawValue) {
            // CodexBar doesn't say whose series is whose, so with several Claude accounts it fills only the hours
            // before Fleet's first reading. The default Codex account takes all of it.
            let first = points.first ?? UsagePoint(at: min(now, reset), used: reset == sub.weekReset ? sub.weekUsed : 100)
            points += Parse.weeklyHistory(codexbar(sub.kind), reset: reset)
                .filter { sub.kind == .codex || ($0.at < first.at && $0.used <= first.used) }
        }
        if reset == sub.weekReset { points.append(UsagePoint(at: now, used: sub.weekUsed)) }
        points.sort { $0.at < $1.at }
        // A window starts at zero; usage never goes down inside one, but for a reset that leaves its reset time in place:
        // Claude's one free reset, and Devin's, which went from 100 to 0 with 39 hours left.
        var out = [UsagePoint(at: start, used: 0)], restarted = false
        points.removeAll { $0.at <= start }
        for (i, p) in points.enumerated() {
            let was = out.last!.used
            let restart = sub.kind == .claude ? !restarted && Offer.resets(from: was, to: p.used, at: p.at)
                : sub.kind == .devin && Self.restarts(from: was, to: p.used, next: i + 1 < points.count ? points[i + 1].used : nil)
            if restart {
                restarted = true
                // Level until the drop: a slope down to it would read as use given back over the minutes between readings.
                out.append(UsagePoint(at: max(out.last!.at, p.at.addingTimeInterval(-1)), used: was))
                out.append(p)
            } else {
                out.append(UsagePoint(at: p.at, used: max(was, p.used)))
            }
        }
        return out
    }

    /// Whether a week's use going from `was` to `used` is a reset, not one bad reading, after which the next is back at
    /// `was` or over. The newest reading has no next, and counts, since the row beside the curve shows it. Not for Codex,
    /// whose curve also takes CodexBar's samples, which don't say whose they are: two accounts with one reset time would
    /// read as resets.
    nonisolated static func restarts(from was: Double, to used: Double, next: Double?) -> Bool {
        used <= was - 10 && (next ?? used) < was
    }

    /// Usage at `t`, read off the curve by straight lines between samples.
    nonisolated static func value(_ points: [UsagePoint], at t: Date) -> Double {
        guard let first = points.first else { return 0 }
        if t <= first.at { return first.used }
        for (a, b) in zip(points, points.dropFirst()) where t <= b.at {
            let span = b.at.timeIntervalSince(a.at)
            return span > 0 ? a.used + (b.used - a.used) * t.timeIntervalSince(a.at) / span : b.used
        }
        return points.last!.used
    }
}

/// Fleet's permanent records under `root`, kept with your other archives and never pruned
///.
enum Archive {
    /// Under XCTest the archive is a new folder in the temp directory, so a test never reads or writes your
    /// records. On a Mac whose test build is ad-hoc signed (Forge) each read under ~/Desktop also stalled about 6 s,
    /// which took the Swift tests from 35 s to between 4 and 53 minutes there.
    static let testing = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    private static let testRoot: URL? = testing
        ? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("fleet-test-archive-\(UUID().uuidString)") : nil
    static let root = testRoot ?? Readers.home.appendingPathComponent("Library/Application Support/Fleet")
    /// The installed Fleet, as against Fleet Dev.
    static let installed = Bundle.main.bundleIdentifier == "org.coordinationresearch.fleet"
    static let aiUsage = root.appendingPathComponent("ai-usage")
    /// This Mac's own battery, which no other Mac reads, so every installed Fleet keeps it.
    static let battery = root.appendingPathComponent("fleet-history/battery")
    private static let here = Host.this(Host.all())
    /// Only the installed Fleet on the daily Mac writes the archives and posts notifications, so Fleet Dev
    /// and the copies every install sends to the workers (scripts/mac.sh) never double a line or an alert.
    static let live = installed && here?.role == "daily"
    /// The installed Fleet on the UI worker (Atlas) keeps the Live, Macs and Pipeline archives too, under
    /// fleet-history/standby, and the daily Mac fills its own gaps from them (historyfill.py), so a Check-in
    /// that sleeps it leaves no hole.
    static let standby = installed && !live && here?.ui == true
    /// Whether this Fleet writes the Live, Macs and Pipeline archives at all.
    static let records = live || standby
    static let history = root.appendingPathComponent(standby ? "fleet-history/standby" : "fleet-history")
    static let macs = history.appendingPathComponent("macs")
    static let pipeline = history.appendingPathComponent("pipeline")

    /// Appends one JSON line, creating the file and its folder when they're missing. Another process may rename a merged
    /// copy over the file meanwhile, so after each write this checks that the name still points at the file it wrote, and
    /// writes again when it doesn't. A line can land twice that way, never go missing. `wrote` runs between the write and
    /// the check, for the tests.
    static func append(_ line: Data, to url: URL, wrote: (() -> Void)? = nil) {
        let data = line + Data("\n".utf8)
        func opened() -> Int32 { open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644) }
        for _ in 0..<3 {
            var fd = opened()
            if fd < 0 {
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                fd = opened()
            }
            guard fd >= 0 else { return }
            let h = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            let whole: Void? = try? h.write(contentsOf: data)
            var written = stat(), named = stat()
            let known = fstat(fd, &written) == 0
            close(fd)
            guard whole != nil, known else { return }
            wrote?()
            if stat(url.path, &named) == 0, named.st_ino == written.st_ino, named.st_dev == written.st_dev { return }
        }
    }

    /// The day file for `t` in `dir`, by local date: dir/yyyy-MM-dd.jsonl.
    static func dayFile(in dir: URL, at t: Date) -> URL {
        dir.appendingPathComponent(dayName(t) + ".jsonl")
    }

    static func dayName(_ t: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: t)
    }

    /// Noon on a `dayName` day; the distant past for text that isn't one.
    static func noon(_ day: String) -> Date {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.date(from: day + " 12") ?? .distantPast
    }

    /// One reading a tool printed as a JSON object, as a line in today's file: `at` first, then the
    /// object without `dropping` (the parts that repeat earlier readings, such as mac-load's histories).
    static func line(_ json: Data, dropping: [String] = [], at now: Date) -> Data? {
        guard var obj = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else { return nil }
        for k in dropping { obj[k] = nil }
        guard !obj.isEmpty else { return nil }
        guard let body = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        let f = ISO8601DateFormatter()
        return Data(#"{"at":"\#(f.string(from: now))","#.utf8) + body.dropFirst()
    }

    /// Gzips every day file in `dir` before today's; the big archives (Macs, Pipeline) shrink about tenfold. A day that
    /// already has its .gz came twice, by a flight west after midnight: its new lines are added to that file.
    static func compressPastDays(in dir: URL, now: Date) async {
        let today = dayName(now) + ".jsonl"
        let names = Set(((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            // One that a run which stopped partway had moved aside (`mergeRepeatedDay`) counts by its own name.
            .map { $0.hasPrefix(".") && $0.hasSuffix(aside) ? String($0.dropFirst().dropLast(aside.count)) : $0 }
            .filter { $0.hasSuffix(".jsonl") && !$0.hasPrefix(".") && $0 < today }).sorted()
        for n in names {
            let plain = dir.appendingPathComponent(n)
            if [plain.path + ".gz", asidePath(plain)].contains(where: FileManager.default.fileExists(atPath:)) {
                await mergeRepeatedDay(plain)
            } else {
                _ = await Readers.run("/usr/bin/gzip", ["-f", plain.path], timeout: 300)
            }
        }
    }

    private static let aside = ".merging"
    private static func asidePath(_ plain: URL) -> String {
        plain.deletingLastPathComponent().appendingPathComponent(".\(plain.lastPathComponent)\(aside)").path
    }

    /// Adds a plain day file's lines to the .gz beside it, each line once, since a run that stopped before the last step
    /// left both. The plain file is moved aside before it's read, so an append meanwhile sees its name gone and writes
    /// again to a new one (`append`), which the next day adds. Any step that fails puts it back for the next day's try.
    /// The .gz is replaced only by one with every line that could be read from it: a gzip that was killed leaves it cut
    /// short, and then the plain file, which it removes last, has the rest. It holds the folder's lock to the end, which
    /// historyfill.py takes before it replaces a .gz, so neither writes over what the other just added.
    private static func mergeRepeatedDay(_ plain: URL) async {
        let fm = FileManager.default, moved = asidePath(plain)
        let packed = URL(fileURLWithPath: plain.path + ".gz")
        let merged = plain.deletingLastPathComponent().appendingPathComponent(".\(plain.lastPathComponent).merge")
        let mergedPacked = URL(fileURLWithPath: merged.path + ".gz"), was = URL(fileURLWithPath: merged.path + ".was.gz")
        func clear() { for file in [merged, mergedPacked, was] { try? fm.removeItem(at: file) } }
        let lock = open(plain.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC)
        guard lock >= 0 else { return }
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { return }
        clear()
        if !fm.fileExists(atPath: moved) { guard rename(plain.path, moved) == 0 else { return } }
        defer {
            clear()
            if fm.fileExists(atPath: moved) { renamex_np(moved, plain.path, UInt32(RENAME_EXCL)) }
        }
        guard let added = try? Data(contentsOf: URL(fileURLWithPath: moved)) else { return }
        var kept = Data()
        if fm.fileExists(atPath: packed.path) {
            // Judged from a copy, so a disk that won't read the .gz now is never taken for one that's cut short.
            guard let raw = try? Data(contentsOf: packed), (try? raw.write(to: was)) != nil,
                  let verdict = await Readers.run("/bin/sh", ["-c", #"/usr/bin/gzip -t "$1" 2>/dev/null; echo $?"#, "sh", was.path], timeout: 300)
            else { return }
            let whole = verdict == Data("0\n".utf8)
            // The first newline is the echo's, since a command that prints nothing reads as one that failed.
            guard let read = await Readers.run("/bin/sh", ["-c", #"echo; /usr/bin/gzip -dc "$1" 2>/dev/null"# + (whole ? "" : "; exit 0"), "sh", was.path], timeout: 300),
                  let end = read.lastIndex(of: 10) else { return }
            kept = whole ? read : Data(read[...end])
        }
        var seen = Set<Data>(), body = Data()
        for line in kept.split(separator: 10) + added.split(separator: 10) where seen.insert(line).inserted {
            body += line + Data("\n".utf8)
        }
        guard (try? body.write(to: merged)) != nil else { return }
        _ = await Readers.run("/usr/bin/gzip", ["-f", merged.path], timeout: 300)
        // gzip removes what it packed only once the .gz is whole.
        guard !fm.fileExists(atPath: merged.path), rename(mergedPacked.path, packed.path) == 0 else { return }
        try? fm.removeItem(atPath: moved)
    }
}

/// Appends one reading a minute (or `every` seconds) to a day file, gzipping past days once a day.
@MainActor
final class ReadingLog {
    private let dir: URL
    private let every: TimeInterval
    private let dropping: [String]
    private var last: Date?
    private var compressedDay: String?

    init(_ dir: URL, every: TimeInterval = 60, dropping: [String] = []) {
        self.dir = dir; self.every = every; self.dropping = dropping
    }

    func add(_ json: Data, now: Date = .now) {
        if let last, now.timeIntervalSince(last) < every { return }
        guard let line = Archive.line(json, dropping: dropping, at: now) else { return }
        last = now
        Archive.append(line, to: Archive.dayFile(in: dir, at: now))
        let day = Archive.dayName(now)
        if compressedDay != day {
            compressedDay = day
            let dir = dir
            Task { await Archive.compressPastDays(in: dir, now: now) }
        }
    }
}
