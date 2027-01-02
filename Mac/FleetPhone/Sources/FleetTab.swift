import FleetPhoneKit
import FleetKit
import SwiftUI

struct FleetTab: View {
    let model: Model
    let showing: Bool
    let across: CGFloat?
    @Bindable private var nav = FleetNav.shared
    @Environment(\.barsOnSide) private var barsOnSide
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var topInset: CGFloat = 0
    @State private var warningHeight: CGFloat = 0
    @AppStorage("cardsShare") private var cardsShare = ListWidth.half
    @State private var position = ScrollPosition(edge: .top)
    @State private var isStacked = true
    private var cardsShow: Bool { across != nil || nav.path.isEmpty }

    private var reading: FleetReading { model.fleet }
    private func problems(at date: Date) -> [String] {
        let own = model.fleetTrouble.since != nil ? model.fleetTrouble.line(at: date) : reading.problem
        return [own, reading.upstreamProblem].compactMap { $0 }
    }

    private func warnings(at date: Date) -> [Warning] {
        let said = problems(at: date)
        let own = said.map { Warning(text: $0) }
        guard let item = nav.arrived else { return own }
        return own + FleetFeed.shared.banner(item, now: date, said: said).map { line in
            Warning(text: line.text, alarm: false, cause: line.cause, part: line.part,
                    symbol: line.stale ? (line.updating ? "arrow.clockwise" : "clock") : "info.circle")
        }
    }

