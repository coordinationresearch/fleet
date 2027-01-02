import AppKit
import SwiftUI

/// The prompt: a plain-text NSTextView in a scroll view. It grows with the text
/// up to five lines at the full size, then steps its font down, to about 1.4x
/// the lines at 14 points, which fits about twice the text, and past that
/// scrolls with the wheel or trackpad. The launcher's key monitor takes Return,
/// the arrows, and Escape before the text view sees them.
struct PromptEditor: NSViewRepresentable {
    let text: String
    /// Where the caret goes when the text changes from outside, in UTF-16 units.
    let caret: Int
    /// Reports the text and the caret after each edit or caret move.
    let onEdit: (String, Int) -> Void
    /// The height the text takes, up to five full-size lines, for the parent's frame.
    @Binding var height: CGFloat
    let placeholder: String
    /// Each "@Name" that picks something, drawn in the accent color.
    var mentions: [NSRange] = []

    static let largest: CGFloat = 20
    static let smallest: CGFloat = 14
    static let maxLines: CGFloat = 5

    /// Five lines at the full size, the tallest the editor gets.
    static var maxHeight: CGFloat { lineHeight(largest) * maxLines }

    static func lineHeight(_ size: CGFloat) -> CGFloat {
        NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: size))
    }

    func makeCoordinator() -> Coordinator { Coordinator(onEdit: onEdit, height: $height) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.verticalScrollElasticity = .allowed

        let view = PromptTextView()
        view.isRichText = false
        // No Writing Tools button beside the caret.
        view.writingToolsBehavior = .none
        view.importsGraphics = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        view.font = .systemFont(ofSize: Self.largest)
        view.textColor = .labelColor
        view.placeholder = placeholder
        view.string = text
        view.delegate = context.coordinator
        view.onWidthChange = { [weak coordinator = context.coordinator] in coordinator?.fit() }
        scroll.documentView = view

        context.coordinator.scroll = scroll
        context.coordinator.view = view
        context.coordinator.fit()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.onEdit = onEdit
        context.coordinator.height = $height
        guard let view = context.coordinator.view else { return }
        view.placeholder = placeholder
        if view.string != text {
            // A completion or a reset, which says where the caret goes.
            context.coordinator.applying = true
            view.string = text
            view.setSelectedRange(NSRange(location: min(caret, (text as NSString).length), length: 0))
            context.coordinator.applying = false
            context.coordinator.fit()
        }
        tint(view)
    }

    private func tint(_ view: NSTextView) {
        guard let layout = view.layoutManager else { return }
        let whole = NSRange(location: 0, length: (view.string as NSString).length)
        layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: whole)
        for mention in mentions where NSMaxRange(mention) <= whole.length {
            layout.addTemporaryAttribute(.foregroundColor, value: NSColor.controlAccentColor, forCharacterRange: mention)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var onEdit: (String, Int) -> Void
        var height: Binding<CGFloat>
        weak var scroll: NSScrollView?
        weak var view: PromptTextView?
        /// True while SwiftUI sets the text, so the caret move isn't reported back during the update.
        var applying = false

        init(onEdit: @escaping (String, Int) -> Void, height: Binding<CGFloat>) {
            self.onEdit = onEdit
            self.height = height
        }

        func textDidChange(_ notification: Notification) {
            report()
            fit()
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            report()
        }

        private func report() {
            guard let view, !applying else { return }
            onEdit(view.string, view.selectedRange().location)
        }

        /// Picks the largest size from 20 down to 14 points whose text fits
        /// in five full-size lines, and the height that text takes.
        func fit() {
            guard let view, let container = view.textContainer, let layout = view.layoutManager,
                  view.bounds.width > 0 else { return }
            var size = PromptEditor.largest
            var used: CGFloat = 0
            while true {
                if view.font?.pointSize != size { view.font = .systemFont(ofSize: size) }
                layout.ensureLayout(for: container)
                used = max(layout.usedRect(for: container).height, PromptEditor.lineHeight(size))
                if used <= PromptEditor.maxHeight + 0.5 || size <= PromptEditor.smallest { break }
                size -= 1
            }
            let next = min(used, PromptEditor.maxHeight).rounded(.up)
            view.needsDisplay = true
            guard abs(next - height.wrappedValue) > 0.5 else { return }
            // Not during SwiftUI's update, which may be what called this.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.height.wrappedValue = next
                self.view?.scrollRangeToVisible(self.view?.selectedRange() ?? NSRange())
            }
        }
    }
}

/// The text view, with a placeholder and a report when its width changes.
final class PromptTextView: NSTextView {
    var placeholder = "" { didSet { if placeholder != oldValue { needsDisplay = true } } }
    var onWidthChange: (() -> Void)?

    /// The lines in view, broken where the view breaks them.
    var shownLines: String {
        guard let layout = layoutManager, let container = textContainer else { return string }
        layout.ensureLayout(for: container)
        let text = string as NSString
        var lines: [String] = []
        layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(forBoundingRect: visibleRect, in: container)) { rect, _, _, glyphs, _ in
            // A line scrolled mostly out of view isn't one the user sees.
            guard rect.midY >= self.visibleRect.minY, rect.midY <= self.visibleRect.maxY else { return }
            let line = text.substring(with: layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil))
            lines.append(line.trimmingCharacters(in: .newlines))
        }
        return lines.joined(separator: "\n")
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = abs(newSize.width - frame.width) > 0.5
        super.setFrameSize(newSize)
        if widthChanged { onWidthChange?() }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, let font else { return }
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: Look.placeholder]
        placeholder.draw(at: .zero, withAttributes: attributes)
    }

    override var isFlipped: Bool { true }
}
