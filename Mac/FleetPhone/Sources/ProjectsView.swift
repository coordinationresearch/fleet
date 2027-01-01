import FleetPhoneKit
import SwiftUI

extension ProjectTile {
    init(_ row: WorkspaceRow, size: CGFloat, model: Model) {
        let known = model.projects.first { $0.id == row.projectID } ?? model.projects.first { $0.name == row.project }
        self.init(project: known ?? Project(id: row.projectID ?? "", name: row.project ?? "?"), size: size,
                  picture: known?.picture, shelf: model.pictures)
    }
}

extension EnvironmentValues {
    @Entry var inboxList: ScrollViewProxy?
}

struct FadingLine<Words: View>: View {
    var atLeast: CGFloat = 0
    @ViewBuilder let words: Words
    private static var fade: CGFloat { 28 }

    var body: some View {
        Room(atLeast: atLeast) { words }
            .mask {
                ViewThatFits(in: .horizontal) {
                    words.hidden().overlay { Rectangle() }
                    HStack(spacing: 0) {
                        Rectangle()
                        LinearGradient(colors: [Palette.black, Palette.black.opacity(0)], startPoint: .leading, endPoint: .trailing)
                            .frame(width: Self.fade)
                    }
                }
            }
            .lineLimit(1)
            .contentShape(.rect)
            .layoutPriority(1)
    }

    private struct Room: Layout {
        let atLeast: CGFloat

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let whole = subviews.first?.sizeThatFits(.unspecified) ?? .zero
            return CGSize(width: min(whole.width, max(atLeast, proposal.width ?? whole.width)), height: whole.height)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews.first?.place(at: bounds.origin, proposal: .unspecified)
        }
    }
}

private struct HeaderRow: Layout {
    var open: CGFloat

