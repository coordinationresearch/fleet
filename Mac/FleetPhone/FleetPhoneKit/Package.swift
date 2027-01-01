// swift-tools-version: 6.1
// The iPhone app's logic with no UIKit: what a reading says, and the order its rows go in. `swift test` runs it on the
// Mac, so the tests need no simulator.
import PackageDescription

let package = Package(
    name: "FleetPhoneKit",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [.library(name: "FleetPhoneKit", targets: ["FleetPhoneKit"])],
    targets: [
        .target(name: "FleetPhoneKit"),
        .testTarget(name: "FleetPhoneKitTests", dependencies: ["FleetPhoneKit"], resources: [.copy("SidebarExamples.json")]),
    ]
)
