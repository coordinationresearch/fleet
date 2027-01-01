import XCTest
@testable import Quotas

/// What a paired iPhone is sent (Mac/Sources/PhoneParts.swift): every part reads back through the phone's own reader, and
/// nothing a popover doesn't show goes out. Every value here is invented.
@MainActor
final class PhonePartsTests: XCTestCase {
    /// A whole second, so a Date survives the feed's epoch seconds exactly.
    let now = Date(timeIntervalSince1970: 1_796_941_500)

    /// Every field of every state has a value, each string of them `text`.
    private func full(_ text: String) throws -> PhoneStates {
        func make<T: Decodable>(_ type: T.Type) throws -> T { try Filled.make(type, text: text, now: now) }
        return PhoneStates(hello: HelloPart(fleet: "0.7.1", mac: text, addresses: ["atlas.local"],
                                            tools: .init(codexbar: true, collector: true, paradev: false, stageHook: true, gh: true)),
                           waiting: try make(WaitingPart.self), waitingAt: now, glance: try make(Glance.self), macs: try make(MacsStore.State.self),
                           macsHistory: try make(MacsStore.History.self), battery: try make(BatteryStore.State.self),
                           quotas: try make(QuotasStore.State.self), pipeline: try make(PipelineStore.State.self),
                           pipelineHistory: try make(PipelineStore.HistoryState.self), hosts: [])
    }

    /// Without the last reading, which a new one loads on a Mac where Fleet has run.
    private func unread() -> PipelineStore {
        let pipeline = PipelineStore()
        var s = pipeline.state
        (s.reading, s.updatedAt) = (nil, nil)
        pipeline.apply(s)
        return pipeline
    }

    /// Stores that have read nothing yet.
    private var empty: PhoneSender {
        PhoneSender(usage: QuotasStore(), pipeline: unread(), macs: MacsStore(), battery: nil, reads: []) { _ in }
    }

    private func feed(_ parts: PhoneParts) -> FleetFeed {
        let sent = parts.readings.parts
        return FleetFeed(fetch: { part, _ in
            FleetFetched(data: PhonePart(rawValue: part).flatMap { sent[$0]?.bytes }, same: false, fetchedAt: nil, error: nil)
        })
    }

    private func file<State: Decodable>(_ parts: PhoneParts, _ part: PhonePart, _ type: State.Type) throws -> Feed.File<State> {
        try Feed.decoder().decode(Feed.File<State>.self, from: try XCTUnwrap(parts.readings.parts[part]?.bytes, part.rawValue))
    }

    // MARK: every part reads back

    func testAFullReadingReadsBack() async throws {
        Filled.left = []
        let states = try full("Atlas")
        XCTAssertEqual(Set(Filled.left), [], "a field the tests here don't cover: add what it takes to Filled.known")
        var parts = PhoneParts()
        parts.take(states, source: "Atlas", now: now)
        XCTAssertEqual(Set(parts.readings.parts.keys), Set(PhonePart.allCases))
        XCTAssertEqual(try file(parts, .hello, HelloPart.self).state, states.hello)
        XCTAssertEqual(try file(parts, .waiting, WaitingPart.self).state, states.waiting)
        XCTAssertEqual(try file(parts, .macs, MacsStore.State.self).state, PhoneClean.macs(states.macs))
        XCTAssertEqual(try file(parts, .macsHistory, MacsStore.History.self).state, PhoneClean.macsHistory(states.macsHistory))

        let phone = feed(parts)
        for part in PhonePart.allCases where part != .hello && part != .waiting {
            await phone.read(part.rawValue)
            let read = phone.parts[part.rawValue]
            XCTAssertNil(read?.failure, part.rawValue)
            XCTAssertEqual(read?.at, parts.readings.parts[part]?.at, part.rawValue)
            XCTAssertEqual(read?.source, "Atlas", part.rawValue)
        }
        XCTAssertEqual(phone.macs.reading?.macs.map(\.name), states.macs.reading?.macs.map(\.name))
        XCTAssertNotNil(phone.battery.reading)
        XCTAssertEqual(phone.battery.updatedAt, states.battery?.updatedAt)
        XCTAssertEqual(phone.usage.claude.map(\.name), states.quotas.claude.map(\.name))
        XCTAssertEqual(phone.pipeline.reading?.merges, states.pipeline.reading?.merges)
        XCTAssertEqual(phone.pipeline.historyState.history?.repos, states.pipelineHistory.history?.repos)
    }

