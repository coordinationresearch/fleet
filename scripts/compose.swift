// Sets the popovers the app drew under Fleet's menu bar items, on glass over a desktop picture, the way they look on a Mac.
//
//     swift scripts/compose.swift <renders> <wallpaper> <out> [--full]
//
// <renders> is what `Fleet Dev --screenshots` wrote: macs.png, pipeline.png, quotas.png, battery.png, and in parts/ each item alone
// (item-*.png) and each popover on a clear background (pop-*.png). On a 1728 by 1117 point screen (a 16-inch MacBook
// Pro, wide enough for the four side by side) at 2x, writes <out>/fleet.jpg with all four popovers open, cropped to them and the menu bar above so it
// reads at README width; --full keeps the whole screen. The menu bar's clock reads now, as the renders' times do.
import AppKit
import CoreImage

var args = CommandLine.arguments
let full = args.contains("--full")
args.removeAll { $0 == "--full" }
guard args.count == 4 else {
    FileHandle.standardError.write(Data("usage: compose.swift <renders> <wallpaper> <out> [--full]\n".utf8))
    exit(2)
}
let renders = URL(fileURLWithPath: args[1]), out = URL(fileURLWithPath: args[3])
guard let wallpaper = NSImage(contentsOfFile: args[2]) else {
    FileHandle.standardError.write(Data("compose.swift: can't read \(args[2])\n".utf8))
    exit(1)
}
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

let screen = NSSize(width: 1728, height: 1117)
let scale: CGFloat = 2
let barHeight: CGFloat = 33
// Left to right, as the app's items sit in the menu bar.
let items = ["pipeline", "macs", "quotas", "battery"]

func image(_ name: String) -> NSImage? { NSImage(contentsOf: renders.appendingPathComponent(name)) }

/// The picture's point size, from its 2x pixels.
func points(_ i: NSImage) -> NSSize {
    let rep = i.representations.first
    return NSSize(width: CGFloat(rep?.pixelsWide ?? Int(i.size.width)) / scale, height: CGFloat(rep?.pixelsHigh ?? Int(i.size.height)) / scale)
}

func symbol(_ name: String, _ size: CGFloat, weight: NSFont.Weight = .regular) -> NSImage? {
    let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight).applying(.init(paletteColors: [.white]))
    return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
}

func text(_ s: String, at p: NSPoint, bold: Bool = false) -> CGFloat {
    let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13.5, weight: bold ? .bold : .medium),
                                                .foregroundColor: NSColor.white]
    let str = NSAttributedString(string: s, attributes: attrs)
    str.draw(at: NSPoint(x: p.x, y: p.y - str.size().height / 2))
    return str.size().width
}

/// Draws the desktop picture to fill the screen, cropped from its middle.
func drawWallpaper() {
    let w = wallpaper.size
    let fill = max(screen.width / w.width, screen.height / w.height)
    let size = NSSize(width: w.width * fill, height: w.height * fill)
    wallpaper.draw(in: NSRect(x: (screen.width - size.width) / 2, y: (screen.height - size.height) / 2, width: size.width, height: size.height))
}

/// Draws the menu bar and returns each Fleet item's frame, in screen points (origin bottom left).
func drawBar(active: Set<String>) -> [String: NSRect] {
    let top = screen.height, mid = top - barHeight / 2
    // A soft darkening under the bar, so its white items read on a light picture too.
    NSGradient(starting: NSColor.black.withAlphaComponent(0.42), ending: NSColor.black.withAlphaComponent(0))?
        .draw(in: NSRect(x: 0, y: top - barHeight * 2.2, width: screen.width, height: barHeight * 2.2), angle: -90)

    var x: CGFloat = 20
    if let apple = symbol("apple.logo", 15, weight: .medium) {
        apple.draw(in: NSRect(x: x, y: mid - 9, width: 15, height: 18))
        x += 36
    }
    x += text("Fleet", at: NSPoint(x: x, y: mid), bold: true) + 22
    for menu in ["File", "Edit", "View", "Window", "Help"] {
        x += text(menu, at: NSPoint(x: x, y: mid)) + 22
    }

    // Right to left: the clock, Control Center, Wi-Fi, then Fleet's four items.
    var right = screen.width - 18
    let format = DateFormatter()
    format.dateFormat = "EEE MMM d  h:mm a"
    let clock = format.string(from: .now)
    let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13.5, weight: .medium)]
    right -= NSAttributedString(string: clock, attributes: attrs).size().width
    _ = text(clock, at: NSPoint(x: right, y: mid))
    for name in ["switch.2", "wifi"] {
        right -= 34
        if let s = symbol(name, 14, weight: .medium) {
            let size = s.size
            s.draw(in: NSRect(x: right + (24 - size.width) / 2, y: mid - size.height / 2, width: size.width, height: size.height))
        }
    }
    right -= 14
    var frames: [String: NSRect] = [:]
    for name in items.reversed() {
        guard let item = image("parts/item-\(name).png") else { continue }
        let size = points(item)
        right -= size.width + 10
        let frame = NSRect(x: right, y: mid - size.height / 2, width: size.width, height: size.height)
        if active.contains(name) {
            NSColor.white.withAlphaComponent(0.22).setFill()
            NSBezierPath(roundedRect: frame.insetBy(dx: -6, dy: -3), xRadius: 6, yRadius: 6).fill()
        }
        item.draw(in: frame)
        frames[name] = frame
    }
    return frames
}

/// The desktop alone at 2x, which each glass panel blurs from.
let desktop: CGImage = {
    let rep = canvas()
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    drawWallpaper()
    NSGraphicsContext.restoreGraphicsState()
    return rep.cgImage!
}()
let ci = CIContext()

