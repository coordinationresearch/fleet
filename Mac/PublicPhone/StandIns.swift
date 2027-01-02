import FleetPhoneKit
import SwiftUI

// Names the shared screens use whose own code this app doesn't have. Each does nothing, or the one thing said here.

/// Where a tapped row goes: its session in the ParaDev app. That's all a tap can do.
@MainActor @Observable final class SessionNav {
    static let shared = SessionNav()

    /// The sessions the list shows, in order.
    @ObservationIgnored var listed: [SessionTarget] = []
    /// The last tap found no ParaDev app on this iPhone.
    var needsParaDev = false

    func open(_ target: SessionTarget?, model: Model, run: SessionOrder? = nil, among: [String] = [], isTap: Bool = false) {
        guard let target else { return }
        if isTap { Haptic.jump.play() }
        Opens.session(target).go { [self] in if !$0 { needsParaDev = true } }
    }
}

extension View {
    /// The mark on the row of a session open beside the list. Nothing opens beside this one.
    func marksOpen(_ ws: String, _ card: String, in space: String, brought: @escaping (String, CGRect?) -> Void) -> some View { self }

    /// A held row's menu, whose every item acts on the session.
    func sessionMenu(_ row: WorkspaceRow, _ target: SessionTarget, model: Model) -> some View { self }
}

/// Projects' pictures. There are none, so `ProjectTile` draws its letter.
@MainActor final class PictureShelf {
    struct Picture {
        let image: Image
        let isTile: Bool
    }

    func picture(_ hash: String, pixels: Int) -> Picture? { nil }
    func want(_ hash: String, pixels: Int) {}
}

/// Which side of the Inbox shows. This one has only the list.
struct InboxSwap {
    let listing = true
}