    func testNothingReadYetSendsOnlyHello() throws {
        var parts = PhoneParts()
        parts.take(empty.states(now: now), source: "Atlas", now: now)
        XCTAssertEqual(Set(parts.readings.parts.keys), [.hello], "a part that was never read isn't an empty one")
        XCTAssertFalse(try file(parts, .hello, HelloPart.self).state.mac.isEmpty)
    }

    /// Read, with nothing found: no Mac, account, project or session.
    func testAnEmptyReadingReadsBack() async throws {
        var states = empty.states(now: now)
        states.waiting = WaitingPart([])
        states.waitingAt = now
        states.macs.updatedAt = now
        states.macsHistory.longAt = ["Atlas": now]
        states.battery = BatteryStore.remote().state
        states.battery?.updatedAt = now
        states.quotas.updatedAt = now
        states.pipeline.updatedAt = now
        (states.pipelineHistory.historyAt, states.pipelineHistory.flowAt, states.pipelineHistory.sessionsAt) = (now, now, now)
        states.glance.macs = Glance.macs(nil, hosts: [], at: now, problem: nil, now: now)
        var parts = PhoneParts()
        parts.take(states, source: "Atlas", now: now)
        XCTAssertEqual(Set(parts.readings.parts.keys), Set(PhonePart.allCases))
        XCTAssertEqual(try file(parts, .waiting, WaitingPart.self).state, WaitingPart([]))
        let phone = feed(parts)
        for part in PhonePart.allCases where part != .hello && part != .waiting {
            await phone.read(part.rawValue)
            XCTAssertNil(phone.parts[part.rawValue]?.failure, part.rawValue)
            XCTAssertNotNil(phone.parts[part.rawValue]?.at, part.rawValue)
        }
    }

    // MARK: when a part changes

    func testOnlyAPartThatChangedGetsANewTime() throws {
        var states = try full("Atlas"), parts = PhoneParts()
        parts.take(states, source: "Atlas", now: now)
        let first = parts.readings.parts.mapValues(\.at)
        parts.take(states, source: "Atlas", now: now.addingTimeInterval(60))
        XCTAssertEqual(parts.readings.parts.mapValues(\.at), first, "a phone that has these is told so")

        // The read failed, so its time stays while its problem is new.
        states.macs.problem = "Couldn't read this Mac"
        parts.take(states, source: "Atlas", now: now.addingTimeInterval(120))
        for part in PhonePart.allCases {
            XCTAssertEqual(try XCTUnwrap(parts.readings.parts[part]).at, try XCTUnwrap(first[part]) + (part == .macs ? 0.001 : 0), accuracy: 0.0001, part.rawValue)
        }
        XCTAssertNotEqual(parts.readings.parts[.macs]?.at, first[.macs])
        XCTAssertEqual(try file(parts, .macs, MacsStore.State.self).problem, "Couldn't read this Mac")
    }

    func testTheSenderSendsAChangeAndStopsWhenOff() async throws {
        let sent = Sent(), macs = MacsStore()
        let sender = PhoneSender(usage: QuotasStore(), pipeline: unread(), macs: macs, battery: nil, reads: []) { await sent.took($0) }
        sender.on = true
        try await until { await sent.last?.parts[.hello] != nil }
        let before = await sent.last?.parts[.macs]
        XCTAssertNil(before)
        macs.show(try Filled.make(MacsReading.self, text: "Atlas", now: now), at: now)
        try await until { await sent.last?.parts[.macs] != nil }
        sender.on = false
        // Off and on again still hears the stores.
        sender.on = true
        let old = await sent.last?.parts[.macs]?.at
        try await Task.sleep(for: .milliseconds(200))
        macs.missed("Couldn't read this Mac")
        try await until { await sent.last?.parts[.macs]?.at != old }
        sender.on = false
        let count = await sent.count
        macs.missed("Still couldn't")
        try await Task.sleep(for: .seconds(1.5))
        let after = await sent.count
        XCTAssertEqual(after, count, "nothing is encoded with no iPhone paired")
    }

