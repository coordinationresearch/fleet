import FleetPhoneKit
import SwiftUI

struct ProblemCard: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Palette.red)
            Text(text)
                .font(.body.weight(.medium))
                .foregroundStyle(Palette.text)
                .fixedSize(horizontal: false, vertical: true)
        }
        .glassCard(tint: Palette.red, padding: 18)
    }
}

struct Warning: Hashable {
    let text: String
    var alarm = true
    var cause: String?
    var part: String?
    var symbol = "questionmark.circle.fill"

    var key: String { "\(alarm) \(symbol) \(cause ?? text)" }
    var id: String { part ?? text }
}

struct WarningToast: View {
    let lines: [Warning]
    var reveal: Date?
    var height: (CGFloat) -> Void = { _ in }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hidden: [String]?

    private var keys: [String] { lines.map(\.key) }
    private var shown: [String] { hidden == keys ? [] : keys }

    var body: some View {
        VStack(spacing: 0) {
            if !shown.isEmpty { toast }
        }
        .animation(.spring(duration: 0.4), value: shown)
        .onChange(of: keys) { _, now in if now != hidden { hidden = nil } }
        .onChange(of: reveal) { hidden = nil }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height($0) }
    }

    private var toast: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(lines, id: \.id) { line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: line.alarm ? "exclamationmark.triangle.fill" : line.symbol)
                        .foregroundStyle(line.alarm ? Palette.red : Palette.tertiary)
                    Text(line.text)
                        .foregroundStyle(line.alarm ? Palette.text : Palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .contentTransition(.identity)
                .transition(.identity)
            }
        }
        .font(.footnote.weight(.medium))
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .noticeGlass(tint: lines.contains(where: \.alarm) ? Palette.red.opacity(0.18) : nil)
        .contentShape(.rect)
        .onTapGesture { hidden = keys }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Hides until something changes")
        .transition(reduceMotion ? .identity : .offset(y: 160))
    }
}

struct EmptyState: View {
    let calm: WaitingCount.Line

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if case .nothing = calm {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.green)
            } else {
                Image(systemName: "questionmark.circle.fill").foregroundStyle(Palette.tertiary)
            }
            TimelineView(.periodic(from: .now, by: 15)) { Text(line($0.date)) }
                .font(.body.weight(.medium))
                .foregroundStyle(Palette.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
    }

    private func line(_ now: Date) -> String {
        switch calm {
        case .nothing(let at): "Nothing waiting on you, as of \(Ago.text(at, now: now))"
        case .unknown(let at?): "Waiting count unknown, last read \(Ago.text(at, now: now))"
        case .unknown(nil): "Waiting count unknown"
        }
    }
}

