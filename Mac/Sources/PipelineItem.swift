#if os(macOS)
import AppKit
import Observation
#endif
import Foundation

/// A project with merge bars of its own: an entry in mac-load's projects.json with "lands", as fleet.py's
/// pipeline_projects reads it, so the app and the scripts agree on which projects those are.
struct PipelineProject: Equatable, Sendable {
    var name: String
    /// "prs": its merged pull requests, which fleet.py reads under its own name in `merges`. "main": each move of main
    /// in its clone's reflog, which fleet.py puts in Other's `by_repo` under its name.
    var lands: String
    /// A hosts.json color name (MacsItem.hostColor), or nil for one of ProjectColor's spares.
    var color: String?
}

enum PipelineProjects {
    /// The projects with "lands" that get bars of their own, in file order; the rest add into Other, as in fleet.py.
    static let bars = 3

    static let defaults: [PipelineProject] = []

    /// The file fleet.py reads: MAC_LOAD_PROJECTS, as for heavy, else projects.json in mac-load's folder.
    static var file: URL {
        ProcessInfo.processInfo.environment["MAC_LOAD_PROJECTS"].map { URL(fileURLWithPath: $0) }
            ?? Readers.macLoad.appendingPathComponent("projects.json")
    }

    /// Read once at launch, as hosts.json is.
    static let current = parse(try? Data(contentsOf: file))

    /// Every entry with "lands" ("prs" or "main") and a main clone, in file order; none gives `defaults`, as an
    /// unreadable file does. A name fleet.py leaves out is left out here too: one of its RESERVED names ("Other" is the
    /// bar every other project adds into) or one with a slash or a leading dot.
    static func parse(_ data: Data?) -> [PipelineProject] {
        guard let data, let all = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return defaults }
        let found = topKeys(data).compactMap { name -> PipelineProject? in
            guard !name.hasPrefix("_"), !name.hasPrefix("."), !name.contains("/"), !name.contains("\\"), !reserved.contains(name),
                  let c = all[name] as? [String: Any], let lands = c["lands"] as? String,
                  ["prs", "main"].contains(lands), let clone = c["main_clone"] as? String, !clone.isEmpty else { return nil }
            return PipelineProject(name: name, lands: lands, color: c["color"] as? String)
        }
        return found.isEmpty ? defaults : found
    }

    /// fleet.py's RESERVED.
    static let reserved: Set<String> = ["Other", "Other PRs"]

    /// A JSON object's own keys in the order the file gives them, which JSONSerialization's dictionary loses: the
    /// strings at depth 1 that a colon follows.
    static func topKeys(_ data: Data) -> [String] {
        let b = [UInt8](data)
        var keys: [String] = [], depth = 0, i = 0
        while i < b.count {
            switch b[i] {
            case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1
            case UInt8(ascii: "\""):
                var j = i + 1
                while j < b.count, b[j] != UInt8(ascii: "\"") { j += b[j] == UInt8(ascii: "\\") ? 2 : 1 }
                guard j < b.count else { return keys }
                var k = j + 1
                while k < b.count, [UInt8(ascii: " "), 9, 10, 13].contains(b[k]) { k += 1 }
                if depth == 1, k < b.count, b[k] == UInt8(ascii: ":"),
                   let key = try? JSONSerialization.jsonObject(with: Data(b[i...j]), options: .fragmentsAllowed) as? String {
                    keys.append(key)
                }
                i = j
            default: break
            }
            i += 1
        }
        return keys
    }
}

/// One color per project wherever Fleet names one: the menu bar's merge bars and Pipeline's Merged chart (user,
/// 2026-11-27). None of them should be a Mac's hosts.json color or cloud yellow.
enum ProjectColor {
    /// Each project's comes from its "color" in projects.json (PipelineProjects). `defaults write <bundle id>
    /// projectColors "<project>=green,<project>=blue"` overrides any of them by hosts.json color name, for trying a
    /// palette in snapshots. Other is teal.
    static var fixed: [String: PlatformColor] {
        colors(PipelineProjects.current, overrides: UserDefaults.standard.string(forKey: "projectColors") ?? "")
    }