    var body: some View {
        Group {
            if let across {
                split(across).onAppear { isStacked = false }
            } else {
                NavigationStack(path: isStacked ? $nav.path.plays { $1.count > $0.count ? .jump : nil } : .constant([])) {
                    tab
                        .toolbarVisibility(barsOnSide ? .visible : .hidden, for: .navigationBar)
                        .navigationDestination(for: FleetPage.self) { screen($0) }
                }
                .overlay(alignment: .bottom) { toasts }
                .task {
                    guard !isStacked else { return }
                    try? await Task.sleep(for: .milliseconds(50))
                    guard !Task.isCancelled else { return }
                    withTransaction(\.disablesAnimations, true) { isStacked = true }
                }
            }
        }
        .onChange(of: across != nil, initial: true) { nav.isBeside = $1 }
        .task(id: showing) {
            guard showing else { return }
            while !Task.isCancelled {
                await model.refreshFleet()
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .task(id: showing && across == nil && nav.path.isEmpty) {
            guard showing, across == nil, nav.path.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(600))
            while !Task.isCancelled {
                await FleetFeed.shared.takeStills(missing: false, tint: Palette.text) { nav.path.isEmpty }
                try? await Task.sleep(for: .seconds(15))
            }
        }
        .task(id: [showing && cardsShow, across == nil, model.hasToken]) {
            guard showing, cardsShow, model.demo == nil, model.hasToken else { return }
            while !Task.isCancelled {
                await FleetFeed.shared.readOld()
                guard !Task.isCancelled else { return }
                if across == nil { await FleetFeed.shared.takeStills(missing: false, tint: Palette.text) { nav.path.isEmpty } }
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .task(id: "\(showing) \(model.fleetTrouble.failures)") {
            guard showing, let wait = model.fleetTrouble.retry else { return }
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            await model.refreshFleet()
        }
    }


    @ViewBuilder private func screen(_ page: FleetPage, isBeside: Bool = false) -> some View {
        switch page {
        case .item(let item): FleetScreen(item: item, model: model, toast: warningHeight, isBeside: isBeside)
        }
    }

    private var toasts: some View {
        VStack(spacing: 10) {
            TimelineView(.periodic(from: .now, by: 5)) { context in
                WarningToast(lines: warnings(at: context.date)) { warningHeight = $0 }
            }
            .padding(.horizontal, Metric.gutter)
            .padding(.bottom, 8)
        }
        .animation(.spring(duration: 0.4), value: model.fleetTrouble)
        .animation(.spring(duration: 0.4), value: reading.problem)
    }

    private var tab: some View {
        ZStack {
            Backdrop(under: across == nil ? .cards : .labels)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            header
                            status
                        }
                    }
                    TimelineView(.periodic(from: .now, by: 5)) { context in
                        cards(now: context.date)
                    }
                    NotSetUp(reading: reading)
                }
                .padding(.horizontal, Metric.gutter)
                .padding(.top, across == nil && (barsOnSide || besideClock) ? 8 - topInset : 8)
                .padding(.bottom, 40 + (across == nil ? warningHeight : 0))
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .background(alignment: .top) { if across == nil { HeaderGlow().padding(.horizontal, -Metric.gutter).offset(y: -120) } }
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .modifier(CardsPlace(position: $position))
            .refreshable {
                await model.refreshFleet()
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { topInset = $0 }
    }

    private var besideClock: Bool { DuoHinge.shared.hasHinge && sizeClass == .regular && !barsOnSide }

    private var header: some View {
        Text("Fleet")
            .font(.largeTitle.weight(.bold))
            .foregroundStyle(Palette.text)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, barsOnSide || besideClock ? Metric.sideBarTop - 28 : 4)
    }

    private var status: some View {
        HStack(spacing: 6) {
            if let up = reading.reply?.upstream {
                if !up.ok { Circle().fill(Palette.red).frame(width: 7, height: 7) }
                TimelineView(.periodic(from: .now, by: 5)) { context in
                    let ago = up.fetchedAt.map { Ago.text($0, now: context.date) }
                    Text(up.ok ? ago.map { "Updated \($0)" } ?? "Updated"
                         : ["\(up.host ?? "The feed") didn't answer", ago.map { "last read \($0)" }].compactMap { $0 }.joined(separator: " · "))
                }
            }
            if model.fleetLoading { ProgressView().controlSize(.mini) }
        }
        .font(.subheadline)
        .monospacedDigit()
        .foregroundStyle(Palette.quiet)
        .lineLimit(1)
        .frame(minHeight: 18)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func opens(_ item: FleetItem, @ViewBuilder card: (Bool?) -> some View) -> some View {
        if reading.glance == nil {
            card(false)
        } else if reading.hasCard(item) {
            NavigationLink(value: FleetPage.item(item)) { card(nil) }.buttonStyle(.plain)
        }
    }

    private func cards(now: Date) -> some View {
        let now = model.now(now)
        let g = reading.glance
        return GlassEffectContainer(spacing: 10) {
            VStack(spacing: 10) {
                opens(.quotas) { isOpen in
                    FleetCard(title: "Quotas", symbol: FleetItem.quotas.symbol, freshness: reading.freshness(.quotas, now: now),
                              note: reading.note(.quotas, now: now), opens: isOpen == nil, isOpen: isOpen == true) {
                        if let q = g?.quotas { QuotasFace(card: QuotasCard(q)) }
                    }
                }
                opens(.pipeline) { isOpen in
                    FleetCard(title: "Pipeline", symbol: FleetItem.pipeline.symbol, freshness: reading.freshness(.pipeline, now: now),
                              note: reading.note(.pipeline, now: now), opens: isOpen == nil, isOpen: isOpen == true) {
                        if let p = g?.pipeline { PipelineFace(card: PipelineCard(p, macs: g?.macs?.macs ?? [])) }
                    }
                }
                opens(.macs) { isOpen in
                    FleetCard(title: "Macs", symbol: FleetItem.macs.symbol, freshness: reading.freshness(.macs, now: now),
                              note: reading.note(.macs, now: now), opens: isOpen == nil, isOpen: isOpen == true) {
                        if let m = g?.macs { MacsFace(card: MacsCard(m)) }
                    }
                }
                opens(.battery) { isOpen in
                    FleetCard(title: ["Battery", g?.battery?.mac].compactMap { $0 }.joined(separator: " · "),
                              symbol: FleetItem.battery.symbol, freshness: reading.freshness(.battery, now: now),
                              note: reading.note(.battery, now: now), opens: isOpen == nil, isOpen: isOpen == true) {
                        if let b = g?.battery { BatteryFace(card: BatteryCard(b)) }
                    }
                }
            }
        }
    }
}

private struct CardsPlace: ViewModifier {
    @Binding var position: ScrollPosition

    func body(content: Content) -> some View {
        if DuoHinge.shared.hasHinge {
            content.scrollPosition($position).keeps(FleetNav.shared.cardsPlace, position: $position)
        } else { content }
    }
}

private struct ByWidth<Wide: View, Narrow: View>: View {
    @ScaledMetric private var least: CGFloat
    private let wide: Wide
    private let narrow: Narrow

    init(least: CGFloat, @ViewBuilder wide: () -> Wide, @ViewBuilder narrow: () -> Narrow) {
        _least = ScaledMetric(wrappedValue: least, relativeTo: .caption)
        self.wide = wide()
        self.narrow = narrow()
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            wide.frame(idealWidth: least, maxWidth: .infinity, alignment: .leading)
            narrow
        }
    }
}

private let roomBeside: CGFloat = 390

struct FleetCard<Content: View>: View {
    let title: String
    let symbol: String
    let freshness: Freshness
    var note: String?
    var opens = false
    var isOpen = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                Image(systemName: symbol)
                    .foregroundStyle(Palette.secondary)
                Text(title)
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                if opens || updating { Spacer(minLength: 8) }
                if updating {
                    ProgressView().controlSize(.mini)
                }
                if opens {
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Palette.tertiary)
                }
            }
            .font(.subheadline.weight(.semibold))
            switch freshness {
            case .never:
                Text("no reading yet")
                    .font(.subheadline)
                    .foregroundStyle(Palette.secondary)
            case .fresh:
                content()
                if let note, !note.isEmpty { footnote(note, symbol: nil) }
            case .stale:
                content()
                footnote(freshness.line ?? "", symbol: "clock")
            case .updating(let age):
                if age != nil { content() }
                footnote(freshness.line ?? "", symbol: "clock")
            }
        }
        .glassCard(tint: isOpen ? Palette.text : nil, padding: 16)
        .contentShape(.rect(cornerRadius: Metric.cardRadius))
        .accessibilityElement(children: .combine)
    }

    private func footnote(_ text: String, symbol: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            if let symbol { Image(systemName: symbol) }
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.footnote)
        .foregroundStyle(Palette.secondary)
    }

    private var updating: Bool {
        if case .updating = freshness { true } else { false }
    }
}

