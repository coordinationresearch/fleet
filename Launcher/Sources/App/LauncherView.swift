import AppKit
import ImageIO
import LauncherCore
import SwiftUI
import UniformTypeIdentifiers

/// The panel's content: 640 points wide with a 22-point corner and darker
/// tinted glass, under a field that grows to five lines. One-line body rows
/// with a trailing key, a caption section title, and a gray fill on the
/// selected row, which the pointer also moves.
enum Look {
    static let width: CGFloat = 640
    static let cornerRadius: CGFloat = 22
    static let fieldFont = Font.system(size: 20)
    /// Above and below the prompt.
    static let headerPadding: CGFloat = 18
    static let firstLineHeight = PromptEditor.lineHeight(PromptEditor.largest)
    static let iconSize: CGFloat = 26
    static let attachmentSize: CGFloat = 48
    static let iconWidth: CGFloat = 18
    static let rowHorizontalPadding: CGFloat = 10
    static let rowHeight: CGFloat = 30
    /// The columns at a row's right edge, fixed so the icons and keys line up down the list: the Mac, then ⌘ and a digit.
    static let macWidth: CGFloat = 20
    static let keysWidth: CGFloat = 32
    /// A type mark's box: a caption line's height, so a chip with the mark alone is as tall as one with words.
    static let markSize: CGFloat = 13
    /// Set by `--snapshot`: draw a flat fill where the glass goes.
    nonisolated(unsafe) static var flat = false
    /// A queue row grows a line or more for the ask and one for the recommendation.
    static let queueLineHeight: CGFloat = 17

    /// The most lines a queue row gives its ask: two, but every question of a Grill, up to wrapLines, since ⌘Return
    /// takes the recommendation for all of them.
    static func askLines(_ stage: Stage?) -> Int { stage == .grill ? wrapLines : 2 }
    static let green = Color(red: 69 / 255, green: 218 / 255, blue: 90 / 255)
    static let red = Color(red: 1, green: 69 / 255, blue: 58 / 255)
    static let yellow = Color(red: 1, green: 214 / 255, blue: 10 / 255)

    /// A tag's color, as ParaDev Fleet's sidebar has it, darker on a light panel.
    static func tone(_ tone: TagParts.Tone, _ scheme: ColorScheme) -> AnyShapeStyle {
        func pick(_ dark: Color, _ light: Color) -> AnyShapeStyle { AnyShapeStyle(scheme == .dark ? dark : light) }
        return switch tone {
        case .onTime: pick(green, Color(red: 26 / 255, green: 127 / 255, blue: 55 / 255))
        case .soon: pick(Color(red: 1, green: 159 / 255, blue: 10 / 255), Color(red: 154 / 255, green: 91 / 255, blue: 0))
        case .late: pick(red, Color(red: 207 / 255, green: 34 / 255, blue: 46 / 255))
        case .plain: AnyShapeStyle(.secondary)
        }
    }

    /// A recommendation's color by how safe ⌘Return is: green, yellow, or red for one that needs you.
    static func color(_ tier: Tier?) -> Color {
        switch tier {
        case .green?: green
        case .yellow?, nil: yellow
        case .red?: red
        }
    }

    static func height(_ row: Row) -> CGFloat {
        if let text = wrapped(row) { return rowHeight + textHeight(text) + 6 }
        if case .jumpTo(let item) = row.kind { return height(item.withoutQuestion, snippet: row.snippet) }
        guard case .queue(let item) = row.kind else { return rowHeight }
        return height(item, snippet: row.snippet)
    }

    /// In a row's menu, the text you act on, in full: the recommendation under Take rec, the ask under Reply.
    /// The queue row cuts both to a line; this is where you read them before pressing.
    static func wrapped(_ row: Row) -> String? {
        switch row.kind {
        case .take(let item): item.question?.recommendation
        case .reply(let item): item.question?.ask
        case .unsent(let kept): (kept.word.map { $0.line + "\n" } ?? "") + kept.text
        default: nil
        }
    }

