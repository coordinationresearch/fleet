import SwiftUI

struct Backdrop: View {
    enum Ground {
        case welcome
        case screens
        case cards
        case words
        case labels
        case page
    }

    var under: Ground = .cards

    var body: some View {
        ZStack {
            PlainGround()
        }
        .ignoresSafeArea()
    }

}


struct PlainGround: View {
    var body: some View {
        LinearGradient(colors: [Palette.lift, Palette.ground], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.45))
    }
}


struct HeaderGlow: View {
    var body: some View { glow }

    private var glow: some View {
        GeometryReader { g in
            ZStack {
                RadialGradient(colors: [Palette.sails[0].opacity(0.22), .clear], center: .center, startRadius: 0, endRadius: 210)
                    .frame(width: 420, height: 420)
                    .position(x: g.size.width * 0.12, y: 30)
                RadialGradient(colors: [Palette.sails[2].opacity(0.16), .clear], center: .center, startRadius: 0, endRadius: 210)
                    .frame(width: 420, height: 420)
                    .position(x: g.size.width * 0.9, y: 10)
            }
        }
        .frame(height: 320)
        .allowsHitTesting(false)
    }
}