private struct Stat: View {
    let value: String
    let label: String
    var color: Color = Palette.text

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value)
                .font(.system(size: 24, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(color)
                .lineLimit(1)
                .fixedSize()
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(Palette.secondary)
                .lineLimit(1)
                .fixedSize()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct Legend: View {
    struct Item: Hashable {
        let label: String
        let color: Color
        var square = false
    }
    let items: [Item]

    var body: some View {
        Flow(spacing: 10) {
            ForEach(items, id: \.self) { item in
                HStack(spacing: 4) {
                    if item.square {
                        RoundedRectangle(cornerRadius: 2, style: .continuous).fill(item.color).frame(width: 8, height: 8)
                    } else {
                        Circle().fill(item.color).frame(width: 8, height: 8)
                    }
                    Text(item.label).monospacedDigit()
                }
            }
        }
        .font(.caption)
        .foregroundStyle(Palette.secondary)
    }
}

private struct QuotasFace: View {
    let card: QuotasCard
    private func ink(_ i: Ink) -> Color { Palette.color(i) }

    var body: some View {
        if card.bars.isEmpty && card.others.isEmpty {
            stacked
        } else {
            ByWidth(least: roomBeside) { beside } narrow: { stacked }
        }
    }

    private var beside: some View {
        HStack(alignment: .top, spacing: 20) {
            Grid(alignment: .topLeading, horizontalSpacing: 18, verticalSpacing: 10) {
                GridRow {
                    Stat(value: card.left, label: "left this week", color: Palette.big(card.leftInk))
                    if let pace = card.pace { Stat(value: pace, label: "pace", color: Palette.big(card.paceInk)) }
                }
                GridRow {
                    if let room = card.roomShort { Stat(value: room, label: "have room") }
                    if let dry = card.dry {
                        Text(dry).font(.footnote.weight(.semibold)).foregroundStyle(ink(card.dryInk)).fixedSize()
                            .frame(maxHeight: .infinity, alignment: .center)
                    }
                }
            }
            .fixedSize()
            AccountBars(bars: card.bars, others: card.others, row: 45, widest: 44)
        }
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Stat(value: card.left, label: "left this week", color: Palette.big(card.leftInk))
                if let pace = card.pace { Stat(value: pace, label: "pace", color: Palette.big(card.paceInk)) }
                if let room = card.roomShort { Stat(value: room, label: "have room") }
            }
            if !card.bars.isEmpty || !card.others.isEmpty { AccountBars(bars: card.bars, others: card.others) }
            if let dry = card.dry {
                Text(dry)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(ink(card.dryInk))
            }
        }
    }
}

private struct AccountBars: View {
    let bars: [QuotasCard.Bar]
    let others: [QuotasCard.Bar]
    var row: CGFloat = 26
    var widest: CGFloat = 30
    private let gap: CGFloat = 4

