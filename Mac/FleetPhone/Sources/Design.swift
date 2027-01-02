import FleetPhoneKit
import SwiftUI


enum Palette {
    static let green = byScheme(light: rgb(0, 133, 49), dark: rgb(69, 218, 90))
    static let greenFill = Color(red: 69 / 255, green: 218 / 255, blue: 90 / 255)
    static let red = byScheme(light: rgb(226, 32, 28), dark: rgb(255, 69, 58))
    static let redFill = Color(red: 255 / 255, green: 69 / 255, blue: 58 / 255)
    static let star = byScheme(light: rgb(155, 106, 0), dark: rgb(255, 214, 10))
    static let text = byScheme(light: .black, dark: .white)
    static let secondary = byScheme(light: .black.withAlphaComponent(0.66), dark: .white.withAlphaComponent(0.6))
    static let tertiary = byScheme(light: .black.withAlphaComponent(0.42), dark: .white.withAlphaComponent(0.38))
    static let rule = Color(uiColor: ruleDrawn)
    static let ruleDrawn = twoWays(light: .black.withAlphaComponent(0.14), dark: .white.withAlphaComponent(0.14))
    static let quiet = Color(uiColor: quietDrawn)
    static let quietDrawn = twoWays(light: .black.withAlphaComponent(0.8), dark: .white.withAlphaComponent(0.82))
    static let edgeBar = UIColor(secondary)
    static let ground = byScheme(light: .white, dark: .black)
    static let black = Color.black
    static let onDark = Color.white
    static let ink = text, inkGround = ground
    static let inkSecondary = byScheme(light: .black.withAlphaComponent(0.75), dark: .white.withAlphaComponent(0.6))
    static let inkUnderTitle = byScheme(light: .black.withAlphaComponent(0.75), dark: .white.withAlphaComponent(0.85))
    private static func byScheme(light: UIColor, dark: UIColor) -> Color { Color(uiColor: twoWays(light: light, dark: dark)) }
    private static func twoWays(light: UIColor, dark: UIColor) -> UIColor {
        isWidget ? dark : UIColor { @Sendable in $0.userInterfaceStyle == .light ? light : dark }
    }
    static let greenBar = byScheme(light: rgb(52, 199, 89), dark: rgb(69, 218, 90))
    static let redBar = byScheme(light: rgb(255, 59, 48), dark: rgb(255, 69, 58))
    static let amberBar = byScheme(light: rgb(255, 149, 0), dark: rgb(255, 159, 10))
    static let blueBar = byScheme(light: rgb(0, 122, 255), dark: .systemBlue)
    static let orangeBar = byScheme(light: rgb(255, 149, 0), dark: .systemOrange)
    static let cloudBar = byScheme(light: rgb(217, 166, 0), dark: rgb(255, 214, 10))
    static let tealBar = byScheme(light: rgb(48, 176, 199), dark: .systemTeal)
    static let greenBig = byScheme(light: rgb(0, 148, 54), dark: rgb(69, 218, 90))
    static let redBig = byScheme(light: rgb(226, 32, 28), dark: rgb(255, 69, 58))
    static let amberBig = byScheme(light: rgb(214, 102, 0), dark: rgb(255, 159, 10))
    private static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> UIColor { UIColor(red: r / 255, green: g / 255, blue: b / 255, alpha: 1) }
    private static let isWidget = Bundle.main.bundleIdentifier?.hasSuffix(".widgets") == true
    static let lift = byScheme(light: UIColor(white: 0.93, alpha: 1), dark: UIColor(white: 0.07, alpha: 1))
    static let firstSail = Color(red: 1, green: 0.46275, blue: 0.07059)
    static let sails = [Color(red: 0.27059, green: 0.78824, blue: 0.42353), Color(red: 0.22745, green: 0.66275, blue: 0.35294).opacity(0.8),
                        Color(red: 0.27451, green: 0.74902, blue: 0.41176).opacity(0.56)]
    static let well = byScheme(light: UIColor(white: 0.97, alpha: 1), dark: UIColor(white: 0.105, alpha: 1))
    static let clearWell = byScheme(light: .black.withAlphaComponent(0.07), dark: .white.withAlphaComponent(0.105))


