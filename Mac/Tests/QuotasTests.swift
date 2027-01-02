import XCTest
@testable import Quotas

final class QuotasTests: XCTestCase {
    @MainActor
    func testSpendArchiveAppendsOneLinePerReading() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("spend-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        QuotasStore.archiveSpend(["2026-11-23": (claude: 12.5, codex: 3)], at: Date(timeIntervalSince1970: 0), to: url)
        QuotasStore.archiveSpend(["2026-11-24": (claude: 1, codex: 0)], at: Date(timeIntervalSince1970: 60), to: url)
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(String(lines[0]), #"{"at":"1970-01-01T00:00:00Z","days":{"2026-11-23":{"claude":12.5,"codex":3}}}"#)
    }

    private func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "json"))
        return try Data(contentsOf: url)
    }
    private let now = Parse.date("2026-11-23T05:40:00Z")!

    func testCswapAccountsBecomeClaudeSubs() throws {
        let subs = try Parse.claudeSubs(cswap: fixture("cswap"), now: now)
        XCTAssertEqual(subs.map(\.name), ["personal", "work", "someone"])
        XCTAssertTrue(subs[0].isFull)
        XCTAssertEqual(subs[0].weekReset, Parse.date("2026-11-23T18:00:00Z"))
        XCTAssertEqual(subs[1].sessionUsed, 88)
        XCTAssertTrue(subs[1].active)
        XCTAssertEqual(subs[1].status, .open)
        XCTAssertEqual(subs[2].weekUsed, 0)
    }

    func testCodexBarReadsOneClaudeAccount() throws {
        let json = """
        [{"provider": "claude", "pace": {"secondary": {"expectedUsedPercent": 50}}, "usage": {
          "primary": {"usedPercent": 30, "windowMinutes": 300, "resetsAt": "2026-11-23T08:00:00Z"},
          "secondary": {"usedPercent": 68, "windowMinutes": 10080, "resetsAt": "2026-11-26T04:00:00Z"}}}]
        """
        let sub = try XCTUnwrap(Parse.providerSub(Data(json.utf8), kind: .claude, now: now))
        XCTAssertEqual(sub.weekUsed, 68)
        XCTAssertEqual(sub.weekReset, Parse.date("2026-11-26T04:00:00Z"))
        XCTAssertEqual(sub.sessionUsed, 30)
        XCTAssertEqual(sub.pace, 50)
        XCTAssertEqual(sub.label, "Claude")
        // The 5-hour session alone isn't a week.
        let session = #"[{"provider": "claude", "usage": {"primary": {"usedPercent": 30, "windowMinutes": 300}}}]"#
        XCTAssertNil(try Parse.providerSub(Data(session.utf8), kind: .claude, now: now))
    }

    func testOnlyServicesTurnedOnInCodexBarAreRead() {
        let json = #"[{"provider": "claude", "enabled": true, "displayName": "Claude"}, {"provider": "codex", "enabled": false}, {"provider": "cursor", "enabled": true}]"#
        XCTAssertEqual(Parse.servicesOn(Data(json.utf8)), [.claude])
        XCTAssertEqual(Parse.servicesOn(Data("not json".utf8)), [.claude, .codex, .devin], "an older CodexBar can't say")
    }

    func testAServiceNotInUseIsNeverReportedUnread() {
        let all: Set<Sub.Kind> = [.claude, .codex, .devin]
        XCTAssertEqual(QuotasStore.unread(read: [.claude], on: all, inUse: [.claude]), [])
        XCTAssertEqual(QuotasStore.unread(read: [.claude], on: all, inUse: all), [.codex, .devin])
        XCTAssertEqual(QuotasStore.unread(read: [], on: [.codex], inUse: all), [.codex], "off in CodexBar isn't a failure")
    }

    func testExpiredLoginKeepsTheLastReading() throws {
        let json = """
        {"accounts": [
          {"number": 3, "alias": "coordination", "usageStatus": "relogin_required", "usage": null,
           "lastGoodUsage": {"sevenDay": {"pct": 100.0, "resetsAt": "2026-11-25T22:00:00.491874+00:00"}}},
          {"number": 4, "alias": "gone", "usageStatus": "relogin_required", "usage": null,
           "lastGoodUsage": {"sevenDay": {"pct": 80.0, "resetsAt": "2026-11-20T22:00:00+00:00"}}},
          {"number": 5, "alias": "fresh", "usage": {"sevenDay": {"pct": 0, "resetsAt": null}}},
          {"number": 6, "alias": "bare", "usageStatus": "no_credentials", "usage": null},
          {"number": 7, "alias": "lapsed", "usageStatus": "token_expired", "usage": null, "loginExpiresAt": "2020-01-01T00:00:00Z",
           "lastGoodUsage": {"sevenDay": {"pct": 10.0, "resetsAt": "2026-11-25T22:00:00Z"}}, "lastGoodFetchedAt": "2026-11-20T10:00:00Z"},
          {"number": 8, "alias": "renews", "usageStatus": "token_expired", "usage": null, "loginExpiresAt": "2099-01-01T00:00:00Z"}
        ]}
        """
        let subs = try Parse.claudeSubs(cswap: Data(json.utf8), now: now)
        XCTAssertTrue(subs[0].needsLogin)
        XCTAssertTrue(subs[0].isFull)
        XCTAssertEqual(subs[0].weekReset, Parse.date("2026-11-25T22:00:00Z"))
        XCTAssertEqual(subs[0].extras, [], "its triangle and details say it, not a second line")
        // A last reading from a week that has since reset says nothing about now.
        XCTAssertEqual(subs[1].weekUsed, 0)
        XCTAssertNil(subs[1].weekReset)
        XCTAssertFalse(subs[1].unstarted)
        XCTAssertTrue(subs[2].unstarted)
        XCTAssertEqual(subs[3...].map(\.needsLogin), [true, true, false], "what relogin calls signed out, and no token that renews itself")
        XCTAssertEqual(subs[4].lastGood, Parse.date("2026-11-20T10:00:00Z"))
        let locked = try Parse.claudeSubs(cswap: Data(#"{"accounts": [{"number": 1, "usageStatus": "keychain_unavailable"}, {"number": 2, "usageStatus": "no_credentials"}]}"#.utf8), now: now)
        XCTAssertEqual(locked.map(\.needsLogin), [false, false])
        XCTAssertEqual(locked.map(\.loginUnread), [true, true])
    }

    func testAnUnaliasedAccountNeverTakesAnotherAccountsAlias() throws {
        let json = """
        {"accounts": [
          {"number": 12, "alias": "dev", "email": "dev@example.net"},
          {"number": 14, "email": "dev@example.org"},
          {"number": 15, "email": "solo@example.com"},
          {"number": 16, "alias": "dev@example.com", "email": "x@example.com"},
          {"number": 17, "email": "dev@example.com"}
        ]}
        """
        let subs = try Parse.claudeSubs(cswap: Data(json.utf8), now: now)
        XCTAssertEqual(subs.map(\.name), ["dev", "dev@example.org", "solo", "dev@example.com", "account 17"])
    }

    func testAnAccountCswapStoppedReadingIsDated() throws {
        let json = """
        {"accounts": [
          {"number": 1, "alias": "a", "usageStatus": "ok", "usageAgeSeconds": 600, "usage": {"sevenDay": {"pct": 5}}},
          {"number": 2, "alias": "b", "usageStatus": "ok", "usageAgeSeconds": 3000, "usage": {"sevenDay": {"pct": 6}}},
          {"number": 3, "alias": "c", "usageStatus": "relogin_required", "lastGoodFetchedAt": "2020-01-01T00:00:00Z", "lastGoodUsage": {"sevenDay": {"pct": 7}}}
        ]}
        """
        let subs = try Parse.claudeSubs(cswap: Data(json.utf8), now: now)
        XCTAssertEqual(subs.map(\.readAt), [nil, now.addingTimeInterval(-3000), nil], "a signed-out account already says when it was read")
        let oldest = Sub.oldestRead(subs, readAt: [.claude: now])
        XCTAssertEqual(QuotasView.usageRead(now, oldest: oldest, now: now.addingTimeInterval(120)), "Usage 2m ago, some from 52m ago")
        XCTAssertEqual(QuotasView.usageRead(now, oldest: now.addingTimeInterval(-600), now: now), "Usage just now")
    }

    func testTwoUnaliasedAccountsWithOneUsernameKeepTheirOwnNames() throws {
        let a = #"{"number": 3, "email": "dev@a.example"}"#, b = #"{"number": 8, "email": "dev@b.example"}"#
        func names(_ list: String...) throws -> [Int: String] {
            let subs = try Parse.claudeSubs(cswap: Data("{\"accounts\": [\(list.joined(separator: ", "))]}".utf8), now: now)
            return Dictionary(uniqueKeysWithValues: subs.map { ($0.slot ?? 0, $0.name) })
        }
        XCTAssertEqual(try names(a, b), [3: "dev", 8: "account 8"])
        XCTAssertEqual(try names(b, a), [3: "dev", 8: "account 8"])
        XCTAssertEqual(try names(a, b, #"{"number": 9, "alias": "account 8"}"#), [3: "dev", 8: "account 8#", 9: "account 8"])
    }

    func testFableLimitReadsFromScoped() throws {
        let json = """
        {"accounts": [
          {"number": 1, "alias": "personal", "usage": {"sevenDay": {"pct": 21.0, "resetsAt": "2026-12-14T17:59:59.677672+00:00"},
           "scoped": [{"pct": 2.0, "resetsAt": "2026-12-14T17:59:59.677870+00:00", "name": "Fable"}]}},
          {"number": 2, "alias": "old", "usage": {"sevenDay": {"pct": 5.0}}}
        ]}
        """
        let subs = try Parse.claudeSubs(cswap: Data(json.utf8), now: now)
        XCTAssertEqual(subs[0].fableUsed, 2)
        XCTAssertEqual(subs[0].fableReset, Parse.date("2026-12-14T17:59:59Z"))
        XCTAssertNil(subs[1].fableUsed, "a cswap without scoped limits shows no Fable bar, not 0%")
    }

    /// The closed Claude header: accounts under cswap's switch line, the next reset that adds room, and an expired login.
    func testClaudeHeaderSaysRoomAndNextReset() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var dead = Sub(name: "test-a", kind: .claude, weekUsed: 58, weekReset: now.addingTimeInterval(96 * 3600))
        dead.loginExpiredOn = ["Nova"]
        let subs = [
            Sub(name: "personal", kind: .claude, weekUsed: 100, weekReset: now.addingTimeInterval(3 * 3600)),
            Sub(name: "xy", kind: .claude, weekUsed: 98, weekReset: now.addingTimeInterval(62 * 3600)),
            Sub(name: "acme", kind: .claude, weekUsed: 3, weekReset: now.addingTimeInterval(1 * 3600)),
            dead,
        ]
        XCTAssertEqual(QuotasView.summary(subs, now: now), "2 with room · next reset 3h · Test A login",
                       "a reset of an account with room adds none, so the next one is a full account's")
        XCTAssertEqual(QuotasView.summary(Array(subs[2...2]), now: now), "1 with room · next reset 60m")
        XCTAssertEqual(QuotasView.headerLines(Array(subs[2...2]), words: [], login: true, now: now),
                       ["1 with room · next reset 60m", "1 with room · reset 60m", "1 with room"], "a narrow header keeps the countdown whole or drops it")
        XCTAssertEqual(QuotasView.headerLines([], words: ["OpenAI $50", "Claude API $1k"], login: true, now: now),
                       ["OpenAI $50 · Claude API $1k", "OpenAI $50"])
        var both = dead
        both.needsLogin = true
        XCTAssertEqual(QuotasView.loginWhere([both]), "Test A: here, Nova", "a login expired here and elsewhere names both")
    }

    func testCodexShowsResetCreditAndCredits() throws {
        let sub = try XCTUnwrap(Parse.providerSub(fixture("codex"), kind: .codex, now: now))
        XCTAssertEqual(sub.weekUsed, 98)
        XCTAssertEqual(sub.pace, 61)
        let expires = try XCTUnwrap(sub.resetExpires)
        XCTAssertEqual(sub.lines(now: expires.addingTimeInterval(-3 * 3600)), ["1 full reset · expires in 3h", "17.8k credits"])
        XCTAssertEqual(sub.lines(now: expires.addingTimeInterval(60)), ["1 full reset · expired", "17.8k credits"],
                       "a reading kept after failed refreshes still counts from now")
    }

    func testEachKindOpensItsUsagePage() {
        let hosts = Sub.Kind.allCases.map { Sub(name: "x", kind: $0, weekUsed: 0).dashboard.host }
        XCTAssertEqual(hosts, ["claude.ai", "chatgpt.com", "app.devin.ai"])
    }

    func testSpentBalanceStaysAtZero() throws {
        var sub = try XCTUnwrap(Parse.providerSub(fixture("devin"), kind: .devin, now: now))
        sub.extras = []
        sub.balance = nil
        let empty = sub.withEmptyBalance()
        XCTAssertEqual(empty.balance, 0)
        XCTAssertEqual(empty.extras, ["$0 extra usage left"])
        let codex = try XCTUnwrap(Parse.providerSub(fixture("codex"), kind: .codex, now: now))
        XCTAssertEqual(codex.withEmptyBalance(), codex)
    }

    func testDevinShowsExtraSpendAndElapsedPace() throws {
        let sub = try XCTUnwrap(Parse.providerSub(fixture("devin"), kind: .devin, now: now))
        XCTAssertEqual(sub.extras, ["$1.1k extra usage left"])
        XCTAssertEqual(sub.pace!, 100 - (sub.weekReset!.timeIntervalSince(now) / Sub.week * 100), accuracy: 0.01)
        XCTAssertEqual(sub.status, .ahead)
    }

    func testSpendSumsByDay() throws {
        let spend = try Parse.spend(fixture("cost"))
        XCTAssertEqual(spend["2026-11-22"]?.claude, 3568.4)
        XCTAssertEqual(spend["2026-11-22"]?.codex, 37.0)
        XCTAssertEqual(spend["2026-11-21"]?.claude, 0)
    }

    func testHistoryMatchesWindowByResetTime() throws {
        let points = try Parse.weeklyHistory(fixture("history"), reset: Parse.date("2026-11-28T12:00:00Z")!)
        XCTAssertEqual(points.map(\.used), [5, 20])
    }

    /// A history whose file is new and whose CodexBar series are `codexbar`.
    @MainActor private func history(codexbar: [[Need.Sample]] = []) -> HistoryStore {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("history-\(UUID().uuidString).jsonl")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return HistoryStore(url: url, codexbar: { _ in codexbar })
    }

    @MainActor func testACurveNeverTakesAnAccountThatResetsHoursApart() {
        // Test A drew Beta's line, which resets 2 hours before it and had the longer series.
        let reset = now.addingTimeInterval(4 * 86_400), other = reset.addingTimeInterval(-2 * 3600)
        let store = history(codexbar: [[sample(other, hoursIn: 20, 60), sample(other, hoursIn: 40, 97), sample(other, hoursIn: 60, 97)],
                                       [sample(reset, hoursIn: 30, 12)]])
        let sub = Sub(name: "test-a", kind: .claude, weekUsed: 77, weekReset: reset)
        XCTAssertEqual(store.curve(for: sub, now: now).map(\.used), [0, 12, 77])
    }

    @MainActor func testCodexbarFillsOnlyTheHoursBeforeFleetsFirstReading() {
        let reset = now.addingTimeInterval(4 * 86_400)
        // The second account resets at the same minute, so only its usage tells it apart.
        let store = history(codexbar: [[sample(reset, hoursIn: 10, 5), sample(reset, hoursIn: 20, 90), sample(reset, hoursIn: 60, 95)]])
        var sub = Sub(name: "a", kind: .claude, weekUsed: 30, weekReset: reset)
        store.record([sub], at: now.addingTimeInterval(-86_400))
        sub.weekUsed = 40
        XCTAssertEqual(store.curve(for: sub, now: now).map(\.used), [0, 5, 30, 40])
    }

    @MainActor func testARenamedAccountKeepsItsHistoryAndAReusedNameDoesNotTakeIt() {
        let a = now.addingTimeInterval(4 * 86_400), b = now.addingTimeInterval(5 * 86_400)
        func sub(_ name: String, _ used: Double, _ reset: Date) -> Sub { Sub(name: name, kind: .claude, weekUsed: used, weekReset: reset) }
        let store = history()
        store.record([sub("dev", 20, a), sub("beta", 50, b)], at: now.addingTimeInterval(-7200))
        // "dev" becomes "test-a", and "beta" takes the name "dev".
        let cr = sub("test-a", 30, a.addingTimeInterval(-1)), dev = sub("dev", 60, b)
        store.record([cr, dev], at: now.addingTimeInterval(-3600))
        XCTAssertEqual(store.curve(for: cr, now: now).map(\.used), [0, 20, 30, 30])
        XCTAssertEqual(store.curve(for: dev, now: now).map(\.used), [0, 50, 60, 60])
        XCTAssertEqual(store.readings(since: now.addingTimeInterval(-86_400)).map { $0.used },
                       [["claude:test-a": 20, "claude:dev": 50], ["claude:test-a": 30, "claude:dev": 60]])
    }

    @MainActor func testANameTakenOverKeepsTheOldOwnersSamples() {
        let a = now.addingTimeInterval(4 * 86_400), b = now.addingTimeInterval(5 * 86_400)
        let store = history()
        store.record([Sub(name: "dev", kind: .claude, weekUsed: 20, weekReset: a), Sub(name: "beta", kind: .claude, weekUsed: 50, weekReset: b)],
                     at: now.addingTimeInterval(-7200))
        // The old "beta" is gone, and "dev" now goes by "beta".
        let beta = Sub(name: "beta", kind: .claude, weekUsed: 30, weekReset: a)
        store.record([beta], at: now.addingTimeInterval(-3600))
        XCTAssertEqual(store.curve(for: beta, now: now).map(\.used), [0, 20, 30, 30])
        XCTAssertEqual(store.readings(since: now.addingTimeInterval(-86_400))[0].used.values.sorted(), [20, 50])
    }

    @MainActor func testAnAccountWithNoResetNowKeepsItsSamples() {
        // Two accounts reset at the same minute; b's login expired, so it has no reset this read.
        let reset = now.addingTimeInterval(4 * 86_400)
        let store = history()
        store.record([Sub(name: "b", kind: .claude, weekUsed: 60, weekReset: reset)], at: now.addingTimeInterval(-7200))
        let a = Sub(name: "a", kind: .claude, weekUsed: 10, weekReset: reset)
        store.record([a, Sub(name: "b", kind: .claude, weekUsed: 60, needsLogin: true)], at: now.addingTimeInterval(-3600))
        XCTAssertEqual(store.curve(for: a, now: now).map(\.used), [0, 10, 10])
    }

    @MainActor func testARenameAcrossATenMinuteMarkStillMoves() {
        let reset = Date(timeIntervalSince1970: (now.addingTimeInterval(4 * 86_400).timeIntervalSince1970 / 600).rounded() * 600)
        let store = history()
        store.record([Sub(name: "old", kind: .claude, weekUsed: 40, weekReset: reset.addingTimeInterval(-1))], at: now.addingTimeInterval(-7200))
        let new = Sub(name: "new", kind: .claude, weekUsed: 50, weekReset: reset.addingTimeInterval(1))
        store.record([new], at: now.addingTimeInterval(-3600))
        XCTAssertEqual(store.curve(for: new, now: now).map(\.used), [0, 40, 50, 50])
    }

    @MainActor func testAnAccountMissingFromOneReadKeepsItsSamples() {
        // a and b reset at the same minute; one read lists only a.
        let reset = now.addingTimeInterval(4 * 86_400)
        let a = Sub(name: "a", kind: .claude, weekUsed: 10, weekReset: reset), b = Sub(name: "b", kind: .claude, weekUsed: 60, weekReset: reset)
        let store = history()
        store.record([a, b], at: now.addingTimeInterval(-10_800))
        store.record([b], at: now.addingTimeInterval(-7200))
        store.record([a], at: now.addingTimeInterval(-3600))
        XCTAssertEqual(store.curve(for: a, now: now).map(\.used), [0, 10, 10, 10])
        store.record([a, b], at: now)
        XCTAssertEqual(store.curve(for: b, now: now).map(\.used), [0, 60, 60, 60, 60])
    }

    @MainActor func testARenameMovesOnceTheOldNameLeavesEvenWithNoResetBefore() {
        let reset = now.addingTimeInterval(4 * 86_400)
        let store = history()
        store.record([Sub(name: "old", kind: .claude, weekUsed: 40, weekReset: reset)], at: now.addingTimeInterval(-10_800))
        let new = Sub(name: "new", kind: .claude, weekUsed: 50, weekReset: reset)
        store.record([new, Sub(name: "old", kind: .claude, weekUsed: 40, needsLogin: true)], at: now.addingTimeInterval(-7200))
        store.record([new], at: now.addingTimeInterval(-3600))
        XCTAssertEqual(store.curve(for: new, now: now).map(\.used), [0, 40, 50, 50, 50])
    }

    @MainActor func testCodexTakesEveryCodexbarSample() {
        let reset = now.addingTimeInterval(4 * 86_400)
        let store = history(codexbar: [[sample(reset, hoursIn: 30, 20), sample(reset, hoursIn: 60, 80)]])
        var sub = Sub(name: "codex", kind: .codex, weekUsed: 20, weekReset: reset)
        store.record([sub], at: reset.addingTimeInterval(-Sub.week + 40 * 3600))
        sub.weekUsed = 85
        XCTAssertEqual(store.curve(for: sub, now: now).map(\.used), [0, 20, 20, 80, 85])
    }

    @MainActor func testAnAccountAddedAtAnothersResetLeavesThatHistoryAlone() {
        let reset = now.addingTimeInterval(4 * 86_400)
        let old = Sub(name: "old", kind: .claude, weekUsed: 80, weekReset: reset)
        let new = Sub(name: "new", kind: .claude, weekUsed: 1, weekReset: reset)
        let store = history()
        store.record([old], at: now.addingTimeInterval(-7200))
        store.record([old, new], at: now.addingTimeInterval(-3600))
        XCTAssertEqual(store.curve(for: old, now: now).map(\.used), [0, 80, 80, 80])
        XCTAssertEqual(store.curve(for: new, now: now).map(\.used), [0, 1, 1])
    }


    func testResetCountdownStaysInHoursUpTo72() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(Format.until(now.addingTimeInterval(5 * 3600), now: now), "5h")
        XCTAssertEqual(Format.until(now.addingTimeInterval(49 * 3600), now: now), "49h")
        XCTAssertEqual(Format.until(now.addingTimeInterval(72 * 3600), now: now), "72h")
        XCTAssertEqual(Format.until(now.addingTimeInterval(80 * 3600), now: now), "3d")
    }

    func testResetCountdownIsInMinutesUpTo90() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(Format.until(now.addingTimeInterval(91 * 60), now: now), "2h")
        XCTAssertEqual(Format.until(now.addingTimeInterval(90 * 60), now: now), "90m")
        XCTAssertEqual([90, 91, 119, 180].map { Format.age(now.addingTimeInterval(-60 * $0), now: now) }, ["90m", "2h", "2h", "3h"],
                       "an age never looks younger as it grows")
        XCTAssertEqual(Format.until(now.addingTimeInterval(31 * 60), now: now), "31m")
        XCTAssertEqual(Format.until(now.addingTimeInterval(-60), now: now), "0m")
    }

    func testFullRowDropsTomorrowUnder24Hours() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let soon = now.addingTimeInterval(13 * 3600)
        let row = SubRow.trailingText(Sub(name: "a", kind: .claude, weekUsed: 100, weekReset: soon), now: now)
        XCTAssertEqual(row, Format.brief(soon) + " · 13h")
        let later = now.addingTimeInterval(40 * 3600)
        let far = SubRow.trailingText(Sub(name: "a", kind: .claude, weekUsed: 100, weekReset: later), now: now)
        XCTAssertEqual(far, Format.weekday(later).prefix(2) + " " + Format.brief(later) + " · 40h")
        XCTAssertFalse(far.contains("tmrw"))
    }

    func testFullRowRoundsToTheHourPast24Hours() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let hour = now.addingTimeInterval(51 * 3600)
        let far = SubRow.trailingText(Sub(name: "a", kind: .claude, weekUsed: 100, weekReset: hour.addingTimeInterval(-60)), now: now)
        XCTAssertEqual(far, Format.weekday(hour).prefix(2) + " " + Format.brief(hour) + " · 51h")
        XCTAssertFalse(far.contains(":"))
        XCTAssertNotNil(far.wholeMatch(of: /[A-Z][a-z] \d{1,2}[ap] · 51h/), far)
        let soon = now.addingTimeInterval(13 * 3600 - 60)
        XCTAssertEqual(SubRow.trailingText(Sub(name: "a", kind: .claude, weekUsed: 100, weekReset: soon), now: now), Format.brief(soon) + " · 13h")
    }

    func testBriefTimeDropsTheM() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let day = cal.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(Format.brief(day.addingTimeInterval(11 * 3600)), "11a")
        XCTAssertEqual(Format.brief(day.addingTimeInterval(19 * 3600 + 59 * 60)), "7:59p")
    }

    func testWhenSaysTomorrowForTheNextDay() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 20, minute: 15))!
        let at = { (day: Int, hour: Int) in cal.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour))! }
        XCTAssertFalse(Format.when(at(8, 22), now: now, calendar: cal).hasPrefix("tmrw"))
        XCTAssertTrue(Format.when(at(9, 14), now: now, calendar: cal).hasPrefix("tmrw "))
        XCTAssertFalse(Format.when(at(10, 20), now: now, calendar: cal).hasPrefix("tmrw"))
    }

    func testBandFloorIsTheMostAnyResetNeeds() {
        // a: 20 left in 10h (2/h). a and b: 80 left in 20h (4/h). The floor is 4.
        let subs = [Sub(name: "a", kind: .claude, weekUsed: 80, weekReset: now.addingTimeInterval(10 * 3600)),
                    Sub(name: "b", kind: .claude, weekUsed: 40, weekReset: now.addingTimeInterval(20 * 3600))]
        let band = Band.from(subs: subs, forecast: [1], now: now)
        XCTAssertEqual(band.floor, 4, accuracy: 0.001)
        // Before a resets: 80 / 10h. Before b: 80 + a's fresh 100 over 20h = 9. The ceiling is 8.
        XCTAssertEqual(band.ceiling, 8, accuracy: 0.001)
        XCTAssertEqual(band.next?.name, "A")
        // At 1 an hour, a gets 10 of its 20 by its reset and the pair 20 of 80 by b's.
        XCTAssertEqual(band.deadlines.map(\.short), [10, 60])
        XCTAssertEqual(band.zone(3), .under)
        XCTAssertEqual(band.zone(5), .inside)
        XCTAssertEqual(band.zone(9), .over)
        XCTAssertEqual(band.ratio(6), 0.75, accuracy: 0.001)
    }

    func testBandSaysWhenItsFloorEnds() {
        // 28 points due in 2 hours, then 70 over the next 48.
        let subs = [Sub(name: "a", kind: .claude, weekUsed: 72, weekReset: now.addingTimeInterval(2 * 3600)),
                    Sub(name: "b", kind: .claude, weekUsed: 30, weekReset: now.addingTimeInterval(50 * 3600))]
        let band = Band.from(subs: subs, forecast: [1], now: now)
        XCTAssertEqual(band.floor, 14, accuracy: 0.001)
        XCTAssertEqual(band.legs.map(\.lasts), [2, 48])
        XCTAssertEqual(band.legs[1].needed, 70.0 / 48, accuracy: 0.001)
        // The week's steady ceiling, 198 over 50h, is under that floor. Two hours at 14 run nothing dry, so there's green,
        // but a day at 15 would, so a longer window's rate still reads against the floor.
        XCTAssertEqual(band.ceilingNow, 16.8, accuracy: 0.001)
        XCTAssertEqual(band.zoneNow(15), .inside)
        XCTAssertEqual(band.zoneNow(17), .over)
        XCTAssertEqual(band.ceiling, 14, accuracy: 0.001)
        XCTAssertEqual(band.zone(15), .over)
        // 100 points due in 10 hours, 90 more by 20, one more by 168: each later leg is charged its own pace, not 9 all week.
        let three = [(0.0, 10.0), (10, 20), (99, 168)].map { used, hours in
            Sub(name: "\(hours)", kind: .claude, weekUsed: used, weekReset: now.addingTimeInterval(hours * 3600))
        }
        let slowing = Band.from(subs: three, forecast: [1], now: now)
        XCTAssertEqual(slowing.legs.map(\.needed)[1], 9, accuracy: 0.001)
        XCTAssertEqual(slowing.ceilingNow, 12, accuracy: 0.001)
        XCTAssertEqual([0.3, 1.5, 1.6, 48, 100].map { Format.span(hours: $0) }, ["18m", "90m", "2h", "48h", "4d"])
        XCTAssertEqual(Band.from(subs: [], forecast: [1], now: now).legs, [])
    }

    func testBandCountsAnUnusedFreeResetAsTheDeadline() {
        let end = Offer.freeReset.end, now = end.addingTimeInterval(-20 * 3600)
        func sub(_ name: String, resetIn h: Double, free: Bool?) -> Sub {
            Sub(name: name, kind: .claude, freeReset: free, weekUsed: 20, weekReset: now.addingTimeInterval(h * 3600))
        }
        let subs = [sub("free", resetIn: 100, free: true), sub("used", resetIn: 100, free: false), sub("unknown", resetIn: 100, free: nil), sub("sooner", resetIn: 10, free: true)]
        let band = Band.from(subs: subs, forecast: [1], now: now)
        XCTAssertEqual(band.deadlines.map(\.name).prefix(2), ["Sooner", "Free"])
        XCTAssertEqual(band.deadlines.map { ($0.hours * 10).rounded() / 10 }, [10, 20, 100, 100])
        XCTAssertEqual(band.floor, 8, accuracy: 0.01)  // 80 by 10h, 160 by 20h, 420 by 100h
        XCTAssertEqual(band.deadlines.map { $0.week != nil }, [false, true, false, false])
        // "free" gets a week back by 20h, due at its weekly reset with the rest: 260 over the 80 hours after the floor.
        XCTAssertEqual(band.legs.last?.needed ?? 0, 3.25, accuracy: 0.01)
        XCTAssertEqual(band.deadlines.last?.cumulative ?? 0, 420, accuracy: 0.01)
        // All week (320 + 100 + 100) / 100 = 5.2, so the floor is the ceiling.
        XCTAssertEqual(band.ceiling, 8, accuracy: 0.01)
        let low = [Sub(name: "a", kind: .claude, freeReset: true, weekUsed: 90, weekReset: now.addingTimeInterval(50 * 3600)),
                   Sub(name: "b", kind: .claude, freeReset: false, weekUsed: 80, weekReset: now.addingTimeInterval(100 * 3600))]
        let few = Band.from(subs: low, forecast: [1], now: now)
        XCTAssertEqual(few.floor, 2.2, accuracy: 0.01)  // a's 10 and the week it gets back, by 50h
        XCTAssertEqual(few.ceiling, 2.3, accuracy: 0.01)  // (30 + 100 + 100) by 100h, under 130 by 50h
        XCTAssertEqual(few.ceilingNow, 2.6, accuracy: 0.01)  // 130 by 50h, with no cap at a fifth over the floor
        // Once the offer ends the weekly reset is the deadline again.
        XCTAssertEqual(Band.from(subs: [sub("free", resetIn: 100, free: true)], forecast: [1], now: end).deadlines.first?.hours ?? 0, 80, accuracy: 0.01)
    }

    func testUnusedFreeResetsRaiseTheCeilingAndTheLaterPace() {
        // Made up: six accounts with 300 points and an unused free reset, 15 hours before the offer ends, at 50/h.
        let end = Offer.freeReset.end, now = end.addingTimeInterval(-15 * 3600)
        func fleet(free: Bool) -> [Sub] {
            let used = 100 - 300.0 / 6
            let ending: [Sub] = (0..<6).map { i in
                Sub(name: "f\(i)", kind: .claude, freeReset: free, weekUsed: used, weekReset: now.addingTimeInterval(Double(40 + 12 * i) * 3600))
            }
            let later: [Sub] = (0..<3).map { i in
                Sub(name: "w\(i)", kind: .claude, weekUsed: 5, weekReset: now.addingTimeInterval(Double(150 + 3 * i) * 3600))
            }
            return ending + later
        }
        let band = Band.from(subs: fleet(free: true), forecast: [6], now: now)
        XCTAssertEqual(band.resets.count, 6)
        XCTAssertEqual(band.floor, 300.0 / 15, accuracy: 0.01)
        XCTAssertEqual(band.zoneNow(50), .inside)
        XCTAssertEqual(band.zoneNow(150), .over, "even with every reset used")
        XCTAssertGreaterThan(band.legs[1].needed, 7, "the weeks given back have to be spent too")
        XCTAssertEqual(band.expiring(at: 50).now, [:])
        // 10 due at the offer's end in 20h and 20 more at 100h are covered at 1 an hour. The week the reset gives back,
        // due at 50h, isn't: 110 by then, 50 spent.
        let given = Band.from(deadlines: [
            Band.Deadline(name: "free", reset: now.addingTimeInterval(20 * 3600), left: 10, cumulative: 0, hours: 20, forecast: 0,
                          week: now.addingTimeInterval(50 * 3600)),
            Band.Deadline(name: "late", reset: now.addingTimeInterval(200 * 3600), left: 20, cumulative: 0, hours: 200, forecast: 0),
        ], forecast: [1])
        XCTAssertTrue(given.deadlines.allSatisfy { $0.short == 0 })
        XCTAssertEqual(given.expiring(at: 1).now, [:], "the 10 it holds now are spent in time")
        XCTAssertEqual(given.expiring(at: 1).later, 60, accuracy: 0.01)
        XCTAssertEqual(given.floor, 2.2, accuracy: 0.001)
        // Used, they're gone: 50/h runs dry.
        XCTAssertEqual(Band.from(subs: fleet(free: false), forecast: [6], now: now).zoneNow(50), .over)
        // In the last quarter hour a free reset counts for nothing, like any deadline that close.
        XCTAssertEqual(Band.from(subs: fleet(free: true), forecast: [6], now: end.addingTimeInterval(-600)).resets, [])
    }

    func testExpiringPutsEachPointOnItsAccount() {
        // 20 due in 10h and 60 in 20h. At 1 an hour a loses 10, and b, with the next 10 hours, loses 50.
        let subs = [Sub(name: "a", kind: .claude, weekUsed: 80, weekReset: now.addingTimeInterval(10 * 3600)),
                    Sub(name: "b", kind: .claude, weekUsed: 40, weekReset: now.addingTimeInterval(20 * 3600))]
        let band = Band.from(subs: subs, forecast: [1], now: now)
        XCTAssertEqual(band.expiring(at: 1).now, ["claude:a": 10, "claude:b": 50])
        XCTAssertEqual(band.expiring(at: 0).now, ["claude:a": 20, "claude:b": 60])
        XCTAssertEqual(band.expiring(at: band.floor).now, [:], "the floor wastes nothing")
        // Two accounts that show one name each lose their own.
        let twins = [Sub(name: "ab-cd", kind: .claude, weekUsed: 80, weekReset: now.addingTimeInterval(10 * 3600)),
                     Sub(name: "ab-CD", kind: .claude, weekUsed: 40, weekReset: now.addingTimeInterval(20 * 3600))]
        XCTAssertEqual(twins[0].label, twins[1].label)
        let lost = Band.from(subs: twins, forecast: [1], now: now).expiring(at: 1).now
        XCTAssertEqual(twins.map { Band.lost($0, in: lost) }, [10, 50])
    }

    @MainActor func testAQuietNightLeavesNoPointsToExpire() {
        // 70 points due in 100 hours, at 1 an hour over the last day and none over the last 4 hours: the bars turned orange
        // every night and cleared by day.
        let store = QuotasStore()
        var state = store.state
        state.claude = [Sub(name: "a", kind: .claude, weekUsed: 30, weekReset: now.addingTimeInterval(100 * 3600))]
        state.band = Band.from(subs: state.claude, forecast: [1], now: now)
        state.burn = Burn(perHour: [240: 0, 1440: 1], capacity: 1, now: now)
        store.apply(state)
        XCTAssertEqual(store.expiring?.now, [:])
        // A slow day does leave some: 100 hours at 0.5 spend 50 of the 70.
        state.burn?.perHour[1440] = 0.5
        store.apply(state)
        XCTAssertEqual(store.expiring?.now["claude:a"] ?? 0, 20, accuracy: 0.01)
        // Unknown while cswap's reads fail.
        state.burn?.dark = now.addingTimeInterval(-3600)
        store.apply(state)
        XCTAssertNil(store.expiring)
    }

    func testWhatExpiresCountsAnOffersEnd() {
        // 10 hours at 1 a point, then 10 at 2: 30 of the 40 are spent.
        let subs = [Sub(name: "a", kind: .claude, weekUsed: 60, weekReset: now.addingTimeInterval(20 * 3600))]
        let hourly = Array(repeating: 1.0, count: 10) + Array(repeating: 2.0, count: 10)
        XCTAssertEqual(Band.from(subs: subs, forecast: [1], now: now).expiring(spending: hourly).now["claude:a"] ?? 0, 10, accuracy: 0.01)
    }

    func testNoPathInsideTheBandRunsDry() {
        // 100 points due in 2 hours, then only the 100 that come back until an empty account resets at 22 hours.
        let subs = [Sub(name: "a", kind: .claude, weekUsed: 0, weekReset: now.addingTimeInterval(2 * 3600)),
                    Sub(name: "b", kind: .claude, weekUsed: 100, weekReset: now.addingTimeInterval(22 * 3600))]
        let band = Band.from(subs: subs, forecast: [1], now: now)
        XCTAssertEqual(band.tops[0], 50, accuracy: 0.01)
        XCTAssertEqual(band.tops[1], 200.0 / 168, accuracy: 0.01, "the 200 that come back last until a's second reset, 168 hours on")
        // Along the tops, what's spent by each reset is never more than there was.
        let many = Band.from(subs: [(72.0, 2.0), (30, 50), (10, 90), (60, 140)].enumerated().map { i, v in
            Sub(name: "s\(i)", kind: .claude, weekUsed: v.0, weekReset: now.addingTimeInterval(v.1 * 3600))
        }, forecast: [1], now: now)
        XCTAssertEqual(many.tops.count, many.legs.count + 1)
        let left = many.deadlines.reduce(0) { $0 + $1.left }
        for (i, d) in many.deadlines.enumerated() {
            var spent = 0.0, at = 0.0
            for (leg, top) in zip(many.legs, many.tops) { spent += top * max(0, min(leg.hours, d.hours) - at); at = leg.hours }
            XCTAssertLessThanOrEqual(spent, left + 100 * Double(i) + 0.01, d.name)
        }
        for (leg, top) in zip(many.legs, many.tops) { XCTAssertGreaterThanOrEqual(top, leg.needed - 0.001) }
        XCTAssertEqual(Band.from(subs: [], forecast: [1], now: now).tops.count, 1)
        // After the last reset there's a week to go on the 100 it brought.
        let one = Band.from(subs: [Sub(name: "a", kind: .claude, weekUsed: 0, weekReset: now.addingTimeInterval(2 * 3600))], forecast: [1], now: now)
        XCTAssertEqual(one.tops[1], 100.0 / 168, accuracy: 0.01)
    }

    @MainActor func testPaceChartSaysItsStepsAndHoursAloud() {
        let subs = [Sub(name: "a", kind: .claude, weekUsed: 0, weekReset: now.addingTimeInterval(2 * 3600)),
                    Sub(name: "b", kind: .claude, weekUsed: 100, weekReset: now.addingTimeInterval(22 * 3600))]
        let band = Band.from(subs: subs, forecast: [1], now: now)
        XCTAssertEqual(PaceChart.spoken(band: band, past: [nil, 12, 3]),
                       "Points an hour that waste nothing and don't run dry: 50.0 to 50.0 for 2h, then 0.0 to 1.2. The last 3 hours peaked at 12.0; the last hour was 3.0. Hours unread: 1.")
        // One step past the day drawn is the only one said.
        let far = Band.from(subs: [Sub(name: "a", kind: .claude, weekUsed: 40, weekReset: now.addingTimeInterval(60 * 3600))], forecast: [1], now: now)
        XCTAssertEqual(PaceChart.spoken(band: far, past: [nil]), "Points an hour that waste nothing and don't run dry: 1.0 to 1.0.")
    }

    @MainActor func testPaceUnreadGetsNoVerdict() {
        let band = Band.from(subs: [Sub(name: "a", kind: .claude, weekUsed: 40, weekReset: now.addingTimeInterval(60 * 3600))], forecast: [1], now: now)
        XCTAssertEqual(PaceSection(band: band, now: 1, window: 240, past: []).word, "on pace")
        XCTAssertEqual(PaceSection(band: band, now: 1, window: 240, past: [], unread: now).word, "unread for \(Format.age(now))")
        // A gap shorter than the chart's hour leaves the 4 hours' pace standing.
        let burn = { (minutes: Double) in Burn(perHour: [240: 1], capacity: 1, now: self.now, dark: self.now.addingTimeInterval(-minutes * 60)) }
        XCTAssertNil(burn(11).paceUnread)
        XCTAssertEqual(burn(31).paceUnread, now.addingTimeInterval(-31 * 60))
        // Past 12 hours there's no rate, and the section still says it's unread.
        let store = QuotasStore(), long = now.addingTimeInterval(-13 * 3600)
        var state = store.state
        state.burn = Burn(perHour: [240: 1], capacity: 1, now: now, until: long, dark: long)
        store.apply(state)
        XCTAssertNil(store.recentRate)
        XCTAssertEqual(store.paceRate?.perHour, 0)
        state.burn?.dark = nil
        store.apply(state)
        XCTAssertNil(store.paceRate)
    }

    @MainActor func testPaceChartHours() {
        let steps = [(0.5, 3.0), (0.9, 1), (1.5, 2), (23.5, 5), (24.5, 9)].map { Burn.Step(at: now.addingTimeInterval(-$0.0 * 3600), points: $0.1) }
        let past = PaceChart.past(steps, now: now)
        XCTAssertEqual(past.count, 24)
        XCTAssertEqual([past[23], past[22], past[21], past[0]], [4, 2, 0, 5])
        // Hours before the log starts, and since its reads began failing, are unknown and not zero.
        let cut = PaceChart.past(steps, now: now, since: now.addingTimeInterval(-22 * 3600), dark: now.addingTimeInterval(-2 * 3600))
        XCTAssertEqual(cut.map { $0 == nil }, [true, true] + Array(repeating: false, count: 20) + [true, true])
    }

    func testPastBandIsTheRangeOfThatHour() {
        let end = Offer.spans[0].end, now = end.addingTimeInterval(30 * 86_400), a = now.addingTimeInterval(1.5 * 3600), b = now.addingTimeInterval(20 * 3600)
        func read(_ ago: Double, _ used: [String: Double], a: Date = a) -> HistoryStore.Reading {
            (now.addingTimeInterval(-ago * 3600), used, ["claude:a": a, "claude:b": b, "codex:x": b])
        }
        // At 2.5 hours ago a had 40 left with 4 hours to go, and b 90 with 22.5. Codex's week is no part of it.
        let past = Band.past([read(0.5, ["claude:a": 90, "claude:b": 20]), read(2.6, ["claude:a": 60, "claude:b": 10, "codex:x": 0])], hours: 8, now: now)
        XCTAssertEqual(past.count, 8)
        XCTAssertEqual(past[5]!.low, 10, accuracy: 0.001)
        XCTAssertEqual(past[7]!.low, max(10.0 / 2, 90.0 / 20.5), accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(past[5]!.high, past[5]!.low)
        // An hour and a half ago still reads the sample from 2.6 hours ago; hours before any sample have no range.
        XCTAssertNotNil(past[6])
        XCTAssertEqual(past.prefix(5).map { $0 == nil }, Array(repeating: true, count: 5))
        // The band now and the band at an hour's middle agree on the same sample.
        let subs = [Sub(name: "a", kind: .claude, weekUsed: 90, weekReset: a), Sub(name: "b", kind: .claude, weekUsed: 20, weekReset: b)]
        let then = Band.from(subs: subs, forecast: [], now: now.addingTimeInterval(-1800))
        XCTAssertEqual(past[7]!.low, then.floor, accuracy: 0.001)
        XCTAssertEqual(past[7]!.high, then.ceilingNow, accuracy: 0.001)
        // An account that reset since its sample holds a full week.
        let reset = Band.past([read(1, ["claude:a": 100], a: now.addingTimeInterval(-0.75 * 3600))], hours: 1, now: now)
        XCTAssertEqual(reset[0]!.low, 100 / (168 - 0.25), accuracy: 0.001)
        XCTAssertEqual(PaceChart.zones([12, 5, nil, 40], [past[5], past[5], past[5], nil]), [past[5]!.zone(12), .under, nil, nil])
        XCTAssertEqual(PaceChart.zones([1, 2], []), [nil, nil], "a feed with no ranges")
    }

    /// Points before an offer count at today's cost, for the range as for the bars, so an hour's color can't change with the offer.
    func testPastBandFollowsWhatAPointCosts() {
        let end = Offer.spans[0].end, now = end.addingTimeInterval(2 * 3600), reset = now.addingTimeInterval(30 * 3600)
        let past = Band.past([(now.addingTimeInterval(-2.6 * 3600), ["claude:a": 50], ["claude:a": reset])], hours: 3, now: now)
        XCTAssertEqual(past[0]!.low, 50 / 32.5 * 2, accuracy: 0.001)
        XCTAssertEqual(past[1]!.low, 50 / 31.5, accuracy: 0.001)
    }


    @MainActor func testPaceChartLabelsKeepClearOfThePaceLine() {
        for from in stride(from: CGFloat(0), through: 90, by: 3) {
            for to in stride(from: from, through: 98, by: 3) {
                for clear in stride(from: CGFloat(0), through: 98, by: 2) {
                    guard let at = PaceChart.label(from: from, to: to, clear: clear) else { continue }
                    XCTAssertGreaterThanOrEqual(at - 6, from - 0.01); XCTAssertLessThanOrEqual(at + 6, to + 0.01)
                    if clear > from, clear < to { XCTAssertGreaterThanOrEqual(abs(at - clear), 7.99, "\(from) \(to) \(clear)") }
                }
            }
        }
        XCTAssertEqual(PaceChart.label(from: 0, to: 40, clear: 80), 20)
        XCTAssertNil(PaceChart.label(from: 0, to: 11, clear: 80))
    }


    @MainActor func testAnAccountsRateIsUnknownWhileReadsFail() {
        var sub = Sub(name: "a", kind: .claude, weekUsed: 10)
        XCTAssertNil(RecentUse.rate(sub, unread: true))
        sub.used2h = 4
        XCTAssertNil(RecentUse.rate(sub, unread: false))
        XCTAssertEqual(RecentUse.rate(sub, unread: true), "?/h")
        sub.rateNow = 9
        XCTAssertEqual(RecentUse.rate(sub, unread: false), "9/h")
        XCTAssertEqual(RecentUse.rate(sub, unread: true), "?/h")
    }

    func testBandSkipsResetsMinutesAwayAndDeadLogins() {
        var dead = Sub(name: "c", kind: .claude, weekUsed: 0, weekReset: now.addingTimeInterval(5 * 3600))
        dead.needsLogin = true
        let subs = [Sub(name: "a", kind: .claude, weekUsed: 90, weekReset: now.addingTimeInterval(600)), dead,
                    Sub(name: "b", kind: .claude, weekUsed: 50, weekReset: now.addingTimeInterval(30 * 3600))]
        let band = Band.from(subs: subs, forecast: [10], now: now)
        // a's 10 minutes away doesn't set the floor; its points count toward b's deadline: 60 over 30h.
        XCTAssertEqual(band.floor, 2, accuracy: 0.001)
        // It still takes this pace first, and loses what 10 minutes can't spend.
        XCTAssertEqual(band.expiring(at: 10).now["claude:a"] ?? 0, 10 - 10.0 / 6, accuracy: 0.01)
        let soon = Band.from(subs: [Sub(name: "a", kind: .claude, weekUsed: 80, weekReset: now.addingTimeInterval(600)),
                                    Sub(name: "b", kind: .claude, weekUsed: 40, weekReset: now.addingTimeInterval(3600))], forecast: [1], now: now)
        XCTAssertEqual(soon.expiring(at: 60).now["claude:a"] ?? 0, 10, accuracy: 0.01)
        XCTAssertEqual(soon.expiring(at: 60).now["claude:b"] ?? 0, 10, accuracy: 0.01, "10 of the hour's 60 went to a")
    }

    func testBandForecastRepeatsTheSameHoursOfPastWeeks() {
        let steps = [Burn.Step(at: now.addingTimeInterval(-Sub.week + 1800), points: 4),
                     Burn.Step(at: now.addingTimeInterval(-2 * Sub.week + 1800), points: 2),
                     Burn.Step(at: now.addingTimeInterval(-Sub.week + 5 * 3600 + 60), points: 6)]
        let f = Band.forecast(steps: steps, since: now.addingTimeInterval(-3 * Sub.week), now: now)
        XCTAssertEqual(f.count, Runway.hours)
        XCTAssertEqual(f[0], 3, accuracy: 0.001)
        XCTAssertEqual(f[5], 3, accuracy: 0.001)
        // A log under a week old forecasts nothing, and the store falls back to a flat rate.
        XCTAssertTrue(Band.forecast(steps: steps, since: now.addingTimeInterval(-86_400), now: now).isEmpty)
        XCTAssertEqual(Band.points([2], hours: 1.5), 3, accuracy: 0.001)
    }

    func testRunwayLastsWhenResetsArriveInTime() {
        let subs = [Sub(name: "a", kind: .claude, weekUsed: 100, weekReset: now.addingTimeInterval(10 * 3600)),
                    Sub(name: "b", kind: .claude, weekUsed: 50, weekReset: now.addingTimeInterval(100 * 3600))]
        // b covers the first 10 hours; then a's fresh window covers 159 hours at 0.5 an hour.
        let r = Runway.project(subs: subs, burnPerHour: 0.5, extraSubs: 0, now: now)
        XCTAssertTrue(r.dryHours.isEmpty)
        XCTAssertEqual(r.points.first?.left, 49.5)
    }

    func testRunwayRunsDryAndAnExtraSubHelps() {
        let subs = [Sub(name: "a", kind: .claude, weekUsed: 90, weekReset: now.addingTimeInterval(50 * 3600))]
        let base = Runway.project(subs: subs, burnPerHour: 2, extraSubs: 0, now: now)
        // 10 points left at 2 an hour runs out after hour 4, and a is back at hour 50.
        XCTAssertEqual(base.dryHours.first, 5)
        XCTAssertEqual(base.dryHours.filter { $0 < 50 }.count, 45)
        let plus = Runway.project(subs: subs, burnPerHour: 2, extraSubs: 1, now: now)
        XCTAssertTrue(plus.dryHours.filter { $0 < 50 }.isEmpty)
        XCTAssertLessThan(plus.dryHours.count, base.dryHours.count)
    }

    func testRunwayRatesFollowLastWeeksHoursAtThePickedLevel() {
        // 7 points used 100 hours before now, and an old step so the log reaches back a week.
        let steps = [Burn.Step(at: now.addingTimeInterval(-8 * 86_400), points: 3),
                     Burn.Step(at: now.addingTimeInterval(-100 * 3600 + 60), points: 7)]
        let r = Runway.rates(steps: steps, level: 2, now: now)
        XCTAssertEqual(r.count, 168)
        // All of last week's use fell in hour 68 of it, so that hour carries the whole week at 2 an hour.
        XCTAssertEqual(r[68], 2 * 168, accuracy: 1e-9)
        XCTAssertEqual(r.reduce(0, +) / 168, 2, accuracy: 1e-9)
        // A log that starts yesterday gives the flat level.
        XCTAssertEqual(Runway.rates(steps: [Burn.Step(at: now.addingTimeInterval(-3600), points: 1)], level: 2, now: now), [2])
    }

    func testRunwayPaceAveragesThreeHoursAgainstWhatTheSubsSustain() {
        // 1 sub sustains 100/168 points an hour; 3 points in one hour, 6 hours ago.
        let steps = [Burn.Step(at: now.addingTimeInterval(-6 * 3600 + 60), points: 3)]
        let pace = Runway.pace(steps: steps, subs: 1, now: now)
        XCTAssertEqual(pace[-6]!, 1 * 168 / 100, accuracy: 1e-9)
        XCTAssertEqual(pace[-5]!, pace[-6]!, accuracy: 1e-9)
        XCTAssertEqual(pace[-3], 0)
        XCTAssertEqual(pace.count, 168)
    }

    func testRunwayUsesEachHoursRate() {
        let subs = [Sub(name: "a", kind: .claude, weekUsed: 90, weekReset: now.addingTimeInterval(500 * 3600))]
        // 10 points left: nothing used the first 3 hours, then 5 an hour runs dry at hour 5.
        let r = Runway.project(subs: subs, rates: [0, 0, 0] + Array(repeating: 5, count: 165), extraSubs: 0, now: now)
        XCTAssertEqual(r.points[2].left, 10)
        XCTAssertEqual(r.dryHours.first, 5)
    }

    func testRunwayPastSumsEachSampleAndLeavesGaps() {
        let ids = ["claude:a", "claude:b"]
        let samples: [(at: Date, used: [String: Double], resets: [String: Date])] = [
            (now.addingTimeInterval(-10 * 3600), ["claude:a": 40], [:]),
            (now.addingTimeInterval(-3 * 3600 - 60), ["claude:a": 90, "claude:b": 20], [:]),
            (now.addingTimeInterval(-2 * 3600 - 60), ["claude:a": 90, "claude:b": 20], ["claude:a": now.addingTimeInterval(-2 * 3600 - 30)]),
        ]
        let p = Runway.past(samples, ids: ids, now: now)
        // Hour -10: b wasn't there yet, so a's 60. Hours -9 to -4 have no sample within the hour.
        XCTAssertEqual(p.first { $0.hour == -10 }?.left, 60)
        XCTAssertNil(p.first { $0.hour == -5 })
        XCTAssertEqual(p.first { $0.hour == -3 }?.left, 90)
        // By hour -2 a's reset had passed, so it counts full even though the sample says 90.
        XCTAssertEqual(p.first { $0.hour == -2 }?.left, 180)
        // Hours -1 and 0 are more than an hour past the last sample.
        XCTAssertEqual(p.last?.hour, -2)
    }



    /// Nova is Laptop to the user: views draw `shown`, files keep the label, and either names the Mac.
    func testAShownNameIsDrawnAndTheLabelKept() {
        let hosts = Host.parse(Data(#"""
        {"Laptop": {"name": "Laptop", "label": "Nova", "shown": "Laptop", "ssh": "desk", "hostnames": ["Nova"]},
         "Atlas": {"label": "Atlas", "ssh": "atlas", "hostnames": ["Atlas", "Old-Name"]}}
        """#.utf8))
        let daily = hosts[1], other = hosts[0]
        XCTAssertEqual([daily.name, daily.id, other.name, other.id], ["Laptop", "Nova", "Atlas", "Atlas"])
        XCTAssertTrue(["nova", "Laptop", "desk"].allSatisfy(daily.answers(to:)))
        XCTAssertFalse(other.answers(to: "Laptop"), "Atlas's old hostname doesn't make it Laptop")
        XCTAssertEqual(Host.this(hosts, names: ["Old-Name"])?.name, "Atlas")
        XCTAssertEqual(LiveMinute.renamed(["Nova": [2, 1], "Laptop": [1, 0], "Gone": [4, 4]], hosts: hosts),
                       ["Laptop": [3, 1], "Gone": [4, 4]], "minutes archived under both names add up")
        XCTAssertEqual(Host.parse(Data(#"{"A": {"name": "Attic", "shown": "Desk", "ssh": "a"}}"#.utf8)).map(\.id), ["Attic"],
                       "a shown name never becomes the one files use")
    }

    func testOtherMacsComeFromHostsJSONAndLoginsAreMarked() {
        let hosts = Host.parse(Data("""
        {"Laptop": {"name": "Laptop", "ssh": "daily-mac", "min_slots": 3},
         "Server": {"name": "the worker", "label": "Ember", "role": "worker", "ssh": "ember"},
         "Third": {"name": "Third", "ssh": "third-mac"}}
        """.utf8))
        XCTAssertEqual(hosts.map(\.key), ["Laptop", "Server", "Third"])
        XCTAssertEqual(Host.others(hosts, hostname: "Laptop-MacBook-Pro.local").map(\.name), ["Ember", "Third"])
        let moved = Host.parse(Data("""
        {"Laptop": {"label": "Nova", "ssh": "daily-mac", "hostnames": ["Nova", "MacBook-Pro"]},
         "Atlas": {"label": "Atlas", "ssh": "atlas", "hostnames": ["Atlas", "Laptop-MacBook-Pro"]},
         "Server": {"label": "Ember", "ssh": "ember"}}
        """.utf8))
        XCTAssertEqual(Host.others(moved, hostname: "Laptop-MacBook-Pro").map(\.name), ["Nova", "Ember"])
        XCTAssertEqual(Host.others(moved, hostname: "MacBook-Pro.local").map(\.name), ["Atlas", "Ember"])
        XCTAssertEqual(Host.others(moved, hostname: "Nova").map(\.name), ["Atlas", "Ember"])
        XCTAssertEqual(Host.others(moved, hostname: "Server-MacBook-Pro").map(\.name), ["Atlas", "Nova"], "sorted by key")
        let dead = RemoteLogins.parse(Data("""
        {"schemaVersion": 3, "accounts": {"1": {"email": "ab@x.com", "authDeadStrikes": 1}, "2": {"email": "cd@x.com", "authDeadStrikes": 0}}}
        """.utf8))!
        var cr = Sub(name: "ab", kind: .claude, weekUsed: 10); cr.email = "ab@x.com"
        var open = Sub(name: "openai", kind: .claude, weekUsed: 0); open.email = "openai@x.com"
        let out = RemoteLogins.annotate([cr, open], with: [.init(host: hosts[1], dead: dead)])
        XCTAssertEqual(out[0].loginExpiredOn, ["Ember"])
        XCTAssertEqual(out[1].missingOn, ["Ember"])
        XCTAssertEqual(out.flatMap(\.extras), [], "a login adds no second line to the row")
        // A Mac that runs no sessions needs no logins (VForge flagged every account, 2026-12-20).
        let rented = Host.parse(Data("""
        {"Laptop": {"label": "Nova", "ssh": "daily-mac", "role": "daily", "hostnames": ["Nova"]},
         "Server": {"label": "Ember", "ssh": "ember"},
         "VForge": {"label": "VForge", "ssh": "vforge", "sessions": false}}
        """.utf8))
        XCTAssertEqual(rented.map(\.sessions), [true, true, false])
        XCTAssertEqual(RemoteLogins.hosts(rented, hostname: "Nova").map(\.name), ["Ember"])
        XCTAssertEqual(open.label, "OpenAI")
        XCTAssertEqual(cr.label, "AB")
        XCTAssertEqual(["test-ac", "acme-openai", "personal", "xyz"].map { Sub(name: $0, kind: .claude, weekUsed: 0).label },
                       ["Test AC", "Acme OpenAI", "Personal", "XYZ"])
    }

    /// cswap rotates its log at 1 MB; the backups still count.
    @MainActor
    func testBurnLogReadsRotatedBackupsOldestFirst() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("claude-swap.log")
        try "2026-12-01 10:00:00,000 - INFO - usage a@x: 7d 10%\n".write(to: dir.appendingPathComponent("claude-swap.log.2"), atomically: true, encoding: .utf8)
        try "2026-12-06 19:00:00,000 - INFO - usage a@x: 7d 30%\n".write(to: dir.appendingPathComponent("claude-swap.log.1"), atomically: true, encoding: .utf8)
        try "2026-12-06 20:00:00,000 - INFO - usage a@x: 7d 35%\n".write(to: log, atomically: true, encoding: .utf8)
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm"
        let kept = dir.appendingPathComponent("kept")
        let reader = BurnLog(url: log, archive: kept)
        XCTAssertEqual(reader.read(now: f.date(from: "2026-12-06 21:00")!).map(\.points), [20, 5])
        XCTAssertEqual(reader.first, f.date(from: "2026-12-01 10:00"))
        // A rotation (a new file under the same name) reads the backups again rather than starting over.
        for (from, to) in [("claude-swap.log.2", "claude-swap.log.3"), ("claude-swap.log.1", "claude-swap.log.2"), ("claude-swap.log", "claude-swap.log.1")] {
            try FileManager.default.moveItem(at: dir.appendingPathComponent(from), to: dir.appendingPathComponent(to))
        }
        try "2026-12-06 21:00:00,000 - INFO - usage a@x: 7d 37%\n".write(to: log, atomically: true, encoding: .utf8)
        XCTAssertEqual(reader.read(now: f.date(from: "2026-12-06 22:00")!).map(\.points).reduce(0, +), 27)
        // Each backup is kept once under its first time, however cswap renumbers it.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: kept.path).sorted(), [
            "claude-swap-2026-12-01_10-00-00.log", "claude-swap-2026-12-06_19-00-00.log", "claude-swap-2026-12-06_20-00-00.log"])
    }

    func testBurnCountsEachRiseInCswapsLog() {
        let log = """
        2026-11-23 08:00:00,100 - INFO - usage a@x.com: 7d 40% (resets Nov 28 03:59)
        2026-11-23 08:05:00,100 - INFO - usage b@x.com: 5h 13% (resets 13:29) · 7d 10% (resets Nov 28 03:59)
        2026-11-23 09:00:00,100 - INFO - usage a@x.com: 7d 46% (resets Nov 28 03:59)
        2026-11-23 09:01:00,100 - INFO - usage a@x.com: 7d 45% (resets Nov 28 03:59)
        2026-11-23 09:02:00,100 - INFO - usage a@x.com: 7d 46% (resets Nov 28 03:59)
        2026-11-23 09:30:00,100 - INFO - usage b@x.com: 5h 20% (resets 13:29) · 7d 12% (resets Nov 28 03:59)
        2026-11-23 09:40:00,100 - INFO - Switched from account 7 to 6
        2026-11-23 09:50:00,100 - INFO - usage b@x.com: 7d 0% (resets Dec 5 03:59)
        2026-11-23 09:55:00,100 - INFO - usage b@x.com: 7d 3% (resets Dec 5 03:59)
        """
        var state = Burn.LogState()
        let steps = Burn.steps(Substring(log), state: &state)
        // a: +6; the 1-point dip is a stale reading, not a climb to count twice. b: +2, reset, +3.
        XCTAssertEqual(steps.map(\.points), [6, 2, 3])
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"
        let at = f.date(from: "2026-11-23 10:00")!
        // Each account's use lately, for its row: a's 9:00 rise is an hour old at 10:00.
        XCTAssertEqual(state.used(minutes: 60, now: at), ["b@x.com": 5])
        XCTAssertEqual(state.used(minutes: 120, now: at), ["a@x.com": 6, "b@x.com": 5])
        XCTAssertEqual(state.used(minutes: Burn.current, now: at), ["b@x.com": 3])
        XCTAssertEqual(state.used(minutes: 60, now: f.date(from: "2026-11-23 09:30")!), ["a@x.com": 6, "b@x.com": 2])
        let burn = Burn.from(steps, subs: 7, now: at)
        XCTAssertNil(burn.perHour[30])               // 30m is no longer a window
        XCTAssertEqual(burn.perHour[120], 11.0 / 2)
        XCTAssertEqual(burn.rate(picked: 120)?.perHour, 11.0 / 2)
        XCTAssertEqual(burn.rate(picked: Burn.recent)?.perHour, 11.0 / 4)   // Pace band's 4 hours, never a tile
        XCTAssertEqual(burn.ratio(120), 5.5 / (700.0 / 168), accuracy: 0.001)
        // With the log starting at 9:00, a 30-day window averages the hour it holds and shows a dash.
        let short = Burn.from(steps, subs: 7, now: at, since: f.date(from: "2026-11-23 09:00")!)
        XCTAssertEqual(short.perHour[TimeRange.d30.minutes], 11)
        XCTAssertTrue(short.covers(120))
        XCTAssertFalse(short.covers(TimeRange.d30.minutes))
        // No subs read, or a log with no rise for 12 hours: unknown, not 0.0×.
        XCTAssertFalse(Burn.from(steps, subs: 0, now: at).covers(120))
        XCTAssertTrue(Burn.from(steps, subs: 7, now: at.addingTimeInterval(11 * 3600)).covers(120))
        let dead = Burn.from(steps, subs: 7, now: at.addingTimeInterval(13 * 3600))
        XCTAssertFalse(dead.covers(120))
        XCTAssertEqual(dead.stopped, steps.last?.at)
        XCTAssertNil(dead.rate(picked: 120))
        let future = Burn.Step(at: dead.now.addingTimeInterval(1), points: 20)
        XCTAssertEqual(Burn.from(steps + [future], subs: 7, now: dead.now), dead, "a line dated ahead of the clock")
    }

    func testHeaderSaysHowLongUntilDryWithin48Hours() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(QuotasView.dry(nil, now: now), "lasts the week")
        XCTAssertEqual(QuotasView.dry(31, now: now), "dry in 31h")
        XCTAssertEqual(QuotasView.dry(47, now: now), "dry in 47h")
        XCTAssertEqual(QuotasView.dry(60, now: now), "dry in 60h")
    }

    /// 2026-12-09: cswap's reads failed with "network" for every account from 19:44 to 23:09, and the 2h tile read
    /// 0.0×. While they fail the window is unknown; the rise logged once they resume spreads over the stretch.
    func testFailedReadsAreUnknownAndTheirPointsSpreadOverThem() {
        let before = """
        2026-12-09 19:38:00,000 - INFO - usage a@x: 7d 41% (resets Dec 10 00:00)
        2026-12-09 19:40:00,000 - WARNING - Usage fetch failed for account 9: http-429, retry-after 0s
        2026-12-09 19:44:00,000 - WARNING - Usage fetch failed for account 1: network
        2026-12-09 19:44:01,000 - WARNING - Usage fetch failed for account 2: network
        2026-12-09 22:59:00,000 - WARNING - Usage fetch failed for account 3: network
        """
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm"
        let start = f.date(from: "2026-12-09 19:40")!
        var state = Burn.LogState()
        XCTAssertEqual(Burn.steps(Substring(before), state: &state), [])
        let now = f.date(from: "2026-12-09 23:10")!
        XCTAssertEqual(state.dark(now: now), start)
        let dark = Burn.from([], subs: 7, now: now, since: f.date(from: "2026-12-01 00:00")!, dark: state.dark(now: now))
        XCTAssertFalse(dark.covers(120))
        XCTAssertTrue(dark.covers(TimeRange.d1.minutes))
        // The runway at the 2h rate reads 24h's instead.
        XCTAssertEqual(dark.rateWindow(120), TimeRange.d1.minutes)
        XCTAssertEqual(dark.rateWindow(TimeRange.d7.minutes), TimeRange.d7.minutes)
        // The menu bar and Pace follow the runway to 24h.
        XCTAssertEqual(dark.rate(picked: 120)?.minutes, TimeRange.d1.minutes)
        // An hour after the last failure, the stretch counts as over.
        XCTAssertNil(state.dark(now: f.date(from: "2026-12-10 00:00")!))

        let after = "2026-12-09 23:10:00,000 - INFO - usage a@x: 7d 55% (resets Dec 10 00:00)\n"
        let steps = Burn.steps(Substring(after), state: &state)
        XCTAssertNil(state.dark(now: now))
        // 14 points over 19:40 to 23:10, in 42 steps of 5 minutes.
        XCTAssertEqual(steps.count, 42)
        XCTAssertEqual(steps.first?.at, start.addingTimeInterval(300))
        XCTAssertEqual(steps.reduce(0) { $0 + $1.points }, 14, accuracy: 0.001)
        XCTAssertEqual(Burn.from(steps, subs: 7, now: now).perHour[120]!, 4, accuracy: 0.01)
        // One account's rate limit alone is not a failed stretch.
        var one = Burn.LogState()
        _ = Burn.steps("2026-12-09 19:40:00,000 - WARNING - Usage fetch failed for account 9: http-429\n", state: &one)
        XCTAssertNil(one.dark(now: start.addingTimeInterval(60)))
    }

    /// A Mac's battery ran out overnight. Until cswap logged a reading after the wake the last 4 hours read 0 points, and every account's bar turned amber to its end.
    @MainActor func testHoursTheMacSleptAreUnknownNotIdle() throws {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm"
        let at = { (time: String) in f.date(from: "2026-12-15 " + time)! }
        let files = try BurnFiles(log: """
        2026-12-15 02:07:00,000 - INFO - usage b@x: 7d 20% (resets Dec 19 16:00)
        2026-12-15 02:22:00,000 - INFO - usage a@x: 7d 38% (resets Dec 16 21:00)
        2026-12-15 07:32:48,000 - WARNING - Usage fetch failed for account 1: network
        2026-12-15 07:32:49,000 - WARNING - Usage fetch failed for account 2: network
        2026-12-15 07:32:50,000 - WARNING - Usage fetch failed for account 3: network
        2026-12-15 02:39:00,000 - INFO - usage a@x: 7d 39% (resets Dec 16 21:00)

        """, series: nil)
        defer { files.remove() }
        let reader = BurnLog(url: files.log, archive: nil)
        let beats = ["02:09", "02:19", "02:29", "07:32"].map(at)

        var now = at("07:46")
        var steps = reader.read(now: now, beats: beats)
        XCTAssertEqual(reader.dark(now: now), at("02:39"), "from the last reading before the sleep")
        let dark = Burn.from(steps, subs: 7, now: now, since: at("00:00"), dark: reader.dark(now: now))
        XCTAssertEqual(dark.paceUnread, at("02:39"))
        XCTAssertNil(dark.rate(picked: Burn.recent).flatMap { $0.minutes == Burn.recent ? $0 : nil }, "no pace of 0")
        XCTAssertNil(reader.dark(now: at("08:33")), "an hour after the wake, no line means no use")

        // The first readings carry the night's use, spread over it: 13 points in the 311 minutes from 2:39.
        try files.append("2026-12-15 07:50:00,000 - INFO - usage a@x: 7d 52% (resets Dec 16 21:00)\n", to: files.log)
        now = at("07:50")
        steps = reader.read(now: now, beats: beats)
        XCTAssertNil(reader.dark(now: now))
        XCTAssertEqual(steps.reduce(0) { $0 + $1.points }, 14, accuracy: 0.001)
        XCTAssertEqual(Burn.from(steps, subs: 7, now: now, since: at("00:00")).perHour[Burn.recent]!, 13 * 60 / 311, accuracy: 0.05)
        // Only the readings within an hour of the wake carry the sleep's use; a later rise is use since it.
        let state = Burn.LogState(asleep: Burn.asleep(beats))
        XCTAssertEqual(state.slept(seen: at("02:07"), at: at("07:50")), at("02:29"))
        XCTAssertNil(state.slept(seen: at("02:07"), at: at("09:30")))
        XCTAssertNil(state.slept(seen: at("07:40"), at: at("07:50")), "already read since the wake")
        // cswap can log the rise before Fleet's first sample after the wake: its own lines date the wake.
        let early = try BurnFiles(log: """
        2026-12-15 02:39:00,000 - INFO - usage a@x: 7d 39% (resets Dec 16 21:00)
        2026-12-15 07:32:10,000 - INFO - usage a@x: 7d 52% (resets Dec 16 21:00)

        """, series: nil)
        defer { early.remove() }
        let first = BurnLog(url: early.log, archive: nil)
        let spread = first.read(now: at("07:36"), beats: ["02:29", "07:35"].map(at))
        XCTAssertNil(first.dark(now: at("07:36")), "read since the wake")
        XCTAssertGreaterThan(spread.count, 50)
        XCTAssertEqual(spread.reduce(0) { $0 + $1.points }, 13, accuracy: 0.001)
        // Fleet closed on an awake Mac isn't sleep: cswap's log went on, so the rise counts when it was logged.
        let closed = try BurnFiles(log: """
        2026-12-15 02:39:00,000 - INFO - usage a@x: 7d 39% (resets Dec 16 21:00)
        2026-12-15 03:30:00,000 - INFO - Refresh starting for account 1 (sha256:00).
        2026-12-15 04:25:00,000 - INFO - Refresh starting for account 2 (sha256:11).
        2026-12-15 05:10:00,000 - INFO - usage a@x: 7d 52% (resets Dec 16 21:00)

        """, series: nil)
        defer { closed.remove() }
        XCTAssertEqual(BurnLog(url: closed.log, archive: nil).read(now: at("05:12"), beats: ["02:29", "05:05"].map(at)),
                       [Burn.Step(at: at("05:10"), points: 13)])
        // Nor is Fleet closed while cswap has nothing to log: the Mac hasn't woken since.
        let quiet = BurnLog(url: early.log, archive: nil)
        XCTAssertEqual(quiet.read(now: at("07:36"), beats: ["02:29", "07:35"].map(at), woke: at("01:00")).map(\.points), [13])
        XCTAssertNotNil(Burn.woke)
        // With a series: two readings hours apart spread a rise until late log lines show the Mac was awake.
        let merged = try BurnFiles(log: "2026-12-15 02:00:00,000 - INFO - Refresh starting for account 1 (sha256:00).\n",
                                   series: row(at("02:00"), "a@x", 39) + row(at("05:00"), "a@x", 52))
        defer { merged.remove() }
        let both = merged.reader()
        XCTAssertGreaterThan(both.read(now: at("05:05"), beats: [at("02:00"), at("05:00")]).count, 30)
        try merged.append(["02:50", "03:40", "04:30"].map { "2026-12-15 \($0):00,000 - INFO - Refresh starting for account 1 (sha256:00).\n" }.joined(), to: merged.log)
        XCTAssertEqual(both.read(now: at("05:06"), beats: [at("02:00"), at("05:00")]).map(\.points), [13])
        // cswap's log alone, quiet as long, says nothing about sleep.
        XCTAssertNil(BurnLog(url: files.log, archive: nil).dark(now: now))
        XCTAssertEqual(Burn.asleep(["02:09", "02:19", "03:10"].map(at)), [])
    }

    // MARK: A usage series beside cswap's log

    /// A cswap log and a usage series in a temp folder, and a BurnLog that reads both.
    private struct BurnFiles {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var log: URL { dir.appendingPathComponent("claude-swap.log") }
        var series: URL { dir.appendingPathComponent("usage.tsv") }

        init(log text: String, series rows: String? = "") throws {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try text.write(to: log, atomically: true, encoding: .utf8)
            if let rows { try rows.write(to: series, atomically: true, encoding: .utf8) }
        }
        func append(_ text: String, to url: URL) throws {
            let h = try FileHandle(forWritingTo: url)
            defer { try? h.close() }
            _ = try h.seekToEnd()
            try h.write(contentsOf: Data(text.utf8))
        }
        @MainActor func reader() -> BurnLog { BurnLog(url: log, archive: nil, series: series) }
        func remove() { try? FileManager.default.removeItem(at: dir) }
    }

    /// 2026-12-08 at that wall time on this Mac, as cswap's log lines read.
    private func dec8(_ time: String) -> Date {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.date(from: "2026-12-08 " + time)!
    }

    private func row(_ at: Date, _ email: String, _ pct: Double) -> String {
        String(format: "%.3f\t%@\t%g\tcache\n", at.timeIntervalSince1970, email, pct)
    }

    private func failures(_ times: [String]) -> String {
        times.enumerated().map { "2026-12-08 \($1),000 - WARNING - Usage fetch failed for account \($0 + 1): network\n" }.joined()
    }

    @MainActor
    func testBurnCountsUseBeforeTheFirstReadingAfterAReset() throws {
        let before = "2026-12-08 10:00:00,000 - INFO - usage a@x: 7d 98%\n"
        let first = dec8("11:45:00"), now = dec8("12:00:00")
        for merged in [false, true] {
            let files = try BurnFiles(log: before, series: merged ? "" : nil)
            defer { files.remove() }
            let reader = files.reader()
            XCTAssertEqual(reader.read(now: dec8("10:00:00")), [])
            if merged {
                try files.append(failures(["11:15:00", "11:16:00", "11:17:00"]), to: files.log)
                try files.append(row(first, "a@x", 3), to: files.series)
            } else {
                try files.append("2026-12-08 11:45:00,000 - INFO - usage a@x: 7d 3%\n", to: files.log)
            }
            // Spread over the failed reads before it, as a rise is, so a reset overnight isn't a burst at wake.
            let reset = merged ? Burn.spread(3, from: dec8("11:15:00"), to: first) : [Burn.Step(at: first, points: 3)]
            XCTAssertEqual(reader.read(now: first), reset)
            try files.append("2026-12-08 12:00:00,000 - INFO - usage a@x: 7d 5%\n", to: files.log)
            let steps = reader.read(now: now)
            XCTAssertEqual(steps, reset + [Burn.Step(at: now, points: 2)])
            XCTAssertEqual(reader.used(minutes: 120, now: now), ["a@x": 5])
            XCTAssertEqual(try XCTUnwrap(Burn.from(steps, subs: 1, now: now, since: reader.first).perHour[120]), 2.5, accuracy: 1e-9)
        }
    }

    /// Codex, round 2: a reading fetched at 12:00 and written at 12:15 came after failed reads for three accounts at
    /// 12:01 to 12:03 and ended their outage early. Merged by time, it goes before them and is counted there.
    @MainActor
    func testALateSeriesRowLandsBeforeTheFailedReadsAfterIt() throws {
        let files = try BurnFiles(log: "2026-12-08 11:50:00,000 - INFO - usage a@x: 7d 40% (resets Dec 13 11:00)\n"
                                  + failures(["12:01:00", "12:02:00", "12:03:00"]))
        defer { files.remove() }
        let reader = files.reader()
        let now = dec8("12:15:00")
        XCTAssertEqual(reader.read(now: now), [])
        XCTAssertEqual(reader.dark(now: now), dec8("12:01:00"))
        try files.append(row(dec8("12:00:00"), "a@x", 42), to: files.series)
        XCTAssertEqual(reader.read(now: now), [Burn.Step(at: dec8("12:00:00"), points: 2)])
        XCTAssertEqual(reader.dark(now: now), dec8("12:01:00"), "still failing")
        // A row after the failures ends them; its point spreads over 12:01 to 12:10.
        try files.append(row(dec8("12:10:00"), "a@x", 43), to: files.series)
        let later = dec8("12:20:00")
        XCTAssertEqual(reader.read(now: later), [Burn.Step(at: dec8("12:00:00"), points: 2),
                                                 Burn.Step(at: dec8("12:05:30"), points: 0.5),
                                                 Burn.Step(at: dec8("12:10:00"), points: 0.5)])
        XCTAssertNil(reader.dark(now: later))
    }

    /// Rows that arrive late and out of order, with log lines between, end as a fresh read of the final files does.
    @MainActor
    func testRowsArrivingOutOfOrderEndAsAFreshRead() throws {
        let files = try BurnFiles(log: "2026-12-08 11:00:00,000 - INFO - usage a@x: 7d 30% (resets Dec 13 11:00)\n")
        defer { files.remove() }
        let reader = files.reader()
        let now = dec8("13:00:00")
        _ = reader.read(now: now)
        try files.append(row(dec8("11:40:00"), "a@x", 35) + row(dec8("11:05:00"), "b@x", 12), to: files.series)
        try files.append(failures(["11:20:00", "11:21:00", "11:22:00"])
                         + "2026-12-08 11:30:00,000 - INFO - usage b@x: 7d 10% (resets Dec 16 14:00)\n", to: files.log)
        _ = reader.read(now: now)
        try files.append(row(dec8("11:10:00"), "a@x", 33) + row(dec8("11:50:00"), "b@x", 15), to: files.series)
        _ = reader.read(now: now)
        try files.append(row(dec8("11:25:00"), "a@x", 34), to: files.series)
        try files.append(failures(["12:40:00", "12:41:00", "12:42:00"]), to: files.log)
        let steps = reader.read(now: now)
        let fresh = files.reader()
        XCTAssertEqual(steps, fresh.read(now: now))
        XCTAssertEqual(reader.dark(now: now), fresh.dark(now: now))
        XCTAssertEqual(reader.dark(now: now), dec8("12:40:00"))
        XCTAssertEqual(steps.reduce(0) { $0 + $1.points }, 3 + 1 + 1 + 3, accuracy: 0.001)
    }

    /// Series rows out of time order, with the log's last reading again and a stale dip, each rise counted once.
    @MainActor
    func testSeriesRowsMergeWithTheLogByTime() throws {
        let log = "2026-12-08 11:00:00,000 - INFO - usage a@x: 7d 30% (resets Dec 13 11:00)\n"
            + "2026-12-08 11:05:00,250 - INFO - usage b@x: 5h 3% (resets 13:29) · 7d 10% (resets Dec 16 14:00)\n"
        // Out of time order: a 35, b 10 (the log's reading again), a 40, a 39 (a stale dip), a 41, b 12.
        let rows = [("11:20:00", "a@x", 40.0), ("11:10:00", "a@x", 35), ("11:06:00", "b@x", 10), ("11:30:00", "a@x", 41),
                    ("11:25:00", "a@x", 39), ("11:15:00", "b@x", 12)].map { row(dec8($0.0), $0.1, $0.2) }.joined()
        let files = try BurnFiles(log: log, series: rows)
        defer { files.remove() }
        XCTAssertEqual(files.reader().read(now: dec8("12:00:00")), [
            Burn.Step(at: dec8("11:10:00"), points: 5), Burn.Step(at: dec8("11:15:00"), points: 2),
            Burn.Step(at: dec8("11:20:00"), points: 5), Burn.Step(at: dec8("11:30:00"), points: 1)])
    }

    /// Laptop's log went from 12:28 Eastern back to 9:34 Pacific on 2026-12-08. With no series the log reads in its
    /// own order, as it did before the series, a piece at a time or at once.
    @MainActor
    func testALogThatGoesBackReadsInItsOwnOrder() throws {
        let first = """
        2026-12-08 12:20:00,000 - INFO - usage a@x: 7d 60% (resets Dec 10 00:00)
        2026-12-08 12:25:00,000 - WARNING - Usage fetch failed for account 1: network
        2026-12-08 12:26:00,000 - WARNING - Usage fetch failed for account 2: network
        2026-12-08 12:27:00,000 - WARNING - Usage fetch failed for account 3: network
        2026-12-08 12:28:23,000 - INFO - usage a@x: 7d 63% (resets Dec 10 00:00)

        """
        let second = """
        2026-12-08 09:34:09,206 - WARNING - Usage fetch failed for account 3: network
        2026-12-08 09:40:00,000 - INFO - usage a@x: 7d 64% (resets Dec 10 00:00)
        2026-12-08 09:50:00,000 - INFO - usage b@x: 7d 5% (resets Dec 12 00:00)
        2026-12-08 10:10:00,000 - INFO - usage b@x: 7d 9% (resets Dec 12 00:00)

        """
        let files = try BurnFiles(log: first, series: nil)
        defer { files.remove() }
        let reader = BurnLog(url: files.log, archive: nil)
        let now = dec8("12:30:00")
        _ = reader.read(now: now)
        try files.append(second, to: files.log)
        var state = Burn.LogState()
        let expected = Burn.steps(Substring(first + second), state: &state)
        XCTAssertEqual(reader.read(now: now), expected)
        XCTAssertEqual(expected.reduce(0) { $0 + $1.points }, 3 + 1 + 4)
        XCTAssertEqual(reader.dark(now: now), state.dark(now: now))
    }

    @MainActor
    func testASeriesReplacedIsReadAgainAndAPartRowWaits() throws {
        let files = try BurnFiles(log: "2026-12-08 11:00:00,000 - INFO - usage a@x: 7d 30% (resets Dec 13 11:00)\n",
                                  series: row(dec8("11:10:00"), "a@x", 32))
        defer { files.remove() }
        let reader = files.reader()
        let now = dec8("12:00:00")
        XCTAssertEqual(reader.read(now: now).map(\.points), [2])
        // A row still being written waits for its newline.
        let next = row(dec8("11:20:00"), "a@x", 35)
        try files.append(String(next.dropLast(4)), to: files.series)
        XCTAssertEqual(reader.read(now: now).map(\.points), [2])
        try files.append(String(next.suffix(4)), to: files.series)
        XCTAssertEqual(reader.read(now: now).map(\.points), [2, 3])
        // A new file under the same name, as long as the old one, is read from its start.
        try (row(dec8("11:10:00"), "a@x", 31) + row(dec8("11:20:00"), "a@x", 36)).write(to: files.series, atomically: true, encoding: .utf8)
        XCTAssertEqual(reader.read(now: now).map(\.points), [1, 5])
        // Gone, it reads as no series.
        try FileManager.default.removeItem(at: files.series)
        XCTAssertEqual(reader.read(now: now), [])
    }

    @MainActor
    func testFirstIsTheEarlierFilesFirstTime() throws {
        let files = try BurnFiles(log: "2026-12-08 11:00:00,000 - INFO - Refresh starting for account 1 (sha256:000000000000).\n",
                                  series: row(dec8("12:00:00"), "a@x", 30) + row(dec8("10:00:00"), "a@x", 29))
        defer { files.remove() }
        let reader = files.reader()
        _ = reader.read(now: dec8("13:00:00"))
        XCTAssertEqual(reader.first, dec8("10:00:00"))
        try (row(dec8("12:00:00"), "a@x", 30)).write(to: files.series, atomically: true, encoding: .utf8)
        _ = reader.read(now: dec8("13:00:00"))
        XCTAssertEqual(reader.first, dec8("11:00:00"))
        XCTAssertEqual(BurnLog(url: files.log, archive: nil).read(now: dec8("13:00:00")), [], "no series unless given one")
    }

    func testSeriesRowsThatDontParseAreSkipped() {
        let good = row(dec8("11:00:00"), "a@x", 30)
        // spend-down's cut row first: no percent, no reading.
        let text = "1796947804.000\t-\t-\tcut\n" + good
            + "garbage\n17969.5\ta@x\n1796947804.1\ta@x\t31\tcache\textra\n1.2.3\ta@x\t5\tcache\n"
            + "1796947804\ta x\t5\tcache\n1796947804\ta@x\t-5\tcache\n"
        XCTAssertEqual(Burn.seriesReadings(Substring(text)).map(\.pct), [30])
        XCTAssertEqual(Burn.seriesReadings(Substring(good)).first?.at, dec8("11:00:00"))
    }

    func testLogKeysKeepTheFileOrderAndTheMilliseconds() {
        let text = """
        2026-12-08 12:28:23,500 - INFO - usage a@x: 7d 26% (resets Dec 11 02:00)
        2026-12-08 09:34:09,206 - WARNING - Usage fetch failed for account 3: network
        2026-12-08 12:30:00,000 - INFO - usage a@x: 7d 27% (resets Dec 11 02:00)

        """
        let r = Burn.readings(Substring(text))
        let ms = { (time: String) in Int64(self.dec8(time).timeIntervalSince1970) * 1000 }
        XCTAssertEqual(r.map(\.key), [ms("12:28:23") + 500, ms("12:28:23") + 500, ms("12:30:00")])
        XCTAssertEqual(r.map(\.at), [dec8("12:28:23"), dec8("09:34:09"), dec8("12:30:00")])
        XCTAssertEqual(r.map(\.pct), [26, nil, 27])
        // A row between the two keys merges after the first two readings, a row on a key after the log's.
        let merged = Burn.merge(r, Burn.seriesReadings(Substring(row(dec8("12:29:00"), "a@x", 26) + row(dec8("12:30:00"), "b@x", 1))))
        XCTAssertEqual(merged.map(\.account), ["a@x", "3", "a@x", "a@x", "b@x"])
        XCTAssertEqual(merged.map(\.pct), [26, nil, 26, 27, 1])
    }

    /// Codex, slice 8 redesign: a log line's key, its stamp plus the fraction as a Date, could land a float's last bit
    /// after the same millisecond read from a series row, so Fleet merged the row first where spend-down merges the
    /// line first. Both key by whole milliseconds.
    func testALogLineAndARowOnTheSameMillisecondMergeLogFirst() {
        let base = Int(dec8("12:00:00").timeIntervalSince1970)
        let wrong = (1...999).filter { ms in
            let log = Burn.readings(Substring(String(format: "2026-12-08 12:00:00,%03d - INFO - usage a@x: 7d 30%% (resets Dec 13 11:00)\n", ms)))
            let series = Burn.seriesReadings(Substring(String(format: "%d.%03d\tb@x\t5\tcache\n", base, ms)))
            return Burn.merge(log, series).map(\.account) != ["a@x", "b@x"]
        }
        XCTAssertEqual(wrong, [])
    }

    /// Codex, slice 8 redesign: with no series, working everything out again from all readings at each change moved a
    /// backdated reading's rise. The first read let go of the 12:01 outage, which no account's later reading could
    /// reach; worked out whole, c's backdated 11:50 reading reached it and its point spread over 12:01 to 12:20.
    /// With no series file, as on Laptop, BurnLog adds each read's lines to the last as it did before the series.
    @MainActor
    func testWithNoSeriesEachReadAddsToTheLastAsBefore() throws {
        let first = """
        2026-12-08 12:00:00,000 - INFO - usage a@x: 7d 10% (resets Dec 13 11:00)
        2026-12-08 12:01:00,000 - WARNING - Usage fetch failed for account 1: network
        2026-12-08 12:02:00,000 - WARNING - Usage fetch failed for account 2: network
        2026-12-08 12:03:00,000 - WARNING - Usage fetch failed for account 3: network
        2026-12-08 12:05:00,000 - INFO - usage b@x: 7d 20% (resets Dec 13 11:00)
        2026-12-08 12:06:00,000 - INFO - usage a@x: 7d 10% (resets Dec 13 11:00)

        """
        let second = """
        2026-12-08 11:50:00,000 - INFO - usage c@x: 7d 5% (resets Dec 13 11:00)
        2026-12-08 12:20:00,000 - INFO - usage c@x: 7d 6% (resets Dec 13 11:00)

        """
        let files = try BurnFiles(log: first, series: nil)
        defer { files.remove() }
        let now = dec8("12:30:00")
        let readers = [files.reader(), BurnLog(url: files.log, archive: nil)]
        XCTAssertEqual(readers.map { $0.read(now: now) }, [[], []])
        try files.append(second, to: files.log)
        var state = Burn.LogState()
        let before = Burn.steps(Substring(first), state: &state) + Burn.steps(Substring(second), state: &state)
        XCTAssertEqual(before, [Burn.Step(at: dec8("12:20:00"), points: 1)])
        XCTAssertEqual(readers.map { $0.read(now: now) }, [before, before])
    }


    func testNewSubsFillOnlyFiveHourWindowsAtATime() {
        // Every sub full for the week, burning 8 points an hour.
        let subs = [Sub(name: "a", kind: .claude, weekUsed: 100, weekReset: now.addingTimeInterval(200 * 3600))]
        // One new sub gives at most 26 points per 5 hours, about 5 an hour: short every window.
        let one = Runway.project(subs: subs, burnPerHour: 8, extraSubs: 1, now: now)
        XCTAssertEqual(one.dryHours.first, 3)
        // Two keep pace hour by hour until their 200 points run out.
        let two = Runway.project(subs: subs, burnPerHour: 8, extraSubs: 2, now: now)
        XCTAssertFalse(two.dryHours.contains { $0 < 20 })
        XCTAssertEqual(Runway.buyNow(subs: subs, burnPerHour: 0, now: now), 0)
    }

    func testASubStillCappedWaitsForItsWindow() {
        let capped = Sub(name: "new", kind: .claude, weekUsed: 30, weekReset: now.addingTimeInterval(150 * 3600),
                         sessionUsed: 100, sessionReset: now.addingTimeInterval(2 * 3600))
        let r = Runway.project(subs: [capped], burnPerHour: 4, extraSubs: 0, now: now)
        XCTAssertEqual(Array(r.dryHours.prefix(2)), [0, 1])
        XCTAssertFalse(r.dryHours.contains(2))
    }

    func testEachEmptyHourKnowsHowManyExtraSubsFillIt() {
        let subs = [Sub(name: "a", kind: .claude, weekUsed: 90, weekReset: now.addingTimeInterval(50 * 3600))]
        let base = Runway.project(subs: subs, burnPerHour: 2, extraSubs: 0, now: now)
        let needs = Runway.extraNeeded(subs: subs, burnPerHour: 2, now: now)
        XCTAssertEqual(Set(needs.keys), Set(base.dryHours))
        // One extra sub covers the gap before a resets.
        XCTAssertEqual(needs[5], 1)
        for (h, k) in needs {
            XCTAssertFalse(Runway.project(subs: subs, burnPerHour: 2, extraSubs: min(k, 5), now: now).dryHours.contains(h) && k <= 5)
        }
        let w = try! XCTUnwrap(base.weakest(extraNeeded: needs))
        XCTAssertEqual(needs[w], needs.values.max())
    }

    func testOpenSubsComeFirstThenFullOnesByReturn() {
        let t = { (h: Double) in self.now.addingTimeInterval(h * 3600) }
        let subs = [Sub(name: "fullLate", kind: .claude, weekUsed: 100, weekReset: t(90)),
                    Sub(name: "openLate", kind: .claude, weekUsed: 30, weekReset: t(150)),
                    Sub(name: "fullSoon", kind: .claude, weekUsed: 100, weekReset: t(5)),
                    Sub(name: "openSoon", kind: .claude, weekUsed: 60, weekReset: t(40))]
        XCTAssertEqual(Sub.ordered(subs).map(\.name), ["openSoon", "openLate", "fullSoon", "fullLate"])
    }

    func testCurveValueInterpolates() {
        let pts = [UsagePoint(at: now, used: 0), UsagePoint(at: now.addingTimeInterval(100), used: 50)]
        XCTAssertEqual(HistoryStore.value(pts, at: now.addingTimeInterval(50)), 25)
        XCTAssertEqual(HistoryStore.value(pts, at: now.addingTimeInterval(500)), 50)
    }

    func testFleetPace() {
        // Seven subs should use one full limit, 100 points, a day.
        let subs = (0..<7).map { Sub(name: "s\($0)", kind: .claude, weekUsed: $0 < 5 ? 100 : 30) }
        let fleet = Fleet(subs: subs, lastDay: 81)
        XCTAssertEqual(fleet.targetPerDay, 100)
        XCTAssertEqual(fleet.ratio, 0.81, accuracy: 0.001)
        XCTAssertEqual(fleet.paceLabel, "Below pace")
        XCTAssertEqual(fleet.open.count, 2)
        XCTAssertEqual(Fleet(subs: subs, lastDay: 105).paceLabel, "On pace")
        // One sub gives 100/7 a day, so 140 points a day needs 9.8 subs.
        XCTAssertEqual(Fleet(subs: subs, lastDay: 140).subsNeeded, 9.8, accuracy: 0.01)
        XCTAssertEqual(Fleet(subs: subs, lastDay: 100).subsNeeded, 7, accuracy: 0.01)
    }

    func testOverPaceAveragesEachSubsDistanceFromItsTick() {
        var a = Sub(name: "a", kind: .claude, weekUsed: 100); a.pace = 40
        var b = Sub(name: "b", kind: .claude, weekUsed: 20); b.pace = 30
        // A sub with no window yet and one needing a login count for nothing.
        let fresh = Sub(name: "c", kind: .claude, weekUsed: 0)
        var dead = Sub(name: "d", kind: .claude, weekUsed: 0); dead.pace = 90; dead.needsLogin = true
        XCTAssertEqual(Fleet(subs: [a, b, fresh, dead]).overPace, 25)
        XCTAssertNil(Fleet(subs: [fresh]).overPace)
        // A provider's out-of-range pace clamps rather than trapping.
        var wild = Sub(name: "w", kind: .claude, weekUsed: 50); wild.pace = -1e20
        XCTAssertEqual(Fleet(subs: [wild]).overPace, 100)
        XCTAssertEqual(Fleet.zone(overPace: 25), .over)
        XCTAssertEqual(Fleet.zone(overPace: 5), .inside)
        XCTAssertEqual(Fleet.zone(overPace: -6), .under)
        // A minus reads green, under the floor too; only over is red.
        XCTAssertEqual(StatusItemController.color(.under), .systemGreen)
        XCTAssertEqual(StatusItemController.color(.inside), .systemGreen)
        XCTAssertEqual(StatusItemController.color(.over), .alertRed)
    }

    func testSpendHistoryFillsFromTheCachedDaysAndTheArchive() {
        var today = Day(date: "2026-12-14"); today.claude = 40
        let zero = Day(date: "2026-12-13")
        let h = QuotasStore.history([zero, today], archived: ["2026-11-01": (10, 1), "2026-12-13": (25, 0)])
        XCTAssertEqual(h.map(\.date), ["2026-11-01", "2026-12-13", "2026-12-14"])
        XCTAssertEqual(h.map(\.claude), [10, 25, 40])
    }

    func testSignedNumbersReadAgainstZero() {
        XCTAssertEqual(Format.signed(22), "+22%")
        XCTAssertEqual(Format.signed(-8), "\u{2212}8%")
        XCTAssertEqual(Format.signed(0), "0%")
        XCTAssertEqual(Format.vsTarget(1.7), "+70%")
        XCTAssertEqual(Format.vsTarget(0.6), "\u{2212}40%")
        XCTAssertEqual(Format.vsPace(2.0), "+100% over pace")
        XCTAssertEqual(Format.vsPace(0.6), "\u{2212}40% under pace")
        XCTAssertEqual(Format.vsPace(1.001), "on pace")
        // A wild reading clamps rather than trapping.
        XCTAssertEqual(Format.vsTarget(1e20), "+99900%")
        XCTAssertEqual(Format.vsTarget(.infinity), "+99900%")
        XCTAssertEqual(Format.vsTarget(.nan), "\u{2212}100%")
    }

    // MARK: weekly need

    private func sample(_ reset: Date, hoursIn: Double, _ used: Double) -> Need.Sample {
        Need.Sample(reset: reset, point: UsagePoint(at: reset.addingTimeInterval(-Sub.week + hoursIn * 3600), used: used))
    }

    func testWindowsMergeReadingsWhoseResetsDisagreeByAMinute() {
        let r = now.addingTimeInterval(3600)
        let w = Need.windows([sample(r, hoursIn: 10, 20), sample(r.addingTimeInterval(-60), hoursIn: 20, 15), sample(r, hoursIn: 30, 50)])
        XCTAssertEqual(w.count, 1)
        // Usage never goes down inside a window, so the 15 reads as 20.
        XCTAssertEqual(w[0].curve.map(\.used), [0, 20, 20, 50])
        XCTAssertEqual(Need.windows([sample(r, hoursIn: 10, 20), sample(r.addingTimeInterval(3600), hoursIn: 10, 90)]).count, 2)
    }

    func testAWeekWithRoomCountsPointsUsed() {
        // Two accounts that reset at `now`, each 100 used by the end, room the whole week until the last sample.
        let windows = Need.windows([sample(now, hoursIn: 167, 90), sample(now.addingTimeInterval(4 * 3600), hoursIn: 167, 60)])
        let week = Need.weeks(windows, now: now, count: 1)[0]
        XCTAssertEqual(week.dryHours, 0)
        XCTAssertGreaterThan(week.used, 140)
        XCTAssertEqual(week.subs, week.used / 100, accuracy: 0.01)
    }

    func testDryHoursStretchTheWeek() {
        // One account full halfway through: it used 100 in 84 hours, so the week needed about 2 subs.
        let windows = Need.windows([sample(now, hoursIn: 84, 100)])
        let week = Need.weeks(windows, now: now, count: 1)[0]
        // Full counts from 98%, which this account reaches at hour 82.
        XCTAssertEqual(week.dryHours, 86)
        XCTAssertEqual(week.subs, 2.05, accuracy: 0.01)
    }

    func testUnusedCountsWhatWasLeftAtEachPastReset() {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.timeZone = cal.timeZone
        let past = now.addingTimeInterval(-2 * 86_400), later = now.addingTimeInterval(86_400)
        let windows = Need.windows([
            sample(past, hoursIn: 167, 85),                            // reset two days ago with 15 left
            sample(past.addingTimeInterval(-8 * 3600), hoursIn: 160, 100), // full at its reset
            sample(past.addingTimeInterval(-30 * 3600), hoursIn: 100, 40),  // last read 68 hours before its reset
            sample(later, hoursIn: 100, 10),                           // still running
        ])
        let byDay = Unused.byDay(windows, now: now, calendar: cal)
        XCTAssertEqual(byDay[f.string(from: past)] ?? 0, 15, accuracy: 0.01)
        XCTAssertEqual(byDay.values.reduce(0, +), 15, accuracy: 0.01)
    }

    func testUnusedUsedSumsGrowthInsideTheSpan() {
        // 0 at the window's start to 70 at hour 70, so the last day of that climb is 24 points.
        let reset = now.addingTimeInterval(98 * 3600)
        let windows = Need.windows([sample(reset, hoursIn: 70, 70)])
        XCTAssertEqual(Unused.used(windows, from: now.addingTimeInterval(-24 * 3600), to: now), 24, accuracy: 0.01)
    }

    func testAdviceAddsOnAnyHeavyWeekAndDropsOnlyWhenAllAreLight() {
        func weeks(_ subs: [Double]) -> [WeekNeed] { subs.map { WeekNeed(end: now, used: 0, dryHours: 0, subs: $0) } }
        XCTAssertEqual(Need.advice(weeks([7.3, 5.7, 4.1, 4.0]), have: 7), .add(1))
        XCTAssertEqual(Need.advice(weeks([6.9, 5.7, 4.1, 4.0]), have: 7), .keep)
        XCTAssertEqual(Need.advice(weeks([6.0, 5.7, 4.1, 4.0]), have: 7), .drop(1))
    }

    // MARK: memory alert and heavy's runs

    private func mac(swapUsed: Double, swapTotal: Double = 10, pressure: Int = 1, hereLinux: Int = 0) throws -> MacsReading.Mac {
        let gib = 1_073_741_824.0
        let json = """
        {"key": "Laptop", "name": "Atlas", "cores": 18, "load": [9, 9, 9], "status": "busy", "level": 1, "per_core": 5, "trend": "steady",
         "swap": {"total": \(swapTotal * gib), "used": \(swapUsed * gib)}, "pressure": \(pressure),
         "mem_groups": [{"label": "Claude Code", "mb": 21504, "procs": 115}, {"label": "Paradev", "mb": 5489, "procs": 1}],
         "placements": {"here": 7, "there": 2, "cloud": 1, "here_linux": \(hereLinux), "there_linux": 0,
                        "linux_here": [{"cmd": "npm run types", "project": "notes", "peak_mb": 2189, "t": 1}]}}
        """
        return try JSONDecoder().decode(MacsReading.Mac.self, from: Data(json.utf8))
    }

    func testMemoryAlertFiresAtNinetyPercentSwapOrCriticalPressure() throws {
        XCTAssertEqual(MemoryAlert.state(try mac(swapUsed: 9.1)), .fire)
        XCTAssertEqual(MemoryAlert.state(try mac(swapUsed: 1, pressure: 4)), .fire)
        XCTAssertEqual(MemoryAlert.state(try mac(swapUsed: 8)), .hold)
        XCTAssertEqual(MemoryAlert.state(try mac(swapUsed: 7)), .clear)
        XCTAssertEqual(MemoryAlert.state(try mac(swapUsed: 0, swapTotal: 0)), .clear)
    }

    func testMemoryAlertNamesTheBiggestGroupsAndLinuxChecksHere() throws {
        let text = try XCTUnwrap(MemoryAlert.text(try mac(swapUsed: 9.5, hereLinux: 4), name: "Laptop"))
        XCTAssertEqual(text.title, "Laptop is short on memory: swap is 9.5 of 10.0 GB")
        XCTAssertEqual(text.body, "Most memory: Claude Code 21.0 GB (115 processes) · Paradev 5.4 GB. "
                       + "4 Linux checks ran here this hour; the cloud lane can take them.")
        let quiet = try XCTUnwrap(MemoryAlert.text(try mac(swapUsed: 1, pressure: 4), name: "The worker"))
        XCTAssertEqual(quiet.title, "The worker is short on memory: memory pressure is critical")
    }

    private func guarded(free: Double, problems: [String], ts: Double = 1_000_000, mirror: Bool = false) throws -> MacsReading.Mac {
        let list = problems.map { "\"\($0)\"" }.joined(separator: ", ")
        let json = """
        {"key": "Server", "name": "Ember", "cores": 10, "load": [1, 1, 1], "status": "calm", "level": 0, "per_core": 0.1, "trend": "steady",
         "disk_guard": {"t": "2026-11-23T20:18:42", "ts": \(ts), "free_gib": \(free), "floor_gib": 100, "worktrees_removed": 0,
                        "offloaded": 0, "mirror_generations": 14, "mirror_stuck": \(mirror), "low": \(free < 100), "problems": [\(list)]}}
        """
        return try JSONDecoder().decode(MacsReading.Mac.self, from: Data(json.utf8))
    }

    func testDiskAlertFiresOnProblemsAndRearmsTenOverTheFloor() throws {
        let now = 1_000_600.0
        let low = try guarded(free: 93.2, problems: ["only 93 GiB free after cleanup and offload"])
        XCTAssertEqual(DiskAlert.state(low, now: now), .fire)
        XCTAssertEqual(DiskAlert.state(try guarded(free: 104, problems: []), now: now), .hold)
        XCTAssertEqual(DiskAlert.state(try guarded(free: 111, problems: []), now: now), .clear)
        XCTAssertEqual(DiskAlert.state(try guarded(free: 111, problems: [], mirror: true), now: now), .hold)
        // A run from hours ago says nothing about the disk now.
        XCTAssertEqual(DiskAlert.state(low, now: now + 3 * 3600), .hold)
        XCTAssertNil(DiskAlert.badge(low, now: now + 3 * 3600))
        let text = try XCTUnwrap(DiskAlert.text(low, name: "Ember"))
        XCTAssertEqual(text.title, "Ember has 93 GB free after cleanup")
        XCTAssertEqual(text.body, "Only 93 GiB free after cleanup and offload. Disk guard keeps clearing every 30 minutes toward 100 GB.")
    }

    func testDiskAlertRepeatsDailyWhileShort() {
        let now = 2_000_000.0
        XCTAssertTrue(DiskAlert.due(lastSent: 0, now: now))
        XCTAssertFalse(DiskAlert.due(lastSent: now - 23 * 3600, now: now))
        XCTAssertTrue(DiskAlert.due(lastSent: now - 24 * 3600, now: now))
        // The Bool an older Fleet stored.
        XCTAssertTrue(DiskAlert.due(lastSent: 1, now: now))
    }

    func testCriticalDiskAlertFollowsTheLiveReadingEvenWithAStaleGuard() throws {
        func live(_ gb: Double) throws -> MacsReading.Mac {
            let json = #"{"key": "Server", "name": "Ember", "cores": 10, "load": [1, 1, 1], "status": "calm", "level": 0, "per_core": 0.1, "trend": "steady", "disk": {"free": \#(gb * 1e9), "total": 1e12}}"#
            return try JSONDecoder().decode(MacsReading.Mac.self, from: Data(json.utf8))
        }
        XCTAssertEqual(DiskAlert.criticalState(try live(22)), .fire)
        XCTAssertEqual(DiskAlert.criticalState(try live(35)), .hold)
        XCTAssertEqual(DiskAlert.criticalState(try live(45)), .clear)
        XCTAssertEqual(DiskAlert.criticalText(try live(22), name: "Ember")?.title, "Ember has 22 GB free")
        XCTAssertNil(DiskAlert.criticalText(try live(45), name: "Ember"))
        // No disk guard status at all, yet the badge is red.
        XCTAssertEqual(DiskAlert.badge(try live(35), now: 0), 2)
        XCTAssertNil(DiskAlert.badge(try live(150), now: 0))
    }

    func testDiskBadgeIsAmberUnderTheFloorAndRedUnderForty() throws {
        let now = 1_000_600.0
        XCTAssertEqual(DiskAlert.badge(try guarded(free: 93, problems: ["x"]), now: now), 1)
        XCTAssertEqual(DiskAlert.badge(try guarded(free: 30, problems: ["x"]), now: now), 2)
        XCTAssertNil(DiskAlert.badge(try guarded(free: 130, problems: []), now: now))
        var m = try guarded(free: 93, problems: ["x"]), calm = try guarded(free: 130, problems: [])
        m.here = true
        calm.here = true
        // Low disk shows in the Disk section; the item's tile keeps its tint and width.
        for here in [true, false] {
            m.here = here
            calm.here = here
            XCTAssertEqual(MacsItem.flag(m, now: now), 1)
            XCTAssertEqual(MacsItemController.tiles([m], now: now)[0].tint, 0)
            XCTAssertEqual(MacsItemController.tiles([m], now: now)[0].rect.maxX,
                           MacsItemController.tiles([calm], now: now)[0].rect.maxX, accuracy: 0.5)
        }
    }

    func testMacReadingDecodesWithoutTheNewFields() throws {
        let json = #"{"key": "Server", "name": "Ember", "cores": 10, "load": [1, 1, 1], "status": "idle", "level": 0, "per_core": 0.1, "trend": "steady"}"#
        let m = try JSONDecoder().decode(MacsReading.Mac.self, from: Data(json.utf8))
        XCTAssertNil(m.placements)
        XCTAssertEqual(MemoryAlert.state(m), .clear)
    }

    /// Codex's sessions that are in no start: on a Mac that couldn't say, on one that didn't answer, and those it named.
    @MainActor func testStartsSayWhichCodexSessionsTheyLeaveOut() throws {
        let hosts = ["Alpha", "Beta", "Gamma"].map { Host(key: $0, name: $0, ssh: "-") }
        let reading = { (host: String, codex: String) in
            try JSONDecoder().decode(SessionReading.self, from: Data(#"{"host":"\#(host)","at":[],"kind":[],"id":[],"kb":[]\#(codex)}"#.utf8))
        }
        let whole = try hosts.map { try reading($0.name, #","codex_unsorted":0"#) }
        XCTAssertEqual(SessionReading.missed(whole, hosts: hosts), CodexStarts())
        let part = SessionReading.missed([try reading("Alpha", #","codex_unsorted":2,"codex_error":"a first row that didn't read""#),
                                          try reading("Beta", #","codex_error":"ImportError: x""#)], hosts: hosts)
        XCTAssertEqual(part, CodexStarts(unread: ["Gamma", "Beta"], unsorted: 2, errors: ["Alpha": "a first row that didn't read", "Beta": "ImportError: x"]))
        for range in [TimeRange.d7, .d30, .d90, .d182] {
            let line = SessionsPanel.missed(minutes: range.minutes, live: nil, starts: part)
            XCTAssertEqual(line?.text, "Codex not read on Beta, Gamma · 2 Codex sessions not counted")
            XCTAssertEqual(line?.why, "Alpha: a first row that didn't read\nBeta: ImportError: x")
            XCTAssertNil(SessionsPanel.missed(minutes: range.minutes, live: nil, starts: CodexStarts()))
        }
        XCTAssertNil(SessionsPanel.missed(minutes: TimeRange.d1.minutes, live: nil, starts: part), "that chart draws the archive")
    }

    func testSessionsCountOnceAcrossMacsByHourAndDay() throws {
        // A Mac set up from another holds copies of its transcripts: a session counts once, for the larger copy.
        let hosts = [Host(key: "Laptop", name: "Nova", ssh: "-", hostnames: ["Nova"]),
                     Host(key: "Atlas", name: "Atlas", ssh: "atlas", hostnames: ["Atlas"])]
        let json = { (host: String, kb: Int) in
            Data(#"{"host":"\#(host)","at":[495000,495001],"kind":[0,1],"id":["aaa","\#(host)"],"kb":[\#(kb),1]}"#.utf8)
        }
        let readings = try [json("Nova", 5), json("Atlas", 9)].map { try JSONDecoder().decode(SessionReading.self, from: $0) }
        let merged = SessionReading.merge(readings, hosts: hosts)
        XCTAssertEqual(merged.count, 3)
        XCTAssertEqual(merged.first { $0.kind == .yours }?.mac, "Atlas")
        XCTAssertEqual(merged.first?.at, Date(timeIntervalSince1970: 495000 * 3600))

        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let now = cal.date(from: DateComponents(year: 2026, month: 11, day: 23, hour: 13))!
        let eleven = cal.date(from: DateComponents(year: 2026, month: 11, day: 23, hour: 11, minute: 5))!
        let starts = [SessionStart(at: eleven, kind: .yours), SessionStart(at: eleven, kind: .subagent),
                      SessionStart(at: eleven, kind: .cloud)] + Array(repeating: SessionStart(at: eleven, kind: .headless), count: 3)
        let h = SessionHours.from(starts, now: now, calendar: cal)
        XCTAssertEqual(h.days.count, 7)
        XCTAssertEqual(h.mine[6][11], 1)
        XCTAssertEqual(h.counts[.headless]?[6][11], 3)
        XCTAssertEqual(h.sum(SessionKind.shown(all: false))[6][11], 2)
        XCTAssertEqual(h.sum(SessionKind.shown(all: true))[6][11], 6)

        // By day: whole weeks from the first session's week (Sunday Nov 15) through this one; today is Monday.
        let d = SessionDays.from(starts + [SessionStart(at: cal.date(byAdding: .day, value: -8, to: eleven)!, kind: .yours, mac: "Atlas")],
                                 now: now, calendar: cal)
        XCTAssertEqual(d.first, cal.date(from: DateComponents(year: 2026, month: 11, day: 15)))
        XCTAssertEqual(d.weeks, 2)
        XCTAssertEqual(d.today, 8)
        XCTAssertEqual(d.counts[.yours]?[0], 1)
        XCTAssertEqual(d.counts[.yours]?[8], 1)
        XCTAssertEqual(d.counts[.headless]?[8], 3)
        XCTAssertEqual(d.counts[.subagent]?[8], 1)
        XCTAssertEqual(d.total(.yours, days: 30), 2)
        XCTAssertEqual(d.total(.yours, days: 7), 1)
        XCTAssertEqual(SessionDays.from([], now: now, calendar: cal).weeks, 26)
    }


    func testTodayCountsSinceMidnightAndProjectsTheLastDaysRate() {
        let cal = Calendar.current
        let now = cal.date(bySettingHour: 6, minute: 0, second: 0, of: Date())!
        // 24 hourly buckets of $10 ending now: six fall after midnight.
        var s = LiveSeries(start: now, sessions: [], subagents: [], headless: [], cloud: [], usd: [], hosts: [],
                           usdMinutes: [1440: 240], coveredHours: 24)
        s.usdBuckets = [1440: Array(repeating: 10, count: 24)]
        let t = s.today(now: now)!
        XCTAssertEqual(t.soFar, 60, accuracy: 0.001)
        XCTAssertEqual(t.projected, 60 + 10 * 18, accuracy: 0.001)
    }

    func testAccountSectionSummarySaysWhatAClosedSectionHolds() {
        let claude = [Sub(name: "a", kind: .claude, weekUsed: 100), Sub(name: "b", kind: .claude, weekUsed: 40),
                      Sub(name: "c", kind: .claude, weekUsed: 0, needsLogin: true)]
        XCTAssertEqual(QuotasView.summary(claude), "1 with room · C login")
        let other = [Sub(name: "codex", kind: .codex, weekUsed: 41.6), Sub(name: "devin", kind: .devin, weekUsed: 12)]
        XCTAssertEqual(QuotasView.summary(other), "Codex 58% · Devin 88%")
    }

    func testHeaderBarsCoverTheWholeSpanInAtMost24() {
        XCTAssertEqual(MiniBars.binned([1, 2, 3]), [1, 2, 3])
        let days = (1...30).map(Double.init)
        let bars = MiniBars.binned(days)
        XCTAssertLessThanOrEqual(bars.count, 24)
        XCTAssertEqual(bars.reduce(0, +), days.reduce(0, +))
        XCTAssertEqual(bars.last, 59)  // the newest two days, 29 and 30
    }

    func testSpendReadsAtMostEvery15Minutes() {
        // 2026-12-10: each install relaunched Fleet on three Macs, and each launch started two codexbar cost reads.
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(QuotasStore.spendDue(lastStart: nil, now: now))
        XCTAssertFalse(QuotasStore.spendDue(lastStart: now.addingTimeInterval(-14 * 60), now: now))
        XCTAssertTrue(QuotasStore.spendDue(lastStart: now.addingTimeInterval(-15 * 60), now: now))
        XCTAssertTrue(QuotasStore.spendDue(lastStart: now.addingTimeInterval(3600), now: now), "a clock set back doesn't stop reads")
    }

    func testRunwayTopFitsTheHighestLine() {
        XCTAssertEqual(InsightsSections.top(peak: 1050, full: 1900), 1134, accuracy: 0.01, "headroom over the peak, not every sub full")
        XCTAssertEqual(InsightsSections.top(peak: 1850, full: 1900), 1900, "never above every sub full")
        XCTAssertEqual(InsightsSections.top(peak: 0, full: 1400), 100, "an empty fleet keeps a visible scale")
    }
}
