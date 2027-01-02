import SwiftUI
import UIKit

@MainActor
enum Haptic {
    case step
    case jump
    case open
    case close
    case toggle
    case create

    func play() {
        switch self {
        case .step, .toggle: Self.selection.selectionChanged()
        case .jump, .close: Self.light.impactOccurred()
        case .open: Self.medium.impactOccurred()
        case .create: Self.heavy.impactOccurred()
        }
    }

    static func fold(opening: Bool) { (opening ? Haptic.open : .close).play() }

    private static let selection = UISelectionFeedbackGenerator()
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let medium = UIImpactFeedbackGenerator(style: .medium)
    private static let heavy = UIImpactFeedbackGenerator(style: .heavy)
}

extension Binding where Value: Sendable {
    @MainActor func plays(_ haptic: @escaping @MainActor (_ old: Value, _ new: Value) -> Haptic?) -> Binding {
        Binding(get: { wrappedValue }, set: { new, transaction in
            haptic(wrappedValue, new)?.play()
            self.transaction(transaction).wrappedValue = new
        })
    }
}

extension View {
    func sheetHaptic(_ isUp: Bool) -> some View {
        onChange(of: isUp) { if isUp { Haptic.open.play() } }
    }
}