    static func color(_ tone: Tone) -> Color {
        switch tone {
        case .good: green
        case .bad: red
        case .neutral: text
        }
    }

    static func color(_ ink: Ink) -> Color {
        switch ink {
        case .plain: text
        case .dim: tertiary
        case .good: green
        case .warn: amber
        case .bad: red
        case .landing: landing
        case .cloud: cloud
        case .host(let name): host(name)
        case .project(let name): project(name)
        case .mode("out"): saverOut
        case .mode: saverCheckIn
        }
    }

    static func bar(_ ink: Ink) -> Color {
        switch ink {
        case .good: greenBar
        case .warn: amberBar
        case .bad: redBar
        case .cloud: cloudBar
        default: color(ink)
        }
    }

    static func big(_ ink: Ink) -> Color {
        switch ink {
        case .good: greenBig
        case .warn: amberBig
        case .bad: redBig
        default: color(ink)
        }
    }

    static let amber = byScheme(light: rgb(184, 88, 0), dark: rgb(255, 159, 10))
    static let amberFill = Color(red: 255 / 255, green: 159 / 255, blue: 10 / 255)

    static let landing = Color.blue
    static let cloud = star
    static let saverOut = star
    static let saverCheckIn = Color.blue

    static func host(_ name: String?) -> Color {
        let named: [String: Color] = [
            "green": greenBar, "teal": tealBar, "blue": blueBar, "indigo": Color.indigo, "purple": Color.purple,
            "pink": Color.pink, "red": redBar, "orange": orangeBar, "yellow": star, "mint": Color.mint,
            "cyan": Color.cyan, "brown": Color.brown,
        ]
        let s = name?.lowercased() ?? ""
        if let color = named[s] { return color }
        guard s.hasPrefix("#"), s.count == 7, let v = Int(s.dropFirst(), radix: 16) else { return Color.gray }
        return Color(red: Double(v >> 16 & 255) / 255, green: Double(v >> 8 & 255) / 255, blue: Double(v & 255) / 255)
    }

    static let tiles: [Color] = [
        Color(red: 0.20, green: 0.47, blue: 0.85), Color(red: 0.42, green: 0.33, blue: 0.82),
        Color(red: 0.68, green: 0.30, blue: 0.72), Color(red: 0.80, green: 0.32, blue: 0.50),
        Color(red: 0.80, green: 0.47, blue: 0.18), Color(red: 0.55, green: 0.42, blue: 0.30),
        Color(red: 0.13, green: 0.55, blue: 0.58), Color(red: 0.42, green: 0.48, blue: 0.56),
    ]

    static func tile(_ name: String) -> Color { tiles[Project.tileIndex(name, count: tiles.count)] }

    static func title(_ project: String) -> String { project }

    static func project(_ name: String) -> Color {
        let bars = [blueBar, greenBar, Color.indigo, orangeBar, Color.purple, Color.pink, Color.yellow]
        return name == "Other" ? tealBar : bars[Project.tileIndex(name, count: bars.count)]
    }
}

extension Font {
    static let message = Font.subheadline
}

enum Metric {
    static let gutter: CGFloat = 20
    static let cardPadding: CGFloat = 20
    static let cardRadius: CGFloat = 26
    static let noticeRadius: CGFloat = 20
    static let barRadius: CGFloat = 22
    static let floatGap: CGFloat = 8
    static let floatWidth: CGFloat = 450
    static let slideCard: CGFloat = 0.9
    static let sectionGap: CGFloat = 28
    static let sideBarTop: CGFloat = 48
    static let sideBar: CGFloat = 84
    static let buttonHeight: CGFloat = 50
    static let listGutter: CGFloat = 16
    static let listCardInset: CGFloat = 14
    static let listCardPad: CGFloat = 4
    static let listCardGap: CGFloat = 8
    static let listCardRadius: CGFloat = 18
    static let listGap: CGFloat = 12
    static let projectRow: CGFloat = 40
    static let folderRow: CGFloat = 28
    static let sessionRow: CGFloat = 34
}

struct Grip: View {
    let width: CGFloat

