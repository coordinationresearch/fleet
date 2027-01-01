// Pairing an iPhone, from the Mac's side: when the listener runs, and what the "Pair an iPhone" window shows. The listener
// itself is in PhoneLink. Not in the private app's Release build, and for now every other build starts it only with -phoneLink.
#if os(macOS)
#if DEBUG || FLEET_PUBLIC
import AppKit
import Network
import Observation

/// What went wrong, and what to do about it, in the window's words.
struct PhoneTrouble: Equatable {
    var title: String
    var fix: String
    /// macOS's own words, for a network error.
    var detail: String?

    init(_ title: String, _ fix: String, detail: String? = nil) {
        self.title = title
        self.fix = fix
        self.detail = detail
    }

    /// For an error from any of the listener's calls. What isn't a `Problem` came from reading the Keychain.
    init(_ error: any Error) {
        switch error as? PhoneListener.Problem {
        case .portTaken:
            self.init("Another app is using Fleet's port",
                      "iPhones connect on port \(PhoneWire.port) of this Mac. Quit any other copy of Fleet, then try again.")
        case .network(let why):
            self.init("This Mac couldn't open a connection", "Check that it's on Wi-Fi or Ethernet, then try again.", detail: why)
        case .noAddress:
            self.init("This Mac isn't on a network", "Join the Wi-Fi your iPhone uses, then try again.")
        case .notSaved:
            self.init("That iPhone wasn't paired", "This Mac's Keychain didn't save it. Unlock the login keychain in Keychain Access, then try again.")
        case .notAllowed:
            self.init("This copy of Fleet can't pair", "It's a test build. Start it with -phoneLink.")
        case .stopped:
            self.init("The code stopped working", "Make a new one.")
        case nil:
            self.init("Fleet couldn't read its paired iPhones", "They're in this Mac's Keychain. Unlock the login keychain in Keychain Access, then try again.")
        }
    }

    /// A removal the Keychain didn't save.
    init(kept name: String) {
        self.init("\(name) may come back", "It's cut off now, but this Mac's Keychain didn't save that, so it may be paired again after Fleet restarts.")
    }
}

@MainActor
@Observable
final class PhonePairing {
    static let shared = PhonePairing()

    enum Step: Equatable {
        case making
        case showing(text: String, ends: Date)
        /// An iPhone used the code, and its name comes next.
        case connecting
        case paired(String, PhoneID)
        /// The iPhone that just paired was removed.
        case removed
        case ended
        /// It used the code and then went away.
        case unfinished
        case failed(PhoneTrouble)
    }

    struct Delays: Sendable {
        /// Before launch's second try, since an updated Fleet can start before the old one lets go of the port.
        var retry = 1.0
        /// For the network to settle, since a change comes as several.
        var network = 2.0
    }

    private enum Made {
        case code(text: String, ends: Date)
        case nothing(PhoneTrouble)
    }

    /// The listener's own word, in the order it said it. `took` is the only writer.
    private(set) var status = PhoneListener.Status()
    private(set) var open = false
    /// Goes up with each code and each close. The listener refuses a number lower than the last one it heard, so it doesn't
    /// matter which call reaches it first.
    private var ask = 0
    /// What came of asking for code `ask`, nil until it's known.
    private var made: Made?

    /// Whether the popovers show the button.
    let allowed: Bool
    @ObservationIgnored private let listener: PhoneListener
    @ObservationIgnored private let addresses: @Sendable () -> [String]
    @ObservationIgnored private let delays: Delays
    @ObservationIgnored private let life: Double
    @ObservationIgnored private var sender: PhoneSender?
    /// The addresses in the newest code.
    @ObservationIgnored private var shownAt: [String] = []
    @ObservationIgnored private var network: NWPathMonitor?
    @ObservationIgnored private var heardNetwork = false
    @ObservationIgnored private var settling: Task<Void, Never>?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    /// Tests pass their own store, port and addresses, and `takes`, since they pair over loopback.
    init(store: any PhoneVaultStore = PhoneKeychain(), port: UInt16 = PhoneWire.port, limits: PhoneListener.Limits = .init(),
         allowed: Bool = PhoneListener.mayListen, delays: Delays = Delays(),
         addresses: @escaping @Sendable () -> [String] = PhoneAddresses.here,
         takes: @escaping @Sendable (NWEndpoint) -> Bool = { PhoneNet.near($0) }) {
        let (changes, changed) = AsyncStream.makeStream(of: PhoneListener.Status.self, bufferingPolicy: .bufferingNewest(1))
        listener = PhoneListener(store: store, port: port, limits: limits, allowed: allowed, takes: takes) { changed.yield($0) }
        self.allowed = allowed
        self.addresses = addresses
        self.delays = delays
        life = limits.offer
        Task { [weak self] in
            for await status in changes { self?.took(status) }
        }
    }