    /// Other's teal, the colors projects.json names, each by its hosts.json name, then the overrides. Keyed by the name
    /// Fleet draws (ProjectName), since the readings key some projects by an old name or their repo's, so a color holds
    /// under every one of them.
    static func colors(_ projects: [PipelineProject], overrides: String = "") -> [String: PlatformColor] {
        var out: [String: PlatformColor] = ["Other": .projectOther]
        for p in projects { if let c = p.color { out[ProjectName.title(p.name)] = MacsItem.hostColor(c) } }
        for pair in overrides.split(separator: ",") {
            let kv = pair.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if kv.count == 2 { out[ProjectName.title(kv[0])] = MacsItem.hostColor(kv[1]) }
        }
        return out
    }
    /// For a project without a color of its own that makes a chart's top three.
    static let spare = PlatformColor.projectSpares

    /// The project's own color under any of its names, nil without one.
    static func own(_ project: String, in colors: [String: PlatformColor] = fixed) -> PlatformColor? { colors[ProjectName.title(project)] }

    /// One color per name, in order: each project's own, and the spares for those without.
    static func each(_ names: [String]) -> [PlatformColor] {
        let colors = fixed
        var spare = self.spare.makeIterator()
        return names.map { own($0, in: colors) ?? spare.next() ?? .neutral }
    }

    static func of(_ project: String) -> PlatformColor {
        let colors = fixed
        return own(project, in: colors) ?? own("Other", in: colors) ?? .projectOther
    }
}

/// What the Pipeline item shares with the popover, on every platform.
enum PipelineItem {
    /// The urgent and important sessions waiting on him. `hidden` where no launcher counts them, `unknown` when its
    /// count is too old to trust.
    enum Pins: Equatable {
        case hidden, unknown, counts(urgent: Int, important: Int)

        /// For VoiceOver.
        var spoken: String {
            switch self {
            case .hidden: ""
            case .unknown: "Urgent and important sessions: unknown. "
            case .counts(let urgent, let important): "\(urgent) urgent and \(important) important waiting on you. "
            }
        }
    }

    /// Colors shared with the popover. Projects take ProjectColor's, and each Mac its hosts.json color.
    static let cloud = PlatformColor.cloudYellow
    /// Green, as merges are: a cloud session waiting to land is the next merge. Purple until 2026-11-30.
    static let toLand = PlatformColor.barGreen
    static let stuck = PlatformColor.barRed
    /// A PR waiting this long to land turns the queue count amber, here and in the popover.
    static let lateMinutes = 30

    /// The projects the merge bars stack, bottom up (the first `PipelineProjects.bars` with "lands", then Other);
    /// any other project adds into Other.
    static let barProjects = names(PipelineProjects.current)

    static func names(_ projects: [PipelineProject]) -> [String] { projects.prefix(PipelineProjects.bars).map(\.name) + ["Other"] }

    /// Each bar's color, bottom up: a project's own, a spare for one without, and Other's teal.
    static func barColors(_ names: [String] = barProjects) -> [PlatformColor] { ProjectColor.each(names) }