    var body: some View {
        Capsule().fill(Palette.tertiary)
            .frame(width: width, height: 4)
            .accessibilityHidden(true)
    }
}

struct RowNumber: View {
    let time: RowTime

    var body: some View {
        HStack(spacing: 2) {
            if time.isStep { Image(systemName: "hourglass").imageScale(.small) }
            Text(time.text).monospacedDigit().lineLimit(1)
        }
        .fixedSize()
        .foregroundStyle(color)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(time.words)
    }

    private var color: Color {
        switch time.tone {
        case .onTime: Palette.green
        case .soon: Palette.amber
        case .late: Palette.red
        case .waited: Palette.secondary
        }
    }
}

struct StageIcon: View {
    let stage: ProjectTree.Stage?
    private var peek = false
    @ScaledMetric(relativeTo: .footnote) private var slot: CGFloat = 20

    init(_ row: WorkspaceRow) { stage = row.folder; peek = row.peek && row.stage == "running" }

    var body: some View {
        if let stage, let icon = stage.icon {
            Text(peek ? "🔍" : icon).fixedSize().frame(width: slot, alignment: .trailing).accessibilityLabel(peek ? "Peek" : stage.title)
        }
    }
}

struct PriorityMark: View {
    let priority: WorkspaceRow.Priority

    init(_ priority: WorkspaceRow.Priority) { self.priority = priority }

    var body: some View {
        Image(systemName: priority.symbol).fontWeight(.heavy).symbolRenderingMode(.monochrome).foregroundStyle(Self.color(priority)).accessibilityLabel(priority.title)
    }

    static func color(_ priority: WorkspaceRow.Priority) -> Color { priority == .urgent ? Palette.red : Palette.star }
}

struct PriorityBadge: View {
    let priority: WorkspaceRow.Priority
    @ScaledMetric(relativeTo: .callout) private var size: CGFloat = 10

    init(_ priority: WorkspaceRow.Priority) { self.priority = priority }

    var body: some View {
        PriorityMark(priority).font(.system(size: size)).fixedSize()
            .background { if priority == .urgent { Circle().fill(Palette.ground).padding(2) } }
            .offset(x: size / 2, y: -size * 0.4)
    }
}

struct MarkedName: View {
    let name: String
    let priority: WorkspaceRow.Priority?

    init(_ name: String, _ priority: WorkspaceRow.Priority?) { (self.name, self.priority) = (name, priority) }

