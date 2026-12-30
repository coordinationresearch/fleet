import Charts
import SwiftUI

/// The corners of every bar the suite draws: the menu bar items, the popovers, the iPhone app and its widgets.
/// `scripts/bar_check.py` refuses a chart bar with corners of its own (docs/adr/the-app.md, "Bars have two shapes").
///
/// A chart's columns and any other block are this shape: 2 pt, less where a side is under 6 pt, so a 3 pt bar isn't a
/// pill. A meter, one thin bar filled from the left, is a `Capsule`. A stack's parts are each this shape in a chart; a
/// stack too thin for that, as in a header or the menu bar, is cut to it whole.
nonisolated struct BarShape: Shape {
    static let radius: CGFloat = 2

    static func corner(_ side: CGFloat) -> CGFloat { min(radius, max(0, side) / 3) }

    func path(in rect: CGRect) -> Path {
        Path(roundedRect: rect, cornerRadius: Self.corner(min(rect.width, rect.height)))
    }
}

extension ChartContent {
    /// A chart bar's corners.
    func barCorners() -> some ChartContent { clipShape(BarShape()) }
}