    /// Each bar project's merges ("prs") or lands ("main") in the last 24 hours, oldest first, then Other's: every
    /// other project's lands, and the PRs of a "prs" project past the first three. A "main" bar takes its name's lands
    /// out of Other; a "prs" bar reads only its PRs, so a checkout of the same name still adds into Other.
    static func day24(_ r: PipelineReading?, projects: [PipelineProject] = PipelineProjects.current, now: Date = .now) -> [[Int]] {
        let byRepo = r?.merges["Other"]?.by_repo
        let slots = { (stamps: [Double]) in PipelineReading.slots(stamps, size: 3600, count: 24, now: now) }
        let hours = { (name: String) -> [Int] in
            let h = Array((r?.hours(name) ?? []).suffix(24))
            return Array(repeating: 0, count: 24 - h.count) + h
        }
        let bars = projects.prefix(PipelineProjects.bars)
        let shown = Set(bars.map(\.name))
        let mains = Set(bars.filter { $0.lands == "main" }.map(\.name))
        let other = byRepo.map { by in slots(by.filter { !mains.contains($0.key) }.values.flatMap { $0 }) } ?? hours("Other")
        let morePRs = (r.map { Array($0.merges.keys) } ?? []).filter { $0 != "Other" && !shown.contains($0) }.sorted()
        return bars.map { p in p.lands == "prs" ? hours(p.name) : slots(byRepo?[p.name] ?? []) }
            + [morePRs.reduce(other) { sum, name in zip(sum, hours(name)).map(+) }]
    }

    /// The sessions working now on each Mac, from Live as the popover's Agents rows count them, the daily Mac first.
    /// Subagents are left out.
    static func sessions(_ macs: [LiveSeries.MacNow], hosts: [Host]) -> [(host: Host, count: Int)] {
        hosts.map { host in
            (host, macs.first { Host.this(hosts, names: [$0.host])?.key == host.key }?.sessions ?? 0)
        }
    }

    /// Sessions working now: every Mac's, as Live counts them, plus the cloud builds. Nil until Live has read the Macs.
    static func working(_ r: PipelineReading?, macs: [LiveSeries.MacNow]?) -> Int? {
        guard let macs else { return nil }
        return macs.reduce(0) { $0 + $1.sessions } + (r?.building.count ?? 0)
    }

    /// The queue's count beside the Q: PRs waiting and the batch landing.
    static func queueCount(_ q: PipelineReading.Queue) -> Int { q.waiting.count + (q.batch?.prs.count ?? 0) }

    /// What the Q's color says: stopped (red Q!), late (amber, a PR waited 30 minutes), landing (blue, a batch
    /// lands), or waiting.
    static func queueState(_ q: PipelineReading.Queue) -> String {
        if q.stopped { return "stopped" }
        if q.waiting.contains(where: { $0.age_min >= lateMinutes }) { return "late" }
        return q.batch != nil ? "landing" : "waiting"
    }
}

#if os(macOS)
/// The Pipeline menu bar item: merges per hour, the last hour's count over
/// the land queue, the sessions working over those waiting on him, and the urgent ones over the
/// important. The popover has the rest.
@MainActor
final class PipelineItemController {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let store: PipelineStore

    init(store: PipelineStore, target: AnyObject, action: Selector) {
        self.store = store
        item.button?.target = target
        item.button?.action = action
        observe()
    }


    var button: NSStatusBarButton? { item.button }

    private func observe() {
        withObservationTracking { show() } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
    }

    private func show() {
        guard let button = item.button else { return }
        let macs = store.live.series?.macs
        let waiting = store.waitingNow
        let urgent = 0
        let pins = PipelineItem.Pins.hidden
        let isSev = false
        let drift = store.live.series?.modelDrift ?? []
        let image = Self.item(store.reading, macs: macs, waiting: waiting, urgent: urgent, pins: pins, sev: isSev, drift: !drift.isEmpty)
        button.image = image
        button.imagePosition = .imageOnly
        // The fill already holds macOS's padding, so the item is exactly the image's width, as the Battery item's.
        item.length = urgent > 0 ? image.size.width : NSStatusItem.variableLength
        let urgentLine = pins.spoken
            + drift.map { "\(PipelineView.driftLine($0)), and Fleet can't put it back on Opus. " }.joined()
        guard let r = store.reading else { button.setAccessibilityLabel(urgentLine + "Loading"); button.toolTip = nil; return }
        let sessions = macs.map { "\($0.reduce(0) { $0 + $1.sessions }) sessions working on the Macs" } ?? "Reading the Macs"
        let onYou = !r.has("ParaDev") ? "" : waiting.map { " \($0.count) waiting on you." } ?? " Waiting on you: unknown."
        button.toolTip = urgentLine + "\(r.lastHour) landed in the last hour, \(r.dayTotal) in 24 hours. \(sessions).\(onYou)"
        button.setAccessibilityLabel(button.toolTip)
        // The text reads to VoiceOver only: a hover tooltip on the menu bar got in the way.
        button.toolTip = nil
    }