    static let wrapFont = NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .callout).pointSize)
    /// The row's width less its padding, icon and ⌘N.
    static let wrapWidth: CGFloat = 520
    static let wrapLines = 5

    static func textHeight(_ text: String, width: CGFloat = wrapWidth) -> CGFloat {
        func measure(_ s: String) -> CGFloat {
            ceil(NSAttributedString(string: s, attributes: [.font: wrapFont])
                .boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                              options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
        }
        return min(measure(text), measure(Array(repeating: "A", count: wrapLines).joined(separator: "\n")))
    }

    static let noticeFont = NSFont.preferredFont(forTextStyle: .body)

    /// A notice's one or two lines, at the list's width.
    static func noticeHeight(_ text: String) -> CGFloat {
        func measure(_ s: String) -> CGFloat {
            ceil(NSAttributedString(string: s, attributes: [.font: noticeFont])
                .boundingRect(with: NSSize(width: width - 2 * listInset - 2 * rowHorizontalPadding, height: .greatestFiniteMagnitude),
                              options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
        }
        return min(measure(text), measure("A\nA"))
    }

    static func height(_ item: QueueItem, snippet: ThreadSnippet? = nil) -> CGFloat {
        let lines = lines(item) + (showsRec(item) ? 1 : 0) + answerLines(item) + (snippet == nil ? 0 : 1)
        return rowHeight + CGFloat(lines) * queueLineHeight + (lines > 0 ? 4 : 0)
    }

    /// The recommendation shows while you can still answer: not under an answer that's on its way to Codex.
    static func showsRec(_ item: QueueItem) -> Bool { item.question?.recommendation != nil && item.question?.pending == nil }

    /// The lines how a Codex question's last answer stands takes, whole: it may run onto a second.
    static func answerLines(_ item: QueueItem) -> Int {
        guard let line = item.question?.answer?.line else { return 0 }
        return max(1, Int((textHeight(line, width: askWidth) / textHeight("A", width: askWidth)).rounded()))
    }

    /// The width a queue row's ask wraps at: the panel less the list's inset, the row's padding and the stage icon.
    /// The ask runs under the chip and ⌘N, so it's wider than wrapWidth; measuring at wrapWidth gave an ask that fits
    /// one line a second, empty one.
    static let askWidth = width - 2 * listInset - 2 * rowHorizontalPadding - iconWidth - 8

    /// The lines a queue row's ask takes, wrapped at the row's width: none, one, or askLines at most.
    static func lines(_ item: QueueItem) -> Int {
        guard let ask = item.question?.ask else { return 0 }
        let one = textHeight("A", width: askWidth)
        return min(askLines(item.stage), max(1, Int((textHeight(ask, width: askWidth) / one).rounded())))
    }
    static let rowGap: CGFloat = 2
    static let maxVisibleRows = LauncherModel.maxRows
    /// About the panel's height with five lines, attachments, the back row, a
    /// notice, and a full list, so a short display opens it where it fits
    /// without moving later.
    static let tallest: CGFloat = 630
    /// How long the list takes to open on ↓ and close on ↑.
    static let unroll: TimeInterval = 0.26
    static let selectedFill = Color.primary.opacity(0.1)
    /// How far the rows sit inside the glass.
    static let listInset: CGFloat = 8
    /// Concentric with the glass's corner: its radius less the rows' inset.
    static let rowShape = RoundedRectangle(cornerRadius: cornerRadius - listInset, style: .continuous)
    /// The clear border around the glass where `GlassShadow` draws.
    static let shadowMargin: CGFloat = 36

    /// The tint on the glass, darker and clearer than plain glass.
    static func glassTint(_ scheme: ColorScheme) -> Color {
        (scheme == .dark ? Color.black : Color.white).opacity(scheme == .dark ? 0.2 : 0.45)
    }

    /// The launcher's own panel, darker than the toasts in dark look so the placeholder reads over a white page: 3.2:1,
    /// where `glassTint` gave 2.4:1.
    static func panelTint(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .black.opacity(0.35) : glassTint(scheme)
    }

    /// The important star. Yellow is too pale to read on light glass.
    static func star(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? yellow : Color(red: 0.8, green: 0.55, blue: 0)
    }

    static func mark(_ level: Priority, _ scheme: ColorScheme) -> Color { level == .urgent ? red : star(scheme) }

    /// The card's three inks: a name, what it asks, and what you read last (the ages, the keys and "and 1 more").
    /// Strong enough for real glass: over a white window the dark card is a middle gray, where white at 55% disappeared.
    static func cardName(_ scheme: ColorScheme) -> Color { scheme == .dark ? .white : .black.opacity(0.9) }
    static func cardAsk(_ scheme: ColorScheme) -> Color { scheme == .dark ? .white.opacity(0.87) : .black.opacity(0.76) }
    static func cardFaint(_ scheme: ColorScheme) -> Color { scheme == .dark ? .white.opacity(0.73) : .black.opacity(0.64) }

    /// The empty field's words, in the card's faint ink. The system's placeholder color comes out a flat gray on glass:
    /// #7C on the #94 the dark panel turns over a white page.
    static let placeholder = NSColor(name: nil) { look in
        NSColor(cardFaint(look.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light))
    }

    /// The second line on a toast. `.secondary` dims to gray over ParaDev's dark window.
    static func quiet(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .white.opacity(0.82) : .black.opacity(0.7)
    }
}

/// What the panel's controller tells its view.
@Observable
final class PanelState {
    /// The prompt's row flew off as a card, so it's gone from the panel, which is fading.
    var lifted = false
}

struct LauncherView: View {
    let model: LauncherModel
    var panel = PanelState()
    let images: ProjectImageCache
    let onHeight: (CGFloat) -> Void
    let onEffect: (Effect) -> Void
    /// Whether the pointer itself just moved, so rows sliding under a still
    /// pointer (scrolling, rows loading) don't take the selection.
    let pointerMoved: () -> Bool
    /// Takes dropped files and images as attachments.
    let onDrop: ([NSItemProvider]) -> Bool
    /// Asks for files to attach.
    var onAttach: () -> Void = {}
    @State private var dropTargeted = false
    /// The list's height when it was last laid out.
    @State private var listHeight: CGFloat = 0
    @State private var editorHeight = PromptEditor.lineHeight(PromptEditor.largest)
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Look.cornerRadius, style: .continuous)
        Unroll(shown: model.showsList ? 1 : 0, leaving: listHeight) {
            header
                .opacity(panel.lifted ? 0 : 1)
            if model.showsList {
                VStack(spacing: 0) {
                    Divider()
                    // A project's actions slide in from the right, and the project list
                    // comes back from the left, as a navigation push and pop.
                    ZStack {
                        results.id(model.level).transition(levelTransition)
                    }
                    .clipped()
                }
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { listHeight = $0 }
                .transition(.modifier(active: ListFade(shown: 0), identity: ListFade(shown: 1)))
            }
        }
        // ↓ and ↑ only: a typed letter's list comes at once.
        .animation(reduceMotion ? nil : .smooth(duration: Look.unroll), value: model.listOpen)
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.28), value: model.level)
        .animation(.smooth(duration: 0.2), value: model.attachments)
        .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: model.expanded)
        .frame(width: Look.width)
        // Its own height, not the window's, so the field can grow and the panel follows.
        .fixedSize(horizontal: false, vertical: true)
        .clipShape(shape)
        .modifier(PanelGlass(shape: shape, tint: Look.panelTint(colorScheme)))
        .overlay {
            if dropTargeted { shape.strokeBorder(Color.primary.opacity(0.35), lineWidth: 2) }
        }
        .onDrop(of: [.fileURL, .image], isTargeted: $dropTargeted, perform: onDrop)
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { onHeight($0) }
        .modifier(GlassShadow(shape: shape))
        .padding(Look.shadowMargin)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                ParadevIcon()
                    .frame(height: Look.firstLineHeight)
                if model.level == .jump, !model.routing {
                    Text("Jump to").font(.callout.weight(.semibold))
                        .padding(.horizontal, 9).padding(.vertical, 3)
                        .fixedSize()
                        // Drawn offscreen, a continuous capsule's outline gets square ends. On screen it has none.
                        .background(Capsule(style: Look.flat ? .circular : .continuous).stroke(Color.accentColor, lineWidth: 1.5).padding(0.75))
                        .frame(height: Look.firstLineHeight)
                }
                PromptEditor(text: model.query, caret: model.caret, onEdit: { model.setQuery($0, caret: $1) },
                             height: $editorHeight, placeholder: model.placeholder,
                             mentions: model.mentionRanges)
                    .frame(height: editorHeight)
            }
            .font(Look.fieldFont)
            .padding(.horizontal, 20).padding(.vertical, Look.headerPadding)
            if !model.attachments.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(model.attachments, id: \.self) { file in
                            AttachmentThumbnail(file: file, app: model.screenshots[file]?.app) { model.detach(file) }
                        }
                    }
                    .padding(.horizontal, 20).padding(.top, 16)
                }
                .scrollIndicators(.never)
                // Up over the space below the prompt, since the strip takes no clicks past its edge and the × reaches above.
                .padding(.top, -Look.headerPadding).padding(.bottom, 14)
                .transition(.opacity)
            }
            if let row = model.launchRow {
                LaunchRowView(model: model, row: row, images: images, onEffect: onEffect, onAttach: onAttach)
                    .padding(.horizontal, 20).padding(.top, model.attachments.isEmpty ? -4 : 0).padding(.bottom, 14)
                    .transition(.opacity)
            }
            if model.level != .top, model.level != .jump {
                Button { _ = model.press(.escape) } label: {
                    Label(model.backTitle, systemImage: "chevron.left")
                }
                .buttonStyle(.plain).focusable(false).font(.callout).foregroundStyle(.secondary)
                .padding(.horizontal, 20).padding(.top, -8).padding(.bottom, 16)
                .transition(.opacity)
            }
        }
    }

    /// The project list always enters and leaves on the left, and a project's
    /// actions on the right, since a leaving list keeps the transition it last had.
    private var levelTransition: AnyTransition {
        if reduceMotion { return .opacity }
        return .move(edge: model.level == .top ? .leading : .trailing).combined(with: .opacity)
    }

    private var results: some View {
        let rows = model.rows
        let called: String? = nil, reasons: String? = nil
        let notice = model.notice ?? called
        let held = model.jumpHeld, alone = called == nil ? model.alone : nil, setup = alone == nil ? model.setupShown : nil
        // Read here with the rows, so a list on its way out keeps its header: read inside, they go blank as ↑ lands.
        let hints = model.keyHints, collapsed = model.collapsed
        let listHeight = rows.prefix(Look.maxVisibleRows).reduce(0) { $0 + Look.height($1) + Look.rowGap }
        return ScrollViewReader { scroller in
            ScrollView {
                // Lazy, so it builds the rows in view: a queue can be long, and each opening built all.
                LazyVStack(alignment: .leading, spacing: Look.rowGap) {
                    HStack(spacing: 0) {
                        Group {
                            if let alone {
                                SetupLine(line: alone)
                            } else {
                                // The row under the prompt says the Mac and the model.
                                sectionTitle(model.sessionRoute == nil ? model.sectionTitle : "New session")
                            }
                        }
                        .layoutPriority(1)
                        keyHints(hints).frame(maxWidth: .infinity, alignment: .trailing)
                        if collapsed {
                            Button { model.expand() } label: {
                                Text("All projects").font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.plain).focusable(false).foregroundStyle(.secondary)
                            .padding(.horizontal, Look.rowHorizontalPadding).padding(.top, 2).padding(.bottom, 4)
                            .help("Down past the last row")
                        }
                    }
                    if let notice {
                        Text(notice).font(Font(Look.noticeFont)).foregroundStyle(.orange)
                            .lineLimit(2)
                            .help(model.notice == nil ? reasons ?? "" : "")
                            .frame(height: Look.noticeHeight(notice), alignment: .topLeading)
                            .padding(.horizontal, Look.rowHorizontalPadding).padding(.bottom, 4)
                    }
                    if let setup { SetupLine(line: .setup(setup)).padding(.bottom, SetupLine.gap) }
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        Button {
                            if let effect = model.press(.number(index + 1)) { onEffect(effect) }
                        } label: {
                            RowLabel(row: row, index: index, fill: fill(row, index), image: image(for: row), opens: opens(row))
                        }
                        .buttonStyle(.plain)
                        .opacity(held ? 0.45 : 1)
                        .focusable(false)
                        .onHover { inside in
                            if inside, pointerMoved() { model.select(index) }
                        }
                        .id(row.id)
                        .transition(.asymmetric(insertion: .opacity, removal: .opacity.combined(with: .move(edge: .trailing))))
                    }
                    if rows.isEmpty, let text = model.emptyText {
                        Text(text).foregroundStyle(.secondary).padding(12)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Look.listInset)
                // A row answered from the panel fades out and the rest close up; a refused one fades back.
                .animation(.easeOut(duration: 0.22), value: model.sent)
            }
            .scrollIndicators(.automatic)
            .frame(height: listHeight + (alone == nil ? 34 : SetupLine.height + 2 * Look.listInset) + (notice.map { Look.noticeHeight($0) + 6 } ?? 0) + (setup == nil ? 0 : SetupLine.height + SetupLine.gap + Look.rowGap) + (rows.isEmpty && model.emptyText != nil ? 40 : 0))
            .onChange(of: model.selection) { _, selection in
                if rows.indices.contains(selection) { scroller.scrollTo(rows[selection].id) }
            }
        }
    }

    /// The keys the panel takes now. A hint that doesn't fit beside the title and the call button drops whole, the last
    /// first.
    private func keyHints(_ hints: [KeyHint]) -> some View {
        ViewThatFits(in: .horizontal) {
            ForEach((0...hints.count).reversed(), id: \.self) { count in
                HStack(spacing: 12) {
                    ForEach(hints.prefix(count), id: \.self) { hint in
                        HStack(spacing: 4) {
                            KeyCaps(hint.keys)
                            Text(hint.label)
                        }
                    }
                }
                .fixedSize()
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1)
                .padding(.horizontal, count == 0 ? 0 : Look.rowHorizontalPadding).padding(.top, 2).padding(.bottom, 4)
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, Look.rowHorizontalPadding).padding(.top, 2).padding(.bottom, 4)
    }

    private func image(for row: Row) -> NSImage? {
        let project: Project
        switch row.kind {
        case .target(.project(let picked)), .complete(.target(.project(let picked))): project = picked
        case .auto:
            guard case .project(let lead)? = model.autoTarget else { return nil }
            project = lead
        case .queue(let item), .jumpTo(let item): return item.workspace.projectId.flatMap { images.images[$0] }
        default: return nil
        }
        return images.images[project.id]
    }

    /// Whether → opens the row's Macs, which its chevron says.
    private func opens(_ row: Row) -> Bool {
        switch row.kind {
        case .target: true
        case .auto: model.autoTarget != nil
        default: false
        }
    }

    private func fill(_ row: Row, _ index: Int) -> Color {
        index == model.selection ? Look.selectedFill : .clear
    }
}

