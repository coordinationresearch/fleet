import FleetPhoneKit
import SwiftUI


struct QuotaBar: View {
    let left: Double
    var tick: Double?
    let height: CGFloat
    var width: CGFloat = 22
    var used: Color = Palette.redBar

    var body: some View {
        (left > 0.005 ? used : Palette.redBar)
            .overlay(alignment: .bottom) {
                if left > 0.005 {
                    Palette.greenBar.frame(height: max(2, height * left))
                }
            }
            .clipShape(BarShape())
            .overlay(alignment: .bottom) {
                if let tick {
                    Rectangle()
                        .fill(Palette.text)
                        .frame(height: 1.5)
                        .clipShape(.capsule)
                        .padding(.horizontal, -1)
                        .offset(y: -height * tick + 0.75)
                }
            }
            .frame(maxWidth: width)
            .frame(height: height)
    }
}

struct LandColumns: View {
    let card: PipelineCard
    let height: CGFloat
    private static let least: CGFloat = 1.5

    private func segment(_ n: Int) -> CGFloat {
        let room = height - Self.least * CGFloat(card.projects.count + 1)
        return Self.least + max(0, room) * CGFloat(n) / CGFloat(card.top)
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 4) {
            ForEach(Array(card.hours.enumerated()), id: \.offset) { i, row in
                VStack(spacing: 0) {
                    ForEach(Array(zip(card.projects, row).reversed().enumerated()), id: \.offset) { _, pair in
                        if pair.1 > 0 {
                            Palette.color(Ink.project(pair.0))
                                .frame(height: segment(pair.1))
                        }
                    }
                    Palette.rule.frame(height: Self.least)
                }
                .clipShape(BarShape())
                .frame(maxWidth: .infinity)
                .frame(height: height, alignment: .bottom)
                .opacity(i == card.hours.count - 1 ? 1 : 0.75)
            }
        }
    }
}