    // MARK: what stays on the Mac

    /// Every string of every state holds one of each thing that may not leave. A field added later is in here too.
    func testNothingPrivateGoesOut() throws {
        let marks = ["/Users/sam/keepout-folder/notes.txt", "sam@keepout.example", "https://keepout.example/a?b=c", "~/keepout/work", "sk-keepout-0123456789",
                     "ghp_keepout0123456789", "--token keepout", "api_key=keepout99", "Bearer keepout.abcdef", "keepout" + String(repeating: "a1", count: 16)]
        for mark in marks {
            for text in [mark, "couldn't read \(mark), so it stopped", "a (\(mark))"] {
                var parts = PhoneParts()
                var states = try full(text)
                // Its ids can't hold any of these (`linkable`), so they're sent as they are.
                for i in states.waiting!.workspaces.indices { states.waiting!.workspaces[i].id = "atlas-1" }
                if let id = states.waiting!.workspaces.first?.projectID, WaitingNow.Workspace.linkable(id) { states.waiting!.workspaces[0].projectID = nil }
                parts.take(states, source: PhoneWire.name(PhoneClean.text(text), or: "Mac"), now: now)
                XCTAssertEqual(parts.readings.parts.count, PhonePart.allCases.count, text)
                for (part, reading) in parts.readings.parts {
                    let said = String(decoding: reading.bytes, as: UTF8.self)
                    if let at = said.range(of: "keepout", options: .caseInsensitive) {
                        let from = said.index(at.lowerBound, offsetBy: -120, limitedBy: said.startIndex) ?? said.startIndex
                        XCTFail("\(part.rawValue) sends \(mark): \(said[from..<at.upperBound])")
                    }
                }
            }
        }
    }

    /// A phone opens a session by its id, so an id that looks like a key stays whole. The rest of its row is cleaned.
    func testASessionsIdStaysWhole() throws {
        let id = String(repeating: "a1", count: 16)
        var states = try full("Atlas")
        states.waiting = WaitingPart([.init(name: "Atlas", at: now.timeIntervalSince1970, workspaces: [
            .init(name: "x", id: id, title: "Fix /Users/sam/work/notes.txt", project: "~/keepout/work", projectID: id),
            .init(name: "y", id: "atlas-2", title: "Fix it", project: "Maps", projectID: "/Users/sam/work"),
        ])])
        XCTAssertEqual(PhoneClean.text(id), "…", "as a title it would go")
        var parts = PhoneParts()
        parts.take(states, source: "Atlas", now: now)
        let rows = try file(parts, .waiting, WaitingPart.self).state.workspaces
        XCTAssertEqual(rows.map(\.id), [id, "atlas-2"])
        XCTAssertTrue(rows.allSatisfy { WaitingNow.Workspace.linkable($0.id) })
        XCTAssertEqual(rows.map(\.name), ["Fix …", "Fix it"])
        XCTAssertEqual(rows.map(\.project), ["…", "Maps"])
        XCTAssertEqual(rows.map(\.projectID), [id, nil])
    }

    /// The list stays, with its own time and why it's old.
    func testAFailedWaitingReadSaysSo() async throws {
        let sent = Sent(), pipeline = unread()
        let sender = PhoneSender(usage: QuotasStore(), pipeline: pipeline, macs: MacsStore(), battery: nil, reads: []) { await sent.took($0) }
        pipeline.showWorkspaces(nil)
        XCTAssertNil(sender.states(now: now).job(.waiting, now: now), "never read, so there's no list to call old")
        pipeline.showWorkspaces([.init(name: "Atlas", at: now.timeIntervalSince1970, workspaces: [.init(name: "x", id: "atlas-1", title: "Fix it")])], at: now)
        sender.on = true
        try await until { await sent.last?.parts[.waiting] != nil }
        func read() async throws -> Feed.File<WaitingPart> {
            let last = await sent.last
            return try Feed.decoder().decode(Feed.File<WaitingPart>.self, from: try XCTUnwrap(last?.parts[.waiting]).bytes)
        }
        let good = try await read()
        XCTAssertNil(good.problem)
        pipeline.showWorkspaces(nil)
        try await until { (try? await read())?.problem != nil }
        let old = try await read()
        XCTAssertEqual(old.state, good.state)
        XCTAssertEqual(old.at, good.at, accuracy: 0.01)
        XCTAssertEqual(sender.states(now: now).waitingAt, now)
        pipeline.showWorkspaces([], at: now.addingTimeInterval(60))
        try await until { if let file = try? await read() { file.problem == nil } else { false } }
        sender.on = false
    }