    // MARK: the app's life

    /// At launch. Listens if an iPhone is paired.
    func start(usage: QuotasStore, pipeline: PipelineStore, macs: MacsStore, battery: BatteryStore?) {
        guard allowed, sender == nil else { return }
        feed(from: PhoneSender(usage: usage, pipeline: pipeline, macs: macs, battery: battery) { [listener] in await listener.update($0) })
        Task { await listen(again: true) }
        observers = [
            NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.changedNetwork() }
            },
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [listener] _ in
                // Lets go of the port before the app is gone, so an updated Fleet finds it free. It takes milliseconds.
                let stopped = DispatchSemaphore(value: 0)
                Task.detached { await listener.stop(); stopped.signal() }
                _ = stopped.wait(timeout: .now() + 0.5)
            },
        ]
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // It says how things are when it starts, which is no change.
                if self.heardNetwork { self.changedNetwork() } else { self.heardNetwork = true }
            }
        }
        monitor.start(queue: .main)
        network = monitor
    }

    func feed(from sender: PhoneSender) {
        self.sender = sender
        follow()
    }

    private func took(_ new: PhoneListener.Status) {
        status = new
        follow()
    }

    /// Readings are made while the window is open or an iPhone is paired.
    private func follow() {
        sender?.on = open || !status.phones.isEmpty
        sender?.paired = !status.phones.isEmpty
    }

    nonisolated func send(_ readings: PhoneReadings) async { await listener.update(readings) }

    func listen(again: Bool = false) async {
        do { try await listener.start() } catch PhoneListener.Problem.portTaken where again {
            try? await Task.sleep(for: .seconds(delays.retry))
            await listen()
        } catch {
            // `status` has the listener's own problem. A Keychain that can't be read shows when the window opens and asks again.
        }
    }

    /// The Mac woke or its network changed: listens again if that stopped, and replaces a code that has the old addresses.
    func changedNetwork() {
        settling?.cancel()
        settling = Task {
            try? await Task.sleep(for: .seconds(delays.network))
            guard !Task.isCancelled else { return }
            sender?.moved()
            switch step {
            case .failed where open: newCode()
            case .making where open && shownAt != addresses(), .showing where open && shownAt != addresses(): newCode()
            default: await listen()
            }
        }
    }

    func stop() async { await listener.stop() }

    // MARK: the window

    func opened() {
        open = true
        follow()
        newCode()
    }

    func closed() {
        open = false
        let n = next()
        follow()
        Task { await listener.endOffer(n) }
    }

    /// Its button shows only once the code before is used up or over.
    func newCode() {
        guard open else { return }
        let n = next()
        Task { await make(n) }
    }

    private func next() -> Int {
        ask += 1
        made = nil
        return ask
    }

    private func make(_ n: Int) async {
        // The code before stops working now, not when this one is made.
        await listener.endOffer(n)
        // So the first thing the iPhone asks for is there.
        await sender?.update()
        guard n == ask else { return }
        // The key's 2 minutes start inside `offer`, before the listener is up.
        let at = addresses(), ends = Date.now + life
        shownAt = at
        let new: Made
        do { new = .code(text: try await listener.offer(n, name: sender?.name ?? "Mac", addresses: at).text, ends: ends) } catch {
            new = .nothing(PhoneTrouble(error))
        }
        if n == ask { made = new }
    }

    /// A removal that isn't saved is in `status`.
    func remove(_ phone: PairedPhone) async { try? await listener.remove(phone.id) }

    /// What the window shows, which is only ever what came of its newest code.
    var step: Step {
        #if DEBUG
        if let drawn { return drawn }
        #endif
        switch made {
        case nil: return .making
        case .nothing(let trouble): return .failed(trouble)
        case .code(let text, let ends):
            guard let offer = status.offer, offer.ask == ask else { return .making }
            switch offer.state {
            case .open: return .showing(text: text, ends: ends)
            case .naming: return .connecting
            case .paired(let id): return status.phones.first { $0.id == id }.map { .paired($0.name, id) } ?? .removed
            case .expired: return .ended
            case .left: return .unfinished
            case .failed(let problem): return .failed(PhoneTrouble(problem))
            }
        }
    }

    /// A problem that isn't the code's own. A removal that isn't saved comes first, so no other hides it.
    var standing: PhoneTrouble? {
        if let kept = status.kept { return PhoneTrouble(kept: kept) }
        if case .failed = step { return nil }
        return status.problem.map { PhoneTrouble($0) }
    }

    #if DEBUG
    private var drawn: Step?

    /// For pictures, which pair with nothing.
    func draw(_ step: Step, _ status: PhoneListener.Status = .init()) { (drawn, self.status) = (step, status) }
    #endif
}
#endif
#endif