    var animatableData: CGFloat {
        get { open }
        set { open = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let whole = subviews.map { $0.sizeThatFits(.unspecified) }
        return CGSize(width: proposal.width ?? whole.map(\.width).reduce(0, +), height: whole.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let name = subviews[0], counts = subviews[1], chevron = subviews[2]
        let end = bounds.width - chevron.sizeThatFits(.unspecified).width
        let least = name.sizeThatFits(ProposedViewSize(width: 0, height: nil)).width
        let room = min(counts.sizeThatFits(.unspecified).width, max(0, end - least))
        func place(_ view: LayoutSubview, at x: CGFloat, _ width: CGFloat) {
            view.place(at: CGPoint(x: bounds.minX + x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(width: width, height: bounds.height))
        }
        place(name, at: 0, end - room * (1 - open))
        place(counts, at: end - room, room)
        place(chevron, at: end, bounds.width - end)
    }
}

struct ProjectsView: View {
    let tree: ProjectTree
    let priority: [WorkspaceRow]
    let recent: [RecentSession]
    let recentOpened: [RecentSession]
    let queue: [WorkspaceRow]
    let flat: FlatList?
    let clean: CleanList?
    let model: Model
    let now: Date
    @Binding var folds: ProjectFolds
    @Binding var whole: Set<String>
    let flyer: String?
    let landed: (CGRect?) -> Void
    let writing: (CGRect?) -> Void
    let removePress: (String) -> Void
    let marked: (String, CGRect?) -> Void
    let page: (InboxItem) -> Void
    private let read: Bool
    @State private var early: String?
    @State private var earlyTaps = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.inboxList) private var inboxList

    static let space = "list"
    static let tile: CGFloat = 22
    static let indent: CGFloat = 32

    init(rows: [WorkspaceRow]?, recent: [RecentSession], queue: [WorkspaceRow], flat: FlatList?, clean: CleanList?, model: Model, now: Date, folds: Binding<ProjectFolds>,
         whole: Binding<Set<String>>, flyer: String?, landed: @escaping (CGRect?) -> Void, writing: @escaping (CGRect?) -> Void,
         removePress: @escaping (String) -> Void, marked: @escaping (String, CGRect?) -> Void, page: @escaping (InboxItem) -> Void) {
        tree = ProjectTree(rows ?? [])
        read = rows != nil
        priority = ListSections.priority(rows ?? [])
        self.recent = recent
        recentOpened = WorkspaceRow.recent(model.status, outbox: model.outbox.entries, most: WorkspaceRow.recentRowsOpened, now: now)
        self.queue = queue
        self.flat = flat
        self.clean = clean
        self.model = model
        self.now = now
        _folds = folds
        _whole = whole
        self.flyer = flyer
        self.landed = landed
        self.writing = writing
        self.removePress = removePress
        self.marked = marked
        self.page = page
    }

    var body: some View {
        GlassEffectContainer(spacing: 0) {
            VStack(alignment: .leading, spacing: Metric.listCardGap) {
                if !read {
                    quiet("Sessions unknown: the worker sent no list")
                } else if let clean {
                    if model.listSort == .cleanList {
                        if clean.priority.isEmpty, clean.next.isEmpty { quiet("Nothing waits on you") }
                    } else if clean.priority.isEmpty, clean.projects.isEmpty, started.isEmpty {
                        quiet("No sessions")
                    }
                } else if let flat {
                    if flat.rows.isEmpty { quiet("No sessions") }
                } else if tree.projects.isEmpty, tree.idle.isEmpty, recent.isEmpty, queue.isEmpty {
                    quiet("No sessions")
                }
                if let clean {
                    cleaned(clean)
                } else if let flat {
                    if !flat.rows.isEmpty { all(flat).listCard() }
                } else {
                    byProject
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: onScreen.flatMap(\.rows), initial: true) { if SessionNav.shared.listed != $1 { SessionNav.shared.listed = $1 } }
        .task(id: earlyTaps) {
            guard early != nil, (try? await Task.sleep(for: .seconds(2))) != nil else { return }
            withAnimation(.easeOut(duration: 0.2)) { early = nil }
        }
    }

    @ViewBuilder
    private var byProject: some View {
        if !priority.isEmpty { priorities(priority).listCard() }
        if !recent.isEmpty { recents.listCard().id(ProjectTree.recentKey) }
        if !queue.isEmpty { queued.listCard() }
        ForEach(tree.projects) { project in
            VStack(alignment: .leading, spacing: 0) {
                header(project)
                if folds.isOpen(project.id) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(project.folders) { one in
                            VStack(alignment: .leading, spacing: 0) { folder(one) }
                                .padding(.horizontal, 16).clipped().padding(.horizontal, -16)
                                .geometryGroup()
                        }
                    }
                    .padding(.bottom, 6)
                    .transition(.opacity)
                }
            }
            .listCard()
        }
        if !tree.idle.isEmpty { VStack(alignment: .leading, spacing: 0) { idle }.listCard() }
    }

    @ViewBuilder
    private func cleaned(_ clean: CleanList) -> some View {
        if !clean.priority.isEmpty { priorities(clean.priority).listCard() }
        if model.listSort == .cleanList {
            if !clean.next.isEmpty { next(clean.next).listCard() }
        } else {
            if !started.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(started) { line($0.row, in: ProjectTree.recentKey, among: started.map(\.row), tag: age($0), copy: true, starting: $0.starting, step: $0.step) }
                }
                .listCard()
            }
            ForEach(clean.projects) { project in
                VStack(alignment: .leading, spacing: 0) {
                    switches(project)
                    if !project.shown.isEmpty {
                        VStack(alignment: .leading, spacing: 0) { ForEach(project.shown) { stage($0, of: project) } }
                            .padding(.bottom, 6)
                            .transition(.opacity)
                    }
                }
                .listCard()
            }
        }
    }

    private var started: [RecentSession] {
        let listed = Set((model.status?.workspaces ?? []).map(\.id))
        return recentOpened.filter { !listed.contains($0.id) }
    }

    private func known(_ id: String) -> Project? {
        model.projects.first { $0.id == id } ?? model.projects.first { $0.name == id }
    }

