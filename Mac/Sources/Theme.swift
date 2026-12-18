#if os(macOS)
import AppKit
#endif
import Charts
import SwiftUI

enum Theme {
    static let green = Color(nsColor: .systemGreen)
    static let amber = Color(nsColor: .systemOrange)
    static let red = Color(nsColor: .alertRed)
    static let session = Color(nsColor: .systemTeal)
    /// Fable: its part of Spend's bars and each Claude account's Fable limit. Indigo, since purple is to-land.
    static let fable = Color(nsColor: .systemIndigo)
    static let claude = Color(nsColor: .systemBlue)
    /// Codex, and wired memory beside the app's blue: teal, since Fleet draws no purple.
    static let codex = Color(nsColor: .systemTeal)
    /// Quota that expired unused on Spend by day: light grey that reads on the dark popover.
    static let unused = Color(nsColor: .systemGray).opacity(0.9)
    static let track = Color.primary.opacity(0.12)
    static let raised = Color.primary.opacity(0.06)

    /// Each popover's headline: one big value, a label beside it, a chip at the right.
    static let hero = Font.system(size: 30, weight: .bold, design: .rounded)
    static let heroLabel = Font.title3.weight(.medium)

    /// A color that moves with the value: green at 0, yellow at 1/3, amber at 2/3, red at 1, blended between and clamped
    /// outside. The range tiles use it so a tile's color says how high its number is, not just which side of a line.
    static func heat(_ x: Double) -> Color {
        let x = min(max(x, 0), 1)
        #if os(macOS)
        return Color(nsColor: NSColor(name: nil) { appearance in
            // A yellow stop between green and orange: blending those two directly passes through olive.
            let stops: [NSColor] = [.systemGreen, .systemYellow, .systemOrange, .alertRed]
            let at = x * Double(stops.count - 1), i = min(Int(at), stops.count - 2)
            let (a, b, f) = (stops[i], stops[i + 1], at - Double(i))
            var out = a
            appearance.performAsCurrentDrawingAppearance {
                out = a.usingColorSpace(.sRGB)?.blended(withFraction: f, of: b.usingColorSpace(.sRGB) ?? b) ?? a
            }
            return out
        })
        #else
        let stops: [PlatformColor] = [.systemGreen, .systemYellow, .systemOrange, .alertRed]
        let at = x * Double(stops.count - 1), i = min(Int(at), stops.count - 2)
        return Color(nsColor: stops[i].blended(withFraction: at - Double(i), of: stops[i + 1]) ?? stops[i])
        #endif
    }

    /// Amber at level 1, red at 2 and above.
    static func level(_ level: Int) -> Color { level >= 2 ? red : amber }

    /// Green while a sub has room, red once it's spent.
    static func color(_ s: Sub.Status) -> Color {
        s == .full ? red : green
    }
}

/// The headline every popover opens with, in one style: the big value, what it counts, and a chip at the right.
struct HeroLine<Trailing: View>: View {
    var value: String
    var valueColor: Color = .primary
    var label: String?
    var labelColor: Color = .primary
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(value).font(Theme.hero).monospacedDigit().foregroundStyle(valueColor)
            if let label {
                Text(label).font(Theme.heroLabel).monospacedDigit().foregroundStyle(labelColor).lineLimit(1).minimumScaleFactor(0.8)
            }
            Spacer(minLength: 4)
            trailing
        }
    }
}

/// The weekly bar: red for what's spent, green for what's left, a black
/// pace tick, an optional thin session bar above, and the Fable limit's thin indigo bar below.
struct UsageBar: View {
    var sub: Sub
    var body: some View {
        VStack(spacing: 3) {
            if let s = sub.sessionUsed {
                bar(s, color: Theme.session, height: 3)
            }
            split(sub.weekUsed, height: 6)
                .overlay(alignment: .leading) {
                    if let pace = sub.pace {
                        GeometryReader { g in
                            RoundedRectangle(cornerRadius: 1).fill(.black)
                                .frame(width: 2, height: 12)
                                .offset(x: g.size.width * pace / 100 - 1, y: -3)
                        }
                    }
                }
            if let f = sub.fableUsed {
                bar(f, color: Theme.fable, height: 3)
            }
        }
    }

