import Charts
import SwiftUI

/// The corners of every bar the suite draws: the menu bar items, the popovers, the iPhone app and its widgets.
/// `scripts/bar_check.py` refuses a chart bar with corners of its own (docs/adr/the-app.md, "Bars have two shapes").
///
/// A chart's columns and any other block are this shape: 2 pt, less where a side is under 6 pt, so a 3 pt bar isn't a
/// pill. A meter, one thin bar filled from the left, is a `Capsule`. A stack is one bar: its outline has the corners, and its
/// colors meet in straight lines.
nonisolated struct BarShape: Shape {
    static let radius: CGFloat = 2

    static func corner(_ side: CGFloat) -> CGFloat { min(radius, max(0, side) / 3) }

    func path(in rect: CGRect) -> Path {
        Path(roundedRect: rect, cornerRadius: Self.corner(min(rect.width, rect.height)))
    }
}

extension ChartContent {
    /// The corners of a chart bar of one color.
    func barCorners() -> some ChartContent { clipShape(BarShape()) }

    /// The corners of a chart's stacks. `whole` draws each stack again as one bar with `.barCorners()`, from `yStart` to
    /// `yEnd` (a bar with only `y` would stack on the colors), and the colors show only inside it.
    func stackCorners<Whole: ChartContent>(@ChartContentBuilder _ whole: () -> Whole) -> some ChartContent {
        // Charts rounds a bar a little by itself, which would show where the colors meet.
        cornerRadius(0).mask(content: whole)
    }
}
