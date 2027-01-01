import Foundation

// What ParaDev Fleet asks the launcher. Open on a workspace's prepared action sends `open-action`,
// and Take or a suggested answer under a terminal sends `answer`.
// The rest is the launch rules its New Workspace overlay asks for: which Mac a session
// goes to, the screenshots just taken, what the overlay did with them, the project a prompt is about, and the five the panel would list for it. One request and one reply, each a line of
// JSON, over a Unix socket only this user can open (RulesSocket.swift). The launcher holds every input already, so the
// overlay copies no rule.

nonisolated public enum LaunchRules {
    /// Changes only when a field's meaning does. A new op or an optional field joins `can` instead.
    public static let version = 1
    /// The ops this launcher answers, sent with each `route` reply; the overlay sends no other. Only `guess` costs
    /// money, so it has a switch of its own. `open-action` and `answer` aren't listed: the bar and the strip send them
    /// without asking `route` first, and say so when nothing opens or goes. `route-prompt` is no op: it says `route`
    /// reads the draft's words, so the overlay asks again as they change.
    static func can(guess: Bool) -> [String] { ["route", "shots", "note", "route-prompt", "rank"] + (guess ? ["guess"] : []) }
    public static let socketPath = NSString(string: "~/.local/state/paradev-launcher/rules.sock").expandingTildeInPath
    /// A refresh older than this can't say where a session goes, so the overlay keeps its own Mac.
    public static let staleAfter: TimeInterval = 300
    /// A `route` that finds the last refresh older than this starts another, and answers from what it has.
    public static let refreshAfter: TimeInterval = 30

    public struct Placed: Equatable, Sendable {
        public var hostId: String
        public var workspace: String

        public init(hostId: String, workspace: String) {
            self.hostId = hostId
            self.workspace = workspace
        }
    }

    public enum Request: Equatable, Sendable {
        /// Where a session goes when it would start on `from` (nil: this Mac), for a project or none, with the draft's
        /// words, which can name one of the user's Macs (`Routing.namesOwnMac`).
        case route(from: String?, project: String?, prompt: String)
        /// Recent screenshots, but for these names.
        case shots(skip: [String])
        /// Screenshots the user sent or removed in the overlay, and a session it started.
        case note(used: [String], placed: Placed?)
        /// The project a prompt is about, with the names of the screenshots attached to it.
        case guess(prompt: String, shots: [String])
        /// The projects the panel would list for a prompt, best first (`ProjectRanker`): instant, and no model is asked.
        case rank(prompt: String)
        /// Open on one of a workspace's prepared actions, by the id ParaDev Fleet showed. It opens that one or nothing.
        /// `peer`: a card's button that opens a Draft in the app it came from at once and leaves the words view as it is.
        case openAction(UrgentBoard.Key, id: String, peer: Bool = false)
        /// The user's yes to a Draft's words, by the hash `showing.json` gave with them.
        case openSend(UrgentBoard.Key, id: String, words: String)
        /// `visit`: this showing of a card went, which closes only the words it asked for. Without it the user closed them.
        case openHide(UrgentBoard.Key, id: String, visit: String? = nil)
        /// A card shows this item, so its words are wanted without a press. Asked again while it shows.
        /// `take`: the user just came to that card, so it may take the view from another item. `visit` names this showing of it.
        case openWords(UrgentBoard.Key, id: String, take: Bool = false, visit: String = "")
        /// Take, or a suggested answer, under a terminal, with the question as the board showed it.
        case take(TakePress)
    }

    /// A project a prompt seems to be about, or none for a scratch session.
    public struct Guess: Equatable, Sendable {
        public var project: Project?
        public var sure: Bool
        /// "prefix" (it starts with the project or mentions it), or a `DetectionResult.Source`.
        public var source: String

        public init(project: Project?, sure: Bool, source: String) {
            self.project = project
            self.sure = sure
            self.source = source
        }
    }

    /// What the service keeps between requests: the app each screenshot it offered shows, and the newest guesses, so
    /// reopening the overlay on a kept draft costs nothing. Both for `keep` seconds.
    @MainActor public final class Memory {
        public let guesses: Bool
        private let now: () -> Date
        private var apps: [String: (app: ScreenshotApp, at: Date)] = [:]
        private var known: [(key: [String], guess: Guess, at: Date)] = []
        /// Guesses still being made, so the same draft asked again meanwhile waits for the first one.
        private var asking: [[String]: Task<Guess?, Never>] = [:]
        static let keep: TimeInterval = 600
        static let most = 32

        /// `guesses` false leaves `guess` out of what the launcher answers.
        public init(guesses: Bool, now: @escaping () -> Date = { Date() }) {
            self.guesses = guesses
            self.now = now
        }

        func offered(_ shots: [Shot]) {
            apps = apps.filter { now().timeIntervalSince($0.value.at) < Self.keep }
            for shot in shots { if let app = shot.app { apps[shot.name] = (app, now()) } }
        }

        func guess(_ prompt: String, shots: [String], model: LauncherModel) async -> Guess? {
            var shown: [ScreenshotApp] = []
            for name in shots {
                if let offer = apps[name], now().timeIntervalSince(offer.at) < Self.keep, !shown.contains(offer.app) { shown.append(offer.app) }
            }
            let key = [prompt] + shown.map(\.name)
            known.removeAll { now().timeIntervalSince($0.at) >= Self.keep }
            if let before = known.first(where: { $0.key == key }) { return before.guess }
            if let asked = asking[key] { return await asked.value }
            let apps = shown
            let task = Task { await model.guess(prompt, apps: apps) }
            asking[key] = task
            let guess = await task.value
            asking[key] = nil
            // A stand-in for a model that didn't answer is asked again next time.
            if let guess, guess.source == DetectionResult.Source.model.rawValue {
                known = known.suffix(Self.most - 1) + [(key, guess, now())]
            }
            return guess
        }
    }

    public enum Refusal: String, Error, Sendable {
        case version, op, badRequest = "bad-request"
    }

    /// Reads one request line. A field of the wrong type refuses the whole line; one it doesn't know is ignored.
    public static func parse(_ line: Data) -> Result<Request, Refusal> {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return .failure(.badRequest) }
        // true and 1.5 aren't versions, though NSNumber reads both as 1.
        func isBool(_ number: NSNumber) -> Bool { CFGetTypeID(number) == CFBooleanGetTypeID() }
        guard let v = object["v"] as? NSNumber, !isBool(v), v.doubleValue == Double(version) else { return .failure(.version) }
        /// The field, nil when it's missing or null; throws when it's another type.
        func field<T>(_ name: String, in object: [String: Any], as: T.Type = T.self) throws -> T? {
            guard let value = object[name], !(value is NSNull) else { return nil }
            guard let value = value as? T else { throw Refusal.badRequest }
            return value
        }
        do {
            switch object["op"] as? String {
            case "route":
                return .success(.route(from: try field("from", in: object), project: try field("project", in: object),
                                      prompt: try field("prompt", in: object) ?? ""))
            case "shots":
                return .success(.shots(skip: try field("skip", in: object) ?? []))
            case "note":
                let placed: [String: Any]? = try field("placed", in: object)
                return .success(.note(used: try field("used", in: object) ?? [], placed: try placed.map {
                    guard let host: String = try field("hostId", in: $0), let workspace: String = try field("workspace", in: $0)
                    else { throw Refusal.badRequest }
                    return Placed(hostId: host, workspace: workspace)
                }))
            case "guess":
                return .success(.guess(prompt: try field("prompt", in: object) ?? "", shots: try field("shots", in: object) ?? []))
            case "rank":
                return .success(.rank(prompt: try field("prompt", in: object) ?? ""))
            case let op? where ["open-action", "open-send", "open-hide", "open-words"].contains(op):
                guard let host: String = try field("hostId", in: object), let workspace: String = try field("workspace", in: object),
                      let id: String = try field("id", in: object) else { throw Refusal.badRequest }
                let key = UrgentBoard.Key(host: host, ws: workspace)
                func flag(_ name: String) throws -> Bool {
                    guard let value: NSNumber = try field(name, in: object) else { return false }
                    guard isBool(value) else { throw Refusal.badRequest }
                    return value.boolValue
                }
                if op == "open-action" { return .success(.openAction(key, id: id, peer: try flag("peer"))) }
                if op == "open-hide" { return .success(.openHide(key, id: id, visit: try field("visit", in: object))) }
                if op == "open-words" { 
                    return .success(.openWords(key, id: id, take: try flag("take"), visit: try field("visit", in: object) ?? ""))
                }
                guard let words: String = try field("words", in: object) else { throw Refusal.badRequest }
                return .success(.openSend(key, id: id, words: words))
            case "answer":
                guard let action: String = try field("action", in: object), let host: String = try field("hostId", in: object),
                      let workspace: String = try field("workspace", in: object), let terminal: String = try field("terminal", in: object),
                      let id: String = try field("id", in: object), let hash: String = try field("hash", in: object)
                else { throw Refusal.badRequest }
                var press = TakePress(hostId: host, workspace: workspace, terminal: terminal, id: id, hash: hash)
                switch action {
                case "take": break
                case "suggested":
                    guard let set: String = try field("set", in: object), let n: NSNumber = try field("n", in: object), !isBool(n),
                          let place = Int(exactly: n), (1...3).contains(place), let text: String = try field("text", in: object),
                          let edited: NSNumber = try field("edited", in: object), isBool(edited) else { throw Refusal.badRequest }
                    press.suggested = .init(set: set, n: place, text: text, edited: edited.boolValue)
                // Any other action is a newer strip's, which this launcher can't send.
                default: return .failure(.op)
                }
                return .success(.take(press))
            default:
                return .failure(.op)
            }
        } catch {
            return .failure(.badRequest)
        }
    }

    private static func marked(_ branch: String, in dir: String?) -> Bool { dir.map { Routing.markPlaced(branch: branch, dir: $0) } ?? false }

    /// A workspace id as a file name.
    static let safeId = try! NSRegularExpression(pattern: "\\A[A-Za-z0-9_-]{1,64}\\z")

    static func isSafeId(_ id: String) -> Bool {
        safeId.firstMatch(in: id, range: NSRange(id.startIndex..., in: id)) != nil
    }

    static func line(_ fields: [String: Any]) -> Data {
        let object = fields.merging(["v": version]) { $1 }
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        return data + Data("\n".utf8)
    }

    static func refuse(_ refusal: Refusal) -> Data { line(["ok": false, "error": refusal.rawValue]) }

    public typealias Shot = (file: URL, name: String, app: ScreenshotApp?)

    /// Answers one request line. `fresh` runs before a route, to read this Mac's load; `recent` finds screenshots but
    /// for the names it's given; `placedDir` is the session-start hook's folder of marks (`Routing.markPlaced`), nil to mark nothing; `open`
    /// opens a workspace's prepared action, with its toast, and is nil on a Mac that keeps none, as are `send`, the user's yes
    /// to a Draft's words, `hide`, which closes them, and `hold`, which shows them for a card; `take` sends a Take
    /// or a suggested answer pressed under a terminal, and is nil over a fixture. The second part is the app's log line, which never holds a
    /// prompt, a question's text or a screenshot's name.
    @MainActor
    public static func respond(_ request: Data, model: LauncherModel, memory: Memory, placedDir: String?, fresh: () -> Void = {},
                               recent: (Set<String>) async -> [Shot],
                               open: ((UrgentBoard.Key, String, _ peer: Bool) async -> Bool)? = nil,
                               send: ((UrgentBoard.Key, String, String) -> ActSend)? = nil,
                               hide: ((UrgentBoard.Key, String, _ visit: String?) -> Void)? = nil,
                               hold: ((UrgentBoard.Key, String, _ take: Bool, _ visit: String) -> Bool)? = nil,
                               take: ((TakePress) async -> TakeReply)? = nil) async -> (reply: Data, log: String) {
        switch parse(request) {
        case .failure(let refusal):
            return (refuse(refusal), "refused: \(refusal.rawValue)")
        case .success(.route(let from, let project, let prompt)):
            fresh()
            let can = can(guess: memory.guesses)
            guard let place = model.place(from: from, project: project, prompt: prompt) else {
                return (line(["ok": true, "can": can, "mac": NSNull()]), "route: can't say")
            }
            let mac: [String: Any] = ["hostId": place.mac.hostId, "label": place.mac.label, "from": place.from.hostId,
                                      "fromLabel": place.from.label, "why": place.why.rawValue]
            let named = Routing.namesOwnMac(prompt, macs: model.hosts.all)
            return (line(["ok": true, "can": can, "mac": mac, "named": named]), "route: \(place.from.label) to \(place.mac.label), \(place.why.rawValue)")
        case .success(.shots(let skip)):
            let found = await recent(model.usedScreenshots.union(skip))
                // One may have been sent or removed in the panel while the copy ran.
                .filter { !model.usedScreenshots.contains($0.name) }
            memory.offered(found)
            let shots = found.map { shot -> [String: Any] in
                ["name": shot.name, "path": shot.file.path, "app": shot.app?.name ?? NSNull(), "bundleId": shot.app?.bundleId ?? NSNull()]
            }
            return (line(["ok": true, "shots": shots]), "shots: \(shots.count)")
        case .success(.note(let used, let placed)):
            model.markUsed(used)
            // Only this Mac's hook reads the mark, as for the launcher's own sessions.
            let marks = placed.map {
                $0.hostId == model.here.hostId && isSafeId($0.workspace) && marked("ws-" + $0.workspace, in: placedDir)
            } ?? false
            return (line(["ok": true, "placed": marks]), "note: \(used.count) used\(marks ? ", placed here" : "")")
        case .success(.guess(let prompt, let shots)):
            guard memory.guesses else { return (refuse(.op), "refused: guess is off") }
            let guess = await memory.guess(prompt, shots: shots, model: model)
            let project = guess?.project.map { ["id": $0.id, "name": $0.name] as Any } ?? NSNull()
            return (line(["ok": true, "project": project, "scratch": guess != nil && guess?.project == nil, "sure": guess?.sure ?? false,
                          "source": guess?.source ?? "none"]),
                    "guess: \(guess.map { "\($0.project?.name ?? "scratch"), \($0.source)\($0.sure ? ", sure" : "")" } ?? "none")")
        case .success(.rank(let prompt)):
            let projects = model.ranked(prompt)
            return (line(["ok": true, "projects": projects.map { ["id": $0.id, "name": $0.name] }]), "rank: \(projects.count)")
        case .success(.openAction(let key, let id, let peer)):
            guard let open else { return (refuse(.op), "refused: no prepared actions here") }
            let opened = await open(key, id, peer)
            return (line(["ok": true, "opened": opened]), "open-action: \(opened ? "opened" : "not opened")")
        case .success(.openSend(let key, let id, let words)):
            guard let send else { return (refuse(.op), "refused: no prepared actions here") }
            let result = send(key, id, words).rawValue
            return (line(["ok": true, "result": result]), "open-send: \(result)")
        case .success(.openHide(let key, let id, let visit)):
            guard let hide else { return (refuse(.op), "refused: no prepared actions here") }
            hide(key, id, visit)
            return (line(["ok": true]), "open-hide")
        case .success(.openWords(let key, let id, let take, let visit)):
            guard let hold else { return (refuse(.op), "refused: no prepared actions here") }
            let shows = hold(key, id, take, visit)
            return (line(["ok": true, "words": shows]), "open-words: \(shows ? "shown" : "none")")
        case .success(.take(let press)):
            guard let take else { return (refuse(.op), "refused: no answers here") }
            let reply = await take(press)
            return (line(reply.fields), "\(press.suggested == nil ? "answer" : "suggested answer"): \(reply.log)")
        }
    }
}

