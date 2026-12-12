import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// The seam between the Mac and iOS. Fleet's stores and views also build for iOS, so the AppKit calls a shared view
// makes go through here, and on the Mac each one is the call the views made before. Code that only the Mac runs
// sits under `#if os(macOS)` instead. `scripts/platform_check.py` fails on a bare `.help(`, `.onHover`,
// `.onContinuousHover`, `NSWorkspace` or `NSPasteboard` outside this file and those blocks.

#if os(macOS)
typealias PlatformColor = NSColor
typealias PlatformFont = NSFont
typealias PlatformImage = NSImage
#else
typealias PlatformColor = UIColor
typealias PlatformFont = UIFont
typealias PlatformImage = UIImage
#endif

enum Platform {
    /// Opens a link in the app that takes it: the browser, Screen Sharing, another app.
    @MainActor static func open(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }

    /// Puts text on the clipboard in place of what was there.
    @MainActor static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }

    /// Whether the Reduce Motion setting is on.
    @MainActor static var reduceMotion: Bool {
        #if os(macOS)
        return NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #else
        return UIAccessibility.isReduceMotionEnabled
        #endif
    }

    /// The tallest a popover's own scroll view grows: the screen less 40 pt on the Mac. On iOS the screen scrolls
    /// the popover's content, so there's no cap.
    @MainActor static var popoverMaxHeight: CGFloat {
        #if os(macOS)
        return (NSScreen.main?.visibleFrame.height ?? 900) - 40
        #else
        return .greatestFiniteMagnitude
        #endif
    }

    /// The size of body text, which SwiftUI's Text draws at by default. The phone draws the popovers at the smallest
    /// Dynamic Type size whatever the phone's own setting (Phone/PhoneFit.swift), so it measures at that size.
    @MainActor static var bodySize: CGFloat {
        #if os(macOS)
        return NSFont.systemFontSize
        #else
        return UIFont.preferredFont(forTextStyle: .body, compatibleWith: UITraitCollection(preferredContentSizeCategory: .extraSmall))
            .pointSize
        #endif
    }

    /// Whether the click being handled is the second of a double-click. iOS has none.
    @MainActor static var doubleClick: Bool {
        #if os(macOS)
        return NSApp.currentEvent?.clickCount == 2
        #else
        return false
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

#if !os(macOS)
// AppKit's spellings that shared code uses, on UIKit's types, so a view or color written on the Mac builds for iOS
// unchanged.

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

extension Color {
    init(nsColor: UIColor) { self.init(uiColor: nsColor) }
}

extension Image {
    init(nsImage: UIImage) { self.init(uiImage: nsImage) }
}

extension PrimitiveButtonStyle where Self == BorderlessButtonStyle {
    /// The Mac's link buttons: plain tinted text.
    static var link: BorderlessButtonStyle { .borderless }
}
#endif

// MARK: the phone's copy of a popover

extension EnvironmentValues {
    /// How much wider than its Mac width a popover lays out: 1 on the Mac. The phone lays each popover out wider,
    /// since iOS's text at its smallest runs about 10% larger than the Mac's, then scales the whole of it to the
    /// screen (Phone/PhoneFit.swift), so lines break where they do on the Mac. A fixed width that holds text (a row's
    /// label column, its numbers) grows by it too; one that holds only a graphic stays.
    @Entry var popoverWiden: CGFloat = 1
    /// Whether the popovers' controls run: the pickers, Stop, Shut down, Away's buttons, and the saver and charge
    /// buttons. Off on a copy of a popover with nowhere to send its presses, which shows them disabled.
    @Entry var controlsOn = true
    /// A demo screenshot on the phone opens the tip whose text starts with this, as a long press would.
    @Entry var demoTip: String?
    /// A demo screenshot on the phone opens this Mac's screen peek (by hosts.json key), as a long press would.
    @Entry var demoPeek: String?
    /// A demo screenshot on the phone opens this hover panel, as a long press would: "sub" (the first account's curve),
    /// "merge" (the newest Merged bar), "flow" (Flow's table), "cloud" (the first cloud session) or "sessions" (the
    /// newest Sessions slot).
    @Entry var demoPanel: String?
    /// How much the phone scales a popover down to fit the screen (Phone/PhoneFit.swift), which its hover panels
    /// draw at too; 1 on the Mac.
    @Entry var popoverScale: CGFloat = 1
}

// MARK: hover

extension View {
    /// A tooltip: `.help` on the Mac. On iOS a long press shows the text.
    func tip(_ text: LocalizedStringKey) -> some View {
        #if os(macOS)
        return help(text)
        #else
        return modifier(TipOnPress(text: Text(text)))
        #endif
    }

    /// A tooltip: `.help` on the Mac. On iOS a long press shows the text, and an empty one shows nothing.
    func tip<S: StringProtocol>(_ text: S) -> some View {
        #if os(macOS)
        return help(text)
        #else
        return modifier(TipOnPress(text: text.isEmpty ? nil : Text(text), key: String(text)))
        #endif
    }

    /// A tooltip: `.help` on the Mac. On iOS a long press shows the text.
    func tip(_ text: Text) -> some View {
        #if os(macOS)
        return help(text)
        #else
        return modifier(TipOnPress(text: text))
        #endif
    }

    /// The pointer resting on the view: `.onHover` on the Mac. On iOS a long press reports `true`, and nothing
    /// reports `false`: whatever the hover opened closes as a popover does, on a tap outside it.
    func linger(perform action: @escaping (Bool) -> Void) -> some View {
        #if os(macOS)
        return onHover(perform: action)
        #else
        return simultaneousGesture(LongPressGesture(minimumDuration: 0.4).onEnded { _ in action(true) })
        #endif
    }

    /// What a hover opens beside the view: a popover on the Mac. On the phone it opens over the screen as a small
    /// popover, drawn at the popover screen's own text size and scale (Phone/PhoneFit.swift's PhonePanel), and a tap
    /// outside it closes it.
    func panel<Panel: View>(isPresented: Binding<Bool>, arrowEdge: Edge, @ViewBuilder content: @escaping () -> Panel) -> some View {
        #if os(macOS)
        return popover(isPresented: isPresented, arrowEdge: arrowEdge, content: content)
        #else
        return modifier(PhonePanel(isPresented: isPresented, panel: content))
        #endif
    }

    /// The pointer moving over the view: `.onContinuousHover` on the Mac. On iOS a long press, then a drag, reports
    /// the finger's place as it moves; lifting it keeps the last place.
    func point(perform action: @escaping (HoverPhase) -> Void) -> some View {
        #if os(macOS)
        return onContinuousHover(perform: action)
        #else
        return gesture(LongPressGesture(minimumDuration: 0.3).sequenced(before: DragGesture(minimumDistance: 0)).onChanged { value in
            if case .second(true, let drag?) = value { action(.active(drag.location)) }
        })
        #endif
    }
}

#if !os(macOS)
/// A long press shows the tip's text in a small popover.
private struct TipOnPress: ViewModifier {
    let text: Text?
    /// The text as a string, when it came as one, for `demoTip`.
    var key: String?
    @State private var shown = false
    @Environment(\.demoTip) private var demoTip

    func body(content: Content) -> some View {
        if let text {
            content
                .simultaneousGesture(LongPressGesture(minimumDuration: 0.4).onEnded { _ in shown = true })
                .popover(isPresented: $shown) {
                    text.font(.caption).padding(10).presentationCompactAdaptation(.popover)
                }
                .task {
                    // A demo opens its tip once the screen has laid out, so the popover finds its place.
                    guard let demoTip, let key, key.hasPrefix(demoTip) else { return }
                    try? await Task.sleep(for: .seconds(1))
                    shown = true
                }
        } else {
            content
        }
    }
}
#endif
