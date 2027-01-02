import AppKit
import LauncherCore
import SwiftUI

/// Where a starting session is, for its toast: the project's picture in a ring that fills, the session's name once it has
/// one, and where it runs. The prompt isn't in it.
struct LaunchNote: Equatable {
    enum Step: Int {
        /// Only when Return left the project to be found.
        case finding
        case naming
        case creating
        case started

        /// How full the ring gets before the next step is really there. Only a started session fills it.
        var fill: CGFloat {
            switch self {
            case .finding: 0.14
            case .naming: 0.46
            case .creating: 0.92
            case .started: 1
            }
        }

        /// How long the step usually takes, in seconds.
        private var usual: Double {
            switch self {
            case .finding: 5
            case .naming: 7
            case .creating: 9
            case .started: 0
            }
        }

        /// Most of the way in the usual time, then ever slower, so a late step still moves and never looks done.
        var motion: Animation {
            self == .started ? .easeOut(duration: 0.3) : .timingCurve(0.2, 0.6, 0.35, 1, duration: usual * 2)
        }
    }

    /// The title until the session has its name.
    static let starting = "Starting session"

    /// The launch's own, from Return to its end. Its toast stays one toast while the steps go by, and only the words that changed blend.
    var id: UUID
    var step: Step
    var picture: NSImage?
    /// In place of a missing picture.
    var symbol: String
    /// Before the Mac: the project, or that it's still being found.
    var place: String
    /// nil until the project is found, since that picks the Mac.
    var mac: Mac?
    /// After the Mac: the agent when it isn't Claude, and that it opens by itself.
    var also: [String] = []

    init(_ plan: LaunchPlan, _ step: Step, id: UUID, picture: NSImage?, exists: Bool = false) {
        self.id = id
        self.step = step
        guard step != .finding else {
            (symbol, place) = ("wand.and.stars", "Finding the project")
            return
        }
        self.picture = picture
        let project = if case .project(let project) = plan.target { project.name } else { "Scratch" }
        symbol = plan.target.projectId == nil ? "sparkles" : "folder"
        place = step != .started ? project : (exists ? "Already in " : "Started in ") + project
        mac = plan.mac
        if plan.agent != .claude { also.append(plan.agent.label) }
        if plan.opens, step != .started { also.append("opens when ready") }
    }
}

/// A launch toast's picture and words, without its glass.
struct LaunchWords: View {
    let note: ToastNote
    let launch: LaunchNote
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 12) {
            LaunchRing(launch: launch)
            VStack(alignment: .leading, spacing: 3) {
                blending(Text(note.title).fontWeight(.semibold).lineLimit(1), as: note.title)
                blending(place, as: launch.place)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let hint = note.hint {
                KeyCaps(hint.keys).foregroundStyle(Look.quiet(colorScheme)).transition(.opacity)
            }
        }
        .padding(.leading, 12).padding(.trailing, 16).padding(.vertical, 10)
        .frame(width: Toaster.width)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func blending(_ words: some View, as id: String) -> some View {
        ZStack(alignment: .leading) {
            words.id(id).transition(reduceMotion ? AnyTransition.opacity : AnyTransition(.blurReplace))
        }
    }

    /// A line too long for the toast drops its last parts whole, down to the project's name, which alone can end early.
    private var place: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(Array(stride(from: launch.also.count, through: 0, by: -1)), id: \.self) { line(mac: launch.mac, also: launch.also.prefix($0)) }
            line(mac: nil, also: [])
        }
        .font(.callout)
        .foregroundStyle(Look.quiet(colorScheme))
    }

    private func line(mac: Mac?, also: ArraySlice<String>) -> some View {
        HStack(spacing: 5) {
            Text(launch.place).lineLimit(1)
            if let mac, !mac.isOnly {
                Text("·")
                Image(systemName: MacIcon.known(mac.symbol)).font(.caption).accessibilityHidden(true)
                Text(mac.label).lineLimit(1)
            }
            ForEach(also, id: \.self) { word in
                Text("·")
                Text(word).lineLimit(1)
            }
        }
    }
}

/// The project's picture, and around it how far the start is: white while it runs, green and whole once it's there.
private struct LaunchRing: View {
    let launch: LaunchNote
    @State private var fill: CGFloat = 0.02
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let line: CGFloat = 2.5

    var body: some View {
        let done = launch.step == .started
        picture
            .frame(width: 30, height: 30)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .frame(width: 40, height: 40)
            .overlay {
                ZStack {
                    RingShape(radius: 9.75).stroke(.primary.opacity(0.16), lineWidth: Self.line)
                    RingShape(radius: 9.75).trim(from: 0, to: fill)
                        .stroke(done ? AnyShapeStyle(Look.green) : AnyShapeStyle(.primary), style: StrokeStyle(lineWidth: Self.line, lineCap: .round))
                }
                .padding(Self.line / 2)
            }
            .onChange(of: launch.step, initial: true) { _, step in
                // `--snapshot` draws one moment of it.
                if Look.flat { return fill = step == .started ? 1 : step.fill * 0.8 }
                // With Reduce Motion it stands at the step it's on, and only a real step moves it.
                withAnimation(reduceMotion ? nil : step.motion) { fill = step.fill }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(done ? "Started" : "In progress")
    }

    @ViewBuilder private var picture: some View {
        if let image = launch.picture {
            Image(nsImage: image).resizable().interpolation(.high).scaledToFill()
        } else {
            Image(systemName: launch.symbol).font(.system(size: 14, weight: .medium))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.primary.opacity(0.1))
        }
    }
}

/// A rounded square's outline, clockwise from the middle of its top edge.
nonisolated private struct RingShape: Shape {
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        let top = CGPoint(x: rect.midX, y: rect.minY)
        let corners = [CGPoint(x: rect.maxX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY),
                       CGPoint(x: rect.minX, y: rect.minY), top]
        var path = Path()
        path.move(to: top)
        for (corner, next) in zip(corners, corners.dropFirst()) { path.addArc(tangent1End: corner, tangent2End: next, radius: radius) }
        path.addLine(to: top)
        return path
    }
}
