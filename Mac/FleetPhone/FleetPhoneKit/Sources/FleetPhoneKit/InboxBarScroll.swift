import CoreGraphics
import Observation

@MainActor @Observable public final class InboxBarScroll {
    public private(set) var away = false
    @ObservationIgnored public var height: CGFloat = 52
    @ObservationIgnored private var turn: CGFloat = 0

    static let up: CGFloat = 28, down: CGFloat = 12

    public init() {}

    public func moved(to y: CGFloat, most: CGFloat, his: Bool) {
        let y = min(max(y, 0), max(most, 0))
        turn = min(turn, max(most, 0))
        guard y > height else { turn = y; return set(false) }
        guard his else { turn = y; return }
        turn = away ? max(turn, y) : min(turn, y)
        if away ? turn - y > Self.up : y - turn > Self.down { turn = y; set(!away) }
    }

    private func set(_ on: Bool) { if away != on { away = on } }
}
