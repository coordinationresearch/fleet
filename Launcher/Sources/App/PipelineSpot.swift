import AppKit
import LauncherCore

/// Where Fleet's Pipeline item is in the menu bar, for the urgent card to hang from. Fleet writes it down each time the
/// item moves or its popover opens or closes (`PipelineItemController.saveFrame`), so this needs no
/// Accessibility grant and asks nothing of Fleet.
enum PipelineSpot {
    private static let fleet = ThisBuild.fleetID
    private static let file = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/state/fleet/pipeline-item.json")

    /// Fleet posts this once it has written that its popover opened or closed. It carries nothing, since any app can post
    /// it: the file says what happened.
    static let popoverNotification = Notification.Name(ThisBuild.fleetID + ".pipeline-popover")

    /// What Fleet wrote down, nil unless the Fleet that wrote it still runs.
    static func item() -> PipelineItemFrame? {
        guard let data = try? Data(contentsOf: file), let item = PipelineItemFrame(data),
              NSRunningApplication(processIdentifier: item.pid)?.bundleIdentifier == fleet else { return nil }
        return item
    }

    static func card(on screen: NSScreen, width: CGFloat) -> CardSpot {
        func display(_ s: NSScreen) -> CardSpot.Display { .init(frame: s.frame, visible: s.visibleFrame) }
        return CardSpot.on(display(screen), item: item()?.frame, displays: NSScreen.screens.map(display), width: width)
    }
}