    private func switches(_ project: CleanList.Project) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if stacked {
                HStack(spacing: 0) {
                    name(of: project)
                    fold(project)
                }
            } else {
                HeaderRow(open: project.isOpen ? 1 : 0) {
                    name(of: project)
                    FadingLine { HStack(spacing: 0) { counts(project) } }
                        .opacity(project.isOpen ? 0 : 1)
                        .animation(turn(after: !project.isOpen), value: project.isOpen)
                        .accessibilityHidden(project.isOpen)
                        .allowsHitTesting(!project.isOpen)
                    fold(project)
                        .animation(opening, value: project.isOpen)
                }
                .animation(turn(after: project.isOpen), value: project.isOpen)
            }
            if stacked, !project.isOpen, !project.counts.isEmpty {
                Flow { counts(project) }.padding(.leading, Self.indent - Self.countInset)
                    .transition(.opacity.animation(countFade))
            }
        }
        .overlay { if project.isOpen { opened(project) } }
    }

    private var countFade: Animation? { reduceMotion ? nil : .easeOut(duration: 0.1) }

    private func turn(after: Bool) -> Animation? { countFade?.delay(after ? 0.1 : 0) }

    private func opened(_ project: CleanList.Project) -> some View {
        Menu { stagePicks(project) } label: { Color.clear.contentShape(.rect) } primaryAction: { press(project) }
            .menuStyle(.button)
            .buttonStyle(RowPressStyle())
            .menuOrder(.fixed)
            .accessibilityHidden(true)
    }

    private func stagePicks(_ project: CleanList.Project) -> some View {
        ForEach(project.counts) { one in
            Toggle("\(one.stage.icon ?? "") \(one.stage.title) (\(one.count))",
                   isOn: Binding(get: { one.isShown }, set: { _ in choose { $0.toggle(one.stage, in: project.id) } }))
        }
    }

    private var stacked: Bool { typeSize.isAccessibilitySize }

    private static let nameRoom: CGFloat = 72
    private static let countInset: CGFloat = 5

    private func fold(_ project: CleanList.Project) -> some View {
        Button { press(project) } label: {
            chevron(project.isOpen)
                .padding(.leading, 8)
                .frame(minHeight: Metric.projectRow)
                .contentShape(.rect)
        }
        .buttonStyle(RowPressStyle())
        .accessibilityHidden(true)
    }

    private func press(_ project: CleanList.Project) { choose { $0.press(project: project.id, hasOwnRows: project.hasOwnRows) } }

    private func name(of project: CleanList.Project) -> some View {
        Button { press(project) } label: {
            title(project.id, project.name, known(project.id), open: nil) { EmptyView() }
                .opacity(project.hasRows ? 1 : 0.5)
                .contentShape(.rect)
        }
        .buttonStyle(RowPressStyle(release: 0.1))
        .accessibilityLabel([project.name, known(project.id)?.detail].compactMap { $0 }.joined(separator: ", "))
        .accessibilityValue(project.isOpen ? "Expanded" : "Collapsed")
        .accessibilityAddTraits(.isHeader)
        .accessibilityActions {
            if project.isOpen {
                ForEach(project.counts) { one in
                    Button("\(one.isShown ? "Hide" : "Show") \(one.stage.title)") { choose { $0.toggle(one.stage, in: project.id) } }
                }
            }
        }
    }

    private func counts(_ project: CleanList.Project) -> some View {
        ForEach(project.counts) { one in
            Button { choose { $0.toggle(one.stage, in: project.id) } } label: {
                Text("\(one.stage.icon ?? "")\(one.count)")
                    .font(.footnote.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Palette.text)
                    .opacity(one.isShown ? 1 : 0.4)
                    .padding(.horizontal, Self.countInset)
                    .frame(minWidth: 36, minHeight: Metric.projectRow)
                    .contentShape(.rect)
            }
            .buttonStyle(RowPressStyle())
            .accessibilityLabel("\(one.count) \(one.stage.title) in \(project.name)")
            .accessibilityAddTraits(one.isShown ? [.isToggle, .isSelected] : .isToggle)
        }
    }

    private func choose(_ change: (inout CleanChoices) -> Void) {
        withAnimation(opening) { change(&model.cleanChoices) }
    }

    private var opening: Animation? { reduceMotion ? nil : .spring(duration: 0.3) }

    @ViewBuilder
    private func stage(_ folder: ProjectTree.Folder, of project: CleanList.Project) -> some View {
        let more = cut(folder.rows, ProjectTree.folderRows, of: folder.id)
        ForEach(folder.rows.dropLast(more)) { line($0, in: folder.project, among: project.rows, time: $0.tag(now: now), staged: true) }
        if more > 0 { showMore(more, of: folder.id).padding(.leading, Self.indent) }
    }

    private func next(_ rows: [WorkspaceRow]) -> some View {
        let more = cut(rows, CleanList.nextRows, of: ProjectTree.nextKey)
        return section(ProjectTree.nextKey, "Next", symbol: "list.number", count: rows.count) { under in
            stages(ListSections.counts(rows), under: under)
        } rows: {
            ForEach(rows.dropLast(more)) { line($0, in: ProjectTree.nextKey, among: rows, time: $0.tag(now: now), copy: true) }
            if more > 0 { showMore(more, of: ProjectTree.nextKey).padding(.leading, Self.indent) }
        }
    }

    private func quiet(_ line: String) -> some View {
        Text(line)
            .font(.subheadline.weight(.medium).monospacedDigit())
            .foregroundStyle(Palette.quiet)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
    }

    private func priorities(_ priority: [WorkspaceRow]) -> some View {
        let shown = marked(priority), hidden = priority.count - shown.count
        return section(ProjectTree.priorityKey, "Priority", symbol: "star", count: priority.count) { under in
            stages(ListSections.counts(priority), under: under)
        } rows: {
            ForEach(shown) { row in
                line(row, in: ProjectTree.priorityKey, among: shown, time: row.tag(now: now), copy: true, badge: true)
            }
            if hidden > 0 { showMore(hidden, "running", of: ProjectTree.priorityKey).padding(.leading, Self.indent) }
        }
    }

    private var recents: some View {
        let shown = recentShown, more = recentOpened.count - recent.count
        return section(ProjectTree.recentKey, "Recent", symbol: "clock", count: shown.count) { _ in recentSummary } rows: {
            ForEach(shown) { line($0.row, in: ProjectTree.recentKey, among: shown.map(\.row), tag: age($0), copy: true, starting: $0.starting, step: $0.step) }
            if more > 0 { showMore(more, of: ProjectTree.recentKey, folds: true).padding(.leading, Self.indent) }
        }
    }

    private var queued: some View {
        let more = cut(queue, ListSections.queueRows, of: ProjectTree.queueKey)
        let asking = ListSections.counts(queue, asking: true)
        return section(ProjectTree.queueKey, "Queue", symbol: "list.number",
                       count: folds.isOpen(ProjectTree.queueKey) ? queue.count : asking.reduce(0) { $0 + $1.rows.count }) { under in
            stages(asking, under: under)
        } rows: {
            ForEach(queue.dropLast(more)) { row in line(row, in: ProjectTree.queueKey, among: queue, time: row.tag(now: now), copy: true) }
            if more > 0 { showMore(more, of: ProjectTree.queueKey).padding(.leading, Self.indent) }
        }
    }

    private func section(_ key: String, _ title: String, symbol: String, count: Int, @ViewBuilder summary: (_ under: Bool) -> some View,
                         @ViewBuilder rows: () -> some View) -> some View {
        let open = folds.isOpen(key)
        return VStack(alignment: .leading, spacing: 0) {
            Button { tap(key) } label: {
                VStack(alignment: .leading, spacing: 0) {
                    sectionTitle(title, symbol, open: open) { if !open, !stacked { FadingLine { summary(false) }.layoutPriority(2) } }
                    if !open, stacked { summary(true).padding(.leading, Self.indent).padding(.bottom, 8) }
                }
                .contentShape(.rect)
            }
            .buttonStyle(RowPressStyle())
            .accessibilityLabel("\(title), \(count)")
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            if open { VStack(alignment: .leading, spacing: 0) { rows() }.padding(.bottom, 6) }
        }
    }

    @ViewBuilder
    private func stages(_ counts: [ProjectTree.Folder], under: Bool) -> some View {
        if under { Flow { tally(counts) } } else { HStack(spacing: 8) { tally(counts) }.fixedSize() }
    }

    private func all(_ flat: FlatList) -> some View {
        let more = flat.cut(whole: whole)
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(flat.rows.dropLast(more)) { line($0.row, in: flat.key, among: flat.rows.map(\.row), tag: age($0), copy: true, starting: $0.starting, step: $0.step, lands: true) }
            if more > 0 { showMore(more, of: flat.key).padding(.leading, Self.indent) }
        }
        .padding(.vertical, 2)
    }


    private func showMore(_ count: Int, _ what: String = "more", of key: String, folds: Bool = false) -> some View {
        let less = folds && whole.contains(key)
        return Button {
            withAnimation(reduceMotion ? nil : .spring(duration: 0.3)) {
                if less { whole.remove(key); inboxList?.scrollTo(key, anchor: .top) } else { whole.insert(key) }
            }
        } label: {
            Text(less ? "Show less" : "Show \(count) \(what)")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Palette.secondary)
                .frame(maxWidth: .infinity, minHeight: Metric.sessionRow, alignment: .leading)
                .contentShape(.rect)
        }
        .buttonStyle(RowPressStyle())
    }

    private func sectionTitle(_ title: String, _ symbol: String, open: Bool, @ViewBuilder summary: () -> some View) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.body.weight(.medium)).foregroundStyle(Palette.secondary)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .frame(width: Self.tile).accessibilityHidden(true)
            FadingLine(atLeast: Self.nameRoom) { Text(title).font(.title3.weight(.semibold)).foregroundStyle(Palette.text) }
            Spacer(minLength: 8)
            summary()
            chevron(open)
        }
        .frame(minHeight: Metric.projectRow)
    }

    private var recentSummary: some View {
        HStack(spacing: 4) {
            ForEach(recent.enumerated().filter { i, one in
                recent.firstIndex { ($0.row.projectID ?? $0.row.project) == (one.row.projectID ?? one.row.project) } == i
            }.map(\.element)) { ProjectTile($0.row, size: 18, model: model) }
            if let age = age(recent[0]) { Text(age).padding(.leading, 4) }
        }
        .font(.footnote.weight(.medium).monospacedDigit())
        .foregroundStyle(Palette.secondary)
        .fixedSize()
    }

    private func age(_ one: RecentSession) -> String? { one.at.map { Age.text(now.timeIntervalSince($0)) ?? "now" } }

    private func tap(_ id: String) {
        withAnimation(reduceMotion ? nil : .spring(duration: 0.3)) { folds.tap(id) }
        if model.demo == nil { folds.keep(in: .standard) }
    }

    private func header(_ project: ProjectTree.Project) -> some View {
        let open = folds.isOpen(project.id)
        let counts = folds.counts(project)
        let known = known(project.id)
        return Button { tap(project.id) } label: {
            VStack(alignment: .leading, spacing: 0) {
                title(project.id, project.name, known, open: open) {
                    if !stacked { FadingLine { HStack(spacing: 8) { tally(counts) } }.layoutPriority(2) }
                }
                if stacked, !counts.isEmpty { Flow { tally(counts) }.padding(.bottom, 8) }
            }
            .contentShape(.rect)
        }
        .buttonStyle(RowPressStyle())
        .accessibilityLabel(([project.name, known?.detail].compactMap { $0 } + counts.map { "\($0.rows.count) \($0.stage.title)" })
            .joined(separator: ", "))
        .accessibilityValue(open ? "Expanded" : "Collapsed")
    }

    private func title(_ id: String, _ name: String, _ known: Project?, open: Bool?,
                       @ViewBuilder counts: () -> some View) -> some View {
        HStack(spacing: 10) {
            ProjectTile(project: known ?? Project(id: id, name: name), size: Self.tile,
                        picture: known?.picture, shelf: model.pictures)
            FadingLine(atLeast: Self.nameRoom) {
                HStack(spacing: 10) {
                    Text(name).font(.title3.weight(.semibold)).foregroundStyle(Palette.text)
                    if let detail = known?.detail {
                        Text(detail).font(.footnote).foregroundStyle(Palette.secondary)
                    }
                }
            }
            Spacer(minLength: 8)
            counts()
            if let open { chevron(open) }
        }
        .frame(minHeight: Metric.projectRow)
    }

    private func tally(_ counts: [ProjectTree.Folder]) -> some View {
        ForEach(counts) { Text("\($0.stage.icon ?? "")\($0.rows.count)") }
            .font(.footnote.weight(.medium).monospacedDigit())
            .foregroundStyle(Palette.secondary)
    }

    @ViewBuilder
    private func folder(_ folder: ProjectTree.Folder) -> some View {
        let open = folds.isOpen(folder.id)
        Button { tap(folder.id) } label: {
            HStack(spacing: 10) {
                Text(folder.stage.icon ?? "").dynamicTypeSize(...DynamicTypeSize.xxxLarge).frame(width: Self.tile).fixedSize()
                Text("\(folder.stage.title) (\(folder.rows.count))").monospacedDigit()
                Spacer(minLength: 0)
                chevron(open)
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Palette.secondary)
            .frame(minHeight: Metric.folderRow)
            .contentShape(.rect)
        }
        .buttonStyle(RowPressStyle())
        .accessibilityLabel("\(folder.stage.title), \(folder.rows.count)")
        .accessibilityValue(open ? "Expanded" : "Collapsed")
        if open {
            let more = cut(folder.rows, ProjectTree.folderRows, of: folder.id)
            ForEach(folder.rows.dropLast(more)) { row in
                line(row, in: folder.project, among: folder.rows, time: row.tag(now: now))
            }
            if more > 0 { showMore(more, of: folder.id).padding(.leading, Self.indent) }
        }
    }

    @ViewBuilder
    private var idle: some View {
        let open = folds.isOpen(ProjectTree.idleKey)
        let rows = tree.idle.flatMap { $0.folders.flatMap(\.rows) }
        Button { tap(ProjectTree.idleKey) } label: {
            HStack(spacing: 10) {
                Text("No stage (\(rows.count))").monospacedDigit()
                Spacer(minLength: 8)
                chevron(open)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Palette.secondary)
            .frame(minHeight: Metric.projectRow)
            .contentShape(.rect)
        }
        .buttonStyle(RowPressStyle())
        .accessibilityValue(open ? "Expanded" : "Collapsed")
        if open { ForEach(rows) { line($0, in: ProjectTree.idleKey, among: rows, tag: $0.project) } }
    }

    private var wordSwap: AnyTransition {
        reduceMotion ? .identity : .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.12).delay(0.1)),
                                               removal: .opacity.animation(.easeOut(duration: 0.1)))
    }

    @ViewBuilder
    private func line(_ row: WorkspaceRow, in card: String, among: [WorkspaceRow], tag: String? = nil, time: RowTime? = nil, copy: Bool = false, badge: Bool = false,
                      starting: Bool = false, step: StartStep? = nil, lands: Bool = false, staged: Bool = false) -> some View {
        let large = typeSize.isAccessibilitySize
        let beside = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 10))
        let step = model.statusKeptAt == nil && model.statusTrouble.since == nil ? step : nil
        let label = beside {
            PriorityMark.named(row.name ?? "A workspace", badge ? nil : row.priority).font(.callout).foregroundStyle(Palette.text).lineLimit(large ? 3 : 1)
                .frame(maxWidth: starting && !large ? nil : .infinity, alignment: .leading)
                .layoutPriority(starting ? 1 : 0)
            HStack(alignment: .firstTextBaseline, spacing: starting ? 0 : 5) {
                if starting {
                    if row.id == early {
                        Text("Still starting").foregroundStyle(Palette.secondary).fixedSize().padding(.trailing, 5).transition(wordSwap).accessibilityHidden(true)
                    } else if let step {
                        stepWords(step, wraps: large).id(step.words).transition(wordSwap)
                    }
                    ProgressView().controlSize(.small).accessibilityLabel(row.id == early ? "Still starting" : step?.words ?? "Starting")
                        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
                } else if let time {
                    RowNumber(time: time)
                } else if let tag {
                    Text(tag).monospacedDigit().foregroundStyle(Palette.secondary).lineLimit(1).fixedSize()
                }
                if copy || staged, !starting { StageIcon(row).font(.footnote) }
            }
            .frame(maxWidth: starting ? .infinity : nil, alignment: large ? .leading : .trailing)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: step)
        }
        .font(.subheadline)
        .padding(.vertical, large ? 6 : 0)
        .frame(minHeight: Metric.sessionRow)
        .padding(.leading, Self.indent)
        .overlay(alignment: .leading) {
            if copy {
                ProjectTile(row, size: 18, model: model)
                    .overlay(alignment: .topTrailing) {
                        if badge, let mark = row.priority {
                            PriorityMark(mark).font(.system(size: 10)).fixedSize()
                                .background { if mark == .urgent { Circle().fill(Palette.ground).padding(2) } }
                                .offset(x: 5, y: -4)
                        }
                    }
                    .frame(width: Self.tile)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel([badge ? row.priority?.title : nil, row.project ?? "No project"].compactMap { $0 }.joined(separator: " "))
            }
        }
        .contentShape(.rect)
        .background {
            if !copy || lands, row.id == flyer {
                Color.clear
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)).halves } action: { landed($0) }
                    .onDisappear { landed(nil) }
            }
        }
        .accessibilityElement(children: .combine)
        if !starting, let target = SessionTarget(row) {
            Button { open(target, in: card, among: among.map(\.id)) } label: { label }
                .buttonStyle(RowPressStyle())
                .marksOpen(row.id, card, in: Self.space, brought: marked)
                .accessibilityHint("Opens the session")
                .sessionMenu(row, target, model: model)
        } else {
            let waiting = Button { if starting { tapEarly(row.id) } } label: { label }
                .buttonStyle(RowPressStyle())
            waiting
        }
    }

    private func stepWords(_ step: StartStep, wraps: Bool) -> some View {
        Group {
            if wraps {
                Text(step.words).padding(.trailing, 5)
            } else {
                ViewThatFits(in: .horizontal) {
                    Text(step.words).fixedSize().padding(.trailing, 5)
                    if let short = step.short { Text(short).fixedSize().padding(.trailing, 5) }
                    Color.clear.frame(width: 0, height: 0)
                }
            }
        }
        .foregroundStyle(Palette.secondary)
        .accessibilityHidden(true)
    }

    private func cut(_ rows: [WorkspaceRow], _ most: Int, of key: String) -> Int {
        whole.contains(key) ? 0 : max(0, rows.count - most)
    }

    private var recentShown: [RecentSession] { whole.contains(ProjectTree.recentKey) ? recentOpened : recent }

    private func marked(_ rows: [WorkspaceRow]) -> [WorkspaceRow] {
        clean != nil || whole.contains(ProjectTree.priorityKey) ? rows : rows.filter { $0.stage != "running" }
    }

    private var onScreen: [SessionOrder.Section] {
        func section(_ key: String, _ rows: [WorkspaceRow]) -> SessionOrder.Section { .init(key, folds.isOpen(key) ? rows : []) }
        func folders(_ project: ProjectTree.Project) -> [WorkspaceRow] {
            project.folders.filter { folds.isOpen($0.id) }.flatMap { $0.rows.dropLast(cut($0.rows, ProjectTree.folderRows, of: $0.id)) }
        }
        func all(_ rows: [RecentSession]) -> [WorkspaceRow] { rows.filter { !$0.starting }.map(\.row) }
        if let clean {
            let first = section(ProjectTree.priorityKey, marked(clean.priority))
            if model.listSort == .cleanList {
                return [first, section(ProjectTree.nextKey, clean.next.dropLast(cut(clean.next, CleanList.nextRows, of: ProjectTree.nextKey)))]
            }
            return [first, .init(ProjectTree.recentKey, all(started))] + clean.projects.map { project in
                .init(project.id, project.shown.flatMap { $0.rows.dropLast(cut($0.rows, ProjectTree.folderRows, of: $0.id)) })
            }
        }
        if let flat {
            return [.init(flat.key, flat.cards.dropLast(flat.cardsCut(whole: whole)).compactMap(\.session)
                              + all(flat.rows.dropLast(flat.cut(whole: whole))).compactMap { SessionTarget($0) })]
        }
        return [section(ProjectTree.priorityKey, marked(priority)), section(ProjectTree.recentKey, all(recentShown)),
                section(ProjectTree.queueKey, queue.dropLast(cut(queue, ListSections.queueRows, of: ProjectTree.queueKey)))]
            + tree.projects.map { section($0.id, folders($0)) }
            + [section(ProjectTree.idleKey, tree.idle.flatMap { $0.folders.flatMap(\.rows) })]
    }

    private func open(_ session: SessionTarget, in card: String, row: Int? = nil, among: [String]) {
        SessionNav.shared.open(session, model: model, run: SessionOrder(onScreen, from: session, in: card, row: row), among: among)
    }

    private func tapEarly(_ id: String) {
        withAnimation(.easeOut(duration: 0.2)) { early = id }
        earlyTaps += 1
    }

    private func chevron(_ open: Bool) -> some View {
        Image(systemName: "chevron.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(Palette.tertiary)
            .rotationEffect(.degrees(open ? 90 : 0))
            .accessibilityHidden(true)
    }
}

private extension CGRect {
    nonisolated var halves: CGRect {
        func half(_ v: CGFloat) -> CGFloat { (v * 2).rounded() / 2 }
        return CGRect(x: half(minX), y: half(minY), width: half(width), height: half(height))
    }
}
