import Foundation

/// Every web page the app opens. Each is fixed here, and none carries anything about the person or their Mac.
public enum Address: String, CaseIterable, Sendable {
    case privacy = "https://fleet.coordination.inc/privacy"
    case guide = "https://fleet.coordination.inc/install"
    /// ParaDev's page in the App Store.
    case paraDev = "https://apps.apple.com/app/id6788926383"

    public var url: URL? { URL(string: rawValue) }

    /// Where the Mac app is, to type on the Mac. The phone only shows it.
    public static let download = "fleet.coordination.inc/download"
}
