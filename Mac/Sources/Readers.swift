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
    static func pythonReady(in folders: [String] = developerFolders) -> Bool {
        folders.contains { FileManager.default.isExecutableFile(atPath: $0 + "/usr/bin/python3") }
    }

    /// Runs a command and returns its stdout, or nil if it fails or runs past `timeout`. iOS runs no commands, so
    /// there it's always nil.
    static func run(_ path: String, _ args: [String], timeout: TimeInterval = 120) async -> Data? {
        guard case .output(let data) = await capture(path, args, timeout: timeout) else { return nil }
        return data
    }

    /// What a command came to: what it printed, a failure (it didn't start, exited with an error or printed nothing), or
    /// why it was stopped.
    enum Captured: Equatable, Sendable {
        case output(Data), failed, timedOut, tooBig
    }

    /// Runs a command as `run` does and says why when there's no output. It always comes back: past `timeout`, or past
    /// `limit` bytes, the command gets SIGTERM, then SIGKILL `grace` seconds later, and nothing more is read, so neither a
    /// command that ignores SIGTERM nor a child of its own that still holds stdout keeps the caller waiting.
    static func capture(_ path: String, _ args: [String], timeout: TimeInterval = 120, limit: Int = .max,
                        grace: TimeInterval = 5) async -> Captured {
        #if os(macOS)
        if path == "/usr/bin/python3", !pythonReady() { return .failed }
        return await Task.detached { wait(path, args, timeout: timeout, limit: limit, grace: grace) }.value
        #else
        return .failed
        #endif
    }

    #if os(macOS)
    private static func wait(_ path: String, _ args: [String], timeout: TimeInterval, limit: Int, grace: TimeInterval) -> Captured {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(home.path)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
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
        guard on.contains(kind), let data = await run(codexbar, ["usage", "--json", "--provider", kind.rawValue]) else { return nil }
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

    @MainActor static func codexbarWeekly(_ kind: Sub.Kind, reset: Date) -> [UsagePoint] {
        Parse.weeklyHistory(codexbarSeries(kind), reset: reset)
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
    private struct Line: Codable { var at: Date; var used: [String: Double]; var resets: [String: Date]?; var balances: [String: Double]? }
    private let url: URL
    private var lines: [Line] = []

    init() {
        // Kept forever with your other usage archives, not in Application Support.
        try? FileManager.default.createDirectory(at: Archive.aiUsage, withIntermediateDirectories: true)
        url = Archive.aiUsage.appendingPathComponent("quotas-history.jsonl")
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        lines = (try? String(contentsOf: url, encoding: .utf8))?
            .split(separator: "\n").compactMap { try? dec.decode(Line.self, from: Data($0.utf8)) } ?? []
    }

    /// Adds a sample, at most one per 10 minutes, and keeps every one.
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

    func record(_ subs: [Sub], at now: Date) {
        if let last = lines.last, now.timeIntervalSince(last.at) < 600 { return }
        let line = Line(at: now, used: Dictionary(subs.map { ($0.id, $0.weekUsed) }, uniquingKeysWith: { a, _ in a }),
                        resets: Dictionary(subs.compactMap { s in s.weekReset.map { (s.id, $0) } }, uniquingKeysWith: { a, _ in a }),
                        balances: Dictionary(subs.compactMap { s in s.balance.map { (s.id, $0) } }, uniquingKeysWith: { a, _ in a }))
        lines.append(line)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(line) { Archive.append(data, to: url) }
    }

    /// How many subs of this kind the newest sample that has any holds, over the last 30 days. Zero means the
    /// service isn't in use here, so a read that fails isn't a problem to report.
    func known(_ kind: Sub.Kind, now: Date) -> Int {
        for l in lines.reversed() {
            if l.at < now.addingTimeInterval(-30 * 86_400) { break }
            let n = l.used.keys.filter { $0.hasPrefix("\(kind.rawValue):") }.count
            if n > 0 { return n }
        }
        return 0
    }

    /// Every sample taken since `since`: each sub's weekly percent used and, when saved, its reset.
    func readings(since: Date) -> [(at: Date, used: [String: Double], resets: [String: Date])] {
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
        out += Readers.codexbarSeries(kind).flatMap { $0 }
        return out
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
        let current = curve(for: sub, now: now)
        var total = sub.weekUsed - Self.value(current, at: max(cut, start))
        if cut < start {
            let previous = samples(for: sub, windowReset: start, now: now)
            if previous.count > 1, let last = previous.last {
                total += last.used - Self.value(previous, at: cut)
            }
        }
        return max(0, total)
    }

    private func samples(for sub: Sub, windowReset reset: Date, now: Date) -> [UsagePoint] {
        let start = reset.addingTimeInterval(-Sub.week)
        var points = lines.compactMap { l -> UsagePoint? in
            guard l.at >= start, l.at < reset, let used = l.used[sub.id] else { return nil }
            return UsagePoint(at: l.at, used: used)
        }
        if sub.kind != .devin {
            points += Readers.codexbarWeekly(sub.kind, reset: reset)
        }
        if reset == sub.weekReset { points.append(UsagePoint(at: now, used: sub.weekUsed)) }
        points.sort { $0.at < $1.at }
        // A window starts at zero; usage never goes down inside one.
        var out = [UsagePoint(at: start, used: 0)]
        for p in points where p.at > start {
            out.append(UsagePoint(at: p.at, used: max(out.last!.used, p.used)))
        }
        return out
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
    static let root = Readers.home.appendingPathComponent("Library/Application Support/Fleet")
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

    /// Gzips every day file in `dir` before today's; the big archives (Macs, Pipeline) shrink about tenfold.
    static func compressPastDays(in dir: URL, now: Date) async {
        let today = dayName(now) + ".jsonl"
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasSuffix(".jsonl") && $0 < today }.sorted()
        for n in names { _ = await Readers.run("/usr/bin/gzip", ["-f", dir.appendingPathComponent(n).path], timeout: 300) }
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