    /// What a process was started with has no shape of its own, so these fields are cleaned by name.
    func testACommandKeepsItsProgramOnly() throws {
        var states = try full("Atlas")
        func started(_ m: inout MacsReading.Mac) {
            m.heavy = m.heavy?.map { var j = $0; j.cmd = "/opt/tools/bin/node server.js keepout"; return j }
            m.untracked = m.untracked?.map { var j = $0; j.cmd = "MODE=keepout npm run keepout"; return j }
            let here = m.placements?.linux_here?.map { var r = $0; r.cmd = "pytest keepout"; return r }
            m.placements?.linux_here = here
            m.groups = m.groups?.map { var g = $0; g.stop = g.stop?.map { var s = $0; s.desc = "sh keepout"; return s }; return g }
            (m.ssh, m.host, m.fan_install, m.power_install) = ("keepout", "keepout", "sudo keepout", "sudo keepout")
        }
        for i in try XCTUnwrap(states.macs.reading).macs.indices { started(&states.macs.reading!.macs[i]) }
        XCTAssertFalse(states.macs.reading!.macs.isEmpty)
        var parts = PhoneParts()
        parts.take(states, source: "Atlas", now: now)
        let sent = String(decoding: try XCTUnwrap(parts.readings.parts[.macs]).bytes, as: UTF8.self)
        XCTAssertFalse(sent.contains("keepout"))
        let mac = try XCTUnwrap(try file(parts, .macs, MacsStore.State.self).state.reading?.macs.first)
        XCTAssertEqual(mac.heavy?.first?.cmd, "node")
        XCTAssertEqual(mac.untracked?.first?.cmd, "npm")
    }

    func testWhatTextKeeps() {
        for same in ["Atlas", "/review", "owner/repo", "America/Los_Angeles", "3 of 4 · 12:30", "read in 1.2 s", "Sam's Mac", "a @ b", "@someone", "18/20 tests",
                     "9F0C1B7A-4D1E-4C55-9B1D-0123456789AB", "feature/new-login", "Claude · Max 20x", "“Done”", "token budget", "Upgrade react@18.2.0", "left-pad@2 breaks",
                     "Fix the password reset", "The key: a faster gate", "KEY findings", "merge_group_2027"] {
            XCTAssertEqual(PhoneClean.text(same), same)
        }
        XCTAssertEqual(PhoneClean.text("sam@example.com"), "sam@…", "two accounts still read apart")
        XCTAssertEqual(PhoneClean.text("open ~/Library/Application Support/Fleet/log.txt now"), "open … now")
        XCTAssertEqual(PhoneClean.text("see https://example.com/a for more"), "see … for more")
        XCTAssertEqual(PhoneClean.error("ssh: no route to host"), "ssh: no route to host")
        XCTAssertEqual(PhoneClean.error("No such file: '/Users/sam/a b/c.json'; gh: timed out"), "No such file…; gh: timed out")
        XCTAssertEqual(PhoneClean.error("can't open logs/today.json"), "can't open…")
    }

    /// A secret that has spaces or quotes goes whole, and so does one under a name of its own.
    func testASecretGoesWhole() {
        for secret in [#"password="keep out now""#, #"password: 'keep out now'"#, "password = “keep out now”", #"{"token": "keep out now"}"#, #"{\"token\": \"keep out now\"}"#,
                       #"password="keep \"out\" now""#, #"password="keep out now"#, #"--password "keep out now""#, "--key='keep out now'", "STRIPE_KEY=keepout99",
                       "AWS_SECRET_ACCESS_KEY=keep/out99", "DB_PASS: keepout", "whsec_keepout0123456789abcdefABCDEF0123", "lin_api_keepout0123456789abcdefABCDEF012345",
                       "Authorization: Basic keepout99==", "authorization: bearer keepout"] {
            for text in [secret, "Rotate \(secret) today"] {
                let clean = PhoneClean.text(text)
                XCTAssertFalse(["keep", "out", "now"].contains { clean.contains($0) }, "\(text) is sent as \(clean)")
            }
        }
        XCTAssertEqual(PhoneClean.text("sam@10.0.0.12"), "sam@…", "an address isn't a version")
        XCTAssertEqual(PhoneClean.error("sam@studio: Permission denied (publickey)"), "studio: Permission denied (publickey)", "not whom ssh signs in as")
    }

