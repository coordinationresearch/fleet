import Foundation


public struct Glance: Decodable, Equatable, Sendable {
    public var v: Int?
    public var quotas: Quotas?
    public var pipeline: Pipeline?
    public var macs: Macs?
    public var battery: Battery?

    public init(v: Int? = 1, quotas: Quotas? = nil, pipeline: Pipeline? = nil, macs: Macs? = nil, battery: Battery? = nil) {
        self.v = v
        self.quotas = quotas
        self.pipeline = pipeline
        self.macs = macs
        self.battery = battery
    }

    enum CodingKeys: String, CodingKey { case v, quotas, pipeline, macs, battery, state }

    public init(from decoder: Decoder) throws {
        var c = try decoder.container(keyedBy: CodingKeys.self)
        if c.contains(.state), !c.contains(.quotas), !c.contains(.pipeline), !c.contains(.macs), !c.contains(.battery) {
            c = try c.nestedContainer(keyedBy: CodingKeys.self, forKey: .state)
        }
        v = try? c.decodeIfPresent(Int.self, forKey: .v)
        quotas = try? c.decodeIfPresent(Quotas.self, forKey: .quotas)
        pipeline = try? c.decodeIfPresent(Pipeline.self, forKey: .pipeline)
        macs = try? c.decodeIfPresent(Macs.self, forKey: .macs)
        battery = try? c.decodeIfPresent(Battery.self, forKey: .battery)
    }

    public static func decode(_ data: Data) throws -> Glance {
        try JSONDecoder().decode(Glance.self, from: data)
    }

    public struct Quotas: Decodable, Equatable, Sendable {
        public var at: Date?
        public var problem: String?
        public var leftPct: Int?
        public var pace: Double?
        public var paceLevel: Int?
        public var dry: String?
        public var accounts: [Account]
        public var main: Int?

        public struct Account: Decodable, Equatable, Sendable {
            public var used: Double
            public var pace: Double?
            public var full: Bool

            public init(used: Double, pace: Double? = nil, full: Bool = false) {
                self.used = used
                self.pace = pace
                self.full = full
            }

            enum CodingKeys: String, CodingKey { case used, pace, full }

            public init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                used = try c.decode(Double.self, forKey: .used)
                pace = try? c.decodeIfPresent(Double.self, forKey: .pace)
                full = (try? c.decodeIfPresent(Bool.self, forKey: .full)) ?? (used >= 98)
            }
        }

        public init(at: Date? = nil, problem: String? = nil, leftPct: Int? = nil, pace: Double? = nil, paceLevel: Int? = nil,
                    dry: String? = nil, accounts: [Account] = [], main: Int? = nil) {
            self.main = main
            self.at = at
            self.problem = problem
            self.leftPct = leftPct
            self.pace = pace
            self.paceLevel = paceLevel
            self.dry = dry
            self.accounts = accounts
        }