    var body: some View {
        if let priority {
            if let face = name.leadingEmoji {
                Text(name)
                    .overlay(alignment: .topLeading) {
                        Text(String(face)).fixedSize().hidden().overlay(alignment: .topTrailing) {
                            PriorityBadge(priority).offset(x: -2)
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(priority.title) \(name)")
            } else {
                let mark = Text(Image(systemName: priority.symbol).symbolRenderingMode(.monochrome)).font(.footnote.weight(.heavy)).foregroundStyle(PriorityMark.color(priority))
                Text("\(mark) \(name)").accessibilityLabel("\(priority.title) \(name)")
            }
        } else {
            Text(name)
        }
    }
}

enum Symbol {
    static let inbox = "rectangle.stack"
    static let screens = "macbook.and.iphone"
    static let settings = "slider.horizontal.3"
}

enum TabIcon {
    private static let shade: CGFloat = 0.25
    private static let line: CGFloat = 1.8

    static let inbox: UIImage = {
        let configuration = UIImage.SymbolConfiguration(pointSize: 18, weight: .medium, scale: .large)
        guard let outline = UIImage(systemName: Symbol.inbox, withConfiguration: configuration),
              let solid = UIImage(systemName: Symbol.inbox + ".fill", withConfiguration: configuration) else { return UIImage() }
        return UIGraphicsImageRenderer(size: outline.size).image { _ in
            solid.draw(at: .zero, blendMode: .normal, alpha: shade)
            outline.draw(at: .zero)
        }.withRenderingMode(.alwaysTemplate)
    }()

    static let fleet = draw(CGSize(width: 27, height: 26)) { context in
        for sail in Sails.paths(in: CGRect(x: 0.75, y: 0.75, width: 25.5, height: 24.5)) {
            context.saveGState()
            context.addPath(sail)
            context.clip()
            shape(sail, in: context, line: line * 2)
            context.restoreGState()
        }
    }

    static let settings = draw(CGSize(width: 26, height: 26)) { context in
        for (y, knob) in [(4.4, 17.5), (13, 8.5), (21.6, 17.5)] as [(CGFloat, CGFloat)] {
            context.setBlendMode(.normal)
            context.setLineWidth(line)
            context.move(to: CGPoint(x: 2.4, y: y))
            context.addLine(to: CGPoint(x: 23.6, y: y))
            context.strokePath()
            shape(CGPath(ellipseIn: CGRect(x: knob - 3.5, y: y - 3.5, width: 7, height: 7), transform: nil), in: context)
        }
    }

    @MainActor
    struct Dim {
        private static let day = Dim(.black), night = Dim(.white)
        static func on(_ scheme: ColorScheme) -> Dim { scheme == .light ? day : night }

        let inbox, fleet, screens, settings: UIImage

        private init(_ bright: UIColor) {
            let color = bright.withAlphaComponent(0.5)
            func dim(_ icon: UIImage) -> UIImage { icon.withTintColor(color, renderingMode: .alwaysOriginal) }
            (inbox, fleet, settings) = (dim(TabIcon.inbox), dim(TabIcon.fleet), dim(TabIcon.settings))
            let configuration = UIImage.SymbolConfiguration(pointSize: 18, weight: .medium, scale: .large)
                .applying(UIImage.SymbolConfiguration(hierarchicalColor: color))
            let symbol = UIImage(systemName: Symbol.screens, withConfiguration: configuration) ?? UIImage()
            screens = UIGraphicsImageRenderer(size: symbol.size).image { _ in symbol.draw(at: .zero) }.withRenderingMode(.alwaysOriginal)
        }
    }

    private static func draw(_ size: CGSize, _ body: (CGContext) -> Void) -> UIImage {
        UIGraphicsImageRenderer(size: size).image { renderer in
            renderer.cgContext.setLineJoin(.round)
            renderer.cgContext.setLineCap(.round)
            body(renderer.cgContext)
        }.withRenderingMode(.alwaysTemplate)
    }

    private static func shape(_ path: CGPath, in context: CGContext, line: CGFloat = TabIcon.line) {
        context.setBlendMode(.copy)
        context.setFillColor(UIColor.black.withAlphaComponent(shade).cgColor)
        context.addPath(path)
        context.fillPath()
        context.setStrokeColor(UIColor.black.cgColor)
        context.setLineWidth(line)
        context.addPath(path)
        context.strokePath()
    }
}

enum CountedIcon {
    static func draw(_ name: String, _ count: Int, in scheme: ColorScheme) -> UIImage {
        let traits = UITraitCollection(userInterfaceStyle: scheme == .light ? .light : .dark)
        let configuration = UIImage.SymbolConfiguration(pointSize: 17, weight: .medium, scale: .large)
        guard let symbol = UIImage(systemName: name, withConfiguration: configuration)?
            .withTintColor(UIColor(Palette.text).resolvedColor(with: traits), renderingMode: .alwaysOriginal) else { return UIImage() }
        let words = NSAttributedString(string: "\(count)", attributes: [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold), .foregroundColor: UIColor(Palette.black)])
        let text = words.size(), size = CGSize(width: 38, height: 38)
        let pill = CGSize(width: max(17, text.width + 8), height: 17)
        let corner = CGRect(x: size.width - pill.width, y: 0, width: pill.width, height: pill.height)
        return UIGraphicsImageRenderer(size: size).image { renderer in
            symbol.draw(at: CGPoint(x: (size.width - symbol.size.width) / 2, y: (size.height - symbol.size.height) / 2))
            renderer.cgContext.setBlendMode(.clear)
            UIBezierPath(roundedRect: corner.insetBy(dx: -2, dy: -2), cornerRadius: 10.5).fill()
            renderer.cgContext.setBlendMode(.normal)
            UIColor(Palette.greenFill).setFill()
            UIBezierPath(roundedRect: corner, cornerRadius: 8.5).fill()
            words.draw(at: CGPoint(x: corner.midX - text.width / 2, y: corner.midY - text.height / 2))
        }.withRenderingMode(.alwaysOriginal)
    }
}

struct Glyph: View {
    var width: CGFloat
    var isGlass = false
    var glow = false
    @Environment(\.accessibilityReduceTransparency) private var reduced

