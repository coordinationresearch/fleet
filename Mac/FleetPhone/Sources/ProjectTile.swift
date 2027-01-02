import FleetPhoneKit
import SwiftUI

struct ProjectTile: View {
    let project: Project
    var size: CGFloat = 28
    var picture: String?
    var shelf: PictureShelf?
    @Environment(\.displayScale) private var scale

    static func shape(_ size: CGFloat, outset: CGFloat = 0) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: size * 0.225 + outset, style: .continuous)
    }

    var body: some View {
        let pixels = Int((size * scale).rounded(.up))
        let drawn = picture.flatMap { shelf?.picture($0, pixels: pixels) }
        ZStack {
            if drawn?.isTile != true {
                ZStack {
                    Palette.tile(project.label)
                    Text(project.tileLetters)
                        .font(.system(size: size * (project.detail == nil ? 0.5 : 0.42), weight: .bold, design: .rounded))
                        .foregroundStyle(Palette.onDark)
                }
                .transition(.opacity)
            }
            if let drawn {
                ZStack {
                    if !drawn.isTile { Palette.lift }
                    drawn.image.resizable().scaledToFill()
                }
                .transition(.opacity)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Self.shape(size))
        .animation(.easeOut(duration: 0.2), value: drawn != nil)
        .task(id: picture.map { "\($0)/\(pixels)" }) {
            if let picture { shelf?.want(picture, pixels: pixels) }
        }
        .accessibilityHidden(true)
    }
}