        enum CodingKeys: String, CodingKey {
            case at, problem, pace, dry, accounts, main
            case leftPct = "left_pct", paceLevel = "pace_level"
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            at = Stamp.read(c, .at)
            problem = try? c.decodeIfPresent(String.self, forKey: .problem)
            leftPct = try? c.decodeIfPresent(Int.self, forKey: .leftPct)
            pace = try? c.decodeIfPresent(Double.self, forKey: .pace)
            paceLevel = try? c.decodeIfPresent(Int.self, forKey: .paceLevel)
            dry = try? c.decodeIfPresent(String.self, forKey: .dry)
            let raw = (try? c.decodeIfPresent([Lossy<Account>].self, forKey: .accounts)) ?? []
            accounts = raw.compactMap(\.value)
            let lead: Int? = try? c.decodeIfPresent(Int.self, forKey: .main)
            main = lead.map { n in raw.prefix(max(0, n)).filter { $0.value != nil }.count }
        }
    }

    public struct Pipeline: Decodable, Equatable, Sendable {
        public var at: Date?
        public var problem: String?
        public var lastHour: Int?
        public var projects: [String]
        public var hours: [[Int]]
        public var queue: Queue?
        public var sessions: [String: Int]
        public var cloud: Int
        public var stuck: Int

        public struct Queue: Decodable, Equatable, Sendable {
            public var count: Int
            public var state: String

            public init(count: Int, state: String) {
                self.count = count
                self.state = state
            }
        }

        public init(at: Date? = nil, problem: String? = nil, lastHour: Int? = nil, projects: [String] = [], hours: [[Int]] = [],
                    queue: Queue? = nil, sessions: [String: Int] = [:], cloud: Int = 0, stuck: Int = 0) {
            self.at = at
            self.problem = problem
            self.lastHour = lastHour
            self.projects = projects
            self.hours = hours
            self.queue = queue
            self.sessions = sessions
            self.cloud = cloud
            self.stuck = stuck
        }

        enum CodingKeys: String, CodingKey {
            case at, problem, projects, hours, queue, sessions, cloud, stuck
            case lastHour = "last_hour"
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            at = Stamp.read(c, .at)
            problem = try? c.decodeIfPresent(String.self, forKey: .problem)
            lastHour = try? c.decodeIfPresent(Int.self, forKey: .lastHour)
            projects = (try? c.decodeIfPresent([String].self, forKey: .projects)) ?? []
            hours = ((try? c.decodeIfPresent([[Int]].self, forKey: .hours)) ?? []).map { $0.map(Self.drawn) }
            queue = try? c.decodeIfPresent(Queue.self, forKey: .queue)
            sessions = ((try? c.decodeIfPresent([String: Int].self, forKey: .sessions)) ?? [:]).mapValues(Self.drawn)
            cloud = Self.drawn((try? c.decodeIfPresent(Int.self, forKey: .cloud)) ?? 0)
            stuck = Self.drawn((try? c.decodeIfPresent(Int.self, forKey: .stuck)) ?? 0)
        }

        private static func drawn(_ n: Int) -> Int { min(max(n, 0), 999) }
    }

    public struct Macs: Decodable, Equatable, Sendable {
        public var at: Date?
        public var problem: String?
        public var macs: [Mac]

        public struct Mac: Decodable, Equatable, Sendable, Identifiable {
            public var id: String { key }
            public var key: String
            public var name: String
            public var role: String?
            public var color: String?
            public var symbol: String?
            public var status: String?
            public var perCore: Double?
            public var loadLevel: Int
            public var freeGb: Double?
            public var freeLevel: Int
            public var mark: Int
            public var staleS: Int?
            public var tailscale: String?

            public init(key: String, name: String, role: String? = nil, color: String? = nil, symbol: String? = nil, status: String? = nil,
                        perCore: Double? = nil, loadLevel: Int = 0, freeGb: Double? = nil, freeLevel: Int = 0, mark: Int = 0,
                        staleS: Int? = nil, tailscale: String? = nil) {
                self.key = key
                self.name = name
                self.role = role
                self.color = color
                self.symbol = symbol
                self.status = status
                self.perCore = perCore
                self.loadLevel = loadLevel
                self.freeGb = freeGb
                self.freeLevel = freeLevel
                self.mark = mark
                self.staleS = staleS
                self.tailscale = tailscale
            }

            enum CodingKeys: String, CodingKey {
                case key, name, role, color, symbol, status, mark, tailscale
                case perCore = "per_core", loadLevel = "load_level", freeGb = "free_gb", freeLevel = "free_level"
                case staleS = "stale_s"
            }

            public init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                key = try c.decode(String.self, forKey: .key)
                name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? key
                role = try? c.decodeIfPresent(String.self, forKey: .role)
                color = try? c.decodeIfPresent(String.self, forKey: .color)
                symbol = try? c.decodeIfPresent(String.self, forKey: .symbol)
                status = try? c.decodeIfPresent(String.self, forKey: .status)
                perCore = try? c.decodeIfPresent(Double.self, forKey: .perCore)
                loadLevel = (try? c.decodeIfPresent(Int.self, forKey: .loadLevel)) ?? 0
                freeGb = try? c.decodeIfPresent(Double.self, forKey: .freeGb)
                freeLevel = (try? c.decodeIfPresent(Int.self, forKey: .freeLevel)) ?? 0
                mark = (try? c.decodeIfPresent(Int.self, forKey: .mark)) ?? 0
                staleS = try? c.decodeIfPresent(Int.self, forKey: .staleS)
                tailscale = try? c.decodeIfPresent(String.self, forKey: .tailscale)
            }

            public var off: Bool { status == "unreachable" || perCore == nil }
        }

        public init(at: Date? = nil, problem: String? = nil, macs: [Mac] = []) {
            self.at = at
            self.problem = problem
            self.macs = macs
        }

        enum CodingKeys: String, CodingKey { case at, problem, macs }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            at = Stamp.read(c, .at)
            problem = try? c.decodeIfPresent(String.self, forKey: .problem)
            macs = (try? c.decodeIfPresent([Lossy<Mac>].self, forKey: .macs))?.compactMap(\.value) ?? []
        }
    }

    public struct Battery: Decodable, Equatable, Sendable {
        public var at: Date?
        public var problem: String?
        public var mac: String?
        public var pct: Int?
        public var state: String?
        public var minutes: Double?
        public var target: Int?
        private struct Target: Decodable {
            let pct: Int
            let minutes: Double
        }
        public var level: Int
        public var mode: String?
        public var phones: [Phone] = []

        public struct Phone: Decodable, Equatable, Sendable {
            public var name: String
            public var key: String?
            public var model: String
            public var color: Int?
            public var level: Int?
            public var charging: Bool?
            public var at: Date?

            public init(name: String, key: String? = nil, model: String, color: Int? = nil, level: Int? = nil, charging: Bool? = nil, at: Date? = nil) {
                (self.name, self.key, self.model, self.color) = (name, key, model, color)
                (self.level, self.charging, self.at) = (level, charging, at)
            }

            enum CodingKeys: String, CodingKey { case name, key, model, color, level, charging, at }

            public init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                name = try c.decode(String.self, forKey: .name)
                key = try? c.decodeIfPresent(String.self, forKey: .key)
                model = try c.decode(String.self, forKey: .model)
                color = try? c.decodeIfPresent(Int.self, forKey: .color)
                level = try? c.decodeIfPresent(Int.self, forKey: .level)
                charging = try? c.decodeIfPresent(Bool.self, forKey: .charging)
                at = Stamp.read(c, .at)
            }

            public func age(now: Date) -> TimeInterval? {
                at.map { now.timeIntervalSince($0) }.flatMap { $0 >= 300 ? $0 : nil }
            }
        }

        public init(at: Date? = nil, problem: String? = nil, mac: String? = nil, pct: Int? = nil, state: String? = nil,
                    minutes: Double? = nil, target: Int? = nil, level: Int = 0, mode: String? = nil, phones: [Phone] = []) {
            self.phones = phones
            self.at = at
            self.problem = problem
            self.mac = mac
            self.pct = pct
            self.state = state
            self.minutes = minutes
            self.target = target
            self.level = level
            self.mode = mode
        }

        enum CodingKeys: String, CodingKey { case at, problem, mac, pct, state, minutes, target, level, mode, phones }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            at = Stamp.read(c, .at)
            problem = try? c.decodeIfPresent(String.self, forKey: .problem)
            mac = try? c.decodeIfPresent(String.self, forKey: .mac)
            pct = try? c.decodeIfPresent(Int.self, forKey: .pct)
            state = try? c.decodeIfPresent(String.self, forKey: .state)
            if state == "charging", let t = try? c.decode(Target.self, forKey: .target),
               let pct, pct < t.pct, (1..<100).contains(t.pct), t.minutes >= 0, t.minutes < Double(Int.max) {
                target = t.pct
                minutes = t.minutes
            } else {
                minutes = try? c.decodeIfPresent(Double.self, forKey: .minutes)
            }
            level = (try? c.decodeIfPresent(Int.self, forKey: .level)) ?? 0
            mode = try? c.decodeIfPresent(String.self, forKey: .mode)
            phones = (try? c.decodeIfPresent([Lossy<Phone>].self, forKey: .phones))?.compactMap(\.value) ?? []
        }
    }
}

