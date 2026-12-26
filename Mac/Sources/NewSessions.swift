import Foundation

/// Which Claude accounts this Mac's next new sessions start on. The account picker shares them over the three that reset
/// soonest, or sends them all to one about to reset, and writes its choice to pin-status.json every 30 seconds.
enum NewSessions: Equatable, Sendable {
    /// cswap's slot numbers.
    case slots(Set<Int>)
    /// No picker here, it's off, or it has no account to give: they start on cswap's default login.
    case defaultLogin
    /// The file can't be read, or the picker stopped writing it.
    case unknown

    func takes(_ sub: Sub) -> Bool? {
        switch self {
        case .slots(let s): sub.slot.map(s.contains) ?? false
        case .defaultLogin: sub.active
        case .unknown: nil
        }
    }

}
