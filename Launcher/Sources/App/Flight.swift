import SwiftUI

/// On Return the launch toast itself starts as the prompt's row, lifts off the panel, which fades under it, and flies
/// up to its place under the notch, the prompt giving way to its words. One sheet of glass goes the whole way: a card
/// that handed over to a toast at the end lay on it for a tenth of a second, which flashed light and put a glow behind
/// the words.
enum Flight {
    static let duration: TimeInterval = 0.4
    /// How long the glass sits over the panel before it leaves. New glass takes about three frames to reach the
    /// screen, and closing the panel sooner left nothing there for them.
    static let lift: TimeInterval = 0.06
    /// From when it leaves the panel to when it has surely landed, on a busy Mac too.
    static let landed = duration + 0.15
    /// Fast off the panel and slow into place.
    static let path = Animation.timingCurve(0.3, 0, 0.1, 1, duration: duration)
    /// The prompt goes first, then the toast's words come, so the two never show through each other.
    static let promptGoes = Animation.easeOut(duration: duration * 0.25).delay(duration * 0.45)
    static let wordsCome = Animation.easeOut(duration: duration * 0.35).delay(duration * 0.65)

    /// The prompt's row in the panel, where the toast starts.
    struct Prompt {
        /// With the panel's line breaks in it: SwiftUI picks its own, and words jumped lines at lift-off.
        let text: String
        /// Its size in the panel, which steps down for a long one.
        let fontSize: CGFloat
        /// On the screen.
        let frame: CGRect
    }
}

/// The prompt as the panel shows it, scaled with the glass it's on. `width` is the glass's on this frame.
struct FlyingPrompt: View, Animatable {
    let prompt: Flight.Prompt
    var width: CGFloat

    var animatableData: CGFloat {
        get { width }
        set { width = newValue }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ParadevIcon().frame(height: Look.firstLineHeight)
            Text(prompt.text)
                .font(.system(size: prompt.fontSize))
                .fixedSize()
        }
        .font(Look.fieldFont)
        .padding(.horizontal, 20).padding(.vertical, Look.headerPadding)
        .frame(width: prompt.frame.width, height: prompt.frame.height, alignment: .topLeading)
        .scaleEffect(width / max(prompt.frame.width, 1), anchor: .leading)
        // The glass sets the layout, not this.
        .frame(width: 0, height: 0, alignment: .leading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
