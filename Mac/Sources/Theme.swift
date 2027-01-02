#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Charts
import SwiftUI

/// Fleet's palette: the one file that says which color a meaning has, on the Mac and in FleetKit on the iPhone. A view
/// uses a meaning's name, at full strength unless it fades one itself. `scripts/palette_check.py` fails on a stock
/// color or a color literal anywhere else, so a color that's missing gets a name here first.
enum Theme {
    /// The name of a choice beside the picked one.
    #if os(macOS)
    static let unpicked = Color.secondary.opacity(0.6)
    #else
    static let unpicked = Color.primary.opacity(0.7)
    #endif
    /// Went through, or fine.
    static let green = Color(nsColor: .barGreen)
    /// A warning.
    static let amber = Color(nsColor: .warning)
    /// A failure, or what stops work.
    static let red = Color(nsColor: .alertRed)

    /// The same four as a graph's mark: a bar, a line, a band or its key. On the iPhone's light pages the colors above are
    /// dark enough to read as small words, 4.7 to 1 on white, so a mark takes Apple's bright one
    ///. On the Mac, and in the dark, a mark and a word are one color.
    static let greenMark = Color(nsColor: .greenMark)
    static let amberMark = Color(nsColor: .amberMark)
    static let redMark = Color(nsColor: .redMark)
    static let codexMark = Color(nsColor: .codexMark)
    /// A color a view was handed, as a mark. Any other color, and one already faded, is itself.
    static func mark(_ color: Color) -> Color {
        color == green ? greenMark : color == amber ? amberMark : color == red ? redMark : color == codex ? codexMark : color
    }

    /// An agent at work.
    static let working = Color(nsColor: .working)
    /// Waiting on the user, and the sessions they started. Its own name beside `cloud`, which draws the same yellow.
    static let attention = Color(nsColor: .cloudYellow)
    /// Waiting for a machine: silver, so it reads as neither a state nor a Mac.
    static let compute = Color(nsColor: .compute)
    /// Waiting for tokens.
    static let tokens = Color(nsColor: .tokens)
    /// GPU in the two-hour load lines, where the CPU beside it can be blue, amber or red.
    static let gpu = Color(nsColor: .greenMark)

    /// Cloud sessions.
    static let cloud = Color(nsColor: .cloudYellow)
    /// Sessions by who runs them, beside `attention` for the user's own.
    static let subagent = Color(nsColor: .systemMint)
    static let unattended = Color(nsColor: .systemBlue)
    /// Spend-down's runs, in Spend's split by who started it. Not `Color.pink`: in the iPhone's menu that ignores
    /// `opacity`, so it stayed bright beside the dimmed columns.
    static let spendDown = Color(nsColor: .systemPink)
    /// Power coming in from the adapter.
    static let adapter = Color(nsColor: .systemYellow)
    /// The battery saver's Out banner.
    static let saverOut = Color(nsColor: .saverOut)
    /// What has no color of its own: Later, Other, a series that isn't the point.
    static let neutral = Color(nsColor: .neutral)
    /// Past red on a graph that heats up.
    static let deepRed = Color(red: 0.6, green: 0.03, blue: 0.1)
    /// White in light and dark: text on a fill, a line over bars, a lit button.
    static let onFill = Color.white
    /// Black in light and dark: a pace tick, text on yellow, a shadow, a pressed button.
    static let ink = Color.black
    /// Where a far Mac's picture leaves room in its window, and behind that window's notices.
    static let letterbox = Color.black

    static let session = Color(nsColor: .systemTeal)
    /// Fable: its part of Spend's bars and each Claude account's Fable limit.
    static let fable = Color(nsColor: .systemIndigo)
    static let claude = Color(nsColor: .systemBlue)
    /// An account's use in the last 2 hours: yellow, which stands out between the bar's red and green.
    static let used2h = Color(nsColor: .cloudYellow)
    /// Codex, and wired memory beside the app's blue: teal, since Fleet draws no purple.
    static let codex = Color(nsColor: .codex)
    /// Quota that expired unused on Spend by day: light grey that reads on the dark popover.
    static let unused = Color(nsColor: .systemGray).opacity(0.9)
    static let track = Color.primary.opacity(0.12)
    static let raised = Color.primary.opacity(0.06)