private struct RowLabel: View {
    @Environment(\.colorScheme) private var colorScheme
    let row: Row
    let index: Int
    let fill: Color
    let image: NSImage?
    let opens: Bool

    var body: some View {
        if case .queue(let item) = row.kind {
            QueueRowLabel(item: item, detail: row.detail, index: index, fill: fill, image: image, snippet: row.snippet)
        } else if case .jumpTo(let item) = row.kind {
            // A thread's row without its question: Jump to finds threads, the queue answers them.
            QueueRowLabel(item: item.withoutQuestion, detail: row.detail, index: index, fill: fill, image: image, snippet: row.snippet, jump: true)
        } else {
            plain
        }
    }

    private var plain: some View {
        VStack(alignment: .leading, spacing: 0) {
            line
            if let text = Look.wrapped(row) {
                Text(text).font(Font(Look.wrapFont)).lineLimit(Look.wrapLines)
                    .foregroundStyle(takeColor.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary))
                    .frame(width: Look.wrapWidth, height: Look.textHeight(text), alignment: .topLeading)
                    .padding(.leading, Look.rowHorizontalPadding + Look.iconWidth + 10).padding(.bottom, 6)
            }
        }
        .contentShape(Rectangle())
        .background(fill, in: Look.rowShape)
        .help(tooltip)
    }

    /// A kept message's words, and why it's here.
    private var tooltip: String { kept?.tooltip ?? "" }

    private var kept: KeptMessage? { if case .kept(let one) = row.kind { one } else { nil } }

    private var takeColor: Color? {
        if case .take(let item) = row.kind { Look.color(item.tier) } else { nil }
    }

    private var markColor: Color? {
        switch row.kind {
        case .priority(_, let level?), .complete(.priority(let level)): Look.mark(level, colorScheme)
        default: nil
        }
    }

    /// The mark "Clear priority" takes away, drawn at its right.
    private var clears: Priority? {
        if case .priority(let item, nil) = row.kind { item.priority } else { nil }
    }

    /// A kept message's row stands among the queue's, so it has their columns.
    private var line: some View {
        HStack(spacing: kept == nil ? 10 : 8) {
            if let image {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFill()
                    .frame(width: Look.iconWidth, height: Look.iconWidth)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            } else {
                Image(systemName: MacIcon.known(row.symbol)).frame(width: Look.iconWidth)
                    .foregroundStyle(markColor.map(AnyShapeStyle.init) ?? AnyShapeStyle(.foreground))
            }
            // A long name is cut and the "?" after it isn't: without it the row would say the message was sent.
            HStack(spacing: 0) {
                let asks = kept?.mayHaveArrived == true && row.title.hasSuffix("?")
                Text(asks ? String(row.title.dropLast()) : row.title).lineLimit(1)
                if asks { Text("?").fixedSize() }
            }
            .accessibilityElement(children: .ignore).accessibilityLabel(row.title)
            Spacer(minLength: 0)
            if let keys = row.keys {
                KeyCaps(keys).foregroundStyle(.secondary)
            }
            if let clears {
                Image(systemName: clears.symbol).font(.callout.weight(.heavy)).symbolRenderingMode(.monochrome)
                    .foregroundStyle(Look.mark(clears, colorScheme)).accessibilityLabel(clears.label)
            } else if !row.detail.isEmpty {
                Text(row.detail).font(kept == nil ? .callout : .callout.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
            }
            if let mac = row.mac {
                MacIcon(mac: mac)
            }
            if kept != nil { TypeMark(type: nil) }
            RowKeys(index: index)
            if opens {
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }
        }
        .font(.body)
        .padding(.horizontal, Look.rowHorizontalPadding)
        .frame(height: Look.rowHeight)
    }
}

