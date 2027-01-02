import SwiftUI


/// A keyboard shortcut as keycaps, one per key, the same everywhere the
/// launcher shows one: "⌘⌃P" is three caps, and a word such as
/// "esc" or "Space" is one (`caps(_:)`), with ⌘ first (`commandFirst(_:)`),
/// and a run such as "⌘1–⌘0" is its two ends' caps with a dash between
/// (`runs(_:)`). Each cap is 15 pt tall and at
/// least as wide, 3 pt of room either side of its key, with a 1-pt rim at
/// 18% of the text's color, a fill at 6%, and the key at 80% in 9.5-pt
/// medium, 2 pt from the next cap. They take the color of what they sit
/// in, so on a prominent button's white text they're white; `onAccent`
/// fills them more there. `idle` dims
/// them, for a key that answers from somewhere else than where the
/// keyboard is now. `small` draws them 13 pt tall with 8.5-pt keys, for a
/// small badge. Every keycap is drawn here.
public struct KeyCaps: View {
    let keys: String
    let idle: Bool
    let size: Size
    @Environment(\.keyCapsOnAccent) private var onAccent

    /// How big the caps are.
    public enum Size: Sendable {
        /// 15 pt tall, 9.5-pt keys: buttons, hints, and cards.
        case regular
        /// 13 pt tall, 8.5-pt keys: inside a small badge.
        case small

        var height: CGFloat { self == .regular ? 15 : 13 }
        var key: CGFloat { self == .regular ? 9.5 : 8.5 }
        var room: CGFloat { self == .regular ? 3 : 2.5 }
        var corner: CGFloat { self == .regular ? 4 : 3.5 }
    }

    public init(_ keys: String, idle: Bool = false, size: Size = .regular) {
        self.keys = keys
        self.idle = idle
        self.size = size
    }

    /// The gap from a button's or a hint's words to its caps.
    public static let gap: CGFloat = 6

    /// One cap per key: each character but a space, a letter followed by
    /// lowercase letters is a word, one key ("esc", "Space", "Tab"), and F
    /// followed by digits is a function key ("F13").
    nonisolated public static func caps(_ keys: String) -> [String] {
        let characters = Array(commandFirst(keys))
        var caps: [String] = []
        var index = 0
        while index < characters.count {
            let character = characters[index]
            var end = index + 1
            if character == "F", end < characters.count, characters[end].isASCII, characters[end].isNumber {
                // A function key, F1 to F20, is one key.
                while end < characters.count, characters[end].isASCII, characters[end].isNumber { end += 1 }
            } else if character.isASCII, character.isLetter {
                while end < characters.count, characters[end].isASCII, characters[end].isLowercase { end += 1 }
            }
            if character != " " { caps.append(String(characters[index..<end])) }
            index = end
        }
        return caps
    }

    /// `keys` with ⌘ first, then ⌃, ⌥, and ⇧, as "⌘⌃P" for macOS's
    /// "⌃⌘P", so a shortcut reads
    /// from the key held most. Only the modifiers before the key move.
    nonisolated public static func commandFirst(_ keys: String) -> String {
        let order: [Character] = ["⌘", "⌃", "⌥", "⇧"]
        let modifiers = keys.prefix { order.contains($0) }
        let sorted = modifiers.sorted { order.firstIndex(of: $0)! < order.firstIndex(of: $1)! }
        return String(sorted) + keys.dropFirst(modifiers.count)
    }

    /// A run of keys' two ends, as "⌘1" and "⌘0" for "⌘1–⌘0", which draw
    /// as caps with a dash between, or `keys` alone.
    nonisolated public static func runs(_ keys: String) -> [String] {
        let ends = keys.split(separator: "–", maxSplits: 1).map(String.init)
        return ends.count == 2 ? ends : [keys]
    }

    /// What VoiceOver says for `keys`, as "Command Control P", and
    /// "Command 1 to Command 0" for a run.
    nonisolated public static func spoken(_ keys: String) -> String {
        runs(keys).map { caps($0).map { names[$0] ?? $0 }.joined(separator: " ") }.joined(separator: " to ")
    }

    nonisolated private static let names: [String: String] = [
        "⌘": "Command", "⌃": "Control", "⌥": "Option", "⇧": "Shift", "↩": "Return", "⏎": "Return", "⇥": "Tab",
        "⌫": "Delete", "⎋": "Escape", "esc": "Escape", "↑": "Up Arrow", "↓": "Down Arrow", "←": "Left Arrow", "→": "Right Arrow",
    ]

    public var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(Self.runs(keys).enumerated()), id: \.offset) { index, run in
                // The dash between a run's ends, at the keys' size.
                // ui-ok system-font-size: matches the caps' fixed 9.5-pt keys
                if index > 0 { Text(verbatim: "–").font(.system(size: size.key, weight: .medium)).opacity(0.8) }
                HStack(spacing: 2) {
                    ForEach(Array(Self.caps(run).enumerated()), id: \.offset) { _, key in
                        cap(key)
                    }
                }
            }
        }
        .fixedSize()
        .opacity(idle ? 0.6 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.spoken(keys))
    }

    /// How far a key's glyph moves down to look centered in its cap. ↩
    /// draws its ink 1.4 pt above the cap's middle where other keys sit
    /// 0.4 pt above, so it read as too high; 1 pt puts it level with them.
    nonisolated static func drop(_ key: String) -> CGFloat {
        key == "↩" ? 1 : 0
    }

    private func cap(_ key: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: size.corner)
        return Text(verbatim: key)
            .font(.system(size: size.key, weight: .medium))
            .monospacedDigit()
            .offset(y: Self.drop(key))
            .opacity(onAccent ? 1 : 0.8)
            .lineLimit(1)
            .padding(.horizontal, size.room)
            .frame(minWidth: size.height, minHeight: size.height, maxHeight: size.height)
            .background(.foreground.opacity(onAccent ? 0.18 : 0.06), in: shape)
            .overlay(shape.strokeBorder(.foreground.opacity(onAccent ? 0.2 : 0.18), lineWidth: 1))
    }
}

extension EnvironmentValues {
    /// Whether keycaps sit on an accent or prominent fill, as a prominent
    /// button's, where they fill more.
    @Entry public var keyCapsOnAccent = false
}

extension View {
    /// Keycaps inside draw for an accent or prominent fill.
    public func keyCapsOnAccent(_ isOn: Bool = true) -> some View {
        environment(\.keyCapsOnAccent, isOn)
    }
}
