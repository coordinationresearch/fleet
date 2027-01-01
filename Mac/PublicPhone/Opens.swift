import FleetPhoneKit
import SwiftUI
import UIKit

/// Everything a tap can open outside the app. A session's link is made from its id alone, and only from an id of letters,
/// digits, "-" and "_". The web pages are fixed (`Address`).
enum Opens {
    case session(SessionTarget)
    case page(Address)
    /// Fleet's own page in iOS's Settings.
    case settings

    private var url: URL? {
        switch self {
        case .session(let target): target.link
        case .page(let page): page.url
        case .settings: URL(string: UIApplication.openSettingsURLString)
        }
    }

    /// `done` hears whether iOS had an app to open it with.
    func go(_ done: @escaping @MainActor @Sendable (Bool) -> Void = { _ in }) {
        guard let url else { return }
        UIApplication.shared.open(url, completionHandler: done)
    }
}