/// A queue row: the stage, the project's picture and the name, with the Inbox's size, the
/// wait, the Mac and the type's mark on the right; under it the ask on up to two lines (a Grill's on up to five), and the recommendation in its
/// tier's color.
private struct QueueRowLabel: View {
    let item: QueueItem
    let detail: String
    let index: Int
    let fill: Color
    let image: NSImage?
    /// Where the typed words were said, when the name doesn't show them.
    var snippet: ThreadSnippet?
    /// In Jump to, the time on the right is the last activity, so the whole tag stays beside the name.
    var jump = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 8) {
                Text(item.stage?.icon ?? "·").frame(width: Look.iconWidth)
                if let image {
                    Image(nsImage: image).resizable().interpolation(.high).scaledToFill()
                        .frame(width: 14, height: 14)
                        .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                }
                title.layoutPriority(1)
                if let priority = item.priority {
                    // The mark as a chip, so the name stays the topic. Dimmed while the row isn't waiting on you.
                    HStack(spacing: 3) {
                        Image(systemName: priority.symbol).fontWeight(.heavy).symbolRenderingMode(.monochrome)
                            .foregroundStyle(Look.mark(priority, scheme)).accessibilityHidden(true)
                        Text(priority.label)
                    }
                    .font(.caption.weight(.semibold)).fixedSize()
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background((priority == .urgent ? Look.red : Look.yellow).opacity(item.readyPriority == nil ? 0.1 : 0.28),
                                    in: Capsule())
                }
                Spacer(minLength: 0)
                if let finish = tag?.finishTime, !jump {
                    // Only where the whole of it fits.
                    ViewThatFits(in: .horizontal) {
                        Text(finish).font(.callout.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                        Color.clear.frame(width: 0, height: 0)
                    }
                    .layoutPriority(0.5)
                }
                if let chip = item.chip {
                    Text(chip).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        // Beside a long name the name is cut, not the size's letter.
                        .fixedSize(horizontal: item.type != nil, vertical: false)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                }
                if item.workspace.archived {
                    Text("archived").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                }
                if let action = item.action {
                    // A prepared action waits in this workspace: ⌃⌥O there, or → then Open its action.
                    ActionMark(label: action)
                }
                if let left = tag?.count, !jump {
                    HStack(spacing: 3) {
                        if item.hasStepTime { StepTimer() }
                        Text(left)
                    }
                    .font(.callout.monospacedDigit()).foregroundStyle(Look.tone(tag?.tone ?? .plain, scheme)).fixedSize()
                }
                if jump || item.showsAge {
                    Text(detail).font(.callout.monospacedDigit())
                        .foregroundStyle(item.overdue && !jump ? Look.tone(.late, scheme) : AnyShapeStyle(.secondary))
                        .fixedSize()
                }
                MacIcon(mac: item.mac)
                TypeMark(type: item.type)
                RowKeys(index: index)
            }
            .frame(height: Look.rowHeight - 6)
            if let snippet {
                Text("\(Text(snippet.yours ? "You: " : "Agent: ").foregroundStyle(.tertiary))\(snippet.before)\(Text(snippet.match).fontWeight(.semibold).foregroundStyle(.primary))\(snippet.after)")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    .frame(width: Look.askWidth, alignment: .leading)
                    .padding(.leading, Look.iconWidth + 8)
                    .frame(height: Look.queueLineHeight, alignment: .topLeading)
            }
            if let ask = item.question?.ask {
                let lines = Look.lines(item)
                Text(ask).font(.callout).foregroundStyle(.secondary).lineLimit(lines)
                    .frame(width: Look.askWidth, alignment: .leading)
                    .padding(.leading, Look.iconWidth + 8)
                    .frame(height: CGFloat(lines) * Look.queueLineHeight, alignment: .topLeading)
            }
            if Look.showsRec(item), let rec = item.question?.recommendation {
                Text("→ " + rec).font(.callout).foregroundStyle(Look.color(item.tier)).lineLimit(1)
                    .padding(.leading, Look.iconWidth + 8).frame(height: Look.queueLineHeight)
            }
            if let answer = item.question?.answer {
                Text(answer.line).font(.callout).foregroundStyle(answer.isOpen ? AnyShapeStyle(.primary) : AnyShapeStyle(Look.red))
                    .lineLimit(Look.answerLines(item))
                    .frame(width: Look.askWidth, alignment: .leading)
                    .padding(.leading, Look.iconWidth + 8)
                    .frame(height: CGFloat(Look.answerLines(item)) * Look.queueLineHeight, alignment: .topLeading)
            }
        }
        .font(.body)
        .padding(.horizontal, Look.rowHorizontalPadding).padding(.vertical, 3)
        .frame(height: Look.height(item, snippet: snippet), alignment: .top)
        .contentShape(Rectangle())
        .background(fill, in: Look.rowShape)
    }

    private var tag: TagParts? { (jump ? item.tagged.whole : item.queueTag).map(TagParts.init) }

    /// The name alone: its time is in the right edge's column. In Jump to the tag stays beside it. A
    /// long name is cut and its tag isn't; the finish time goes first.
    private var title: some View {
        ViewThatFits(in: .horizontal) {
            name(item.name, tag: jump ? tag : nil, finish: tag?.finish)
            name(item.name, tag: jump ? tag : nil, finish: nil)
        }
    }

    private func name(_ label: String, tag: TagParts?, finish: String?) -> some View {
        HStack(spacing: 6) {
            Text(label).lineLimit(1)
            if let tag {
                HStack(spacing: 0) {
                    if item.hasStepTime { StepTimer().padding(.trailing, 3).foregroundStyle(Look.tone(tag.tone, scheme)) }
                    Text(tag.text).foregroundStyle(Look.tone(tag.tone, scheme))
                    if let finish { Text(" · " + finish).foregroundStyle(.secondary) }
                }
                .font(.callout.monospacedDigit()).fixedSize()
            }
        }
    }
}

