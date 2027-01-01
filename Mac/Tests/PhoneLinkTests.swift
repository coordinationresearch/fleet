import CryptoKit
import Network
import Security
import XCTest
@testable import Quotas

/// The connection between an iPhone and this Mac (Mac/Sources/PhoneLink). The connection tests run a real listener and
/// real TLS clients over loopback, on a free port. Nothing here leaves this Mac or opens the Keychain.
final class PhoneLinkTests: XCTestCase {
    // MARK: messages

    func testARequestIsOnePartAndNothingElse() throws {
        XCTAssertEqual(String(decoding: try PhoneWire.encode(PhoneRequest(.macsHistory)), as: UTF8.self), #"{"have":null,"part":"macs-history","v":1}"#)
        func read(_ s: String) -> PhoneRequest? { try? PhoneWire.decode(PhoneRequest.self, from: Data(s.utf8)) }
        XCTAssertEqual(read(#"{"v":1,"part":"macs","have":12.5}"#), PhoneRequest(.macs, have: 12.5))
        XCTAssertEqual(read(#"{"v":1,"part":"macs"}"#), PhoneRequest(.macs))
        for bad in [#"{"v":1,"part":"shell"}"#, #"{"v":2,"part":"macs"}"#, #"{"part":"macs"}"#, #"{"v":1}"#, #"{"v":1,"part":"macs","run":"ls"}"#,
                    #"{"v":1,"part":["macs"]}"#, #"{"v":1,"part":"macs","have":"12"}"#, #"["macs"]"#, "macs", "", "{"] {
            XCTAssertNil(read(bad), bad)
        }
        XCTAssertNil(read(#"{"v":1,"part":"macs"}"# + String(repeating: " ", count: 512)), "over 512 bytes")
    }

    func testAFramesLengthIsCheckedFirst() {
        XCTAssertEqual(PhoneWire.frame(Data([7, 8])), Data([0, 0, 0, 2, 7, 8]))
        XCTAssertEqual(PhoneWire.length(Data([0, 0, 2, 0]), limit: 512), 512)
        for bad in [[0, 0, 2, 1], [0, 0, 0, 0], [255, 255, 255, 255], [0, 0, 1]] as [[UInt8]] { XCTAssertNil(PhoneWire.length(Data(bad), limit: 512)) }
        XCTAssertEqual(PhoneWire.length(PhoneWire.frame(Data(count: 70000)).prefix(4), limit: PhoneWire.answerLimit), 70000)
    }

    /// Random bytes, and real messages with a few bytes changed, never crash a decoder or get past its rules.
    func testRandomBytes() throws {
        var random = SystemRandomNumberGenerator()
        let real = [try PhoneWire.encode(PhoneRequest(.quotas, have: 1)), try PhoneWire.encode(PairRequest(name: "Sam's iPhone")),
                    try PhoneWire.encode(PairAnswer(id: .random(), key: .random())), Data(try code().text.utf8), PhoneKnock(id: .random(), key: .random()).data]
        for round in 0..<20_000 {
            var bytes: Data
            if round % 2 == 0 {
                bytes = Data((0..<Int.random(in: 0...600)).map { _ in UInt8.random(in: 0...255, using: &random) })
            } else {
                bytes = real.randomElement()!
                for _ in 0..<Int.random(in: 1...3) { bytes[Int.random(in: 0..<bytes.count)] = UInt8.random(in: 0...255, using: &random) }
                if round % 5 == 0 { bytes = bytes.prefix(Int.random(in: 0...bytes.count)) }
            }
            _ = try? PhoneWire.decode(PhoneRequest.self, from: bytes)
            if let r = try? PhoneWire.decode(PairRequest.self, from: bytes) { XCTAssert((1...40).contains(r.name.count)) }
            if let a = try? PhoneWire.decode(PairAnswer.self, from: bytes) { XCTAssertEqual(a.key.data.count, 32) }
            if let c = try? PhoneCode(text: String(decoding: bytes, as: UTF8.self)) {
                XCTAssert(c.addresses.allSatisfy(PhoneCode.reachable) && !c.addresses.isEmpty && c.port >= 1024 && c.pin.count == 32)
            }
            if let k = PhoneKnock(bytes) { XCTAssert(bytes.count == 49 && bytes.first == 1 && k.data == bytes) }
            if bytes.count >= 4, let n = PhoneWire.length(bytes.prefix(4), limit: 512) { XCTAssert((1...512).contains(n)) }
        }
    }

    func testANameIsOneShortVisibleLine() {
        XCTAssertEqual(PhoneWire.name("Sam's iPhone", or: "iPhone"), "Sam's iPhone")
        XCTAssertEqual(PhoneWire.name(" a\nb\u{202e}c\u{0}\u{200b} ", or: "iPhone"), "abc")
        XCTAssertEqual(PhoneWire.name("\n\u{2028}", or: "iPhone"), "iPhone")
        XCTAssertEqual(PhoneWire.name(String(repeating: "x", count: 400), or: "iPhone").count, 40)
        let tall = "e" + String(repeating: "\u{301}", count: 2000)
        XCTAssertEqual(PhoneWire.name("Sam" + tall, or: "iPhone"), "Sam", "one character of 4,001 bytes")
        XCTAssertEqual(PhoneWire.name(tall, or: "iPhone"), "iPhone")
        XCTAssertLessThanOrEqual(PhoneWire.name(String(repeating: "👩‍👩‍👧‍👦", count: 40), or: "iPhone").utf8.count, 160)
        for blank in ["\u{34f}", "\u{301}", "\u{3164}"] { XCTAssertEqual(PhoneWire.name(blank, or: "iPhone"), "iPhone", "shows as nothing") }
        for kept in ["é", "e\u{301}", "❤️", "携帯"] { XCTAssertEqual(PhoneWire.name(kept, or: "iPhone"), kept) }
    }

    func testAKeyNeverPrints() {
        let key = PhoneKey.random()
        for text in ["\(key)", String(reflecting: key), "\(PairAnswer(id: .random(), key: key))"] {
            XCTAssertFalse(text.contains(key.data.base64EncodedString()) || text.contains("32 bytes"), text)    // the id beside it has 16
        }
        var dumped = ""
        dump(PhoneKnock(id: .random(), key: key), to: &dumped)
        XCTAssertFalse(dumped.contains("32 bytes"), dumped)
    }

    // MARK: the code

    private func code(_ addresses: [String] = ["studio.local", "192.168.1.20", "100.64.0.7"]) throws -> PhoneCode {
        try XCTUnwrap(PhoneCode(name: "Studio", port: 41837, addresses: addresses, pin: Data(repeating: 1, count: 32), key: .random()))
    }

    func testTheCodeReadsBack() throws {
        let made = try code()
        XCTAssertEqual(try PhoneCode(text: made.text), made)
        XCTAssertLessThan(try made.text.utf8.count, 400)
        XCTAssertNil(PhoneCode(name: "Studio", port: 41837, addresses: ["203.0.113.9"], pin: Data(count: 32), key: .random()), "nowhere near to reach it")
        let worst = try XCTUnwrap(PhoneCode(name: String(repeating: "\"é\u{301}\u{301}", count: 20), port: 65535,
            addresses: [String(repeating: "a", count: 63) + ".local"] + (1...7).map { "fd00:1111:2222:3333:4444:5555:6666:777\($0)" }, pin: Data(repeating: 255, count: 32), key: .random()))
        XCTAssertEqual(worst.addresses.count, 8)
        XCTAssertEqual(try PhoneCode(text: worst.text), worst, "the longest code still fits")
    }

    func testTheCodesDecoderIsStrict() throws {
        let good = try code().text
        func refuses(_ old: String, _ new: String, line: UInt = #line) {
            XCTAssert(good.contains(old), line: line)
            XCTAssertThrowsError(try PhoneCode(text: good.replacingOccurrences(of: old, with: new)), new, line: line)
        }
        refuses(#""fleet":1"#, #""fleet":2"#)
        refuses(#""fleet":1"#, #""fleet":1,"url":"x""#)
        refuses("192.168.1.20", "203.0.113.9")
        refuses("192.168.1.20", "127.0.0.1")
        refuses("192.168.1.20", "192.168.276")
        refuses("192.168.1.20", "::ffff:192.168.1.20")
        refuses("studio.local", "studio.example.com")
        refuses("studio.local", "a/b.local")
        refuses("41837", "80")
        refuses("41837", "70000")
        refuses(#""pin":"AQ"#, #""pin":""#)
        refuses(#""key":""#, #""key":"AAAA"#)
        refuses(#""studio.local""#, Array(repeating: #""studio.local""#, count: 7).joined(separator: ","))
        XCTAssertThrowsError(try PhoneCode(text: "https://example.com/?" + good))
        XCTAssertThrowsError(try PhoneCode(text: good + String(repeating: " ", count: 1024)))
    }

    func testWhichAddressesAreNear() {
        func near(_ s: String) -> Bool { PhoneNet.near(.hostPort(host: NWEndpoint.Host(s), port: 1)) }
        for s in ["10.0.0.1", "172.16.0.1", "172.31.255.254", "192.168.0.1", "169.254.3.4", "100.64.0.1", "::ffff:192.168.0.1", "fe80::1", "fd00::1"] {
            XCTAssert(near(s), s)
        }
        for s in ["127.0.0.1", "::1", "8.8.8.8", "172.32.0.1", "172.15.0.1", "192.169.0.1", "100.63.0.1", "100.128.0.1", "0.0.0.0", "::", "::ffff:8.8.8.8",
                  "2001:db8::1", "fec0::1", "ff02::1", "studio.local"] {
            XCTAssertFalse(near(s), s)
        }
    }

    func testTheAddressesOffered() {
        let found: [PhoneAddresses.Interface] = [.init(address: "127.0.0.1", tunnel: true), .init(address: "169.254.9.9", tunnel: false),
            .init(address: "192.168.1.20", tunnel: false), .init(address: "10.8.0.2", tunnel: true), .init(address: "100.64.0.7", tunnel: true),
            .init(address: "203.0.113.9", tunnel: false), .init(address: "192.168.1.20", tunnel: false)]
        XCTAssertEqual(PhoneAddresses.pick(localName: "Studio", interfaces: found), ["studio.local", "192.168.1.20", "100.64.0.7", "169.254.9.9"])
        XCTAssertEqual(PhoneAddresses.pick(localName: nil, interfaces: []), [])
        XCTAssert(PhoneAddresses.here().allSatisfy(PhoneCode.reachable))
    }

    // MARK: who is known

    private func knock(_ a: PairAnswer) -> PhoneKnock { PhoneKnock(id: a.id, key: a.key) }

    func testAOneTimeKeyWorksOnceAndForTwoMinutes() throws {
        var book = try PhoneBook(store: MemoryStore())
        let start = ContinuousClock.now
        let first = PhoneKnock(id: .pairing, key: book.open(for: .seconds(120), now: start))
        XCTAssertNil(book.admit(PhoneKnock(id: .pairing, key: .random()), now: start), "a wrong key")
        XCTAssertEqual(book.admit(first, now: start + .seconds(119)), .pairing, "and a wrong try before it doesn't use it up")
        XCTAssertNil(book.admit(first, now: start + .seconds(119)), "used")
        let late = PhoneKnock(id: .pairing, key: book.open(for: .seconds(120), now: start))
        XCTAssertNil(book.admit(late, now: start + .seconds(120)), "expired")
        XCTAssertNil(book.admit(late, now: start), "and gone")
        let old = PhoneKnock(id: .pairing, key: book.open(for: .seconds(120)))
        _ = book.open(for: .seconds(120))
        XCTAssertNil(book.admit(old), "a new code ends the one before")
    }

    func testAPhoneIsKnownByItsOwnKeyOnly() throws {
        let store = MemoryStore()
        var book = try PhoneBook(store: store)
        let a = try book.pair(name: "A"), b = try book.pair(name: "B")
        XCTAssertEqual(book.admit(knock(a)), .phone(a.id))
        XCTAssertNil(book.admit(PhoneKnock(id: a.id, key: b.key)), "another phone's key")
        XCTAssertNil(book.admit(PhoneKnock(id: .random(), key: a.key)), "an unknown id")
        XCTAssertNil(book.admit(PhoneKnock(id: .pairing, key: a.key)), "no code is showing")
        let saved = try PhoneWire.encode(try XCTUnwrap(store.saved))
        for key in [a.key, b.key] { XCTAssertNil(saved.range(of: Data(key.data.base64EncodedString().utf8)), "the Mac never keeps a phone's key") }

        var later = try PhoneBook(store: store)
        XCTAssertEqual(later.phones.map(\.name), ["A", "B"])
        try later.remove(a.id)
        XCTAssertNil(later.admit(knock(a)))
        XCTAssertEqual(later.admit(knock(b)), .phone(b.id))
        try later.remove(b.id)
        XCTAssertNil(store.saved, "nothing stays saved with no phone left")
    }

    func testAStoreThatFails() throws {
        let store = MemoryStore()
        var book = try PhoneBook(store: store)
        let a = try book.pair(name: "A")
        store.fails = true
        XCTAssertThrowsError(try book.pair(name: "B"))
        XCTAssertEqual(book.phones.map(\.name), ["A"])
        XCTAssertThrowsError(try book.remove(a.id))
        XCTAssertNil(book.admit(knock(a)), "out at once, though the save failed")
        XCTAssertThrowsError(try PhoneBook(store: store), "a vault that can't be read isn't an empty one")
        XCTAssertThrowsError(try book.saveAgain())
        XCTAssertEqual(book.unsaved, "A")
        store.fails = false
        XCTAssertEqual(store.saved?.phones.map(\.name), ["A"], "still saved, so it would be back after a restart")
        try book.saveAgain()
        XCTAssertNil(book.unsaved)
        XCTAssertNil(store.saved)
    }

    func testAPartAddedLaterIsntGiven() throws {
        let raw = #"{"id":"AAAAAAAAAAAAAAAAAAAAAQ==","name":"A","paired":0,"parts":["macs","from-a-newer-fleet"],"check":""}"#
        let phone = try JSONDecoder().decode(PairedPhone.self, from: Data(raw.utf8))
        XCTAssertEqual(phone.parts, [.macs])
        XCTAssertEqual(try JSONDecoder().decode(PairedPhone.self, from: JSONEncoder().encode(phone)), phone)
        let again = String(decoding: try JSONEncoder().encode(phone), as: UTF8.self)
        XCTAssert(again.contains("from-a-newer-fleet"), "saved again as it was, for when this Mac is back on the newer Fleet")
    }

    /// A copy of the vault in another keychain, such as a restored one, is never read, changed or deleted. This opens no item.
    func testTheVaultIsInOneKeychain() throws {
        let item = try PhoneKeychain().item()
        let searched = try XCTUnwrap(item[kSecMatchSearchList] as? [SecKeychain])
        XCTAssertEqual(searched.count, 1)
        XCTAssert(CFEqual(searched[0], try XCTUnwrap(item[kSecUseKeychain]) as CFTypeRef))
    }

    func testTheReadingsTaken() {
        var readings = PhoneReadings()
        XCTAssert(readings.set(.macs, at: 7, bytes: Self.macs))
        XCTAssertFalse(readings.set(.macs, at: 8, bytes: Data()))
        XCTAssertFalse(readings.set(.macs, at: 8, bytes: Data(count: PhoneWire.answerLimit + 1)))
        XCTAssertEqual(readings.parts[.macs]?.bytes, Self.macs)
    }

    func testTheCertificateHoldsTheMacsKey() throws {
        let key = P256.Signing.PrivateKey()
        let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, try PhoneIdentity.certificate(for: key) as CFData))
        XCTAssertEqual(SecCertificateCopySubjectSummary(certificate) as String?, "Fleet")
        let read = try XCTUnwrap(SecKeyCopyExternalRepresentation(try XCTUnwrap(SecCertificateCopyKey(certificate)), nil)) as Data
        XCTAssertEqual(read, key.publicKey.x963Representation)
        XCTAssertEqual(try PhoneIdentity(key: key.rawRepresentation).pin, PhoneTLS.pin(publicKey: read), "the pin is the key's, so it lasts over restarts")
    }

    // MARK: over a real connection

    private static let macs = Data(#"{"v":1,"at":7,"source":"Studio","problem":null,"state":{}}"#.utf8)

    private func listener(_ store: MemoryStore = MemoryStore(), port: UInt16 = 0, limits: PhoneListener.Limits = .init(),
                          takes: @escaping @Sendable (NWEndpoint) -> Bool = { _ in true }) -> PhoneListener {
        var readings = PhoneReadings()
        readings.set(.macs, at: 7, bytes: Self.macs)
        let l = PhoneListener(readings: readings, store: store, port: port, limits: limits, allowed: true, takes: takes)
        addTeardownBlock { await l.stop() }
        return l
    }

    private func offer(_ l: PhoneListener) async throws -> PhoneCode { try await l.offer(name: "Studio", addresses: ["192.168.1.20"]) }

    /// Pairs a phone and opens a connection for it.
    private func paired(_ l: PhoneListener, name: String = "Sam's iPhone") async throws -> (code: PhoneCode, answer: PairAnswer, phone: Phone) {
        let code = try await offer(l)
        let answer = try await XCTUnwrapAsync(await Phone(code).pair(name))
        return (code, answer, try await connected(code, answer))
    }

    /// Starts a listener on the port another one here just left, which macOS frees about 10 ms after `stop` returns. A Fleet that
    /// quit has already freed it: 8 of 8 new processes got the port at once.
    private func started(_ l: PhoneListener) async throws {
        for _ in 0..<50 {
            do { return try await l.start() } catch PhoneListener.Problem.portTaken { try await Task.sleep(for: .milliseconds(20)) }
        }
        try await l.start()
    }

    private func connected(_ code: PhoneCode, _ answer: PairAnswer) async throws -> Phone {
        let phone = Phone(code)
        let up = await phone.connect()
        XCTAssert(up, phone.why.why)
        await phone.send(knock(answer).data)
        return phone
    }

    private func XCTUnwrapAsync<T>(_ value: T?, line: UInt = #line) async throws -> T { try XCTUnwrap(value, line: line) }

    func testAPairedPhoneReadsAPart() async throws {
        let l = listener()
        let (_, answer, phone) = try await paired(l)
        let first = await phone.ask(.macs), again = await phone.ask(.macs, have: 7), older = await phone.ask(.macs, have: 6), none = await phone.ask(.quotas)
        XCTAssertEqual(first, Self.macs)
        XCTAssertEqual(again, PhoneWire.same)
        XCTAssertEqual(older, Self.macs)
        XCTAssertEqual(none, PhoneWire.none)
        let status = await l.status
        XCTAssertEqual(status.phones.map(\.name), ["Sam's iPhone"])
        XCTAssertEqual(status.phones.map(\.id), [answer.id])
        XCTAssertFalse(status.offering)
    }

    func testTheLargestAnswerArrivesWhole() async throws {
        let l = listener()
        var readings = PhoneReadings()
        let big = Data((0..<PhoneWire.answerLimit).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        XCTAssert(readings.set(.daily, at: 1, bytes: big))
        XCTAssertFalse(readings.set(.daily, at: 2, bytes: big + [0]))
        await l.update(readings)
        let (_, _, phone) = try await paired(l)
        let got = await phone.ask(.daily)
        XCTAssertEqual(got, big)
    }

    func testARemovedPhoneIsCutOffAndTheOtherIsnt() async throws {
        let l = listener()
        let (code, gone, a) = try await paired(l, name: "A")
        let (_, _, b) = try await paired(l, name: "B")
        let before = await a.ask(.macs)
        XCTAssertEqual(before, Self.macs)
        try await l.remove(gone.id)
        let cut = await a.closes(within: 1)
        XCTAssert(cut, "its open connection closes at once")
        let still = await b.ask(.macs)
        XCTAssertEqual(still, Self.macs)
        let back = try await connected(code, gone)
        let refusal = await back.frame()
        XCTAssertEqual(refusal, PhoneWire.refused)
    }

    func testAWrongKeyAndAnUnknownIdLookTheSame() async throws {
        let l = listener()
        let (code, answer, _) = try await paired(l)
        for knock in [PhoneKnock(id: answer.id, key: .random()), PhoneKnock(id: .random(), key: answer.key), PhoneKnock(id: .pairing, key: code.key)] {
            let phone = Phone(code)
            _ = await phone.connect()
            await phone.send(knock.data)
            let said = await phone.frame(), shut = await phone.closes(within: 1)
            XCTAssertEqual(said, PhoneWire.refused)
            XCTAssert(shut)
        }
    }

    func testAnExpiredCodeFailsAndNothingListensAfter() async throws {
        var limits = PhoneListener.Limits()
        limits.offer = 0.3
        let l = listener(limits: limits)
        let code = try await offer(l)
        try await Task.sleep(for: .seconds(0.8))
        let status = await l.status
        XCTAssertEqual(status, .init(offer: .init(ask: 1, state: .expired)))
        let up = await Phone(code).connect()
        XCTAssertFalse(up)
    }

    func testTwoPhonesRacingForOneCode() async throws {
        let l = listener()
        for round in 1...10 {
            let code = try await offer(l)
            let phones = [Phone(code), Phone(code), Phone(code)]
            for p in phones { let up = await p.connect(); XCTAssert(up) }
            let won = await withTaskGroup(of: PairAnswer?.self) { group in
                for p in phones { group.addTask { await p.pair("racer", connected: true) } }
                return await group.reduce(into: [PairAnswer]()) { if let a = $1 { $0.append(a) } }
            }
            XCTAssertEqual(won.count, 1)
            let known = await l.status.phones.count
            XCTAssertEqual(known, round)
        }
    }

    func testABadMessageClosesOnlyItsOwnConnection() async throws {
        var limits = PhoneListener.Limits()
        limits.request = 0.4
        let l = listener(limits: limits)
        let (code, answer, good) = try await paired(l)
        let bad: [(String, Data)] = [
            ("oversized", Data([0, 0, 2, 1]) + Data(count: 513)), ("huge", Data([255, 255, 255, 255])), ("empty", Data(count: 4)),
            ("truncated", Data([0, 0, 0, 40]) + Data("{".utf8)), ("slow", Data([0, 0, 0, 40])), ("not JSON", PhoneWire.frame(Data([0xff, 0xfe]))),
            ("unknown part", PhoneWire.frame(Data(#"{"v":1,"part":"shell"}"#.utf8))), ("version", PhoneWire.frame(Data(#"{"v":2,"part":"macs"}"#.utf8))),
            ("a name, not a request", PhoneWire.frame(try PhoneWire.encode(PairRequest(name: "x")))),
        ]
        for (what, bytes) in bad {
            let phone = try await connected(code, answer)
            let fine = await phone.ask(.macs)
            XCTAssertEqual(fine, Self.macs, what)
            await phone.send(bytes)
            let shut = await phone.closes(within: 2)
            XCTAssert(shut, what)
            let other = await good.ask(.macs)
            XCTAssertEqual(other, Self.macs, "after \(what)")
        }
    }

    func testABadKnockGetsNoAnswer() async throws {
        let l = listener()
        let code = try await offer(l)
        let phone = Phone(code)
        _ = await phone.connect()
        await phone.send(Data([2]) + PhoneKnock(id: .pairing, key: code.key).data.dropFirst())
        let shut = await phone.closes(within: 1)
        XCTAssert(shut, "another version")
        let paired = await Phone(code).pair("A")
        XCTAssertNotNil(paired, "and the code still works")
    }

    func testASlowHandshakeAndASilentKnockAreDropped() async throws {
        var limits = PhoneListener.Limits()
        limits.knock = 0.5
        let l = listener(limits: limits)
        let code = try await offer(l)
        let silent = Phone(code, tls: .tcp), idle = Phone(code)
        for p in [silent, idle] { let up = await p.connect(); XCTAssert(up, p.why.why) }
        await idle.send(Data([1, 2, 3]))
        for p in [silent, idle] { let shut = await p.closes(within: 2); XCTAssert(shut) }
    }

    func testAPhoneThatGoesQuietGivesItsPlaceBack() async throws {
        var limits = PhoneListener.Limits()
        limits.idle = 0.5
        let (_, _, phone) = try await paired(listener(limits: limits))
        let shut = await phone.closes(within: 2)
        XCTAssert(shut)
    }

    func testANinthConnectionIsRefused() async throws {
        let l = listener()
        let (code, answer, first) = try await paired(l)
        var eight = [first]
        for _ in 2...8 { eight.append(try await connected(code, answer)) }
        for p in eight { let got = await p.ask(.macs); XCTAssertEqual(got, Self.macs) }
        let ninth = await Phone(code).connect()
        XCTAssertFalse(ninth)
        let still = await first.ask(.macs)
        XCTAssertEqual(still, Self.macs)
        eight.removeLast().close()
        try await Task.sleep(for: .seconds(0.3))
        let next = try await connected(code, answer)
        let got = await next.ask(.macs)
        XCTAssertEqual(got, Self.macs, "a place that was given back can be used")
    }

    /// The rule the app ships with, over loopback, which isn't one of its addresses.
    func testASourceOutsideTheListIsRefused() async throws {
        let l = PhoneListener(store: MemoryStore(), port: 0, allowed: true)
        addTeardownBlock { await l.stop() }
        let code = try await offer(l)
        let up = await Phone(code).connect()
        XCTAssertFalse(up)
        let paired = await Phone(code).pair("A")
        XCTAssertNil(paired)
    }

    func testFiveAnswersASecondOverAllOfAPhonesConnections() async throws {
        let l = listener()
        let (code, answer, a) = try await paired(l)
        let b = try await connected(code, answer)
        let began = ContinuousClock.now
        for _ in 0..<6 {
            for p in [a, b] {
                let got = await p.ask(.macs)
                XCTAssertEqual(got, Self.macs)
            }
        }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - began, .seconds(2), "the 7th waits for the 2nd and the 12th for the 7th")
    }

    /// A phone that hangs up while its answer waits gives its place back at once, not when the answer would have gone.
    func testAPhoneThatHangsUpWhileItWaitsIsNoticed() async throws {
        let l = listener(limits: .init(requestsASecond: 8, second: 3600))
        let (code, answer, first) = try await paired(l)
        var all = [first]
        while all.count < 8 { all.append(try await connected(code, answer)) }
        for p in all { let got = await p.ask(.macs); XCTAssertEqual(got, Self.macs) }
        let ninth = await Phone(code).connect()
        XCTAssertFalse(ninth, "eight are in")
        await all[7].send(PhoneWire.frame(try PhoneWire.encode(PhoneRequest(.macs))))
        try await Task.sleep(for: .milliseconds(100))
        all[7].hangUp()
        var up = false
        for _ in 0..<100 where !up {
            up = await Phone(code).connect()
            if !up { try await Task.sleep(for: .milliseconds(50)) }
        }
        XCTAssert(up)
    }

    /// Requests that come before the last answer went out are answered too, one at a time and in order.
    func testRequestsSentAllAtOnceAreAnsweredInOrder() async throws {
        let l = listener(limits: .init(second: 0.2))
        let (_, _, phone) = try await paired(l)
        let asked = try (0..<12).map { PhoneWire.frame(try PhoneWire.encode(PhoneRequest(.macs, have: $0 % 3 == 0 ? 7 : nil))) }
        await phone.send(asked.reduce(Data(), +))
        for i in 0..<12 {
            let got = await phone.frame()
            XCTAssertEqual(got, i % 3 == 0 ? PhoneWire.same : Self.macs, "answer \(i + 1)")
        }
    }

    func testHowLongTheNextAnswerWaits() {
        let limits = PhoneListener.Limits(), start = ContinuousClock.now
        func wait(_ sent: [Double], at now: Double) -> Double {
            PhoneListener.wait(sent.map { start + .seconds($0) }, limits, now: start + .seconds(now))
        }
        XCTAssertEqual(wait([], at: 0), 0)
        XCTAssertEqual(wait([0, 0, 0, 0], at: 0), 0)
        XCTAssertEqual(wait([0, 0, 0, 0, 0], at: 0.25), 0.75, accuracy: 1e-6)
        XCTAssertEqual(wait([0, 0, 0, 0, 0], at: 9), 0)
        XCTAssertEqual(wait([0, 0.5, 0.5, 0.5, 0.5], at: 1), 0, accuracy: 1e-6)
        XCTAssertEqual(wait([0.5, 0.5, 0.5, 0.5, 1], at: 1), 0.5, accuracy: 1e-6)
        // Eight that wake together after the Mac stalled: five go, and the sixth waits a whole second.
        var sent = [0.0, 0, 0, 0, 0]
        for i in 0..<8 {
            let w = wait(sent, at: 5)
            XCTAssertEqual(w, i < 5 ? 0 : 1, accuracy: 1e-6)
            if w == 0 { sent = Array((sent + [5]).suffix(5)) }
        }
    }


    func testAPhoneRemovedWhileItsAnswerWaitsGetsNone() async throws {
        for stops in [false, true] {
            let l = listener(limits: .init(requestsASecond: 1, second: 3600))
            let (_, answer, phone) = try await paired(l)
            let got = await phone.ask(.macs)
            XCTAssertEqual(got, Self.macs)
            await phone.send(PhoneWire.frame(try PhoneWire.encode(PhoneRequest(.macs))))
            try await Task.sleep(for: .milliseconds(100))
            if stops { await l.stop() } else { try await l.remove(answer.id) }
            let shut = await phone.closes(within: 10)
            XCTAssert(shut, "closed with nothing sent")
        }
    }

    /// Eight connections that never show a key can't keep a phone out.
    func testSilentConnectionsGiveUpTheirPlaces() async throws {
        let l = listener()
        let code = try await offer(l)
        let silent = (0..<8).map { _ in Phone(code, tls: .tcp) }
        for p in silent { let up = await p.connect(); XCTAssert(up) }
        let answer = await Phone(code).pair("A")
        XCTAssertNotNil(answer)
        let oldest = await silent[0].closes(within: 1), newest = await silent[7].closes(within: 0.2)
        XCTAssert(oldest && !newest, "the oldest goes first")
    }

    /// Each closing connection holds one of the files the whole app may have open.
    func testOnlySoManyRefusalsAreClosingAtOnce() async throws {
        let l = listener()
        let code = try await offer(l)
        var kept: [Phone] = [], most = 0
        for _ in 0..<40 {
            let p = Phone(code)
            _ = await p.connect()
            await p.send(PhoneKnock(id: .random(), key: .random()).data)
            kept.append(p)
            most = max(most, await l.refusing.count)
        }
        XCTAssertLessThanOrEqual(most, 8)
        try await Task.sleep(for: .seconds(1.5))
        let left = await l.refusing.count
        XCTAssertEqual(left, 0)
        let answer = await Phone(code).pair("A")
        XCTAssertNotNil(answer, "and a phone still gets in")
    }

    // MARK: calls that overlap

    /// Runs on the listener, so both tasks are queued, in this order, before its old connection to the port can close.
    private static func overlap<A: Sendable, B: Sendable>(on l: isolated PhoneListener, first: @escaping @Sendable (isolated PhoneListener) async throws -> A,
                                                          second: @escaping @Sendable (isolated PhoneListener) async throws -> B,
                                                          after: @Sendable (isolated PhoneListener) -> Void) -> (Task<A, any Error>, Task<B, any Error>) {
        let one = Task { try await first(l) }
        let two = Task { try await second(l) }
        after(l)
        return (one, two)
    }

    func testStopEndsAStartThatStillWaits() async throws {
        let l = listener()
        let (code, _, _) = try await paired(l)
        let (start, stop) = await Self.overlap(on: l, first: { try await $0.start() }, second: { $0.stop() }) { $0.stop() }
        _ = try await stop.value
        let result = await start.result
        XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? PhoneListener.Problem, .stopped) }
        try await Task.sleep(for: .milliseconds(300))
        let on = await l.status.listening, up = await Phone(code).connect()
        XCTAssertFalse(on || up)
        try await l.start()
        let again = await l.status.listening
        XCTAssert(again)
    }

    func testClosingTheSheetEndsACodeThatStillWaits() async throws {
        let l = listener()
        _ = try await offer(l)
        let (code, end) = await Self.overlap(on: l, first: { try await $0.offer(name: "Studio", addresses: ["192.168.1.20"]) }, second: { $0.endOffer() }) { $0.endOffer() }
        _ = try await end.value
        let result = await code.result
        XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? PhoneListener.Problem, .stopped) }
        try await Task.sleep(for: .milliseconds(300))
        let status = await l.status
        XCTAssertEqual(status, .init())
    }

    /// The window numbers its calls, and they can arrive out of order.
    func testALateCallFromBeforeIsRefused() async throws {
        let l = listener(), at = ["192.168.1.20"]
        await l.endOffer(2)
        do { _ = try await l.offer(1, name: "Studio", addresses: at); XCTFail("a code from before the window closed") } catch {
            XCTAssertEqual(error as? PhoneListener.Problem, .stopped)
        }
        let closed = await l.status
        XCTAssertEqual(closed, .init())
        let code = try await l.offer(3, name: "Studio", addresses: at)
        await l.endOffer(2)
        let answer = await Phone(code).pair("A")
        XCTAssertNotNil(answer, "the end of an older code leaves this one alone")
    }

    /// The window closes in the moment the iPhone is saved. Its key is on the way, so it still gets it.
    func testClosingRightAfterPairingKeepsTheIPhone() async throws {
        let l = listener(), code = try await offer(l), phone = Phone(code)
        let paired = Task { await phone.pair("A") }
        for _ in 0..<1000 {
            if case .paired = await l.status.offer?.state { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        await l.endOffer()
        let answer = await paired.value, known = await l.status.phones.map(\.id)
        XCTAssertEqual(known, [try XCTUnwrap(answer).id])
    }

    func testOfTwoCodesAtOnceTheLaterWorks() async throws {
        let l = listener()
        _ = try await offer(l)
        let make: @Sendable (isolated PhoneListener) async throws -> PhoneCode = { try await $0.offer(name: "Studio", addresses: ["192.168.1.20"]) }
        let (one, two) = await Self.overlap(on: l, first: make, second: make) { $0.endOffer() }
        let earlier = await one.result, later = try await two.value
        XCTAssertThrowsError(try earlier.get(), "never a code that can't work")
        let answer = await Phone(later).pair("A")
        XCTAssertNotNil(answer)
    }

    /// A phone that used the old code but hasn't sent its name yet can't finish once a new code shows.
    func testANewCodeEndsThePairingBeforeIt() async throws {
        let l = listener()
        let code = try await offer(l), old = Phone(code)
        let up = await old.connect()
        XCTAssert(up)
        await old.send(PhoneKnock(id: .pairing, key: code.key).data)
        for _ in 0..<100 {
            if await !l.status.offering { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let next = try await offer(l)
        let shut = await old.closes(within: 2)
        XCTAssert(shut)
        let names = await l.status.phones.map(\.name)
        XCTAssertEqual(names, [])
        let answer = await Phone(next).pair("B")
        XCTAssertNotNil(answer)
    }

    /// The listener failing and a removal waiting to be saved are two things to say.
    func testATakenPortDoesntHideAnUnsavedRemoval() async throws {
        let other = listener(), code = try await offer(other)
        let store = MemoryStore()
        var book = try PhoneBook(store: store)
        let a = try book.pair(name: "A")
        _ = try book.pair(name: "B")
        let l = listener(store, port: code.port)
        func taken(line: UInt = #line) async {
            do { try await l.start(); XCTFail("it shares the port", line: line) } catch { XCTAssertEqual(error as? PhoneListener.Problem, .portTaken, line: line) }
        }
        await taken()
        store.fails = true
        do { try await l.remove(a.id); XCTFail("it saved") } catch { XCTAssertEqual(error as? PhoneListener.Problem, .notSaved) }
        await taken()
        let both = await l.status
        XCTAssertEqual(both, .init(phones: both.phones, problem: .portTaken, kept: "A"))
        store.fails = false
        await taken()
        let shown = await l.status
        XCTAssertEqual(shown, .init(phones: both.phones, problem: .portTaken), "once it's saved")
        XCTAssertEqual(store.saved?.phones.map(\.name), ["B"])
    }

    func testARemovalThatWasntSavedIsTriedAgain() async throws {
        let store = MemoryStore(), l = listener(store)
        let (_, answer, phone) = try await paired(l)
        store.fails = true
        do { try await l.remove(answer.id); XCTFail("it saved") } catch { XCTAssertEqual(error as? PhoneListener.Problem, .notSaved) }
        let shut = await phone.closes(within: 1)
        XCTAssert(shut)
        try await l.start()
        let still = await l.status.kept
        XCTAssertEqual(still, "Sam's iPhone")
        store.fails = false
        try await l.start()
        let after = await l.status
        XCTAssertEqual(after.phones, [])
        XCTAssertNil(after.kept)
        XCTAssertFalse(after.listening)
        XCTAssertNil(store.saved)
    }

    func testAPhoneTakesNoOtherMacAndNoOlderTLS() async throws {
        let l = listener()
        let code = try await offer(l)
        let wrong = try XCTUnwrap(PhoneCode(name: "Studio", port: code.port, addresses: code.addresses, pin: Data(count: 32), key: code.key))
        let up = await Phone(wrong).connect()
        XCTAssertFalse(up, "the certificate's key isn't the one in the code")
        let old = NWProtocolTLS.Options()
        sec_protocol_options_set_max_tls_protocol_version(old.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_verify_block(old.securityProtocolOptions, { _, _, done in done(true) }, .global())
        let older = await Phone(code, tls: NWParameters(tls: old)).connect()
        XCTAssertFalse(older)
        let phone = Phone(code)
        _ = await phone.connect()
        XCTAssertEqual(phone.version, .TLSv13)
    }

    func testNothingListensWithoutAPhoneOrACode() async throws {
        let store = MemoryStore(), l = listener(store)
        try await l.start()
        let idle = await l.status
        XCTAssertFalse(idle.listening)
        let code = try await offer(l)
        await l.endOffer()
        let closed = await l.status.listening, up = await Phone(code).connect()
        XCTAssertFalse(closed || up)

        let (_, answer, _) = try await paired(l)
        await l.endOffer()
        let open = await l.status.listening
        XCTAssert(open, "a paired phone keeps it on")
        try await l.remove(answer.id)
        let after = await l.status, reached = await Phone(code).connect()
        XCTAssertEqual(after, .init())
        XCTAssertFalse(reached)
        XCTAssertNil(store.saved)
    }

    func testAPairedPhoneIsStillKnownAfterARestart() async throws {
        let store = MemoryStore(), first = listener(store)
        let (code, answer, _) = try await paired(first)
        await first.stop()
        let second = listener(store, port: code.port)
        try await started(second)
        let phone = try await connected(code, answer)
        let got = await phone.ask(.macs)
        XCTAssertEqual(got, Self.macs)
        // The same port again at once, as when the sheet closes and opens.
        await second.stop()
        try await second.start()
        let on = await second.status.listening
        XCTAssert(on)
    }

    /// The Mac changes its identity only once no phone knows it, one that's halfway through pairing included.
    func testRemovingTheLastPhoneWhileAnotherPairs() async throws {
        let store = MemoryStore(), first = listener(store)
        let (_, gone, _) = try await paired(first, name: "A")
        let code = try await offer(first), b = Phone(code)
        let up = await b.connect()
        XCTAssert(up)
        await b.send(PhoneKnock(id: .pairing, key: code.key).data)
        for _ in 0..<100 {
            if await !first.status.offering { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let still = await first.status.offering
        XCTAssertFalse(still, "B used the code")
        try await first.remove(gone.id)
        await b.send(PhoneWire.frame(try PhoneWire.encode(PairRequest(name: "B"))))
        let answer = try await XCTUnwrapAsync(await b.frame().flatMap { try? PhoneWire.decode(PairAnswer.self, from: $0) })
        await first.stop()

        let second = listener(store, port: code.port)
        try await started(second)
        let back = try await connected(code, answer)
        let got = await back.ask(.macs)
        XCTAssertEqual(got, Self.macs, "B still knows this Mac by the pin it scanned")
        try await second.remove(answer.id)
        let next = try await offer(second)
        XCTAssertNotEqual(next.pin, code.pin, "and with no phone left the next one gets a new identity")
    }

    func testATakenPortSaysSo() async throws {
        let first = listener()
        let code = try await offer(first)
        let second = listener(port: code.port)
        do {
            _ = try await offer(second)
            XCTFail("it shares the port")
        } catch { XCTAssertEqual(error as? PhoneListener.Problem, .portTaken) }
        let status = await second.status
        XCTAssertEqual(status, .init(problem: .portTaken))
        await first.stop()
        try await Task.sleep(for: .milliseconds(300))
        let next = try await offer(second)
        XCTAssertEqual(next.port, code.port, "and the next try works once the port is free")
        let clear = await second.status.problem
        XCTAssertNil(clear)
    }

    func testItOnlyListensWhenThisBuildMay() async throws {
        XCTAssertFalse(PhoneListener.mayListen, "Fleet Dev without -phoneLink, as these tests run in")
        let l = PhoneListener(store: MemoryStore(), port: 0)
        for call in [{ try await l.start() }, { _ = try await l.offer(name: "Studio", addresses: ["192.168.1.20"]) }] as [() async throws -> Void] {
            do { try await call(); XCTFail("it listens") } catch { XCTAssertEqual(error as? PhoneListener.Problem, .notAllowed) }
        }
    }

    // MARK: the source

    /// Nothing in the folder can start a program, press a control, read a file or fetch anything, and only
    /// PhoneKeychain.swift opens the Keychain.
    func testTheFolderReachesNothingElse() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/PhoneLink")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThanOrEqual(files.count, 7)
        let banned = ["Process", "ControlRunner", "NSAppleScript", "Readers", "URLSession", "FileManager", "FileHandle", "NSWorkspace", "UserDefaults",
                      "posix_spawn", "popen", "system", "dlopen", "fopen", "contentsOf", "contentsOfFile", "write"]
        let keychain = ["SecItemAdd", "SecItemCopyMatching", "SecItemUpdate", "SecItemDelete", "SecIdentityCreateWithCertificate", "SecPKCS12Import"]
        for file in files {
            let words = Set(try String(contentsOf: file, encoding: .utf8).components(separatedBy: CharacterSet(charactersIn: "_").union(.alphanumerics).inverted))
            let name = file.lastPathComponent
            XCTAssertEqual(banned.filter(words.contains), [], name)
            if name == "PhoneKeychain.swift" { XCTAssert(words.contains("SecItemAdd")) } else {
                // PhoneIdentity.swift's comment says why it doesn't use the last but one.
                XCTAssertEqual(keychain.filter(words.contains).filter { $0 != "SecIdentityCreateWithCertificate" || name != "PhoneIdentity.swift" }, [], name)
            }
        }
    }
}

/// The vault in memory, which can be told to fail.
final class MemoryStore: PhoneVaultStore, @unchecked Sendable {
    private let lock = NSLock()
    private var vault: PhoneVault?
    private var failing = false
    struct Refused: Error {}

    var saved: PhoneVault? { lock.withLock { vault } }
    var fails: Bool { get { lock.withLock { failing } } set { lock.withLock { failing = newValue } } }
    func load() throws -> PhoneVault? { try lock.withLock { if failing { throw Refused() }; return vault } }
    func save(_ new: PhoneVault?) throws { try lock.withLock { if failing { throw Refused() }; vault = new } }
}

/// Whether an answer already came. Only its phone's queue touches it.
final class Once: @unchecked Sendable { var done = false }
final class Why: @unchecked Sendable {
    private let lock = NSLock()
    private var value = "no answer in 10 s"
    var why: String {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// A phone's end, in as few steps as slice 5's will need.
final class Phone: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "phone")
    private let code: PhoneCode
    /// Why `connect` failed.
    let why = Why()

    init(_ code: PhoneCode, tls: NWParameters? = nil) {
        self.code = code
        connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: code.port)!, using: tls ?? PhoneTLS.phone(pin: code.pin))
    }

    deinit { connection.forceCancel() }

    var version: tls_protocol_version_t? {
        (connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata)
            .map { sec_protocol_metadata_get_negotiated_tls_protocol_version($0.securityProtocolMetadata) }
    }

    func close() { connection.forceCancel() }

    /// Ends the connection in an orderly way, as an app that quits does.
    func hangUp() { connection.cancel() }

    /// One value, from the callback or from the clock, whichever is first.
    private func first<T: Sendable>(within seconds: Double, or late: T, _ body: @escaping (@escaping @Sendable (T) -> Void) -> Void) async -> T {
        let once = Once(), queue = queue
        return await withCheckedContinuation { c in
            let end: @Sendable (T) -> Void = { value in queue.async { if !once.done { once.done = true; c.resume(returning: value) } } }
            queue.asyncAfter(deadline: .now() + seconds) { end(late) }
            body(end)
        }
    }

    func connect() async -> Bool {
        let once = why
        let up = await first(within: 10, or: false) { [connection, queue] end in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: end(true)
                case .waiting, .failed, .cancelled:
                    once.why = "\(state)"
                    end(false)
                default: break
                }
            }
            connection.start(queue: queue)
        }
        if !up { close() }
        return up
    }

    func send(_ data: Data) async {
        _ = await first(within: 5, or: false) { [connection] end in connection.send(content: data, completion: .contentProcessed { end($0 == nil) }) }
    }

    private func receive(_ count: Int, within seconds: Double = 10) async -> Data? {
        await first(within: seconds, or: nil) { [connection] end in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, _ in end(data?.count == count ? data : nil) }
        }
    }

    func frame() async -> Data? {
        guard let header = await receive(PhoneWire.headerBytes), let n = PhoneWire.length(header, limit: PhoneWire.answerLimit) else { return nil }
        return await receive(n)
    }

    func ask(_ part: PhonePart, have: Double? = nil) async -> Data? {
        await send(PhoneWire.frame(try! PhoneWire.encode(PhoneRequest(part, have: have))))
        return await frame()
    }

    /// Whether the Mac ends the connection in this time, with nothing more sent.
    func closes(within seconds: Double) async -> Bool {
        await first(within: seconds, or: false) { [connection] end in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, done, error in end(data == nil && (done || error != nil)) }
        }
    }

    func pair(_ name: String, connected: Bool = false) async -> PairAnswer? {
        if !connected { guard await connect() else { return nil } }
        await send(PhoneKnock(id: .pairing, key: code.key).data)
        await send(PhoneWire.frame(try! PhoneWire.encode(PairRequest(name: name))))
        return await frame().flatMap { try? PhoneWire.decode(PairAnswer.self, from: $0) }
    }
}

/// Calls in the order they're made, for tests that number nothing.
extension PhoneListener {
    func offer(name: String, addresses: [String]) async throws -> PhoneCode { try await offer(ask + 1, name: name, addresses: addresses) }
    func endOffer() { endOffer(ask + 1) }
}

extension PhoneListener.Status {
    /// A code an iPhone can still use.
    var offering: Bool { offer?.state == .open }
}