    var body: some View {
        sails
            .background { if glow { sails.scaleEffect(1.1).blur(radius: width * 0.16).opacity(0.55) } }
            .accessibilityHidden(true)
    }

    private var sails: some View {
        ZStack {
            ForEach(Sails.paths.indices, id: \.self) { i in
                if isGlass {
                    Sail(index: i).fill((i == 0 ? Palette.firstSail : .white).opacity(reduced ? 1 : Self.strengths[i]))
                        .overlay(Sail(index: i).stroke(Color.white.opacity(0.3), lineWidth: 0.75))
                } else {
                    Sail(index: i).fill(i == 0 ? Palette.firstSail : Palette.sails[i])
                }
            }
        }
        .frame(width: width, height: width * Sails.bounds.height / Sails.bounds.width)
    }

    private static let strengths = [0.97, 0.72, 0.44]

    private nonisolated struct Sail: Shape {
        let index: Int

        func path(in rect: CGRect) -> Path { Path(Sails.paths(in: rect)[index]) }
    }
}

extension View {
    func glassCard(tint: Color? = nil, padding: CGFloat = Metric.cardPadding) -> some View {
        self
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(tint.map { Glass.regular.tint($0.opacity(0.22)) } ?? .regular,
                         in: .rect(cornerRadius: Metric.cardRadius))
    }

    func listCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: Metric.listCardRadius, style: .continuous)
        return self
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Metric.listCardInset)
            .padding(.vertical, Metric.listCardPad)
            .clipShape(shape)
            .glassEffect(.regular, in: shape)
            .geometryGroup()
    }

    func glassChip(tint: Color? = nil, small: Bool = false) -> some View {
        self
            .font(.subheadline.weight(.medium))
            .foregroundStyle(small ? Palette.secondary : Palette.text)
            .padding(.horizontal, small ? 11 : 14)
            .padding(.vertical, small ? 6 : 9)
            .glassEffect(tint.map { Glass.regular.tint($0.opacity(0.35)) } ?? .regular, in: .capsule)
    }

    func sectionTitle() -> some View {
        self
            .font(.title2.weight(.bold))
            .foregroundStyle(Palette.text)
            .padding(.horizontal, 4)
    }
}

struct CapsuleButton: ButtonStyle {
    var tint: Color?
    var wide = true
    var ink: Color?
    var small = false
    var keepsTint = false
    var wraps = false

    func makeBody(configuration: Configuration) -> some View {
        CapsuleLabel(label: configuration.label, tint: tint, wide: wide, ink: ink, small: small, keepsTint: keepsTint, wraps: wraps)
    }
}

private struct CapsuleLabel<Label: View>: View {
    let label: Label
    let tint: Color?
    let wide: Bool
    let ink: Color?
    let small: Bool
    let keepsTint: Bool
    let wraps: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let tint = enabled || keepsTint ? tint : nil
        let shape = wraps ? AnyShape(.rect(cornerRadius: Metric.buttonHeight / 2)) : AnyShape(.capsule)
        label
            .font(.body.weight(.semibold))
            .foregroundStyle(tint == nil ? (enabled ? ink ?? Palette.text : Palette.tertiary) : Palette.black)
            .lineLimit(wraps ? nil : typeSize.isAccessibilitySize ? 3 : 1)
            .multilineTextAlignment(.center)
            .minimumScaleFactor(wraps ? 1 : 0.8)
            .fixedSize(horizontal: false, vertical: wraps)
            .padding(.horizontal, wide || small ? 14 : 22)
            .padding(.vertical, wraps || typeSize.isAccessibilitySize ? 8 : 0)
            .frame(minWidth: small ? 56 : nil, maxWidth: wide ? .infinity : nil, minHeight: small ? 44 : Metric.buttonHeight)
            .contentShape(shape)
            .glassEffect(tint.map { Glass.regular.tint($0.opacity(0.75)).interactive() } ?? .regular.interactive(), in: shape)
            .animation(.smooth(duration: 0.2), value: enabled)
    }
}