/// What `open-send` answers. `sending` once it's under way: how it went comes in the file the overlay reads.
nonisolated public enum ActSend: String, Sendable {
    case sent, sending, changed, refused, unsure, already
}

/// Take, or a suggested answer, pressed under a terminal, with the question as the board showed it.
nonisolated public struct TakePress: Equatable, Sendable {
    public var hostId: String
    public var workspace: String
    public var terminal: String
    public var id: String
    public var hash: String
    /// The suggested answer the user picked, with the words to send; nil for Take.
    public var suggested: Suggested?

    public struct Suggested: Equatable, Sendable {
        public var pick: Suggestions.Pick
        public var text: String

        public init(set: String, n: Int, text: String, edited: Bool) {
            (pick, self.text) = (Suggestions.Pick(set: set, n: n, edited: edited), text)
        }
    }

    public init(hostId: String, workspace: String, terminal: String, id: String, hash: String, suggested: Suggested? = nil) {
        self.suggested = suggested
        self.hostId = hostId
        self.workspace = workspace
        self.terminal = terminal
        self.id = id
        self.hash = hash
    }
}

/// How a press under a terminal went.
nonisolated public struct TakeReply: Equatable, Sendable {
    /// Nil once it's sent.
    public var refusal: ActRefusal?
    /// The Inbox was asked. False when the launcher's own checks refused it.
    public var asked: Bool

    public init(refusal: ActRefusal?, asked: Bool) {
        self.refusal = refusal
        self.asked = asked
    }

    var fields: [String: Any] {
        var fields: [String: Any] = ["ok": true, "sent": refusal == nil]
        if let refusal {
            fields["why"] = refusal.line
            if refusal.mayHaveArrived { fields["uncertain"] = true }
        }
        return fields
    }

    /// For the app's log. The Inbox's reasons can quote the question, so only the launcher's own are in it.
    var log: String {
        guard let refusal else { return "sent" }
        return asked ? refusal.outcome : "not sent, \(refusal.reason)"
    }
}

