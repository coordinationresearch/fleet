import Foundation
import Testing
@testable import FleetPhoneKit

/// What a stranger reads when something's missing or broken, and the web pages the app can open.
struct ReachTests {
    private func words(_ state: Reach) throws -> Reach.Words { try #require(state.words(mac: "Studio")) }

    @Test func eachStateSaysWhatHappenedThenWhatToDo() throws {
        #expect(Reach.fine.words(mac: "Studio") == nil)
        #expect(try words(.connecting).title == "Connecting to Studio")
        #expect(try words(.noLocalNetwork).title == "Fleet isn't allowed on your local network")
        #expect(try words(.elsewhere).title == "Can't reach Studio")
        #expect(try words(.elsewhere).detail == "Join its Wi-Fi, or set up Tailscale on both your Mac and this iPhone.")
        #expect(try words(.noAnswer).title == "Studio didn't answer")
        #expect(try words(.noAnswer).detail.hasPrefix("It may be asleep."))
        #expect(try words(.removed).title == "Studio no longer knows this iPhone")
        #expect(try words(.noCamera).title == "Fleet isn't allowed to use the camera")
        #expect(try words(.badCode).title == "That code didn't work")
        #expect(try words(.noParaDev).title == "Studio doesn't have ParaDev")
        #expect(try words(.noStageHook).title == "Fleet can't tell which sessions wait on you")
    }

    @Test func noTwoStatesReadAlike() {
        let all = Reach.allCases.compactMap { $0.words(mac: "Studio") }
        #expect(all.count == Reach.allCases.count - 1)
        #expect(Set(all.map(\.title)).count == all.count && Set(all.map(\.detail)).count == all.count)
        for words in all {
            #expect(!words.title.hasSuffix(".") && words.detail.hasSuffix("."), "\(words.title)")
        }
    }

    @Test func theButtonIsTheStepTheWordsName() throws {
        for state in [Reach.noLocalNetwork, .noCamera] {
            #expect(try words(state).action == .settings && words(state).detail.contains("in Settings"))
        }
        for state in [Reach.elsewhere, .noAnswer] { #expect(try words(state).action == .tryAgain) }
        for state in [Reach.noParaDev, .noStageHook] {
            #expect(try words(state).action == .guide && !words(state).isProblem)
        }
        // The first screen's own button scans.
        for state in [Reach.removed, .badCode] { #expect(try words(state).action == nil) }
    }

    @Test func aStateIsAboutPairingOrKeepsTheReadingsAndNeverBoth() {
        #expect(Reach.allCases.filter(\.isAboutPairing) == [.removed, .noCamera, .badCode])
        #expect(Reach.allCases.filter(\.keepsReading) == [.noLocalNetwork, .elsewhere, .noAnswer])
    }

    @Test func agesCountUp() {
        let at = Date(timeIntervalSince1970: 1_797_286_440)
        #expect(Reach.kept(at, now: at + 12 * 60) == "The readings here are 12 min old.")
        #expect(Reach.kept(at, now: at + 3 * 86400) == "The readings here are 3 d old.")
        #expect(Reach.answered(at, now: at + 12 * 60) == "Last answered 12 min ago")
        #expect(Reach.answered(at, now: at + 59) == "Last answered just now")
        #expect(Reach.answered(at, now: at + 60) == "Last answered 1 min ago")
        #expect(Reach.answered(nil, now: at) == "Hasn't answered yet")
    }

    @Test func theAppOpensTheseWebPagesAndNoOthers() {
        #expect(Address.allCases.compactMap(\.url?.absoluteString) == [
            "https://fleet.coordination.inc/privacy", "https://fleet.coordination.inc/install", "https://apps.apple.com/app/id6788926383",
        ])
    }
}