/// The sand timer before the time left on a step that runs out, in the text's own size and color.
struct StepTimer: View {
    var body: some View { Image(systemName: "hourglass").imageScale(.small).accessibilityHidden(true) }
}

/// What this Mac lacks, with the button that helps, or that no thread fits. It stands in a row's columns.
private struct SetupLine: View {
    let line: LauncherModel.Alone
    @State private var copied = false
    @Environment(\.colorScheme) private var scheme
    static let height: CGFloat = 24
    /// Under it, before the first row.
    static let gap: CGFloat = 8

    private var setup: Setup? { if case .setup(let one) = line { one } else { nil } }

    private var symbol: String {
        guard let setup else { return "magnifyingglass" }
        return setup.blocks ? "exclamationmark.triangle.fill" : "info.circle"
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).frame(width: Look.iconWidth)
                .foregroundStyle(setup?.blocks == true ? Look.tone(.soon, scheme) : AnyShapeStyle(.secondary))
                .accessibilityHidden(true)
            Text(setup?.line ?? LauncherModel.noThread)
                .foregroundStyle(setup?.blocks == true ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            if let link = setup?.link { Link(link.title, destination: link.url).focusable(false) }
            if let command = setup?.command {
                Button(copied ? "Copied. Paste it in Terminal" : "Copy the sign-in command") {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(command, forType: .string)
                }
                .buttonStyle(.link).focusable(false).help(command)
            }
        }
        .font(.body).lineLimit(1)
        .frame(height: Self.height)
        .padding(.horizontal, Look.rowHorizontalPadding)
    }
}

