// The private app's Release build has none of PhoneLink but the two files the iPhone shares (PhoneWire, PhoneCode): it has
// its own phone app, and must never listen here. A Debug build has it for the tests and Fleet Dev, and listens only when
// started with -phoneLink. Only the public Release build can listen without that.
#if os(macOS) && (DEBUG || FLEET_PUBLIC)
import Foundation
import Network

/// What the listener may send, and all it ever gets: finished bytes for each part, and when each was read. It holds no
/// store, no control and no path, so nothing a phone sends can reach one.
struct PhoneReadings: Sendable {
    struct Reading: Sendable { let at: Double; let bytes: Data }
    private(set) var parts: [PhonePart: Reading] = [:]

    /// `bytes` is the feed's envelope, whose `at` is this one. False, and the last reading stays, when it's empty or over 1 MB.
    @discardableResult
    mutating func set(_ part: PhonePart, at: Double, bytes: Data) -> Bool {
        guard (1...PhoneWire.answerLimit).contains(bytes.count) else { return false }
        parts[part] = Reading(at: at, bytes: bytes)
        return true
    }
}

/// Answers paired iPhones. It's off until `start` or `offer`, and on only while a phone is paired or a code is showing.
///
/// Everything here, the network's callbacks too, runs on `queue`, which is the actor's own executor. So each step below
/// finishes before another connection's step begins.
actor PhoneListener {
    struct Limits: Sendable {
        var connections = 8
        /// Seconds from the connection to a whole knock, the TLS handshake included.
        var knock = 5.0
        /// For the rest of a request once its length has come, and for a pairing phone's name.
        var request = 5.0
        /// Between requests. A phone asks every 30 s at the least, so a silent one is gone and gives its place back.
        var idle = 90.0
        /// For the phone to take an answer, which may be 1 MB over a slow link.
        var answer = 30.0
        /// For a last answer to arrive after the Mac closes its end: a refusal, and a new phone's key, which is sent only once.
        var refusal = 1.0
        var pairing = 10.0
        var requestsASecond = 5
        /// The second in `requestsASecond`. Only tests change it.
        var second = 1.0
        var offer = 120.0
    }

    enum Problem: Error, Equatable {
        /// This build doesn't listen (`mayListen`).
        case notAllowed
        case portTaken
        case network(String)
        /// It has no `.local` name and no address a phone could reach.
        case noAddress
        /// The Keychain refused.
        case notSaved
        case stopped
    }

    /// One code, and what became of it.
    struct Offer: Equatable, Sendable {
        enum State: Equatable, Sendable {
            case open
            /// An iPhone used it, and its name comes next.
            case naming
            case paired(PhoneID)
            /// Nobody used it in time.
            case expired
            /// The iPhone that used it went away first.
            case left
            case failed(Problem)
        }
        /// The caller's number for it.
        let ask: Int
        var state = State.open
    }

    /// For the pairing window.
    struct Status: Equatable, Sendable {
        var listening = false
        var offer: Offer?
        var phones: [PairedPhone] = []
        var problem: Problem?
        /// The iPhone whose removal the Keychain refused. It's cut off now, and back when Fleet starts again unless a later
        /// save works. Every call below tries it again.
        var kept: String?
    }

    /// The iPhone app isn't out, so every build needs -phoneLink, and no release shows a button for an app nobody can get.
    /// The public release that comes with the app always listens (docs/plans/public-iphone.md, slice 8).
    static let mayListen = CommandLine.arguments.contains("-phoneLink")

    private enum Stage: Equatable {
        case knocking
        /// It used the one-time key, and its name comes next.
        case naming
        case paired(PhoneID)
    }

    private struct Link {
        let connection: NWConnection
        var stage = Stage.knocking
        var deadline = 0
        /// It asked, and its answer hasn't gone out yet.
        var answering = false
        /// The length of its next request, when that came before the answer to this one went out.
        var early: Data?
    }

    private nonisolated let queue = DispatchSerialQueue(label: "fleet.phone-link")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let store: any PhoneVaultStore
    private let port: UInt16
    private let limits: Limits
    private let allowed: Bool
    private let takes: @Sendable (NWEndpoint) -> Bool
    private let changed: @Sendable (Status) -> Void

    private var readings: PhoneReadings
    private var book: PhoneBook?
    private var links: [Int: Link] = [:]
    /// Refused connections that are still closing. They aren't in `links`, so they have their own limit: each holds one of
    /// the files the whole app may have open.
    private(set) var refusing: Set<Int> = []
    private var lastLink = 0
    /// When each phone's last answers went out, at most `requestsASecond` of them.
    private var answers: [PhoneID: [ContinuousClock.Instant]] = [:]
    /// The highest number heard from the window. A lower one comes too late, and is refused.
    private(set) var ask = 0
    private var offer: Offer?
    /// Goes up each time listening stops, so a `listen` that waited can tell it's no longer wanted.
    private var stops = 0
    private var problem: Problem?
    private var told: Status?

    private var listener: NWListener?
    private var pin = Data()
    private var ready = false
    /// A cancelled listener that still holds the port.
    private var leaving: NWListener?
    private var untilReady: [CheckedContinuation<Void, any Error>] = []
    private var untilLeft: [CheckedContinuation<Void, Never>] = []

    /// Port 0 takes any free one, for tests. Tests also pass their own `allowed` and `takes`, since they run over loopback,
    /// which isn't near.
    init(readings: PhoneReadings = PhoneReadings(), store: any PhoneVaultStore = PhoneKeychain(), port: UInt16 = PhoneWire.port,
         limits: Limits = Limits(), allowed: Bool = PhoneListener.mayListen,
         takes: @escaping @Sendable (NWEndpoint) -> Bool = { PhoneNet.near($0) },
         changed: @escaping @Sendable (Status) -> Void = { _ in }) {
        self.readings = readings
        self.store = store
        self.port = port
        self.limits = limits
        self.allowed = allowed
        self.takes = takes
        self.changed = changed
    }

    // MARK: what the app calls

    var status: Status {
        Status(listening: ready, offer: offer, phones: book?.phones ?? [], problem: problem, kept: book?.unsaved)
    }

    /// At launch: listens if a phone is paired, and otherwise only reads the Keychain. Throws the store's own error when the
    /// vault can't be read, and the next call reads it again. A listener that failed stays off until the next call, so the app
    /// calls this again when the Mac wakes or its network changes. Throws `.stopped` when something stopped it meanwhile.
    func start() async throws {
        try open()
        problem = nil
        if book?.phones.isEmpty == false { try await listen() }
        tell()
    }

    /// Opens pairing for 2 minutes and returns what the QR code holds. It takes the place of the offer before, and cuts off a
    /// phone that was still pairing with that one.
    ///
    /// The window numbers what it asks for in the order its buttons were pressed, and its calls can arrive in another order.
    /// So a code from before the window closed can never open after it.
    func offer(_ n: Int, name: String, addresses: [String]) async throws -> PhoneCode {
        guard heard(n) else { throw Problem.stopped }
        try open()
        problem = nil
        // Before the wait, or a connection closing meanwhile would find nothing to listen for and stop the listener.
        let now = ContinuousClock.now, life = Duration.seconds(limits.offer)
        guard let key = book?.open(for: life, now: now) else { throw Problem.stopped }
        offer = Offer(ask: n)
        cutOffPairing()
        // On the clock the key expires on, which counts sleep and ignores a change to the Mac's time.
        Task { [weak self] in
            try? await Task.sleep(until: now + life, clock: .continuous)
            await self?.expire(n)
        }
        do {
            try await listen()
            guard offer == Offer(ask: n), let bound = listener?.port?.rawValue else { throw Problem.stopped }
            guard let code = PhoneCode(name: name, port: bound, addresses: addresses, pin: pin, key: key) else { throw Problem.noAddress }
            tell()
            return code
        } catch {
            if offer?.ask == n { end() }
            throw error
        }
    }

    /// The window closed, or wants another code. A phone that was still pairing is cut off.
    func endOffer(_ n: Int) { if heard(n) { end() } }

    private func heard(_ n: Int) -> Bool {
        guard n >= ask else { return false }
        ask = n
        return true
    }

    private func end() {
        offer = nil
        book?.closeOffer()
        cutOffPairing()
        settle()
    }

    /// Ends the code only. A phone that used it in time may finish.
    private func closeOffer(_ n: Int? = nil, as state: Offer.State) {
        guard offer?.state == .open, n == nil || offer?.ask == n else { return }
        offer?.state = state
        book?.closeOffer()
    }

    private func expire(_ n: Int) {
        closeOffer(n, as: .expired)
        settle()
    }

    private func cutOffPairing() {
        for (n, link) in links where link.stage == .naming { close(n) }
    }

    /// Forgets a phone and closes its connections at once.
    func remove(_ id: PhoneID) throws {
        try open()
        for (n, link) in links where link.stage == .paired(id) { close(n) }
        answers[id] = nil
        defer { settle() }
        do { try book?.remove(id) } catch { throw Problem.notSaved }
    }

    func update(_ readings: PhoneReadings) { self.readings = readings }

    func stop() {
        offer = nil
        book?.closeOffer()
        for n in links.keys { close(n) }
        stopListening(.stopped)
        settle()
    }

    // MARK: listening

    private func open() throws {
        guard allowed else { throw Problem.notAllowed }
        if book == nil { book = try PhoneBook(store: store) }
        try? book?.saveAgain()
    }

    private func listen() async throws {
        let stops = stops
        while leaving != nil {
            await withCheckedContinuation { untilLeft.append($0) }
            guard self.stops == stops else { throw Problem.stopped }
        }
        if ready { return }
        if listener == nil {
            guard let raw = book?.vault.identity else { throw Problem.stopped }
            let identity = try PhoneIdentity(key: raw)
            let new = try NWListener(using: PhoneTLS.mac(identity.tls), on: NWEndpoint.Port(rawValue: port) ?? .any)
            new.newConnectionHandler = { [weak self] c in
                guard let self else { return c.forceCancel() }
                self.assumeIsolated { $0.accept(c) }
            }
            new.stateUpdateHandler = { [weak self, weak new] state in self?.assumeIsolated { $0.listener(new, is: state) } }
            pin = identity.pin
            listener = new
            new.start(queue: queue)
        }
        try await withCheckedThrowingContinuation { untilReady.append($0) }
        guard ready, self.stops == stops else { throw Problem.stopped }
    }

    private func listener(_ which: NWListener?, is state: NWListener.State) {
        if case .cancelled = state, which == nil || which === leaving {
            leaving = nil
            untilLeft.forEach { $0.resume() }
            untilLeft = []
            return
        }
        guard which === listener else { return }
        switch state {
        case .ready:
            ready = true
            untilReady.forEach { $0.resume() }
            untilReady = []
        case .failed(let error), .waiting(let error):
            let why: Problem = error == .posix(.EADDRINUSE) ? .portTaken : .network(Self.words(error))
            problem = why
            // Its code can't be used now. A phone that's already connected keeps its connection.
            closeOffer(as: .failed(why))
            stopListening(why)
            tell()
        default: break
        }
    }

    /// "Network is down", where the error's own description starts with "POSIXErrorCode(rawValue: 50)".
    static func words(_ error: NWError) -> String {
        if case .posix(let code) = error { String(cString: strerror(code.rawValue)) } else { "\(error)" }
    }

    private func stopListening(_ why: Problem) {
        stops += 1
        untilReady.forEach { $0.resume(throwing: why) }
        untilReady = []
        guard let old = listener else { return }
        listener = nil
        ready = false
        leaving = old
        old.cancel()
    }

    /// After any change: with no phone paired and no pairing under way, nothing listens.
    private func settle() {
        if let book, book.phones.isEmpty, !book.offering, !links.values.contains(where: { $0.stage == .naming }) {
            for n in links.keys { drop(n) }
            stopListening(.stopped)
            self.book?.renew()
        }
        tell()
    }

    private func tell() {
        let now = status
        guard now != told else { return }
        told = now
        changed(now)
    }

    // MARK: one connection

    private func accept(_ connection: NWConnection) {
        guard listener != nil, takes(connection.endpoint) else { return connection.forceCancel() }
        if links.count >= limits.connections {
            // The oldest that hasn't shown a key gives up its place, so silent connections can't keep the paired phones out.
            guard let oldest = links.filter({ $0.value.stage == .knocking }).keys.min() else { return connection.forceCancel() }
            drop(oldest)
        }
        lastLink += 1
        let n = lastLink
        links[n] = Link(connection: connection)
        connection.stateUpdateHandler = { [weak self] state in
            self?.assumeIsolated {
                switch state {
                case .ready: $0.read(n, PhoneKnock.bytes) { $0.knocked(n, $1) }
                case .waiting, .failed, .cancelled: $0.close(n)
                default: break
                }
            }
        }
        limit(n, to: limits.knock)
        connection.start(queue: queue)
    }

    private func knocked(_ n: Int, _ data: Data) {
        guard let knock = PhoneKnock(data) else { return close(n) }
        switch book?.admit(knock) {
        case .pairing:
            links[n]?.stage = .naming
            offer?.state = .naming
            limit(n, to: limits.request)
            readFrame(n) { $0.named(n, $1) }
            tell()
        case .phone(let id):
            links[n]?.stage = .paired(id)
            limit(n, to: limits.idle)
            readNext(n)
        case nil:
            send(n, PhoneWire.refused) { $0.refused(n) }
        }
    }

    private func named(_ n: Int, _ data: Data) {
        guard links[n]?.stage == .naming, let request = try? PhoneWire.decode(PairRequest.self, from: data) else { return close(n) }
        guard let answer = try? book?.pair(name: request.name), let body = try? PhoneWire.encode(answer) else {
            offer?.state = .failed(.notSaved)
            return close(n)
        }
        // Paired, so closing the window or a new code no longer cuts it off before its key arrives.
        links[n]?.stage = .paired(answer.id)
        offer?.state = .paired(answer.id)
        send(n, body, failed: { me in
            // It never got the key, so nothing could use this record.
            if me.offer?.state == .paired(answer.id) { me.offer?.state = .left }
            try? me.book?.remove(answer.id)
            me.settle()
        }) { $0.finish(n, within: $0.limits.pairing) }
    }

    private func asked(_ n: Int, _ data: Data) {
        guard case .paired(let id) = links[n]?.stage, let phone = book?.phone(id),
              let request = try? PhoneWire.decode(PhoneRequest.self, from: data), phone.parts.contains(request.part) else { return close(n) }
        links[n]?.answering = true
        readNext(n)
        answer(n, request)
    }

    /// Sends the answer, or looks again once the phone may have one: at most 5 leave in any second over all its connections.
    /// Only answers that went out count, so one that waits holds nothing back. A phone removed meanwhile has no link by now.
    private func answer(_ n: Int, _ request: PhoneRequest) {
        guard case .paired(let id) = links[n]?.stage else { return }
        let sent = answers[id, default: []], wait = Self.wait(sent, limits, now: .now)
        limit(n, to: wait + limits.answer)
        guard wait <= 0 else {
            return queue.asyncAfter(deadline: .now() + wait) { [weak self] in self?.assumeIsolated { $0.answer(n, request) } }
        }
        let reading = readings.parts[request.part]
        let body = reading.map { $0.at == request.have ? PhoneWire.same : $0.bytes } ?? PhoneWire.none
        send(n, body) { $0.answered(n) }
        answers[id] = Array((sent + [.now]).suffix(limits.requestsASecond))
    }

    private func answered(_ n: Int) {
        links[n]?.answering = false
        limit(n, to: limits.idle)
        guard let early = links[n]?.early else { return }
        links[n]?.early = nil
        readBody(n, early) { $0.asked(n, $1) }
    }

    /// Seconds until the next answer may go to a phone whose last ones went out at `sent`.
    static func wait(_ sent: [ContinuousClock.Instant], _ limits: Limits, now: ContinuousClock.Instant) -> Double {
        guard sent.count >= limits.requestsASecond, let first = sent.suffix(limits.requestsASecond).first else { return 0 }
        return max(0, limits.second - (now - first) / .seconds(1))
    }

    // MARK: bytes in and out

    /// Exactly `count` bytes, or the connection closes.
    private func read(_ n: Int, _ count: Int, then: @escaping @Sendable (isolated PhoneListener, Data) -> Void) {
        links[n]?.connection.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self] data, _, _, _ in
            self?.assumeIsolated { me in
                guard me.links[n] != nil else { return }
                guard let data, data.count == count else { return me.close(n) }
                then(me, data)
            }
        }
    }

    private func readFrame(_ n: Int, then: @escaping @Sendable (isolated PhoneListener, Data) -> Void) {
        read(n, PhoneWire.headerBytes) { $0.readBody(n, $1, then: then) }
    }

    /// Reads the length of the next request, also while an answer waits: with no read under way, a phone that hangs up goes
    /// unnoticed. The rest stays unread until the answer is out.
    private func readNext(_ n: Int) {
        read(n, PhoneWire.headerBytes) { me, header in
            if me.links[n]?.answering == true { me.links[n]?.early = header } else { me.readBody(n, header) { $0.asked(n, $1) } }
        }
    }

    /// A frame of at most 512 bytes. Its length is checked before any of its body is read.
    private func readBody(_ n: Int, _ header: Data, then: @escaping @Sendable (isolated PhoneListener, Data) -> Void) {
        guard let count = PhoneWire.length(header, limit: PhoneWire.requestLimit) else { return close(n) }
        limit(n, to: limits.request)
        read(n, count, then: then)
    }

    private func send(_ n: Int, _ body: Data, failed: @escaping @Sendable (isolated PhoneListener) -> Void = { _ in },
                      then: @escaping @Sendable (isolated PhoneListener) -> Void) {
        links[n]?.connection.send(content: PhoneWire.frame(body), completion: .contentProcessed { [weak self] error in
            self?.assumeIsolated { me in
                if error != nil { failed(me); return me.close(n) }
                if me.links[n] != nil { then(me) }
            }
        })
    }

    /// Closes the connection in this many seconds, unless it's given a new limit first.
    private func limit(_ n: Int, to seconds: Double) {
        guard links[n] != nil else { return }
        links[n]!.deadline += 1
        let deadline = links[n]!.deadline
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            self?.assumeIsolated { if $0.links[n]?.deadline == deadline { $0.close(n) } }
        }
    }

    /// Closes at once and throws away what was still to be sent.
    private func close(_ n: Int) { if drop(n) { settle() } }

    /// Closes after a refusal, which still goes out unless as many as may connect are closing already.
    private func refused(_ n: Int) {
        guard refusing.count < limits.connections else { return close(n) }
        refusing.insert(n)
        finish(n, within: limits.refusal)
    }

    /// Closes after a last answer, which still goes out. It no longer counts as one of the 8, so it gets this long at most.
    private func finish(_ n: Int, within seconds: Double) {
        guard let link = links.removeValue(forKey: n) else { return }
        link.connection.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state { self?.assumeIsolated { _ = $0.refusing.remove(n) } }
        }
        link.connection.cancel()
        queue.asyncAfter(deadline: .now() + seconds) { link.connection.forceCancel() }
        settle()
    }

    @discardableResult
    private func drop(_ n: Int) -> Bool {
        guard let link = links.removeValue(forKey: n) else { return false }
        link.connection.stateUpdateHandler = nil
        link.connection.forceCancel()
        // One phone at most is naming, and a new code or the end of this one takes `offer` away before cutting it off.
        if link.stage == .naming, offer?.state == .naming { offer?.state = .left }
        return true
    }
}
#endif