public enum FleetPart: String, CaseIterable, Sendable {
    case glance, quotas, pipeline, pipelineHistory = "pipeline-history", macs, macsHistory = "macs-history", daily

    public var staleAfter: TimeInterval? {
        switch self {
        case .glance: nil
        case .quotas: 15 * 60
        case .pipeline: 6 * 60
        case .pipelineHistory: 30 * 60
        case .macs: 60
        case .macsHistory: 15 * 60
        case .daily: 3 * 60
        }
    }
}

public enum GlanceItem: String, CaseIterable, Sendable {
    case quotas, pipeline, macs, battery

    public var part: FleetPart {
        switch self {
        case .quotas: .quotas
        case .pipeline: .pipeline
        case .macs: .macs
        case .battery: .daily
        }
    }

    public var staleAfter: TimeInterval { part.staleAfter ?? 60 }
}

public enum Freshness: Equatable, Sendable {
    case fresh
    case stale(age: TimeInterval, why: String?)
    case updating(age: TimeInterval?)
    case never

    public static func of(at: Date?, limit: TimeInterval, now: Date, why: String?) -> Freshness {
        guard let at else { return .never }
        let age = max(0, now.timeIntervalSince(at))
        return age < limit ? .fresh : .stale(age: age, why: why)
    }

    public var isFresh: Bool { self == .fresh }