    static let barProjects = PipelineItem.barProjects

    static func day24(_ r: PipelineReading?, now: Date = .now) -> [[Int]] { PipelineItem.day24(r, now: now) }


    /// About 76 pt, or 69 without `pins`: merges per hour for the last 4 hours, 8 without them (Fleet's and other
    /// projects' lands on top), scaled to the busiest hour of the last 24, so a quiet stretch draws short bars. Then the last hour's count over the
    /// land queue (its small Q faint, amber once a PR has waited 30 minutes, blue while a batch lands; Q! red when it has stopped), and
    /// a blue dot with the sessions working over a dot with the sessions waiting on him, amber once one has waited an
    /// hour, and last a red dot with the urgent sessions waiting over a star with the important ones, seen or not
    ///. While a SEV is open the queue's count sits on a red fill (the same day). The squares per
    /// session these replaced said which Mac each ran on, which he never acted on. Stuck cloud builds show only in the popover: a red corner on the pair read as "blocked by you", and a build
    /// reads stuck for up to 24 hours, so it was on nearly all the time. An amber line along the
    /// bottom while a Mac's default model is off Opus and live.py couldn't put it back; the popover says which and why.
    /// The public build has no land queue, so its count sits alone; without ParaDev (the reading's `absent`) the
    /// waiting count goes too, and the working count sits alone.
    static func image(_ r: PipelineReading?, macs: [LiveSeries.MacNow]?, waiting: WaitingNow?, pins: PipelineItem.Pins = .hidden, sev: Bool = false,
                      drift: Bool = false, ink: NSColor? = nil) -> NSImage {
        let h: CGFloat = 22, barH: CGFloat = 16, y0 = (h - barH) / 2
        // The third pair takes the older 4 hours' room.
        let showsPins = pins != .hidden, n = showsPins ? 4 : 8
        let colors24 = PipelineItem.barColors()
        let day24 = day24(r)
        let top = CGFloat(max((0..<24).map { i in day24.reduce(0) { $0 + $1[i] } }.max() ?? 0, 4))
        let barW: CGFloat = 2, gap: CGFloat = 1
        let sparkW = CGFloat(n) * (barW + gap) - gap

        let font = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .bold)
        func text(_ s: String, _ c: NSColor = .labelColor) -> NSAttributedString {
            NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: ink ?? c])
        }
        // Small and faint, so the count beside it doesn't read as two digits.
        func queueMark(_ c: NSColor) -> NSMutableAttributedString {
            NSMutableAttributedString(string: "Q", attributes: [.font: NSFont.systemFont(ofSize: 6, weight: .semibold),
                                                                 .foregroundColor: ink?.withAlphaComponent(0.7) ?? c, .kern: 1])
        }
        let merged = text(r.map { "\($0.lastHour)" } ?? "–")
        let queue: NSMutableAttributedString? = Self.showsQueue ? {
            guard let q = r?.queue else {
                let s = queueMark(.tertiaryLabelColor)
                s.append(text("–", .secondaryLabelColor))
                return s
            }
            if q.stopped { return NSMutableAttributedString(attributedString: text("Q!", .barRed)) }
            let waiting = PipelineItem.queueCount(q)
            let late = PipelineItem.queueState(q) == "late"
            // Only the Q takes the state's color: a blue or amber count was hard to read on a light menu bar.
            let digits: NSColor = waiting == 0 ? .secondaryLabelColor : .labelColor
            let s = queueMark(late ? .barAmber : q.batch != nil ? .landing : .tertiaryLabelColor)
            s.append(text("\(waiting)", digits))
            return s
        }() : nil
        // A SEV's fill has one color on it: white, or red where the item itself is red and the fill is white.
        if sev, let queue {
            queue.addAttribute(.foregroundColor, value: ink == nil ? NSColor.onFill : .barRed, range: NSRange(location: 0, length: queue.length))
        }
        let numW = ceil(max(merged.size().width, queue?.size().width ?? 0))

        let working = PipelineItem.working(r, macs: macs)
        let workText = working.map { text("\($0)", $0 == 0 ? .secondaryLabelColor : .labelColor) } ?? text("–", .secondaryLabelColor)
        let waits = r?.has("ParaDev") ?? true
        let waitText = waiting.map { text("\($0.count)", $0.count == 0 ? .secondaryLabelColor : .labelColor) } ?? text("–", .secondaryLabelColor)
        let waitDot: NSColor = waiting?.late() == true ? .barAmber : .secondaryLabelColor
        let dot: CGFloat = 3.5, mark: CGFloat = 5
        let countW = ceil(max(workText.size().width, waits ? waitText.size().width : 0))

        let pinText = { (k: Int, c: NSColor) -> NSAttributedString in
            guard case .counts(let u, let i) = pins else { return text("–", .secondaryLabelColor) }
            let v = k == 0 ? u : i
            return text("\(v)", v == 0 ? .secondaryLabelColor : c)
        }
        let pinOn = { (k: Int) -> Bool in if case .counts(let u, let i) = pins { return (k == 0 ? u : i) > 0 }; return false }
        let pinMark: CGFloat = 7
        let pinW = ceil(max(pinText(0, .barRed).size().width, pinText(1, .labelColor).size().width))
        let total = sparkW + 2 + numW + 4 + mark + countW + (showsPins ? 4 + pinMark + pinW : 0)
        return NSImage.bar(NSSize(width: total, height: h)) { _ in
            var x: CGFloat = 0
            for i in 0..<n {
                let alpha: CGFloat = i == n - 1 ? 1 : 0.75
                let stack = day24.map { hours in hours[24 - n + i] > 0 ? max(1, barH * CGFloat(hours[24 - n + i]) / top) : 0 }
                var y = y0
                NSGraphicsContext.saveGraphicsState()
                let tall = max(1, stack.reduce(0, +)), corner = BarShape.corner(min(barW, tall))
                NSBezierPath(roundedRect: NSRect(x: x, y: y0, width: barW, height: tall), xRadius: corner, yRadius: corner).addClip()
                // A faint stub marks an hour with no merges, so the axis reads as hours.
                (ink ?? NSColor.labelColor).withAlphaComponent(0.18).setFill()
                NSRect(x: x, y: y0, width: barW, height: 1).fill()
                for (k, bh) in stack.enumerated() where bh > 0 {
                    (ink ?? colors24[k]).withAlphaComponent(alpha).setFill()
                    NSRect(x: x, y: y, width: barW, height: bh).fill()
                    y += bh
                }
                NSGraphicsContext.restoreGraphicsState()
                x += barW + gap
            }
            x += 2 - gap
            if let queue {
                merged.draw(at: NSPoint(x: x + numW - merged.size().width, y: h / 2 - 0.5))
                if sev {
                    let line = queue.size(), mid = h / 2 - line.height / 2
                    (ink ?? .barRed).setFill()
                    NSBezierPath(roundedRect: NSRect(x: x + numW - line.width - 1.5, y: mid - 4.75, width: line.width + 3, height: 9.5),
                                 xRadius: 2.5, yRadius: 2.5).fill()
                }
                queue.draw(at: NSPoint(x: x + numW - queue.size().width, y: h / 2 - queue.size().height + 0.5))
            } else {
                merged.draw(at: NSPoint(x: x + numW - merged.size().width, y: (h - merged.size().height) / 2))
            }
            x += numW + 4
            // Alone, the working count sits on the middle line.
            let topY = waits ? h / 2 - 0.5 : (h - waitText.size().height) / 2, botY = h / 2 - waitText.size().height + 0.5
            let lineH = waitText.size().height
            (ink ?? (working == nil ? NSColor.secondaryLabelColor : NSColor.working)).setFill()
            NSBezierPath(ovalIn: NSRect(x: x, y: topY + lineH / 2 - 0.5 - dot / 2, width: dot, height: dot)).fill()
            workText.draw(at: NSPoint(x: x + mark + countW - workText.size().width, y: topY))
            if waits {
                (ink ?? waitDot).setFill()
                NSBezierPath(ovalIn: NSRect(x: x, y: botY + lineH / 2 - 0.5 - dot / 2, width: dot, height: dot)).fill()
                waitText.draw(at: NSPoint(x: x + mark + countW - waitText.size().width, y: botY))
            }
            x += mark + countW + 4
            if showsPins {
                let lineH = pinText(0, .labelColor).size().height
                for k in 0..<2 {
                    let y = k == 0 ? h / 2 - 0.5 : h / 2 - lineH + 0.5, mid = y + lineH / 2 - 0.5
                    (ink ?? (!pinOn(k) ? .tertiaryLabelColor : k == 0 ? .barRed : .cloudYellow)).setFill()
                    if k == 0 {
                        Self.badge(center: NSPoint(x: x + 2.75, y: mid), radius: 3.25).fill()
                    } else {
                        Self.star(center: NSPoint(x: x + 2.75, y: mid), radius: 3).fill()
                    }
                    let t = pinText(k, k == 0 ? .barRed : .labelColor)
                    t.draw(at: NSPoint(x: x + pinMark + pinW - t.size().width, y: y))
                }
            }
            if drift {
                // Below the bars, which start at y0: the item keeps its width and its other colors.
                (ink ?? NSColor.barAmber).setFill()
                NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: total, height: 1.5), xRadius: 0.75, yRadius: 0.75).fill()
            }
            return true
        }
    }

    /// While an urgent pinned workspace waits on him, red's the only color: the item draws in white
    /// on SaverFill's rounded red, as the Battery item does in a saver mode, at the width macOS gives it anyway
    /// (never wider). The project colors, amber and the blue dot come back once nothing urgent waits.
    static func item(_ r: PipelineReading?, macs: [LiveSeries.MacNow]?, waiting: WaitingNow?, urgent: Int,
                     pins: PipelineItem.Pins = .hidden, sev: Bool = false, drift: Bool = false) -> NSImage {
        guard urgent > 0 else { return image(r, macs: macs, waiting: waiting, pins: pins, sev: sev, drift: drift) }
        return SaverFill.filled(image(r, macs: macs, waiting: waiting, pins: pins, sev: sev, ink: .onFill), urgentFill)
    }

    /// A disc with a "!" cut out of it, the mark an urgent session has everywhere (`exclamationmark.circle.fill`), drawn
    /// here since the symbol's own "!" fills in at this size.
    static func badge(center c: NSPoint, radius r: CGFloat) -> NSBezierPath {
        let path = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
        path.windingRule = .evenOdd
        path.appendRect(NSRect(x: c.x - 0.6, y: c.y - 0.5, width: 1.2, height: 2.5))
        path.appendRect(NSRect(x: c.x - 0.6, y: c.y - 2, width: 1.2, height: 1))
        return path
    }

    /// A five-pointed star, the mark an important session has everywhere.
    static func star(center: NSPoint, radius: CGFloat) -> NSBezierPath {
        let path = NSBezierPath()
        for i in 0..<10 {
            let a = CGFloat.pi / 2 + CGFloat(i) * .pi / 5, r = i % 2 == 0 ? radius : radius * 0.45
            let p = NSPoint(x: center.x + cos(a) * r, y: center.y + sin(a) * r)
            i == 0 ? path.move(to: p) : path.line(to: p)
        }
        path.close()
        return path
    }

    static let urgentFill = NSColor.barRed

    static let showsQueue = false
}
#endif