struct RowPressStyle: ButtonStyle {
    var outset: CGFloat = 0
    var release: Double = 0.35

    func makeBody(configuration: Configuration) -> some View {
        let down = configuration.isPressed
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Palette.text.opacity(down ? 0.16 : 0))
                    .padding(.horizontal, -8)
                    .padding(.vertical, -outset)
                    .animation(down ? nil : .easeOut(duration: release), value: down)
            }
    }
}

struct EqualRow: Layout {
    var spacing: CGFloat = 10

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let count = CGFloat(subviews.count), gaps = spacing * (count - 1)
        let widest = subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? widest * count + gaps
        let share = max(0, (width - gaps) / count)
        let height = subviews.map { $0.sizeThatFits(ProposedViewSize(width: share, height: proposal.height)).height }
            .max() ?? 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let count = CGFloat(subviews.count), gaps = spacing * (count - 1)
        let share = max(0, (bounds.width - gaps) / count)
        for (i, subview) in subviews.enumerated() {
            let x = bounds.minX + CGFloat(i) * (share + spacing)
            subview.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: share, height: bounds.height))
        }
    }
}

struct StackedLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(spacing: 2) {
            configuration.icon.font(.body.weight(.semibold))
            configuration.title.font(.footnote.weight(.semibold))
        }
        .padding(.vertical, 4)
    }
}

extension UIColor {
    var isLight: Bool {
        var (r, g, b, a) = (CGFloat.zero, CGFloat.zero, CGFloat.zero, CGFloat.zero)
        guard getRed(&r, green: &g, blue: &b, alpha: &a) else { return false }
        func linear(_ c: CGFloat) -> CGFloat { c * a <= 0.04045 ? c * a / 12.92 : pow((c * a + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b) > 0.179
    }
}

struct RoundButton: ButtonStyle {
    var ink = Palette.text
    var size: CGFloat = 48
    var around: CGFloat = 0

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font((size < 44 ? Font.subheadline : .title3).weight(.medium))
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .foregroundStyle(ink)
            .frame(width: size, height: size)
            .contentShape(.circle)
            .glassEffect(.regular.interactive(), in: .circle)
            .padding(around)
            .contentShape(.rect)
            .padding(.horizontal, -around)
    }
}

extension View {
    func noticeGlass(tint: Color? = nil) -> some View {
        self
            .glassEffect((tint.map { Glass.regular.tint($0) } ?? .regular).interactive(), in: .rect(cornerRadius: Metric.noticeRadius))
            .background(Palette.ground.opacity(0.6), in: .rect(cornerRadius: Metric.noticeRadius))
    }

    func glassField() -> some View {
        self
            .font(.body)
            .foregroundStyle(Palette.text)
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .glassEffect(.regular, in: .rect(cornerRadius: 20))
    }

    func groupTitle() -> some View {
        self
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Palette.quiet)
            .textCase(.uppercase)
            .tracking(0.6)
            .padding(.horizontal, 6)
    }
}

struct Flow: Layout {
    var spacing: CGFloat = 8
    var lines: CGFloat?
    var isNarrowest = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? (isNarrowest ? 0 : .infinity))
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0,
                      height: rows.map(\.height).reduce(0, +) + (lines ?? spacing) * CGFloat(max(rows.count - 1, 0)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for i in row.items {
                let size = subviews[i].sizeThatFits(.unspecified)
                subviews[i].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + (lines ?? spacing)
        }
    }

    private struct Row { var items: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows: [Row] = [Row()]
        for i in subviews.indices {
            let size = subviews[i].sizeThatFits(.unspecified)
            let needed = rows[rows.count - 1].items.isEmpty ? size.width : rows[rows.count - 1].width + spacing + size.width
            if needed > width, !rows[rows.count - 1].items.isEmpty {
                rows.append(Row(items: [i], width: size.width, height: size.height))
            } else {
                rows[rows.count - 1].items.append(i)
                rows[rows.count - 1].width = needed
                rows[rows.count - 1].height = max(rows[rows.count - 1].height, size.height)
            }
        }
        return rows
    }
}
