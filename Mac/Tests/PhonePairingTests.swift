import AppKit
import CoreImage
import Network
import SwiftUI
import XCTest
@testable import Quotas

/// "Pair an iPhone" (Mac/Sources/PhonePairing.swift, PairView.swift), with a real listener and a phone over loopback. Nothing
/// here leaves this Mac, opens the Keychain or shows a window.
@MainActor
final class PhonePairingTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_796_941_500)

    private func pairing(_ store: MemoryStore = MemoryStore(), port: UInt16 = 0, offer: Double = 120, retry: Double = 0.3,
                         addresses: @escaping @Sendable () -> [String] = { ["atlas.local", "192.168.1.20"] }) -> PhonePairing {
        var limits = PhoneListener.Limits()
        limits.offer = offer
        limits.requestsASecond = 20
        let made = PhonePairing(store: store, port: port, limits: limits, allowed: true, delays: .init(retry: retry, network: 0.05),
                                addresses: addresses, takes: { _ in true })
        addTeardownBlock { await made.stop() }
        return made
    }

    private func code(_ p: PhonePairing, line: UInt = #line) async throws -> PhoneCode {
        try await until(line) { if case .making = p.step { false } else { true } }
        guard case .showing(let text, _) = p.step else {
            XCTFail("no code shows but \(p.step)", line: line)
            throw NoCode()
        }
        return try PhoneCode(text: text)
    }
    private struct NoCode: Error {}

    /// Opens the window unless it's open, scans its code and pairs, and waits for the window to say so.
    private func paired(_ p: PhonePairing, _ name: String = "Sam's iPhone") async throws -> (Phone, PairAnswer, PhoneCode) {
        if !p.open { p.opened() }
        let code = try await code(p), phone = Phone(code)
        let answer = await phone.pair(name)
        try await until { if case .paired(name, _) = p.step { true } else { false } }
        return (phone, try XCTUnwrap(answer), code)
    }

    private func failed(_ p: PhonePairing) -> PhoneTrouble? { if case .failed(let t) = p.step { t } else { nil } }

    // MARK: pairing and reading

    func testAPhonePairsAndReadsEveryPart() async throws {
        let p = pairing()
        func fill<T: Decodable>(_ type: T.Type) throws -> T { try Filled.make(type, text: "Atlas", now: now) }
        let usage = QuotasStore(), pipeline = PipelineStore(), macs = MacsStore(), battery = BatteryStore.remote()
        usage.apply(try fill(QuotasStore.State.self))
        pipeline.apply(try fill(PipelineStore.State.self))
        pipeline.apply(try fill(PipelineStore.HistoryState.self))
        pipeline.showWorkspaces(try fill([WaitingNow.MacWorkspaces].self), at: now)
        macs.apply(try fill(MacsStore.State.self))
        macs.apply(try fill(MacsStore.History.self))
        battery.apply(try fill(BatteryStore.State.self))
        p.feed(from: PhoneSender(usage: usage, pipeline: pipeline, macs: macs, battery: battery, reads: []) { [p] in await p.send($0) })

        let (pairing, answer, code) = try await paired(p)
        pairing.close()
        XCTAssertEqual(p.status.phones.map(\.name), ["Sam's iPhone"])
        XCTAssertFalse(p.status.offering, "the code is used up")

        let phone = Phone(code)
        let up = await phone.connect()
        XCTAssert(up)
        await phone.send(PhoneKnock(id: answer.id, key: answer.key).data)
        // The Mac makes its first readings once it listens, which takes a busy Mac longer than pairing does.
        let end = ContinuousClock.now + .seconds(30)
        while await phone.ask(.hello) == PhoneWire.none, .now < end { try await Task.sleep(for: .milliseconds(50)) }
        var got: [String: Data] = [:]
        for part in PhonePart.allCases {
            let data = await phone.ask(part)
            XCTAssertNotEqual(data, PhoneWire.none, part.rawValue)
            got[part.rawValue] = data
        }
        XCTAssertEqual(try Feed.decoder().decode(Feed.File<HelloPart>.self, from: try XCTUnwrap(got["hello"])).state.mac, "Atlas")
        XCTAssertNoThrow(try Feed.decoder().decode(Feed.File<WaitingPart>.self, from: try XCTUnwrap(got["waiting"])))
        let sent = got, feed = FleetFeed(fetch: { part, _ in FleetFetched(data: sent[part], same: false, fetchedAt: nil, error: nil) })
        for part in PhonePart.allCases where part != .hello && part != .waiting {
            await feed.read(part.rawValue)
            XCTAssertNotNil(feed.parts[part.rawValue]?.at, part.rawValue)
            XCTAssertNil(feed.parts[part.rawValue]?.failure, part.rawValue)
        }
        let again = await phone.ask(.macs, have: feed.parts["macs"]?.at)
        XCTAssertEqual(again, PhoneWire.same, "a copy it has isn't sent twice")
    }

    /// The picture a camera sees, border and plate included, read with macOS's own detector.
    func testTheDrawnCodeScans() throws {
        let made = try XCTUnwrap(PhoneCode(name: "Atlas", port: 41837, addresses: ["atlas.local", "192.168.1.20", "100.64.0.7"],
                                           pin: Data(repeating: 7, count: 32), key: .random()))
        for scheme in [ColorScheme.dark, .light] {
            let drawn = ImageRenderer(content: PairCodeView(text: try made.text).padding(30).background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, scheme))
            drawn.scale = 2
            let image = CIImage(cgImage: try XCTUnwrap(drawn.cgImage))
            let detector = try XCTUnwrap(CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]))
            let read = detector.features(in: image).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
            XCTAssertEqual(try read.map { try PhoneCode(text: $0) }, [made])
        }
    }

    // MARK: the window

    func testClosingTheWindowEndsTheCode() async throws {
        let p = pairing()
        p.opened()
        let code = try await code(p)
        XCTAssertTrue(p.status.listening && p.status.offering)
        p.closed()
        try await until { !p.status.listening }
        let phone = Phone(code), up = await phone.connect()
        XCTAssertFalse(up, "nothing listens with no iPhone paired")
        XCTAssertEqual(p.step, .making, "so the next open starts on a new code")
    }

    /// Closed before the code it asked for was even begun.
    func testClosingAtOnceLeavesNoCode() async throws {
        let p = pairing()
        p.opened()
        p.closed()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(p.status, .init(), "no code works and nothing listens")
        XCTAssertEqual(p.step, .making)
        p.newCode()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(p.status, .init(), "a closed window asks for no code")
    }

    /// Opened and closed many times in one go: only the last code works.
    func testOnlyTheLastCodeWorks() async throws {
        let p = pairing()
        for _ in 0..<5 {
            p.opened()
            p.closed()
        }
        p.opened()
        p.newCode()
        let code = try await code(p), answer = await Phone(code).pair("Sam's iPhone")
        XCTAssertNotNil(answer)
        try await until { if case .paired("Sam's iPhone", _) = p.step { true } else { false } }
    }

    /// It used the code in its last moment, and the code's time ran out before it sent its name.
    func testACodeThatRunsOutWhileAnIPhonePairs() async throws {
        let p = pairing(offer: 1)
        p.opened()
        let code = try await code(p), phone = Phone(code), up = await phone.connect()
        XCTAssert(up)
        await phone.send(PhoneKnock(id: .pairing, key: code.key).data)
        try await until { p.step == .connecting }
        try await Task.sleep(for: .seconds(1.2))
        XCTAssertEqual(p.step, .connecting, "not ended, since New code would cut it off")
        await phone.send(PhoneWire.frame(try PhoneWire.encode(PairRequest(name: "Sam's iPhone"))))
        try await until { if case .paired("Sam's iPhone", _) = p.step { true } else { false } }
    }

    /// Opened again at once, while the readings the new code waits for are still being made.
    func testOpeningAgainEndsTheOldCode() async throws {
        let p = pairing(), gate = Gate()
        p.feed(from: PhoneSender(usage: QuotasStore(), pipeline: PipelineStore(), macs: MacsStore(), battery: nil, reads: []) { _ in await gate.pass() })
        p.opened()
        let old = try await code(p)
        await gate.hold()
        p.closed()
        p.opened()
        try await until { await gate.waits }
        let answer = await Phone(old).pair("Sam's iPhone")
        XCTAssertNil(answer, "the window closed on this code")
        await gate.open()
        let new = try await code(p)
        XCTAssertNotEqual(new.key, old.key)
        XCTAssertEqual(p.status.phones, [])
    }

    /// The Keychain was locked at launch, so the iPhones in it come with the first code.
    func testAnIPhoneFromTheKeychainDidntJustPair() async throws {
        let store = MemoryStore(), before = pairing(store)
        _ = try await paired(before)
        await before.stop()
        store.fails = true
        let p = pairing(store)
        await p.listen()
        XCTAssertEqual(p.status.phones, [])
        store.fails = false
        p.opened()
        let shown = try await code(p)
        XCTAssertEqual(p.status.phones.map(\.name), ["Sam's iPhone"])
        try await Task.sleep(for: .milliseconds(300))
        guard case .showing = p.step else { return XCTFail("the code went away: \(p.step)") }
        let answer = await Phone(shown).pair("Spare iPhone")
        XCTAssertNotNil(answer)
        try await until { if case .paired("Spare iPhone", _) = p.step { true } else { false } }
    }

    func testTheCodeEnds() async throws {
        let p = pairing(offer: 0.4)
        p.opened()
        _ = try await code(p)
        try await until { p.step == .ended }
        p.newCode()
        _ = try await code(p)
    }

    func testAPhoneThatGoesAwayHalfway() async throws {
        let p = pairing()
        p.opened()
        let code = try await code(p), phone = Phone(code)
        _ = await phone.connect()
        await phone.send(PhoneKnock(id: .pairing, key: code.key).data)
        try await until { p.step == .connecting }
        phone.close()
        try await until { p.step == .unfinished }
        XCTAssertTrue(p.status.phones.isEmpty)
    }

    func testRemove() async throws {
        let p = pairing(), (phone, _, _) = try await paired(p)
        phone.close()
        await p.remove(try XCTUnwrap(p.status.phones.first))
        try await until { p.status.phones.isEmpty }
        XCTAssertNil(p.standing)
        XCTAssertEqual(p.step, .removed, "it no longer says the iPhone is paired")
    }

    func testRemovingAnotherIPhoneLeavesTheNewOne() async throws {
        let p = pairing(), (first, _, _) = try await paired(p)
        first.close()
        p.newCode()
        let (second, _, _) = try await paired(p, "Kitchen iPhone")
        second.close()
        await p.remove(try XCTUnwrap(p.status.phones.first { $0.name == "Sam's iPhone" }))
        try await until { p.status.phones.count == 1 }
        guard case .paired("Kitchen iPhone", _) = p.step else { return XCTFail("\(p.step)") }
    }

    /// What only an open popover reads otherwise (PhoneSender.reads).
    func testHistoriesAreReadOnlyWhileAnIPhoneIsPaired() async throws {
        var ran = 0
        let p = pairing(), pipeline = PipelineStore(), macs = MacsStore()
        p.feed(from: PhoneSender(usage: QuotasStore(), pipeline: pipeline, macs: macs, battery: nil,
                                 reads: [.init(every: 0.05, first: 0.05) { ran += 1 }]) { _ in })
        p.opened()
        _ = try await code(p)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(ran, 0, "an open window isn't an iPhone")

        let (phone, _, _) = try await paired(p)
        phone.close()
        try await until { ran > 2 }
        p.closed()
        let then = ran
        try await until { ran > then + 2 }

        await p.remove(try XCTUnwrap(p.status.phones.first))
        try await until { p.status.phones.isEmpty }
        let last = ran
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(ran, last, "the last iPhone is gone")

        let real = PhoneSender.reads(pipeline: pipeline, macs: macs, battery: BatteryStore.remote())
        XCTAssertEqual(real.map(\.every), [300, 600, 1800])
        XCTAssertEqual(PhoneSender.reads(pipeline: pipeline, macs: macs, battery: nil).count, 2, "no battery")
    }

    // MARK: what goes wrong

    func testARemovalThatIsntSaved() async throws {
        let store = MemoryStore(), p = pairing(store), (phone, _, _) = try await paired(p)
        phone.close()
        store.fails = true
        await p.remove(try XCTUnwrap(p.status.phones.first))
        try await until { p.standing == PhoneTrouble(kept: "Sam's iPhone") }
        XCTAssertTrue(p.status.phones.isEmpty, "cut off all the same")
        await p.listen()
        XCTAssertNotNil(p.standing, "Try again, which failed again")
        store.fails = false
        await p.listen()
        try await until { p.standing == nil }
        XCTAssertNil(store.saved)
    }

    /// Two things the Keychain didn't save, and each is said.
    func testAPairingThatIsntSavedAfterARemovalThatWasnt() async throws {
        let store = MemoryStore(), p = pairing(store), (phone, _, _) = try await paired(p)
        phone.close()
        store.fails = true
        await p.remove(try XCTUnwrap(p.status.phones.first))
        try await until { p.step == .removed }
        p.newCode()
        let code = try await code(p), answer = await Phone(code).pair("Kitchen iPhone")
        XCTAssertNil(answer)
        try await until { self.failed(p) != nil }
        XCTAssertEqual(failed(p), PhoneTrouble(PhoneListener.Problem.notSaved))
        XCTAssertEqual(p.standing, PhoneTrouble(kept: "Sam's iPhone"))
    }

    func testAPairingThatIsntSaved() async throws {
        let store = MemoryStore(), p = pairing(store)
        p.opened()
        let code = try await code(p), phone = Phone(code)
        store.fails = true
        let answer = await phone.pair("Sam's iPhone")
        XCTAssertNil(answer)
        try await until { self.failed(p) != nil }
        XCTAssertEqual(failed(p), PhoneTrouble(PhoneListener.Problem.notSaved))
        XCTAssertNil(p.standing, "said once")
    }

    func testAKeychainThatCantBeRead() async throws {
        let store = MemoryStore(), p = pairing(store)
        store.fails = true
        p.opened()
        try await until { self.failed(p) != nil }
        XCTAssertEqual(failed(p)?.title, "Fleet couldn't read its paired iPhones")
        store.fails = false
        p.newCode()
        _ = try await code(p)
    }

    func testNoAddress() async throws {
        let at = Addresses([]), p = pairing(addresses: { at.now })
        p.opened()
        try await until { self.failed(p) != nil }
        XCTAssertEqual(failed(p), PhoneTrouble(PhoneListener.Problem.noAddress))
        // It joins a network, and the code comes by itself.
        at.now = ["192.168.1.20"]
        p.changedNetwork()
        let first = try await code(p, failing: false)
        XCTAssertEqual(first.addresses, ["192.168.1.20"])
        // Another network, so the code on screen would lead nowhere.
        at.now = ["192.168.7.31"]
        p.changedNetwork()
        try await until { if case .showing(let text, _) = p.step { (try? PhoneCode(text: text))?.addresses == ["192.168.7.31"] } else { false } }
    }

    private func code(_ p: PhonePairing, failing: Bool) async throws -> PhoneCode {
        try await until { if case .showing = p.step { true } else { false } }
        return try await code(p)
    }

    /// An updated Fleet can start before the old one lets go of the port.
    func testAPortThatIsTakenIsTriedOnceMore() async throws {
        let store = MemoryStore(), first = pairing(store), (phone, _, _) = try await paired(first)
        phone.close()
        await first.stop()

        let other = try NWListener(using: .tcp, on: .any)
        other.newConnectionHandler = { $0.cancel() }
        other.start(queue: .main)
        try await until { (other.port?.rawValue ?? 0) != 0 }
        let port = try XCTUnwrap(other.port?.rawValue)

        let p = pairing(store, port: port, retry: 0.5)
        await p.listen()
        try await until { p.status.problem == .portTaken }
        XCTAssertEqual(p.standing, PhoneTrouble(PhoneListener.Problem.portTaken))
        let launch = Task { await p.listen(again: true) }
        try await Task.sleep(for: .milliseconds(150))
        other.cancel()
        await launch.value
        try await until { p.status.listening }
        XCTAssertNil(p.status.problem)
    }

    func testEveryProblemSaysWhatToDo() {
        let all: [any Error] = [PhoneListener.Problem.notAllowed, PhoneListener.Problem.portTaken, PhoneListener.Problem.network(PhoneListener.words(.posix(.ENETDOWN))),
                                PhoneListener.Problem.noAddress, PhoneListener.Problem.notSaved, PhoneListener.Problem.stopped, MemoryStore.Refused()]
        let said = all.map { PhoneTrouble($0) } + [PhoneTrouble(kept: "Sam's iPhone")]
        XCTAssertEqual(Set(said.map(\.title)).count, said.count)
        XCTAssertTrue(said.allSatisfy { !$0.fix.isEmpty })
        XCTAssertEqual(said.compactMap(\.detail), ["Network is down"])
    }

    /// As tall as its page, and with more iPhones than fit, as tall as the screen allows.
    func testTheWindowIsNeverTallerThanTheScreen() async throws {
        for count in [0, 2, 40] {
            let phones = (0..<count).map { PairedPhone(id: .random(), name: "iPhone \($0)", paired: now, parts: [], check: Data()) }
            let p = PhonePairing(store: MemoryStore(), allowed: false)
            p.draw(.ended, .init(phones: phones))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.contentViewController = NSHostingController(rootView: PairPhonePage(pairing: p))
            window.orderBack(nil)
            defer { window.close() }
            let whole = NSHostingController(rootView: PairPhonePage(pairing: p, scrolls: false)).sizeThatFits(in: CGSize(width: 380, height: 10_000)).height
            let fits = min(whole, Platform.popoverMaxHeight)
            var height: CGFloat = 0
            for _ in 0..<100 {
                height = window.contentLayoutRect.height
                if abs(height - fits) < 1 { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(height, fits, accuracy: 1, "\(count) iPhones, a page of \(whole)")
            XCTAssertEqual(whole > Platform.popoverMaxHeight, count == 40, "\(whole)")
        }
    }

    func testTheCountdown() {
        XCTAssertEqual(PairPhonePage.left(until: now.addingTimeInterval(120), now: now), "2:00")
        XCTAssertEqual(PairPhonePage.left(until: now.addingTimeInterval(64.2), now: now), "1:05")
        XCTAssertEqual(PairPhonePage.left(until: now, now: now.addingTimeInterval(3)), "0:00")
    }
}

private final class Addresses: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String]
    init(_ list: [String]) { self.list = list }
    var now: [String] { get { lock.withLock { list } } set { lock.withLock { list = newValue } } }
}

/// Holds the readings back while a test looks.
private actor Gate {
    private var held = false
    private(set) var waits = false
    func hold() { held = true }
    func open() { held = false }
    func pass() async {
        while held {
            waits = true
            try? await Task.sleep(for: .milliseconds(10))
        }
        waits = false
    }
}
