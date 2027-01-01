import Foundation

public enum ListWidth {
    public static let least: CGFloat = 300
    public static let leastWithClock: CGFloat = 320
    public static let half = 0.5

    public static func range(wide: CGFloat, bar: CGFloat) -> ClosedRange<CGFloat> {
        let most = (wide - bar - (bar > 0 ? least : leastWithClock)).rounded()
        guard most > least else { return (wide / 2).rounded()...(wide / 2).rounded() }
        return least...most
    }

    public static func width(left: Double?, page: Bool, wide: CGFloat, bar: CGFloat) -> CGFloat {
        let range = range(wide: wide, bar: bar)
        guard let left else { return page ? range.upperBound : range.lowerBound }
        return min(max(left.rounded(), range.lowerBound), range.upperBound)
    }

    public static func width(share: Double, wide: CGFloat, bar: CGFloat) -> CGFloat {
        let range = range(wide: wide, bar: bar)
        return min(max((wide * share).rounded(), range.lowerBound), range.upperBound)
    }
}
