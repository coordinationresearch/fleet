import Foundation
import Synchronization

/// A Mac from mac-load's hosts.json. The launcher runs on one and treats one other as remote.
nonisolated public struct Mac: Sendable, Hashable {
    /// The hosts.json key ("Desk", "Shed", "Server").
    public var key: String
    /// The name the user reads: hosts.json's `shown` ("Desk"), else its label.
    public var label: String
    /// hosts.json's own label where `label` is another name ("MacBook"): "@" and the files still take it.
    public var alias: String?
    /// Paradev's host ID, for `--host`. Empty on an only Mac until ParaDev's first list names it.
    public var hostId: String { learned?.id ?? fixedId }
    private let fixedId: String
    /// Set on an only Mac, which no file gives an ID. Every copy of the Mac shares it, so all of them know the ID at once.
    private var learned: LearnedID?
    /// The SSH alias the other Macs use to reach this one.
    public var sshAlias: String
    /// Hostname prefixes that mean this Mac.
    public var hostnames: [String]
    /// hosts.json's role: "daily" for the Mac the user sits at, "worker" for the others, nil when the file has none.
    public var role: String?
    /// hosts.json's `spare`: a worker that takes a new session only while it's under `Routing.sessionBusy`.
    public var spare: Bool
    /// hosts.json's `"sessions": false`: a worker no fresh session moves to. True when the key is missing. A rented Mac
    /// reads `"rented_projects": true` instead: its own ParaDev lists only the projects that land from there.
    public var sessions: Bool
    /// hosts.json's `"rented": true`: a Mac that takes a session only for a project its list holds.
    public var rented: Bool
    /// hosts.json's `"starts_elsewhere"`: IDs of projects whose new sessions go to another Mac unless the prompt names this one
    /// with "@", such as ones that have to deploy, install or sign in on another.
    public var startsElsewhere: Set<String>
    /// hosts.json's `"ui": true`: the Mac agents' UI work runs on, so another free worker takes a session first.
    public var ui: Bool
    /// The Mac the Inbox's service runs on, by hosts.json.
    public var inbox: Bool
    /// hosts.json's SF Symbol for this Mac, the one Fleet and ParaDev Fleet draw.
    public var symbol: String

    public init(key: String, label: String, hostId: String, sshAlias: String, hostnames: [String] = [], role: String? = nil,
                spare: Bool = false, sessions: Bool = true, rented: Bool = false, startsElsewhere: Set<String> = [],
                ui: Bool = false, inbox: Bool = false, symbol: String? = nil, alias: String? = nil) {
        self.alias = alias
        self.key = key
        self.label = label
        fixedId = hostId
        self.sshAlias = sshAlias
        self.hostnames = hostnames
        self.role = role
        self.spare = spare
        self.sessions = sessions
        self.rented = rented
        self.startsElsewhere = startsElsewhere
        self.ui = ui
        self.inbox = inbox
        self.symbol = symbol ?? "desktopcomputer"
    }

    /// The only Mac there is, on one with no hosts.json. It goes by "this Mac", and no list or menu offers it.
    static func only() -> Mac {
        var mac = Mac(key: "local", label: "this Mac", hostId: "", sshAlias: "localhost", role: "daily")
        mac.learned = LearnedID()
        return mac
    }

    /// Whether it's the only one.
    public var isOnly: Bool { learned != nil }

    /// Takes the host ID a ParaDev list from this Mac gave. Does nothing for a Mac hosts.json lists.
    func learn(hostId: String) { learned?.id = hostId }

    /// Whether `name` is one of this Mac's: the one drawn, its label in hosts.json or its key.
    public func answers(to name: String?) -> Bool { name != nil && [label, alias, key].contains(name) }

    /// The `--local` or `--host <id>` arguments for a CLI call that targets this Mac.
    public func hostArguments(from here: Mac) -> [String] {
        self == here ? ["--local"] : ["--host", hostId]
    }
}

