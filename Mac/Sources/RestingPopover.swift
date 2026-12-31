#if os(macOS)
import AppKit

/// An item's popover. Closed, a plain NSPopover keeps its window, and SwiftUI goes on laying out and drawing the content
/// there at every reading, as if it were open: 14 to 18% of a core on the daily Mac, against 1% before any popover had
/// opened. This one lets go of its content a minute after it closes and takes the same one back as it
/// opens, so a row left open stays open.
final class RestingPopover: NSPopover {
    /// How long a closed popover stays ready: 29% of reopenings come within a minute of the close.
    static let readyFor: TimeInterval = 60

    private var resting: NSViewController?
    private var timer: Timer?

    /// Leaves a field he was typing in, which sends what he typed as the popover closes and not when it lets go of the field.
    func endTyping() {
        guard let window = contentViewController?.view.window, (window.firstResponder as? NSText)?.isEditable == true else { return }
        window.makeFirstResponder(nil)
    }

    /// Lets go of the content `after` seconds from now, unless the popover is up by then.
    func restLater(after: TimeInterval = RestingPopover.readyFor) {
        timer?.invalidate()
        let t = Timer(timeInterval: after, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.rest() } }
        t.tolerance = after / 10
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func rest() {
        timer = nil
        guard !isShown, let content = contentViewController else { return }
        resting = content
        contentViewController = nil
    }

    /// Takes the content back, before the popover is sized and shown.
    func wake() {
        timer?.invalidate()
        timer = nil
        guard let content = resting else { return }
        resting = nil
        contentViewController = content
    }
}
#endif