    var body: some View {
        let stacked = bars.count > 6
        let columns = stacked ? (bars.count + 1) / 2 : bars.count
        let full = row * 2 + gap
        HStack(alignment: .bottom, spacing: 3) {
            ForEach(0..<columns, id: \.self) { i in
                if stacked {
                    VStack(spacing: gap) {
                        QuotaBar(left: bars[i].left, tick: bars[i].tick, height: row, width: widest)
                        if i + columns < bars.count {
                            QuotaBar(left: bars[i + columns].left, tick: bars[i + columns].tick, height: row, width: widest)
                        } else {
                            Color.clear.frame(maxWidth: widest).frame(height: row)
                        }
                    }
                } else {
                    QuotaBar(left: bars[i].left, tick: bars[i].tick, height: full, width: widest)
                }
            }
            if !others.isEmpty {
                if !bars.isEmpty {
                    Capsule().fill(Palette.rule).frame(width: 2, height: full).padding(.horizontal, 5)
                }
                ForEach(Array(others.enumerated()), id: \.offset) { _, bar in QuotaBar(left: bar.left, tick: bar.tick, height: full, width: widest) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityHidden(true)
    }
}

private struct PipelineFace: View {
    let card: PipelineCard
    private func ink(_ i: Ink) -> Color { Palette.color(i) }

    var body: some View {
        ByWidth(least: roomBeside) { beside } narrow: { stacked }
    }

    private var beside: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 20) {
                Grid(alignment: .topLeading, horizontalSpacing: 18, verticalSpacing: 10) {
                    GridRow { Stat(value: card.lastHour, label: "last hour"); queue }
                    GridRow {
                        Stat(value: card.working.map(String.init) ?? "–", label: "working")
                        Stat(value: "\(card.stuck)", label: "stuck", color: card.stuck > 0 ? Palette.redBig : Palette.tertiary)
                    }
                }
                .fixedSize()
                VStack(alignment: .leading, spacing: 8) {
                    MergeBars(card: card, height: 60)
                    Legend(items: card.projects.map { .init(label: Palette.title($0), color: Palette.color(Ink.project($0))) })
                }
            }
            sessions
        }
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Stat(value: card.lastHour, label: "last hour")
                queue
                Stat(value: card.working.map(String.init) ?? "–", label: "working")
                Stat(value: "\(card.stuck)", label: "stuck", color: card.stuck > 0 ? Palette.redBig : Palette.tertiary)
            }
            MergeBars(card: card)
            Legend(items: card.projects.map { .init(label: Palette.title($0), color: Palette.color(Ink.project($0))) })
            sessions
        }
    }

    @ViewBuilder private var sessions: some View {
        if !card.counts.isEmpty {
            Legend(items: card.counts.filter { $0.label != "stuck" }
                .map { .init(label: "\($0.label) \($0.n)", color: Palette.bar($0.ink), square: true) })
        }
        if let line = card.sessionsLine {
            Text(line)
                .font(.caption)
                .foregroundStyle(Palette.secondary)
        }
    }

    private var queue: some View { EmptyView() }
}

private struct MergeBars: View {
    let card: PipelineCard
    var height: CGFloat = 40

    var body: some View {
        VStack(spacing: 3) {
            LandColumns(card: card, height: height)
            HStack {
                Text("8h ago")
                Spacer()
                Text("now")
            }
            .font(.caption2)
            .foregroundStyle(Palette.tertiary)
        }
        .accessibilityHidden(true)
    }
}

private struct MacsFace: View {
    let card: MacsCard
    private func ink(_ i: Ink) -> Color { Palette.color(i) }
    @ScaledMetric(relativeTo: .subheadline) private var name: CGFloat = 146
    @ScaledMetric(relativeTo: .subheadline) private var load: CGFloat = 30
    @ScaledMetric(relativeTo: .subheadline) private var free: CGFloat = 48

    var body: some View {
        if card.rows.count > 3 {
            let half = (card.rows.count + 1) / 2
            ByWidth(least: 580) {
                HStack(alignment: .top, spacing: 20) {
                    list(card.rows.prefix(half), paired: true)
                    list(card.rows.dropFirst(half), paired: true)
                }
            } narrow: {
                list(card.rows[...])
            }
        } else {
            list(card.rows[...])
        }
    }