/// A Mac as the icon Fleet and ParaDev Fleet's sidebar give it (hosts.json's `symbol`), in gray, with its name on hover. Nothing when it's the only
/// Mac.
struct MacIcon: View {
    let mac: Mac
    var font: Font = .callout

    var body: some View {
        if !mac.isOnly {
            Image(systemName: Self.known(mac.symbol)).font(font).foregroundStyle(.secondary)
                .frame(width: Look.macWidth)
                .help(mac.label)
                .accessibilityLabel(mac.label)
        }
    }

    /// A symbol this macOS doesn't have would draw nothing, so it becomes a plain computer.
    static func known(_ symbol: String) -> String {
        NSImage(systemSymbolName: symbol, accessibilityDescription: nil) == nil ? "desktopcomputer" : symbol
    }
}

/// A session's type as a small gray mark at the row's right, with its name on hover. A row without a
/// type keeps the space, so the columns before it stay in line.
private struct TypeMark: View {
    let type: SessionType?

    var body: some View {
        Group {
            if let type {
                Image(systemName: type.symbol).font(.caption).foregroundStyle(.secondary)
                    .help(type.title)
                    .accessibilityLabel(type.title)
            } else {
                Color.clear
            }
        }
        .frame(width: Look.markSize, height: Look.markSize)
    }
}