    public var line: String? {
        switch self {
        case .fresh: nil
        case .never: "no reading yet"
        case let .stale(age, why): [Freshness.old(age), why].compactMap { $0 }.joined(separator: " · ")
        case let .updating(age): "\(age.map(Freshness.old) ?? "no reading yet") · \(Freshness.updatingWord)"
        }
    }

    public static let updatingWord = "updating"

    public static func old(_ age: TimeInterval) -> String { span(age) + " old" }

    static func span(_ age: TimeInterval) -> String {
        let s = max(0, Int(held: age))
        if s < 60 { return "\(s) s" }
        if s < 3600 { return "\(s / 60) min" }
        if s < 48 * 3600 { return "\(s / 3600) h" }
        return "\(s / 86400) d"
    }
}

public struct FleetReply: Decodable, Equatable, Sendable {
    public var upstream: Upstream?
    public var index: FeedIndex?
    public var glance: Glance?
    public var waiting: Int?

    public init(upstream: Upstream? = nil, index: FeedIndex? = nil, glance: Glance? = nil, waiting: Int? = nil) {
        self.upstream = upstream
        self.index = index
        self.glance = glance
        self.waiting = waiting
    }

    enum CodingKeys: String, CodingKey { case upstream, index, glance, waiting }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        upstream = try? c.decodeIfPresent(Upstream.self, forKey: .upstream)
        index = try? c.decodeIfPresent(FeedIndex.self, forKey: .index)
        glance = try? c.decodeIfPresent(Glance.self, forKey: .glance)
        waiting = try? c.decodeIfPresent(Int.self, forKey: .waiting)
    }

    public static func decode(_ data: Data) throws -> FleetReply {
        try JSONDecoder().decode(FleetReply.self, from: data)
    }

    public struct Upstream: Decodable, Equatable, Sendable {
        public var host: String?
        public var ok: Bool
        public var error: String?
        public var fetchedAt: Date?

        public init(host: String? = nil, ok: Bool = true, error: String? = nil, fetchedAt: Date? = nil) {
            self.host = host
            self.ok = ok
            self.error = error
            self.fetchedAt = fetchedAt
        }

        enum CodingKeys: String, CodingKey { case host, ok, error, fetchedAt = "fetched_at" }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            host = try? c.decodeIfPresent(String.self, forKey: .host)
            error = try? c.decodeIfPresent(String.self, forKey: .error)
            ok = (try? c.decodeIfPresent(Bool.self, forKey: .ok)) ?? (error == nil)
            fetchedAt = Stamp.read(c, .fetchedAt)
        }

        public var failure: String? {
            guard !ok else { return nil }
            if let error, !error.isEmpty { return error }
            return "\(host ?? "The feeding Mac") didn't answer"
        }
    }
}

