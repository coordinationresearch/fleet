import AppKit
import SwiftUI

/// Numbers roll to their new value: each popover's root sets
/// SwiftUI's numeric text transition (`rollsNumbers()`), and each store sets
/// its new reading inside `rolling {}`, so every number that changes rolls
/// and every bar slides, in one quarter second. Not under Reduce Motion.
extension Animation {
    /// The roll: lands as `.snappy` does without its overshoot, and
    /// ends in 0.25 s, so nothing keeps redrawing after a reading lands.
    static var roll: Animation { .timingCurve(0.4, 0.6, 0.2, 1, duration: 0.25) }
}

@MainActor
func rolling(_ change: () -> Void) {
    if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
        change()
    } else {
        withAnimation(.roll, change)
    }
}

extension View {
    /// Text inside rolls its digits when a reading changes inside `rolling {}`.
    func rollsNumbers() -> some View { contentTransition(.numericText()) }
}