    private func split(_ used: Double, height: CGFloat) -> some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.green)
                Capsule().fill(Theme.red).frame(width: g.size.width * min(max(used, 0), 100) / 100)
            }
        }
        .frame(height: height)
    }

    private func bar(_ value: Double, color: Color, height: CGFloat) -> some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.track)
                Capsule().fill(color).frame(width: g.size.width * min(max(value, 0), 100) / 100)
            }
        }
        .frame(height: height)
    }
}


extension PlatformColor {
    /// Amber for menu bar text and tints: systemOrange is too pale on a light menu bar, so light mode gets a darker one.
    static let barAmber = dynamic("barAmber", light: PlatformColor(srgbRed: 0.80, green: 0.42, blue: 0, alpha: 1), dark: .systemOrange)
    /// Red for text and fills: Apple's Increase Contrast reds, since systemRed's dark #FF453A sank into a dark popover
    /// or menu bar over a warm wallpaper.
    static let alertRed = dynamic("alertRed", light: PlatformColor(srgbRed: 0.84, green: 0, blue: 0.08, alpha: 1),
                                  dark: PlatformColor(srgbRed: 1, green: 0.41, blue: 0.38, alpha: 1))
    /// Cloud sessions: yellow, which no Mac, repo or state uses, darkened on light backgrounds where systemYellow washes out.
    static let cloudYellow = dynamic("cloudYellow", light: PlatformColor(srgbRed: 0.85, green: 0.65, blue: 0, alpha: 1), dark: .systemYellow)
}

#if os(macOS)
extension NSImage {
    /// Every menu bar item draws at this multiple of its design size.
    static let barScale: CGFloat = 1.15

    /// A menu bar image: `draw` works in design points, and the image comes out `barScale` times larger.
    static func bar(_ size: NSSize, draw: @escaping (NSRect) -> Bool) -> NSImage {
        let s = barScale
        return NSImage(size: NSSize(width: ceil(size.width * s), height: ceil(size.height * s)), flipped: false) { _ in
            NSGraphicsContext.current?.cgContext.scaleBy(x: s, y: s)
            return draw(NSRect(origin: .zero, size: size))
        }
    }
}
#endif

/// A y-axis that tops out just above the data with 4 or 5 gridlines, instead of Charts' own rounding,
/// which put a peak of 52 under a top of 100.
struct YScale: Equatable {
    var top: Double
    var ticks: [Double]

    /// The smallest 1, 2, 2.5 or 5 step (times a power of 10) that covers `peak` in 4 steps or fewer.
    /// `whole` keeps counts on whole-number steps.
    init(peak: Double, floor: Double = 4, whole: Bool = true) {
        let peak = max(peak, floor)
        let magnitude = pow(10, (log10(peak / 4)).rounded(.down))
        let step = [1, 2, 2.5, 5, 10].map { $0 * magnitude }
            .first { $0 * 4 >= peak && (!whole || $0 == $0.rounded()) } ?? magnitude * 10
        let n = Int((peak / step - 1e-9).rounded(.up))
        top = Double(n) * step
        ticks = (0...n).map { Double($0) * step }
    }

    var domain: ClosedRange<Double> { 0...top }
}

/// A date axis label centered on its gridline. Swift Charts puts a date label's leading edge on the line whatever
/// its anchor (and hides one in a zero-width frame), so the label is a 60 pt frame drawn half its width to the left.
enum CenteredDateLabel {
    static func mark(_ v: AxisValue, _ format: Date.FormatStyle) -> some AxisMark {
        AxisValueLabel(centered: false, horizontalSpacing: 0) {
            if let d = v.as(Date.self) { Text(d, format: format).fixedSize().frame(width: 60).offset(x: -30) }
        }
    }
}