    func testShortSecretsGoToo() {
        for secret in ["password=1234", "token: abcd", "sk-abcdef", "gho_abcdef", "AKIAabcdef", "--key=x", "--key x", "a@b.co", "/a/b"] {
            let clean = cleaned(#"{"name":"\#(secret)"}"#)
            XCTAssertNotEqual(PhoneClean.text(secret), secret)
            XCTAssertEqual(clean, #"{"name":"\#(PhoneClean.text(secret))"}"#)
        }
    }

    private func cleaned(_ json: String) -> String {
        var names: [String: String] = [:]
        return String(decoding: PhoneClean.strings(in: Data(json.utf8), names: &names), as: UTF8.self)
    }

    /// Two accounts with one name before the @ are still two entries, in the same order each time.
    func testKeysStayApart() throws {
        let groups = [#""sam@work.example":{"n":2}"#, #""sam@home.example":{"n":1}"#]
        for order in [groups, groups.reversed()] {
            let json = #"{"at":1,"groups":{\#(order.joined(separator: ","))},"first":"sam@work.example"}"#
            struct Read: Decodable, Equatable { struct Group: Decodable, Equatable { var n: Int }; var groups: [String: Group]; var first: String }
            let read = try JSONDecoder().decode(Read.self, from: Data(cleaned(json).utf8))
            XCTAssertEqual(read.groups, ["sam@…": .init(n: 1), "sam@… 2": .init(n: 2)])
            XCTAssertEqual(read.groups[read.first]?.n, 2, "a name elsewhere still finds its entry")
        }
    }

    /// A key that came with a "…" is never taken for a cleaned one.
    func testAKeyThatLooksCleanedStaysApart() throws {
        let read = try JSONDecoder().decode([String: Int].self, from: Data(cleaned(#"{"…":1,"/Users/sam/a":2,"… 2":3,"/a/b":4}"#).utf8))
        XCTAssertEqual(read.count, 4, "\(read)")
        XCTAssertEqual(Set(read.values), [1, 2, 3, 4])
    }

    /// An account added later takes the next number, in whichever part it comes first.
    func testAKeyKeepsItsName() throws {
        var names: [String: String] = [:]
        func read(_ json: String) throws -> [String: Int] {
            try JSONDecoder().decode([String: Int].self, from: PhoneClean.strings(in: Data(json.utf8), names: &names))
        }
        XCTAssertEqual(try read(#"{"sam@work.example":1}"#), ["sam@…": 1])
        XCTAssertEqual(try read(#"{"sam@home.example":2,"sam@work.example":1}"#), ["sam@…": 1, "sam@… 2": 2])
        XCTAssertEqual(try read(#"{"sam@home.example":2}"#), ["sam@… 2": 2], "also once the other is gone")
    }

    // MARK: what doesn't fit

    func testALongListSendsTheSessionsThatWait() throws {
        var states = try full("Atlas")
        let long = String(repeating: "A long title ", count: 40)
        states.waiting = WaitingPart([.init(name: "Atlas", at: now.timeIntervalSince1970, workspaces: (0..<6000).map { i in
            .init(stage: i % 100 == 99 ? "quick" : i % 2 == 0 ? "running" : "parked", name: "x", id: "atlas-\(i)", title: "\(i) \(long)", project: "Maps", projectID: "maps")
        })])
        var parts = PhoneParts()
        parts.take(states, source: "Atlas", now: now)
        let file = try file(parts, .waiting, WaitingPart.self), rows = file.state.workspaces
        XCTAssertEqual(rows.filter { $0.stage == "quick" }.count, 60, "every one that waits")
        XCTAssertGreaterThan(rows.count, 1000)
        XCTAssertFalse(rows.contains { $0.stage == "later" }, "the ones put off go first")
        XCTAssertEqual(rows.map { Int($0.id.dropFirst(6))! }, rows.map { Int($0.id.dropFirst(6))! }.sorted(), "in the order they came")
        XCTAssertEqual(file.problem, "The list is too long to send whole, and \((6000 - rows.count).formatted()) sessions aren't in it")
        XCTAssertEqual(try XCTUnwrap(states.waiting).fitting(.max).left, 0)
    }

    /// A phone that has the last reading would be told it's still the newest.
    func testAReadingThatIsTooBigSaysSo() throws {
        var states = try full("Atlas"), parts = PhoneParts()
        parts.take(states, source: "Atlas", now: now)
        let good = try file(parts, .macs, MacsStore.State.self)
        XCTAssertNil(good.problem.flatMap { $0.contains("too big") ? $0 : nil })
        func grow() {
            states.macs.updatedAt = states.macs.updatedAt?.addingTimeInterval(60)
            states.macs.screenFailures = Dictionary(uniqueKeysWithValues: (0..<20_000).map { ("Atlas \($0)", "It didn't answer, and this says so at some length \($0)") })
        }
        grow()
        parts.take(states, source: "Atlas", now: now)
        let old = try file(parts, .macs, MacsStore.State.self)
        XCTAssertGreaterThan(old.at, good.at)
        XCTAssertEqual(old.at, good.at, accuracy: 0.01, "as old as it is")
        XCTAssertEqual(old.state, good.state)
        XCTAssertEqual(old.problem, "The newest reading was too big to send. This is the one before it.")
        grow()
        parts.take(states, source: "Atlas", now: now)
        XCTAssertEqual(try file(parts, .macs, MacsStore.State.self).at, old.at, "said once, so the phone doesn't fetch it again")
        states.macs.screenFailures = [:]
        parts.take(states, source: "Atlas", now: now)
        XCTAssertEqual(try file(parts, .macs, MacsStore.State.self).state, PhoneClean.macs(states.macs))
    }

    /// The rest of the JSON, numbers above all, stays byte for byte.
    func testCleaningLeavesTheJSONAlone() throws {
        let json = #"{"a\/b":1.50,"at":1796941500.25,"list":["x\"y","\\","","\/Users\/sam\/notes\/a"],"sam@example.com":null,"é":"\u00e9 ok"}"#
        let clean = cleaned(json)
        XCTAssertEqual(clean, #"{"a\/b":1.50,"at":1796941500.25,"list":["x\"y","\\","","…"],"sam@…":null,"é":"\u00e9 ok"}"#)
    }
}

private actor Sent {
    private(set) var last: PhoneReadings?
    private(set) var count = 0
    func took(_ r: PhoneReadings) { last = r; count += 1 }
}

/// Waits for something to become true, for at most 10 seconds.
@MainActor
func until(_ line: UInt = #line, _ done: () async -> Bool) async throws {
    for _ in 0..<500 {
        if await done() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    XCTFail("it never happened", line: line)
}

/// Makes a value of any Decodable type with every field filled in, the optional ones too: `text` for a string, an item
/// in each list, `now` for a date. So a test over a whole state covers a field nobody has written yet.
struct Filled: Decoder {
    /// Strings that a type with set values takes, tried when it refuses `text`.
    static let known = ["claude", "codex", "battery", "running", "waiting", "working", "idle", "done", "ok", "normal", "off", "on", "low", "main", "app", "devin", "weekly",
                        "08:00", "2026-12-09", "sample"]

    final class Asked { var string = false, keys = false }
    /// Keys that hold a time.
    private static let times = ["at", "_at", "At", "t", "since", "Since", "start", "end", "reset", "time", "_ts", "due", "created"]
    var text: String
    var now: Date
    var codingPath: [any CodingKey] = []
    var userInfo: [CodingUserInfoKey: Any] { [:] }
    /// What this value is made from, when `text` doesn't do.
    var string: String?
    var key: String?
    var numbered = false
    var asked = Asked()

    static func make<T: Decodable>(_ type: T.Type, text: String, now: Date) throws -> T { try Filled(text: text, now: now).value(type, at: nil) }

    func value<T: Decodable>(_ type: T.Type, at key: (any CodingKey)?) throws -> T {
        if type == Date.self { return now as! T }
        if type == URL.self { return URL(string: "https://keepout.example/")! as! T }
        var d = self
        d.codingPath += key.map { [$0] } ?? []
        guard d.codingPath.count < 24 else { throw DecodingError.valueNotFound(type, .init(codingPath: d.codingPath, debugDescription: "too deep")) }
        (d.string, d.key, d.numbered, d.asked) = (nil, nil, false, Asked())
        do { return try T(from: d) } catch {
            if d.asked.string {
                for known in Self.known {
                    d.string = known
                    if let v = try? T(from: d) { return v }
                }
            } else if d.asked.keys {
                d.numbered = true
                if let v = try? T(from: d) { return v }
                d.numbered = false
                for known in Self.known {
                    d.key = known
                    if let v = try? T(from: d) { return v }
                }
            }
            throw error
        }
    }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedDecodingContainer<Key> { .init(Keyed<Key>(d: self)) }
    func unkeyedContainer() -> any UnkeyedDecodingContainer { List(d: self) }
    func singleValueContainer() -> any SingleValueDecodingContainer { One(d: self) }

    func plain<T>(_ type: T.Type, at key: (any CodingKey)? = nil) -> T? {
        let name = (key ?? codingPath.last)?.stringValue ?? ""
        switch type {
        case is String.Type: asked.string = true; return (string ?? text) as? T
        case is Bool.Type: return true as? T
        case is Double.Type: return (Self.times.contains { name == $0 || name.hasSuffix($0) && $0.count > 1 } ? now.timeIntervalSince1970 - 60 : 42) as? T
        case is Int.Type: return 3 as? T
        default: return nil
        }
    }

    struct One: SingleValueDecodingContainer {
        var d: Filled
        var codingPath: [any CodingKey] { d.codingPath }
        func decodeNil() -> Bool { false }
        func decode<T: Decodable>(_ type: T.Type) throws -> T { try d.plain(type) ?? d.value(type, at: nil) }
    }

    struct List: UnkeyedDecodingContainer {
        var d: Filled
        var codingPath: [any CodingKey] { d.codingPath }
        /// A session's start is a row of four numbers, the third a place in a list.
        var count: Int? { codingPath.contains { $0.stringValue == "starts" } ? 4 : 1 }
        var currentIndex = 0
        var isAtEnd: Bool { currentIndex >= count! }
        mutating func decodeNil() -> Bool { false }
        mutating func decode<T: Decodable>(_ type: T.Type) throws -> T { currentIndex += 1; return try d.plain(type) ?? d.value(type, at: nil) }
        mutating func nestedContainer<K: CodingKey>(keyedBy type: K.Type) -> KeyedDecodingContainer<K> { currentIndex += 1; return d.container(keyedBy: type) }
        mutating func nestedUnkeyedContainer() -> any UnkeyedDecodingContainer { currentIndex += 1; return d.unkeyedContainer() }
        mutating func superDecoder() -> any Decoder { d }
    }

    struct Keyed<Key: CodingKey>: KeyedDecodingContainerProtocol {
        var d: Filled
        var codingPath: [any CodingKey] { d.codingPath }
        var allKeys: [Key] {
            d.asked.keys = true
            return [d.numbered ? Key(intValue: 3) : Key(stringValue: d.key ?? d.text)].compactMap { $0 }
        }
        func contains(_ key: Key) -> Bool { true }
        func decodeNil(forKey key: Key) -> Bool { false }
        func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T { try d.plain(type, at: key) ?? d.value(type, at: key) }
        func decodeIfPresent<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T? {
            if let v = d.plain(type, at: key) { return v }
            do { return try d.value(type, at: key) } catch {
                Filled.left.append((d.codingPath + [key]).map(\.stringValue).joined(separator: "."))
                return nil
            }
        }
        func nestedContainer<K: CodingKey>(keyedBy type: K.Type, forKey key: Key) -> KeyedDecodingContainer<K> { d.container(keyedBy: type) }
        func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedDecodingContainer { d.unkeyedContainer() }
        func superDecoder() -> any Decoder { d }
        func superDecoder(forKey key: Key) -> any Decoder { d }
    }

    /// The optional fields it couldn't fill.
    nonisolated(unsafe) static var left: [String] = []
}