func canvas() -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(screen.width * scale), pixelsHigh: Int(screen.height * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = screen
    return rep
}

/// What's behind a panel at `frame`, blurred and a little more saturated, as a dark glass popover shows it.
func frosted(_ frame: NSRect) -> NSImage? {
    let input = CIImage(cgImage: desktop)
    let blurred = input.clampedToExtent()
        .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 34 * scale])
        .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.5, kCIInputBrightnessKey: -0.03])
    let rect = CGRect(x: frame.minX * scale, y: frame.minY * scale, width: frame.width * scale, height: frame.height * scale)
    guard let cg = ci.createCGImage(blurred, from: rect) else { return nil }
    return NSImage(cgImage: cg, size: frame.size)
}

/// The popover's size in points: its clear render when there is one, else the opaque one.
func popoverSize(_ name: String) -> NSSize? {
    (image("parts/pop-\(name).png") ?? image("\(name).png")).map(points)
}

/// Draws one popover at `frame`: a soft shadow, then glass (the blurred desktop under a dark tint, with a light rim
/// brighter along the top), then the app's own drawing. Without a clear render it draws the opaque one.
func drawPopover(_ name: String, at frame: NSRect) {
    let radius: CGFloat = 16
    let path = NSBezierPath(roundedRect: frame, xRadius: radius, yRadius: radius)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.4)
    shadow.shadowBlurRadius = 40
    shadow.shadowOffset = NSSize(width: 0, height: -16)
    shadow.set()
    NSColor.black.withAlphaComponent(0.5).setFill()
    path.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGraphicsContext.saveGraphicsState()
    path.addClip()
    if let clear = image("parts/pop-\(name).png") {
        frosted(frame)?.draw(in: frame)
        NSColor(calibratedWhite: 0.07, alpha: 0.6).setFill()
        frame.fill()
        NSGradient(starting: NSColor.white.withAlphaComponent(0.07), ending: NSColor.white.withAlphaComponent(0))?
            .draw(in: NSRect(x: frame.minX, y: frame.maxY - 120, width: frame.width, height: 120), angle: -90)
        clear.draw(in: frame)
    } else if let opaque = image("\(name).png") {
        opaque.draw(in: frame)
    }
    NSGraphicsContext.restoreGraphicsState()

    let rim = NSBezierPath(roundedRect: frame.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5)
    rim.lineWidth = 1
    NSColor.white.withAlphaComponent(0.14).setStroke()
    rim.stroke()
    NSGraphicsContext.saveGraphicsState()
    NSRect(x: frame.minX, y: frame.maxY - 40, width: frame.width, height: 40).clip()
    NSColor.white.withAlphaComponent(0.22).setStroke()
    rim.stroke()
    NSGraphicsContext.restoreGraphicsState()
}

/// Where each open popover goes: the last one centered under its item and kept on screen, and the others in a row to
/// its left, in the menu bar's order, so several open at once don't overlap. A row that runs off the left edge moves
/// right as far as the screen allows.
func layout(_ open: [String], items frames: [String: NSRect]) -> [String: NSRect] {
    var placed: [String: NSRect] = [:]
    var nextRight: CGFloat?
    for name in open.reversed() {
        guard let size = popoverSize(name), let item = frames[name] else { continue }
        var x = min(max(12, item.midX - size.width / 2), screen.width - size.width - 12)
        if let r = nextRight { x = min(x, r - size.width) }
        placed[name] = NSRect(x: x, y: screen.height - barHeight - 7 - size.height, width: size.width, height: size.height)
        nextRight = x - 18
    }
    guard let left = placed.values.map(\.minX).min(), let right = placed.values.map(\.maxX).max(), left < 12 else { return placed }
    let shift = min(12 - left, screen.width - 12 - right)
    return placed.mapValues { $0.offsetBy(dx: shift, dy: 0) }
}

// A missing or unreadable part stops it, so a sync never publishes a picture with an item or popover left out.
for part in items.flatMap({ ["parts/item-\($0).png", "parts/pop-\($0).png"] }) where image(part) == nil {
    FileHandle.standardError.write(Data("compose.swift: can't read \(renders.appendingPathComponent(part).path)\n".utf8))
    exit(1)
}
let shots: [(file: String, open: [String])] = [("fleet", items)]
for shot in shots {
    let rep = canvas()
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    drawWallpaper()
    let frames = drawBar(active: Set(shot.open))
    let placed = layout(shot.open, items: frames)
    if placed.count != shot.open.count || placed.values.contains(where: { $0.minX < 0 }) {
        FileHandle.standardError.write(Data("compose.swift: the popovers don't fit side by side on the screen\n".utf8))
        exit(1)
    }
    for name in shot.open { if let f = placed[name] { drawPopover(name, at: f) } }
    NSGraphicsContext.restoreGraphicsState()
    var picture = rep
    if !full, let first = placed.values.first {
        // From the screen's top to below the shadows, with 150 points of desktop either side, in top-left pixels.
        let all = placed.values.reduce(first) { $0.union($1) }
        let right = min(screen.width, all.maxX + 150), left = max(0, min(all.minX - 150, right - all.width - 300))
        let bottom = max(0, all.minY - 70)
        let crop = CGRect(x: left * scale, y: 0, width: (right - left) * scale, height: (screen.height - bottom) * scale)
        if let cut = rep.cgImage?.cropping(to: crop) { picture = NSBitmapImageRep(cgImage: cut) }
    }
    let file = out.appendingPathComponent("\(shot.file).jpg")
    guard let jpeg = picture.representation(using: .jpeg, properties: [.compressionFactor: 0.86]) else {
        FileHandle.standardError.write(Data("compose.swift: couldn't encode \(file.path)\n".utf8))
        exit(1)
    }
    try jpeg.write(to: file)
    print(file.path)
}