/// An only Mac's host ID, kept in memory. Two are equal only when they're the same one, so learning the ID changes no
/// Mac's hash.
nonisolated private final class LearnedID: Sendable, Hashable {
    private let value = Mutex("")
    var id: String {
        get { value.withLock { $0 } }
        set { value.withLock { $0 = newValue } }
    }
    static func == (a: LearnedID, b: LearnedID) -> Bool { a === b }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

/// The Mac the launcher runs on and the one it sends sessions to, read from hosts.json, or this Mac alone (`one`).
/// The other Mac is the first other one in the file, as mac-load's `hostload.other_mac` picks.
/// `all` is every Mac, whose workspaces the queue lists.
nonisolated public struct Hosts: Sendable, Equatable {
    public var here: Mac
    /// Nil when there's no other Mac.
    public var other: Mac?
    public var all: [Mac]

    public init(here: Mac, other: Mac?, all: [Mac]? = nil) {
        let other = other == here ? nil : other
        self.here = here
        self.other = other
        self.all = all ?? [here] + (other.map { [$0] } ?? [])
    }

    /// This Mac alone.
    public static func one() -> Hosts { Hosts(here: .only(), other: nil) }

    /// Whether this Mac is the only one: no Mac to pick, no load to compare and nothing to reach over ssh.
    public var isOne: Bool { workers.isEmpty }

    /// Every Mac but this one, in file order: the order a new session tries them in.
    public var workers: [Mac] { all.filter { $0 != here } }

    /// The Mac hosts.json gives this host ID, nil when it names none: a caller never falls back to another Mac, which
    /// could hold a different workspace with the same ID.
    /// What an only Mac kept before it knew its ID has none, and is its own. Until it knows, any other ID is nobody's: the
    /// message may be for a Mac hosts.json used to list.
    public func mac(hostId: String) -> Mac? {
        if here.isOnly, hostId.isEmpty { return here }
        return all.first { $0.hostId == hostId }
    }

    /// Whether this only Mac's ID isn't known yet, so nobody can say whose a kept ID is.
    public var isLearning: Bool { here.isOnly && here.hostId.isEmpty }

    public static let paths = ThisBuild.hosts.map { NSString(string: $0).expandingTildeInPath }

    /// Every Mac in hosts.json, in file order.
    public static func macs(json: Data) throws -> [Mac] {
        /// A symbol that isn't text reads as none, so a bad icon never costs the list its Macs.
        struct Symbol: Decodable {
            var name: String?
            init(from decoder: Decoder) throws { name = try? decoder.singleValueContainer().decode(String.self) }
        }
        /// A value that isn't a list of IDs holds nothing back, as hostload.starts_project reads it.
        struct IDs: Decodable {
            var ids: [String]?
            init(from decoder: Decoder) throws { ids = try? decoder.singleValueContainer().decode([String].self) }
        }
        struct Entry: Decodable {
            var label: String?
            var shown: String?
            var name: String?
            var hostnames: [String]?
            var ssh: String?
            var host_id: String?
            var role: String?
            var spare: Bool?
            var sessions: Bool?
            var rented: Bool?
            var rented_projects: Bool?
            var starts_elsewhere: IDs?
            var ui: Bool?
            var inbox: Bool { false }
            var symbol: Symbol?
        }
        // JSONDecoder drops key order, so read the order from JSONSerialization's ordered keys.
        let entries = try JSONDecoder().decode([String: Entry].self, from: json)
        return try orderedKeys(json).compactMap { key in
            guard let entry = entries[key], let hostId = entry.host_id, let ssh = entry.ssh else { return nil }
            let own = entry.label ?? entry.name ?? key
            return Mac(key: key, label: entry.shown ?? own, hostId: hostId, sshAlias: ssh, hostnames: entry.hostnames ?? [],
                       role: entry.role, spare: entry.spare ?? false,
                       sessions: entry.rented == true ? entry.rented_projects == true : entry.sessions ?? true,
                       rented: entry.rented ?? false, startsElsewhere: Set(entry.starts_elsewhere?.ids ?? []), ui: entry.ui ?? false,
                       inbox: entry.inbox, symbol: entry.symbol?.name,
                       alias: entry.shown == nil || entry.shown == own ? nil : own)
        }
    }

    /// The top-level keys in the order the file writes them.
    static func orderedKeys(_ json: Data) throws -> [String] {
        let text = String(decoding: json, as: UTF8.self)
        let pattern = try NSRegularExpression(pattern: #"^\s*"([^"]+)"\s*:\s*\{"#, options: .anchorsMatchLines)
        return pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    /// This Mac is the one with the longest hostname that prefixes this one's ("shed-2" also starts with
    /// "shed"), else the first in the file.
    /// The other is the first other Mac. Nil when the file names fewer than two.
    public static func pick(hostname: String, macs: [Mac]) -> Hosts? {
        let fits = macs.map { mac in mac.hostnames.filter { hostname.hasPrefix($0) }.map(\.count).max() ?? 0 }
        let best = fits.max() ?? 0
        let here = best > 0 ? macs[fits.firstIndex(of: best)!] : macs.first
        guard let here, let other = macs.first(where: { $0 != here }) else { return nil }
        return Hosts(here: here, other: other, all: macs)
    }

    /// Reads the hostname with gethostname, which never does a DNS lookup.
    public static var hostname: String {
        var buffer = [CChar](repeating: 0, count: 256)
        gethostname(&buffer, 255)
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// The first hosts.json that names two Macs, or nil.
    public static func load() -> Hosts? {
        for path in paths {
            guard let data = FileManager.default.contents(atPath: path),
                  let macs = try? macs(json: data),
                  let hosts = pick(hostname: hostname, macs: macs) else { continue }
            return hosts
        }
        return nil
    }

    /// `load`'s Macs, else this one alone.
    public static func current() -> Hosts { load() ?? one() }
}

/// The numbers are `mac-load/hostload.py`'s too, and a test holds the two together.
nonisolated public enum Routing {
    public static let busy = 4.0
    public static let clearRatio = 0.5
    /// Load per core under which a worker takes a new session while the daily Mac is over its cap, and the daily Mac's cap
    /// when cap.json is missing or stale or the cap is lifted while the user is away.
    public static let sessionBusy = 2.0
    /// Seconds a cap.json reading stays fresh.
    public static let capFresh = 90.0
    /// Seconds a worker's health check stays fresh: hostload.py's HEALTH_FRESH.
    public static let healthFresh = 20 * 60.0

    /// The daily Mac's load cap as mac-load publishes it: whether it's on, the cap and the load per core it read. `off` is
    /// a cap the user turned off; one that's neither on nor off is lifted, because the user is away from the daily Mac.
    public struct Cap: Sendable, Equatable {
        public var on: Bool
        public var cap: Double
        public var load: Double
        public var time: Double
        public var off: Bool

        public init(on: Bool, cap: Double, load: Double, time: Double, off: Bool = false) {
            self.on = on
            self.off = off
            self.cap = cap
            self.load = load
            self.time = time
        }
    }

    /// Whether the daily Mac is over its load cap: a fresh cap.json that's on with its load at the cap or more, else
    /// (no cap.json, a stale one, or a cap lifted while the user is away) its own load at `sessionBusy` per core or more.
    /// A cap the user turned off moves nothing.
    public static func overCap(_ cap: Cap?, load: Double?, now: Double) -> Bool {
        if let cap, abs(now - cap.time) <= capFresh, cap.on || cap.off { return cap.on && cap.load >= cap.cap }
        return (load ?? 0) >= sessionBusy
    }

    /// The worker a fresh session goes to while the daily Mac is over its cap or this worker is at
    /// `sessionBusy` per core or more: of the other workers that have the project and aren't stopped by
    /// their health check, the least loaded under `sessionBusy` per core, the `ui` one after the rest and the `spare` one
    /// last; else the least loaded that isn't `spare`, when it's less loaded than this Mac. It
    /// needn't be at half this Mac's load, which would keep every session off a worker that is only somewhat busy.
    /// Never the daily Mac, unless `daily` (the second start row's pick from a worker, the daily Mac first), nor one whose `sessions` is false. Nil keeps it here.
    public static func sessionWorker(_ hosts: Hosts, loads: [Mac: Double], haveProject: Set<Mac>, sick: Set<Mac> = [],
                                     mine: Double?, daily: Bool = false) -> Mac? {
        let ready = hosts.workers.filter {
            (daily || $0.role != "daily") && $0.sessions && haveProject.contains($0) && !sick.contains($0) && loads[$0] != nil
        }
        /// 0 for the daily Mac, then the other workers, the `ui` Mac and the `spare` one.
        func rank(_ mac: Mac) -> Int { mac.role == "daily" ? 0 : mac.spare ? 3 : mac.ui ? 2 : 1 }
        // `min` keeps the first of two equals, so a tie goes by file order.
        if let free = ready.filter({ loads[$0]! < sessionBusy }).min(by: { (rank($0), loads[$0]!) < (rank($1), loads[$1]!) }) { return free }
        guard let mine else { return nil }
        return ready.filter { !$0.spare && loads[$0]! < mine }.min { loads[$0]! < loads[$1]! }
    }

    /// The Mac a new session goes to. On the daily Mac while it's over its cap, or on a worker at `sessionBusy` per
    /// core or more, `sessionWorker`'s pick. Otherwise
    /// the rule for a launch here: the other Mac only when this one is at `busy` per core or more and the
    /// other at half that or less, and only when it has the project and its health check doesn't stop new sessions. `flip` (the second start row) swaps the choice: from this
    /// Mac to the worker a busy daily Mac would pick (or the first with the project), from a worker back here.
    public static func route(_ hosts: Hosts, loads: [Mac: Double], haveProject: Set<Mac>, sick: Set<Mac> = [],
                             overCap: Bool = false, flip: Bool = false) -> Mac {
        let here = hosts.here, other = hosts.other
        let mine = loads[here]
        // A Mac no session starts on (such as a rented one) hands a launch there to the first worker that takes sessions.
        var pick = here.sessions ? here : hosts.workers.first { $0.sessions && haveProject.contains($0) } ?? here
        let busyWorker = here.role == "worker" && (mine ?? 0) >= sessionBusy
        if (here.role == "daily" && overCap) || busyWorker {
            pick = sessionWorker(hosts, loads: loads, haveProject: haveProject, sick: sick, mine: mine) ?? here
        } else if let other, other.sessions, haveProject.contains(other), !sick.contains(other), let mine, let theirs = loads[other], mine >= busy, theirs <= mine * clearRatio {
            pick = other
        }
        if flip {
            pick = pick != here ? here
                : sessionWorker(hosts, loads: loads, haveProject: haveProject, sick: sick, mine: .infinity, daily: true)
                ?? hosts.workers.first { $0.sessions && haveProject.contains($0) } ?? here
        }
        return pick
    }

    /// Why `place` chose its Mac, as the New Workspace overlay reads it.
    public enum Why: String, Sendable {
        case stay
        case overCap = "over-cap"
        case busy, sick
        case noProject = "no-project"
        /// hosts.json's `"sessions": false`.
        case noSessions = "no-sessions"
    }

    /// Where a session that would start on `from` goes, for ParaDev Fleet's New Workspace overlay (LaunchRules.swift): `route`
    /// as if `from` were this Mac, after leaving a Mac that can't take the session. `projects` holds each Mac's list
    /// that read; a Mac with none counts as having the project while the session is there, but never draws one in. A
    /// session viewed on a worker never moves to the daily Mac, unless that worker lacks the project. One whose `prompt`
    /// names one of the user's own Macs (`namesOwnMac`) goes to no rented Mac.
    public static func place(_ hosts: Hosts, from: Mac, project: String?, projects: [Mac: Set<String>], loads: [Mac: Double],
                             sick: Set<Mac> = [], overCap: Bool = false, prompt: String = "") -> (mac: Mac, why: Why) {
        let ownOnly = namesOwnMac(prompt, macs: hosts.all)
        // With no project named, any Mac but a rented one fits.
        func has(_ mac: Mac) -> Bool {
            !(ownOnly && mac.rented) && project.map { projects[mac]?.contains($0) == true && !mac.startsElsewhere.contains($0) } ?? !mac.rented
        }
        guard let other = hosts.all.first(where: { $0 != from }) else { return (from, .stay) }
        let hosts = Hosts(here: from, other: other, all: hosts.all)
        let have = Set(hosts.workers.filter(has))
        /// The worker for a session that can't stay: `sessionWorker`'s pick at any load, else the first with the project.
        func away() -> Mac? {
            sessionWorker(hosts, loads: loads, haveProject: have, sick: sick, mine: .infinity)
                ?? hosts.workers.first { $0.role != "daily" && $0.sessions && have.contains($0) && !sick.contains($0) }
        }
        if ownOnly, from.rented {
            // It can't stay, even while no list has loaded: the daily Mac, which every project is on, takes it then.
            return (away() ?? hosts.all.first { $0.role == "daily" } ?? from, .noSessions)
        }
        if let project, let list = projects[from], !list.contains(project) {
            if let daily = hosts.workers.first(where: { $0.role == "daily" && has($0) }) {
                return (place(hosts, from: daily, project: project, projects: projects, loads: loads, sick: sick, overCap: overCap, prompt: prompt).mac, .noProject)
            }
            return (away() ?? from, .noProject)
        }
        // A rented Mac keeps only a session whose project its list holds: one that didn't read confirms nothing. Any Mac
        // sends on a project it starts elsewhere. With no other worker for it, the daily Mac takes it, and takes one that
        // starts elsewhere even while its own list hasn't read (`LauncherModel.has` counts that as having it too).
        let elsewhere = project.map(from.startsElsewhere.contains) ?? false
        if elsewhere || from.rented && !has(from) {
            let daily = hosts.workers.first { $0.role == "daily" && (has($0) || elsewhere && projects[$0] == nil) }
            return (away() ?? daily).map { ($0, .noSessions) } ?? (from, .stay)
        }
        if !from.sessions { return away().map { ($0, .noSessions) } ?? (from, .stay) }
        // Its health check stops new sessions, so its own load doesn't count: in a short lull no
        // other Mac may be under it, and the session would stay on a Mac that can't run it.
        if from.role == "worker", sick.contains(from) {
            return sessionWorker(hosts, loads: loads, haveProject: have, sick: sick, mine: .infinity).map { ($0, .sick) } ?? (from, .stay)
        }
        let pick = route(hosts, loads: loads, haveProject: have, sick: sick, overCap: overCap)
        return (pick, pick == from ? .stay : from.role == "daily" && overCap ? .overCap : .busy)
    }

    /// Whether a prompt names one of the user's own Macs, by a name hosts.json gives it ("Desk", "MacBook") or as "my
    /// Mac", "my laptop" or "the MacBook". That session never starts on a rented Mac, which can't reach them.
    public static func namesOwnMac(_ prompt: String, macs: [Mac]) -> Bool {
        guard !prompt.isEmpty else { return false }
        // "Shed 64" and "shed-64" as dictation writes them: a digit may stand apart from the letters beside it.
        let names = macs.filter { !$0.rented }.flatMap { [$0.label, $0.alias ?? ""] }.filter { !$0.isEmpty }.map {
            NSRegularExpression.escapedPattern(for: $0)
                .replacingOccurrences(of: "(?<=[A-Za-z])(?=[0-9])|(?<=[0-9])(?=[A-Za-z])", with: "[ -]?", options: .regularExpression)
        }
        let pattern = "(?<!\\w)(?<!\\bv[ -])(?:" + (names + ["mac ?books?", "(?:my|this) (?:macs?|laptop|computer)"]).joined(separator: "|") + ")(?!\\w)"
        return prompt.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Load per core from `sysctl -n vm.loadavg hw.ncpu` output, as "{ 12.13 18.12 23.21 }\n10": the higher of the
    /// 1- and 5-minute loads, as mac-load reads it. The 1-minute load alone drops between two
    /// builds, so a worker that is about to be busy again would keep a new session.
    public static func perCore(sysctl output: String) -> Double? {
        let numbers = output
            .split(separator: "\n").prefix(2).joined(separator: " ")
            .split(whereSeparator: { " {}".contains($0) })
            .compactMap { Double($0) }
        guard numbers.count >= 4, numbers[3] > 0 else { return nil }
        return max(numbers[0], numbers[1]) / numbers[3]
    }

    /// The remote read: load and core count, then the health check's `stops` and `time`, then
    /// what each agent runs there with no model picked (`ModelPick.defaults(remote:)`).
    public static let remoteRead = "sysctl -n vm.loadavg hw.ncpu; f=~/.local/state/fleet-health/status.json; "
        + "/usr/bin/plutil -extract stops json -o - $f 2> /dev/null; echo; /usr/bin/plutil -extract time raw -o - $f 2> /dev/null; "
        + ModelPick.remoteRead

    /// Whether `remoteRead`'s output says a fresh health check stops new sessions on that Mac.
    public static func sick(remote output: String, now: Double) -> Bool {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.count >= 4, let time = Double(lines[3]), now - time <= healthFresh,
              let stops = try? JSONSerialization.jsonObject(with: Data(lines[2].utf8)) as? [String] else { return false }
        return stops.contains("sessions")
    }

    /// How long a mark stands: past any session's start.
    public static let placedKeep = 24 * 3600.0

    /// Marks a branch the launcher started on this Mac with an empty file in `dir`, and drops marks older than `placedKeep`. False when
    /// the mark wasn't written.
    @discardableResult
    public static func markPlaced(branch: String, dir: String, now: Date = Date()) -> Bool {
        let files = FileManager.default
        guard !branch.isEmpty, !branch.contains("/"), !branch.hasPrefix(".") else { return false }
        try? files.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for name in (try? files.contentsOfDirectory(atPath: dir)) ?? [] {
            let path = (dir as NSString).appendingPathComponent(name)
            if let made = (try? files.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
               now.timeIntervalSince(made) > placedKeep {
                try? files.removeItem(atPath: path)
            }
        }
        return files.createFile(atPath: (dir as NSString).appendingPathComponent(branch), contents: Data())
    }

    /// This Mac's, read the same way.
    public nonisolated static func localPerCore() -> Double? {
        var loads = [Double](repeating: 0, count: 3)
        guard getloadavg(&loads, 3) > 1 else { return nil }
        return max(loads[0], loads[1]) / Double(ProcessInfo.processInfo.activeProcessorCount)
    }
}