/// `--rules-fixture`: made-up loads, cap, health and project lists for a check on any Mac,
/// by hosts.json key. Nothing live is read.
nonisolated public struct RulesFixture: Decodable, Sendable {
    public struct Cap: Decodable, Sendable { public var on: Bool, cap: Double, load: Double }
    public var loads: [String: Double]
    public var cap: Cap?
    public var sick: [String]?
    /// Each Mac's projects. A Mac left out has a list that didn't read.
    public var projects: [String: [Project]]
    /// What the model would answer, by prompt: a project id, or "scratch". Any other prompt gets no answer.
    public var guesses: [String: String]?

    /// Answers from `guesses`, so a check makes no model call.
    public struct Detector: ProjectDetector {
        public var guesses: [String: String]
        public func detect(prompt: String, screenshots: [String], profiles: [ProjectProfile]) async -> DetectionResult? {
            guesses[prompt].map { DetectionResult(projectId: $0 == "scratch" ? nil : $0, confident: true, source: .model) }
        }
    }

    public var detector: Detector { Detector(guesses: guesses ?? [:]) }

    @MainActor
    public func apply(to model: LauncherModel, now: Date = Date()) {
        for mac in model.hosts.all {
            model.apply(load: loads[mac.key], for: mac)
            model.apply(sick: sick?.contains(mac.key) ?? false, for: mac)
            guard let list = projects[mac.key] else { continue }
            if mac == model.here { model.apply(projects: list) } else { model.apply(remoteProjects: list, for: mac) }
        }
        model.apply(cap: cap.map { Routing.Cap(on: $0.on, cap: $0.cap, load: $0.load, time: now.timeIntervalSince1970) })
        model.apply(refreshed: now)
    }
}