    private func list(_ rows: ArraySlice<MacsCard.Row>, paired: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Spacer()
                Text("per core").frame(width: load + 20, alignment: .trailing)
                Text("free").frame(width: free, alignment: .trailing)
            }
            .font(.caption2.weight(.medium))
            .foregroundStyle(Palette.tertiary)
            .padding(.bottom, -4)
            ForEach(rows) { row in
                Group {
                    if paired {
                        HStack(spacing: 8) {
                            title(row, clock: false).frame(maxWidth: .infinity, alignment: .leading)
                            readings(row, bar: 36)
                        }
                    } else {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) {
                                title(row).frame(minWidth: name, alignment: .leading).layoutPriority(1)
                                readings(row)
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                title(row)
                                readings(row)
                            }
                        }
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func title(_ row: MacsCard.Row, clock: Bool = true) -> some View {
        HStack(spacing: 6) {
            Image(systemName: row.symbol)
                .machineOutline()
                .font(.footnote.weight(.semibold))
                .foregroundStyle(row.off ? Palette.tertiary : ink(row.hostInk))
                .frame(width: 20)
            Text(row.name)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(row.off ? Palette.secondary : Palette.text)
                .lineLimit(1)
            badge(row, clock: clock)
        }
    }

    private func readings(_ row: MacsCard.Row, bar: CGFloat? = nil) -> some View {
        HStack(spacing: 8) {
            LoadBar(perCore: row.perCore ?? 0, color: barColor(row)).frame(minWidth: bar ?? 24, maxWidth: bar ?? .infinity)
            number(row.load, ink(row.loadInk)).minimumScaleFactor(bar == nil ? 1 : 0.7)
                .frame(minWidth: load, maxWidth: bar.map { _ in load }, alignment: .trailing)
            number(row.free == "--" ? "–" : "\(row.free) GB", ink(row.freeInk)).minimumScaleFactor(bar == nil ? 1 : 0.7)
                .frame(minWidth: free, maxWidth: bar.map { _ in free }, alignment: .trailing)
        }
    }

    private func barColor(_ row: MacsCard.Row) -> Color {
        if row.heldStale { return Palette.secondary }
        return Palette.bar(row.loadInk == .plain ? .good : row.loadInk)
    }

    @ViewBuilder
    private func badge(_ row: MacsCard.Row, clock: Bool) -> some View {
        if row.off {
            Image(systemName: "wifi.slash").font(.caption2).foregroundStyle(Palette.secondary)
                .accessibilityLabel("doesn't answer")
        } else {
            if row.status == "throttling" {
                Image(systemName: "thermometer.high").font(.caption2).foregroundStyle(Palette.amber)
                    .accessibilityLabel("throttling")
            } else if let mark = row.mark {
                Image(systemName: "exclamationmark.triangle.fill").font(.caption2).foregroundStyle(ink(mark))
                    .accessibilityLabel("a warning")
            }
            if let held = row.held {
                HStack(spacing: 2) {
                    if clock { Image(systemName: "clock") }
                    Text(held.replacingOccurrences(of: " old", with: ""))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(Palette.secondary)
                .fixedSize()
                .accessibilityLabel(held)
            }
        }
    }

    private func number(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.subheadline.weight(.semibold).monospacedDigit())
            .foregroundStyle(color)
            .lineLimit(1)
    }
}

private struct LoadBar: View {
    let perCore: Double
    let color: Color

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.rule)
                Capsule().fill(color)
                    .frame(width: perCore > 0 ? max(6, g.size.width * min(perCore / 4, 1)) : 0)
            }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }
}

private struct BatteryFace: View {
    let card: BatteryCard
    private func ink(_ i: Ink) -> Color { Palette.color(i) }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                numbers
                Spacer(minLength: 0)
                mode
            }
            VStack(alignment: .leading, spacing: 10) {
                numbers
                mode
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: card.symbol).foregroundStyle(ink(card.symbolInk))
                    Text(card.pct).foregroundStyle(ink(card.ink))
                }
                .font(.system(size: 24, weight: .bold, design: .rounded).monospacedDigit())
                Text(card.state)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let time = card.time {
                    Text([time, card.timeLabel].compactMap { $0 }.joined(separator: " "))
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(ink(card.ink))
                        .fixedSize(horizontal: false, vertical: true)
                }
                mode
            }
        }
    }

    private var numbers: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: card.symbol)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(ink(card.symbolInk))
            VStack(alignment: .leading, spacing: 1) {
                Text(card.pct)
                    .font(.system(size: 24, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(ink(card.ink))
                    .fixedSize()
                Text(card.state)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Palette.secondary)
                    .fixedSize()
            }
            if let time = card.time {
                Stat(value: time, label: card.timeLabel ?? "", color: ink(card.ink))
                    .fixedSize()
                    .padding(.leading, 12)
            }
        }
    }

    @ViewBuilder
    private var mode: some View {
        if let mode = card.mode {
            Label(mode.word, systemImage: mode.symbol)
                .font(.footnote.weight(.medium))
                .foregroundStyle(ink(mode.ink))
                .fixedSize()
                .glassChip(small: true)
        }
    }
}