public struct FeedIndex: Decodable, Equatable, Sendable {
    public var v: Int?
    public var source: String?
    public var parts: [String: Part]

    public struct Part: Decodable, Equatable, Sendable {
        public var at: Double?
        public var bytes: Int?
    }

    enum CodingKeys: String, CodingKey { case v, source, parts }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try? c.decodeIfPresent(Int.self, forKey: .v)
        source = try? c.decodeIfPresent(String.self, forKey: .source)
        parts = (try? c.decodeIfPresent([String: Part].self, forKey: .parts)) ?? [:]
    }
}

public struct PartReply: Equatable, Sendable {
    public var part: String?
    public var fetchedAt: Date?
    public var error: String?
    public var same: Bool
    public var file: FeedFile?

    public static func decode(_ data: Data) throws -> PartReply {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "not an object"))
        }
        let fetched = (json["fetched_at"] as? Double).map { Date(timeIntervalSince1970: $0) }
            ?? (json["fetched_at"] as? String).flatMap(Stamp.parse)
        let file = try (json["file"] as? [String: Any]).map(FeedFile.init(json:))
        return PartReply(part: json["part"] as? String, fetchedAt: fetched, error: json["error"] as? String,
                         same: json["same"] as? Bool == true, file: file)
    }
}

public struct FeedFile: Equatable, Sendable {
    public var v: Int?
    public var at: Double?
    public var source: String?
    public var problem: String?
    public var data: Data

    init(json: [String: Any]) throws {
        v = json["v"] as? Int
        at = json["at"] as? Double
        source = json["source"] as? String
        problem = json["problem"] as? String
        data = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
    }
}

public struct FleetReading: Equatable, Sendable {
    public var reply: FleetReply?
    public var problem: String?
    public var updating: Bool

    public init(reply: FleetReply? = nil, problem: String? = nil, updating: Bool = false) {
        self.reply = reply
        self.problem = problem
        self.updating = updating
    }

    public var glance: Glance? { reply?.glance }

    public func freshness(_ item: GlanceItem, now: Date) -> Freshness {
        let at: Date?, problem: String?
        switch item {
        case .quotas: (at, problem) = (glance?.quotas?.at, glance?.quotas?.problem)
        case .pipeline: (at, problem) = (glance?.pipeline?.at, glance?.pipeline?.problem)
        case .macs: (at, problem) = (glance?.macs?.at, glance?.macs?.problem)
        case .battery: (at, problem) = (glance?.battery?.at, glance?.battery?.problem)
        }
        let why = self.problem ?? reply?.upstream?.failure ?? problem
        let base = Freshness.of(at: at, limit: item.staleAfter, now: now, why: why)
        guard updating else { return base }
        switch base {
        case let .stale(age, _): return .updating(age: age)
        case .never: return .updating(age: nil)
        case .fresh, .updating: return base
        }
    }

    public func note(_ item: GlanceItem, now: Date) -> String? {
        guard freshness(item, now: now).isFresh else { return nil }
        switch item {
        case .quotas: return glance?.quotas?.problem
        case .pipeline: return glance?.pipeline?.problem
        case .macs: return glance?.macs?.problem
        case .battery: return glance?.battery?.problem
        }
    }

    public var upstreamProblem: String? { reply?.upstream?.failure }
}
