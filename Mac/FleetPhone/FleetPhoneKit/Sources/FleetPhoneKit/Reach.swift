import Foundation

/// How this iPhone stands with its Mac, and every word the app says about it. A state says what happened, then what to do.
///
/// Two rows of the same story need no state here, since the list says them from the reading itself: nothing waits
/// (`WaitingCount.line`), and another Mac behind the paired one didn't answer (`Queue.oldLines`).
public enum Reach: CaseIterable, Equatable, Sendable {
    /// The Mac answers.
    case fine
    /// Asked, with no answer yet. It lasts at most `patience`.
    case connecting
    /// The person said no to iOS's local network question.
    case noLocalNetwork
    /// No address of the Mac can be reached from this network.
    case elsewhere
    /// An address was reached or should have been, and nothing came back: asleep, off, Fleet quit, or a guest network that
    /// keeps devices apart. The phone can't tell which.
    case noAnswer
    /// The Mac refused this iPhone's key. Its kept readings are deleted.
    case removed
    /// The person said no to the camera.
    case noCamera
    /// A scanned code that isn't Fleet's, ran out, or was used before.
    case badCode
    /// The Mac has no ParaDev, so there are no sessions to list.
    case noParaDev
    /// The Mac has ParaDev and no stage hook, so nothing says which sessions wait.
    case noStageHook

    /// How long a Mac has to answer: a Tailscale tunnel can take seconds to come back.
    public static let patience: TimeInterval = 15

    /// The button under the words.
    public enum Action: Equatable, Sendable {
        case tryAgain, settings, guide

        public var title: String {
            switch self {
            case .tryAgain: "Try again"
            case .settings: "Open Settings"
            case .guide: "Open the install guide"
            }
        }
    }

    public struct Words: Equatable, Sendable {
        /// What happened.
        public var title: String
        /// What to do about it.
        public var detail: String
        public var action: Action?
        /// Something failed. Otherwise it's a step still to take, or a wait.
        public var isProblem = true
    }

    /// Nil while there's nothing to say. `mac` is the paired Mac's name.
    public func words(mac: String) -> Words? {
        switch self {
        case .fine: nil
        case .connecting:
            Words(title: "Connecting to \(mac)", detail: "This can take \(Int(Self.patience)) seconds.", isProblem: false)
        case .noLocalNetwork:
            Words(title: "Fleet isn't allowed on your local network",
                  detail: "That's how it reaches \(mac). Turn on Local Network for Fleet in Settings.", action: .settings)
        case .elsewhere:
            Words(title: "Can't reach \(mac)",
                  detail: "Join its Wi-Fi, or set up Tailscale on both your Mac and this iPhone.", action: .tryAgain)
        case .noAnswer:
            Words(title: "\(mac) didn't answer",
                  detail: "It may be asleep. Wake it, make sure Fleet is open there, then try again.", action: .tryAgain)
        case .removed:
            Words(title: "\(mac) no longer knows this iPhone", detail: "To pair again, scan a new code.")
        case .noCamera:
            Words(title: "Fleet isn't allowed to use the camera",
                  detail: "It needs the camera to scan the code. Turn on Camera for Fleet in Settings.", action: .settings)
        case .badCode:
            Words(title: "That code didn't work",
                  detail: "A code lasts 2 minutes and works once. Press Pair an iPhone on your Mac again, then scan the new code.")
        case .noParaDev:
            Words(title: "\(mac) doesn't have ParaDev",
                  detail: "Fleet lists the sessions you run in ParaDev. Install it on that Mac to see them here.", action: .guide, isProblem: false)
        case .noStageHook:
            Words(title: "Fleet can't tell which sessions wait on you",
                  detail: "\(mac) needs Fleet's stage hook, which marks what each session waits on. The install guide has the steps.",
                  action: .guide, isProblem: false)
        }
    }

    /// The last readings stay on screen, so their age belongs beside the words.
    public var keepsReading: Bool { self == .noLocalNetwork || self == .elsewhere || self == .noAnswer }

    /// Said on the first screen, where there's no Mac to read: pairing didn't work, or ended.
    public var isAboutPairing: Bool { self == .removed || self == .noCamera || self == .badCode }

    /// The age of the readings still on screen.
    public static func kept(_ at: Date, now: Date) -> String {
        "The readings here are \(Freshness.old(now.timeIntervalSince(at)))."
    }

    /// When the Mac last answered.
    public static func answered(_ at: Date?, now: Date) -> String {
        guard let at else { return "Hasn't answered yet" }
        let age = now.timeIntervalSince(at)
        return age < 60 ? "Last answered just now" : "Last answered \(Freshness.span(age)) ago"
    }
}

/// The address that worked, by how it gets there.
public enum Route: Equatable, Sendable {
    case local, tailscale

    public var title: String {
        switch self {
        case .local: "Local network"
        case .tailscale: "Tailscale"
        }
    }
}