/// The row's ⌘ number as keycaps. A row past the ninth keeps the space, so the columns before it stay in line.
private struct RowKeys: View {
    let index: Int

    var body: some View {
        Group {
            if index < 9 { KeyCaps("⌘\(index + 1)").foregroundStyle(.secondary) } else { Color.clear.frame(height: 1) }
        }
        .frame(width: Look.keysWidth, alignment: .trailing)
    }
}

/// A prepared action is waiting in the workspace.
struct ActionMark: View {
    let label: String

    var body: some View {
        Image(systemName: "play.fill").font(.caption).foregroundStyle(Look.green)
            .help(label).accessibilityLabel(label)
    }
}

/// A dropped or pasted file under the prompt: an image's thumbnail or the
/// file's icon, with a button that removes it.
private struct AttachmentThumbnail: View {
    let file: URL
    /// For a screenshot the panel picked up, the app it was taken in.
    var app: ScreenshotApp?
    let onRemove: () -> Void
    @State private var image: NSImage?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Group {
            if let image {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFill()
            } else {
                Image(nsImage: NSWorkspace.shared.icon(forFile: file.path)).resizable().scaledToFit().padding(6)
            }
        }
        .frame(width: Look.attachmentSize, height: Look.attachmentSize)
        .background(Color.primary.opacity(0.06), in: shape)
        .clipShape(shape)
        .overlay { shape.strokeBorder(Color.primary.opacity(0.12)) }
        .overlay(alignment: .topTrailing) {
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill").font(.system(size: 15))
                    .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.6))
                    .padding(8).contentShape(Rectangle())
            }
            // Outside the button: taken back inside its label, the padding took no clicks past the drawn size.
            .buttonStyle(.plain).focusable(false).help("Remove").padding(-8)
            .offset(x: 5, y: -5)
        }
        .overlay(alignment: .bottomLeading) {
            if let icon = app.flatMap(Self.icon) {
                Image(nsImage: icon).resizable().frame(width: 18, height: 18)
                    .shadow(color: .black.opacity(0.35), radius: 1.5)
                    .padding(3)
            }
        }
        .help(app.map { "Screenshot of \($0.name)" } ?? file.lastPathComponent)
        .task(id: file) {
            guard Attachments.isImage(file) else { return }
            let file = file
            image = await Task.detached { Self.thumbnail(file) }.value
        }
    }

    private static func icon(_ app: ScreenshotApp) -> NSImage? {
        guard let id = app.bundleId, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
    }

    /// A small copy, so a full-size screenshot isn't decoded for every frame.
    nonisolated private static func thumbnail(_ file: URL) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 160,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: .zero)
    }
}