    /// Each popover's headline: one big value, a label beside it, a chip at the right.
    static let hero = Font.system(size: 30, weight: .bold, design: .rounded)
    static let heroLabel = Font.title3.weight(.medium)

    /// A color that moves with the value: green at 0, yellow at 1/3, amber at 2/3, red at 1, blended between and clamped
    /// outside. The range tiles use it so a tile's color says how high its number is, not just which side of a line.
    /// `mark` is for a bar beside the number, which is a word.
    static func heat(_ x: Double, mark: Bool = false) -> Color {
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
        let stops: [PlatformColor] = mark ? [.greenMark, .cloudYellow, .amberMark, .redMark] : [.barGreen, .heatYellow, .warning, .alertRed]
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
    /// Points left that expire at the last 24 hours' pace, drawn at the end of what's left.
    var expiring = 0.0
    var body: some View {
        VStack(spacing: 3) {
            if let s = sub.sessionUsed {
                bar(s, color: Theme.session, height: 3)
            }
            split(sub.weekUsed, height: 6)
                .overlay(alignment: .leading) {
                    if let pace = sub.pace {
                        GeometryReader { g in
                            RoundedRectangle(cornerRadius: 1).fill(Theme.ink)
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
                Capsule().fill(Theme.greenMark)
                if expiring > 0 {
                    let w = g.size.width * min(expiring, 100 - used) / 100
                    Rectangle().fill(Theme.amberMark).frame(width: w).offset(x: g.size.width - w)
                }
                Capsule().fill(Theme.redMark).frame(width: g.size.width * min(max(used, 0), 100) / 100)
                // What the last 2 hours used, at the end of what's used.
                // Nothing on a week just reset: that use was the last week's.
                if let recent = sub.used2h, used > 0 {
                    let w = max(2, g.size.width * min(recent, used) / 100)
                    Rectangle().fill(Theme.used2h).frame(width: w).offset(x: max(0, g.size.width * min(used, 100) / 100 - w))
                }
            }
            .clipShape(Capsule())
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

extension View {
    /// The Mac's own second and third grays are for a plain popover, and too faint over the iPhone's pictures.
    @ViewBuilder func pictureGrays() -> some View {
        #if os(macOS)
        self
        #else
        foregroundStyle(Color.primary, Color.primary.opacity(0.72), Color.primary.opacity(0.62))
        #endif
    }
}

extension ShapeStyle where Self == HierarchicalShapeStyle {
    /// The label beside a small number: the third gray in the Mac's popover, the second over the iPhone's pictures.
    static var smallLabel: HierarchicalShapeStyle {
        #if os(macOS)
        .tertiary
        #else
        .secondary
        #endif
    }
}

extension PlatformColor {
    /// A color with one value on a light background and another on a dark one.
    static func dynamic(_ name: String, light: PlatformColor, dark: PlatformColor) -> PlatformColor {
        #if os(macOS)
        return NSColor(name: name) { a in a.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light }
        #else
        return UIColor { $0.userInterfaceStyle == .dark ? dark : light }
        #endif
    }
}

/// The palette's AppKit side, for the menu bar's drawing and what it shares with the popovers.
extension PlatformColor {
    static let working = PlatformColor.systemBlue
    static let compute = dynamic("compute", light: PlatformColor(srgbRed: 0.48, green: 0.48, blue: 0.48, alpha: 1),
                                 dark: PlatformColor(srgbRed: 0.79, green: 0.79, blue: 0.79, alpha: 1))
    static let tokens = PlatformColor.systemMint
    #if os(macOS)
    static let warning = PlatformColor.systemOrange
    static let barGreen = PlatformColor.systemGreen
    #else
    /// On the iPhone's light pages Apple's are too pale to read as small words: 2 to 1. These are its `Palette`'s own.
    static let warning = dynamic("warning", light: PlatformColor(srgbRed: 184 / 255, green: 88 / 255, blue: 0 / 255, alpha: 1), dark: .systemOrange)
    static let barGreen = dynamic("barGreen", light: PlatformColor(srgbRed: 0 / 255, green: 133 / 255, blue: 49 / 255, alpha: 1), dark: .systemGreen)
    #endif
    /// The menu bar's failures and stops, as a fill or a tint.
    static let barRed = PlatformColor.systemRed
    static let neutral = PlatformColor.systemGray
    #if os(macOS)
    /// A title bar's switch while it's on, as macOS's own are.
    static let switchedOn = PlatformColor.controlAccentColor
    #endif
    static let onFill = PlatformColor.white
    /// A batch landing, on the queue's Q.
    static let landing = PlatformColor.systemBlue
    /// Codex's share of the pool's bar.
    #if os(macOS)
    static let codex = PlatformColor.systemTeal
    #else
    static let codex = dynamic("codex", light: PlatformColor(srgbRed: 0 / 255, green: 126 / 255, blue: 151 / 255, alpha: 1), dark: .systemTeal)
    #endif

    /// The Macs tile's and graphs' CPU and GPU, and memory: teal, so orange and red on a bar always mean a warning
    ///.
    static let cpu = PlatformColor(srgbRed: 77 / 255, green: 160 / 255, blue: 255 / 255, alpha: 1)
    static let gpu = PlatformColor(srgbRed: 48 / 255, green: 192 / 255, blue: 80 / 255, alpha: 1)
    static let memory = PlatformColor.systemTeal
    /// The tile of a Mac that doesn't answer.
    static let tileOff = PlatformColor.gray.withAlphaComponent(0.18)

    /// The battery icon while a charge limit holds it or it drains on the adapter.
    static let batteryHeld = PlatformColor.systemOrange
    /// The battery saver's modes: Apple's Low Power yellow for Out, blue for Check-in.
    static let saverOut = PlatformColor.systemYellow
    #if os(macOS)
    /// Out's name and leaf, as words on the popover.
    static let saverOutMark = PlatformColor.systemYellow
    #else
    /// The iPhone's light pages are too bright for yellow words.
    static let heatYellow = dynamic("heatYellow", light: PlatformColor(srgbRed: 155 / 255, green: 106 / 255, blue: 0 / 255, alpha: 1), dark: .systemYellow)
    static let saverOutMark = heatYellow
    #endif
    static let saverCheckIn = PlatformColor.systemBlue
    /// On Out's yellow: near-black, and at the 20% warning a dark red, about 5:1, where the usual amber would vanish.
    static let saverInk = PlatformColor(white: 0, alpha: 0.88)
    static let saverWarnInk = PlatformColor(srgbRed: 0xA8 / 255.0, green: 0x20 / 255.0, blue: 0x0D / 255.0, alpha: 1)

    /// A project with no color of its own: Other's, then the spares for one that makes a chart's top three, lime and sand.
    /// Mint and cyan until 2026-12-29, which read as Other's teal beside it (ProjectColorTests keeps them apart).
    static let projectOther = PlatformColor.systemTeal
    static let projectSpares: [PlatformColor] = [
        dynamic("projectLime", light: PlatformColor(srgbRed: 0.45, green: 0.50, blue: 0.05, alpha: 1),
                dark: PlatformColor(srgbRed: 0.78, green: 0.88, blue: 0.29, alpha: 1)),
        dynamic("projectSand", light: PlatformColor(srgbRed: 0.68, green: 0.60, blue: 0.44, alpha: 1),
                dark: PlatformColor(srgbRed: 0.95, green: 0.89, blue: 0.76, alpha: 1)),
    ]

    /// A Mac's or a project's own color: hosts.json's named colors (green, teal, …) or #rrggbb, grey for anything else.
    /// The files choose these, so every name they may use is here.
    static func named(_ name: String?) -> PlatformColor {
        switch name?.lowercased() ?? "" {
        case "green": return .systemGreen
        case "teal": return .systemTeal
        case "blue": return .systemBlue
        case "indigo": return .systemIndigo
        case "purple": return .systemPurple
        case "pink": return .systemPink
        case "red": return .systemRed
        case "orange": return .systemOrange
        case "yellow": return .systemYellow
        case "mint": return .systemMint
        case "cyan": return .systemCyan
        case "brown": return .systemBrown
        case let s where s.hasPrefix("#") && s.count == 7:
            guard let v = Int(s.dropFirst(), radix: 16) else { return .systemGray }
            return PlatformColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
        default: return .systemGray
        }
    }

    /// Amber for menu bar text and tints: systemOrange is too pale on a light menu bar, so light mode gets a darker one.
    static let barAmber = dynamic("barAmber", light: PlatformColor(srgbRed: 0.80, green: 0.42, blue: 0, alpha: 1), dark: .systemOrange)
    /// Red for text and fills: Apple's Increase Contrast reds, since systemRed's dark #FF453A sank into a dark popover
    /// or menu bar over a warm wallpaper.
    #if os(macOS)
    private static let lightRed = PlatformColor(srgbRed: 0.84, green: 0, blue: 0.08, alpha: 1)
    #else
    private static let lightRed = PlatformColor(srgbRed: 226 / 255, green: 32 / 255, blue: 28 / 255, alpha: 1)
    #endif
    static let alertRed = dynamic("alertRed", light: lightRed,
                                  dark: PlatformColor(srgbRed: 1, green: 0.41, blue: 0.38, alpha: 1))
    /// Green, amber, red and Codex's teal as a graph's mark (`Theme.greenMark`).
    #if os(macOS)
    static let greenMark = barGreen, amberMark = warning, redMark = alertRed, codexMark = codex
    #else
    static let greenMark = dynamic("greenMark", light: PlatformColor(srgbRed: 52 / 255, green: 199 / 255, blue: 89 / 255, alpha: 1), dark: barGreen)
    static let amberMark = dynamic("amberMark", light: PlatformColor(srgbRed: 1, green: 149 / 255, blue: 0, alpha: 1), dark: warning)
    static let redMark = dynamic("redMark", light: PlatformColor(srgbRed: 1, green: 59 / 255, blue: 48 / 255, alpha: 1), dark: alertRed)
    static let codexMark = dynamic("codexMark", light: PlatformColor(srgbRed: 48 / 255, green: 176 / 255, blue: 199 / 255, alpha: 1), dark: codex)
    #endif
    /// Gold for Cloud and attention, darkened on light backgrounds where systemYellow washes out.
    static let cloudYellow = dynamic("cloudYellow", light: PlatformColor(srgbRed: 0.85, green: 0.65, blue: 0, alpha: 1), dark: .systemYellow)
}

#if os(macOS)
extension NSColor {
    /// This color at `opacity` of its own, still following the appearance it draws in: withAlphaComponent on labelColor
    /// fixes it to the app's appearance, which drew the % white on a light menu bar.
    func faded(_ opacity: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            var resolved = self
            appearance.performAsCurrentDrawingAppearance { resolved = self.usingColorSpace(.sRGB) ?? self }
            return resolved.withAlphaComponent(resolved.alphaComponent * opacity)
        }
    }
}
#else
// AppKit's color calls that the palette uses, on UIKit's type.
extension UIColor {
    convenience init(srgbRed red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) {
        self.init(red: red, green: green, blue: blue, alpha: alpha)
    }

    /// `fraction` of the way from this color to `other`, in sRGB, resolved for the light or dark trait it draws in.
    func blended(withFraction fraction: CGFloat, of other: UIColor) -> UIColor? {
        UIColor { traits in
            var a = (r: CGFloat(0), g: CGFloat(0), b: CGFloat(0), a: CGFloat(0)), b = a
            guard self.resolvedColor(with: traits).getRed(&a.r, green: &a.g, blue: &a.b, alpha: &a.a),
                  other.resolvedColor(with: traits).getRed(&b.r, green: &b.g, blue: &b.b, alpha: &b.a) else { return self }
            let f = min(max(fraction, 0), 1)
            return UIColor(red: a.r + (b.r - a.r) * f, green: a.g + (b.g - a.g) * f, blue: a.b + (b.b - a.b) * f,
                           alpha: a.a + (b.a - a.a) * f)
        }
    }
}
#endif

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