/// The icon of the ParaDev app sessions open in, as macOS draws it, beside the prompt: ParaDev Fleet's, else the official
/// app's. With neither installed, a sparkle stands in.
struct ParadevIcon: View {
    static let image: NSImage? = {
        let fork = ParadevApp.forkInstallPath
        if FileManager.default.fileExists(atPath: fork) { return NSWorkspace.shared.icon(forFile: fork) }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: ParadevApp.official.bundleId)
            .map { NSWorkspace.shared.icon(forFile: $0.path) }
    }()

    var body: some View {
        if let image = Self.image {
            Image(nsImage: image).resizable().interpolation(.high)
                .frame(width: Look.iconSize, height: Look.iconSize)
        } else {
            Image(systemName: "sparkle").foregroundStyle(.secondary)
        }
    }
}

/// The panel's glass, or a flat fill in `--snapshot`, since glass doesn't draw into a cached bitmap.
struct PanelGlass<S: Shape>: ViewModifier {
    let shape: S
    let tint: Color
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        if Look.flat {
            content.background(Color(white: colorScheme == .dark ? 0.14 : 0.96), in: shape)
        } else {
            content.glassEffect(.regular.tint(tint), in: shape)
        }
    }
}

/// The field, and the list under it uncovered from its top down as the glass grows. The rows keep
/// their places and the glass clips them. A list on its way out has already left the layout, so `leaving`, its height
/// while it was there, stands in for it: without that the glass snapped shut in one frame.
private struct Unroll: Layout {
    /// 0 with the list put away, 1 with all of it out.
    var shown: CGFloat
    let leaving: CGFloat
    var animatableData: CGFloat {
        get { shown }
        set { shown = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) }
        guard let field = sizes.first else { return .zero }
        let list = sizes.count > 1 ? sizes[1].height : leaving
        return CGSize(width: field.width, height: field.height + list * max(0, shown))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let full = ProposedViewSize(width: bounds.width, height: nil)
        var y = bounds.minY
        for subview in subviews {
            subview.place(at: CGPoint(x: bounds.minX, y: y), proposal: full)
            y += subview.sizeThatFits(full).height
        }
    }
}

/// Keeps a leaving list drawn while the glass closes over it. Its rows stay solid until the last of them.
private struct ListFade: ViewModifier, Animatable {
    var shown: CGFloat
    var animatableData: CGFloat {
        get { shown }
        set { shown = newValue }
    }

    func body(content: Content) -> some View { content.opacity(min(1, shown * 6)) }
}

/// A shadow drawn in the clear margin around the glass and cut out under it,
/// in place of the window's, which in dark mode draws a nearly opaque black
/// line along the glass's bottom edge.
struct GlassShadow<S: InsettableShape>: ViewModifier {
    let shape: S
    var shown = true

    func body(content: Content) -> some View {
        content.background {
            shape.fill(.black)
                .shadow(color: .black.opacity(shown ? 0.3 : 0), radius: 16, y: 8)
                .mask {
                    Rectangle().padding(-Look.shadowMargin)
                        .overlay { shape.inset(by: -0.5).blendMode(.destinationOut) }
                        .compositingGroup()
                }
        }
    }
}
