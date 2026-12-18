import AppKit
import CoreImage

// Draws Fleet's icon for both the Mac and the iPhone: the Quotas item's bars as Liquid Glass, twelve in a 6 by 2 grid
// as the menu bar stacks twelve subs, each green for what's left under red for what's spent, with a white pace tick
// (the user picked it on 2026-12-14). Writes the Icon Composer bundle both apps build from, and with an asset catalog,
// the same bars flat for the iPhone app's own screens (its Glyph view: the Inbox and Fleet headers, the Welcome screen).
//
//   swift Mac/Icon/draw.swift Mac/Icon/AppIcon.icon Mac/<app>/Assets.xcassets
//
// Render a preview with Icon Composer's ictool (Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables):
//   ictool <AppIcon.icon> --export-image --output-file out.png --platform iOS --rendition Default --width 1024 --height 1024 --scale 1
let size = 1024
let args = CommandLine.arguments
let bundle = args[1]

typealias RGB = (r: Double, g: Double, b: Double)
// The menu bar's colours: systemGreen and alertRed.
let green: RGB = (52, 199, 89), red: RGB = (255, 69, 58)

func canvas() -> NSBitmapImageRep {
    NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
}

func draw(_ body: () -> Void) -> NSBitmapImageRep {
    let rep = canvas()
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    body()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

// A colour lightened toward white at the top of its shape, the base colour at the bottom.
func fill(_ path: NSBezierPath, _ c: RGB, alpha: Double = 1) {
    func col(_ lift: Double) -> NSColor {
        NSColor(deviceRed: (c.r + (255 - c.r) * lift) / 255, green: (c.g + (255 - c.g) * lift) / 255,
                blue: (c.b + (255 - c.b) * lift) / 255, alpha: alpha)
    }
    NSGradient(starting: col(0.3), ending: col(0))!.draw(in: path, angle: -90)
}

struct Bar { let rect: NSRect; let left: Double; let pace: Double }

// What's left in each bar, fullest first, as the menu bar sorts them: the top row holds the fuller half.
let lefts: [Double] = [0.94, 0.86, 0.78, 0.7, 0.63, 0.56, 0.49, 0.41, 0.33, 0.25, 0.16, 0.08]
let pace = 0.5

func layout() -> [Bar] {
    let rows = 2, columns = 6
    let barW = 84.0, gap = 30.0
    let gridH = 600.0, rowGap = 36.0
    let barH = (gridH - Double(rows - 1) * rowGap) / Double(rows)
    let x0 = (Double(size) - (Double(columns) * barW + Double(columns - 1) * gap)) / 2
    let y0 = (Double(size) - gridH) / 2
    var out: [Bar] = []
    for (i, l) in lefts.enumerated() {
        let row = i / columns, col = i % columns
        // AppKit's y runs up: row 0 (the fuller half) sits on top.
        let y = y0 + Double(rows - 1 - row) * (barH + rowGap)
        out.append(Bar(rect: NSRect(x: x0 + Double(col) * (barW + gap), y: y, width: barW, height: barH), left: l, pace: pace))
    }
    return out
}

let bars = layout()
func shape(_ r: NSRect) -> NSBezierPath { NSBezierPath(roundedRect: r, xRadius: r.width / 2, yRadius: r.width / 2) }

let greenLayer = draw {
    for b in bars {
        NSGraphicsContext.current!.saveGraphicsState()
        shape(b.rect).addClip()
        var g = b.rect
        g.size.height = max(b.rect.width, b.rect.height * b.left)
        fill(shape(g), green)
        NSGraphicsContext.current!.restoreGraphicsState()
    }
}

let redLayer = draw {
    for b in bars {
        // From half a bar's width under the green's rounded top, so no gap shows beside the cap.
        NSGraphicsContext.current!.saveGraphicsState()
        shape(b.rect).addClip()
        var r = b.rect
        let greenTop = b.rect.minY + max(b.rect.width, b.rect.height * b.left)
        r.origin.y = greenTop - b.rect.width / 2
        r.size.height = b.rect.maxY - r.origin.y
        fill(NSBezierPath(rect: r), red)
        NSGraphicsContext.current!.restoreGraphicsState()
    }
}

let tickLayer = draw {
    NSColor.white.setFill()
    for b in bars {
        let y = b.rect.minY + b.rect.height * b.pace
        let t = 14.0, over = 10.0
        NSBezierPath(roundedRect: NSRect(x: b.rect.minX - over, y: y - t / 2, width: b.rect.width + 2 * over, height: t),
                     xRadius: t / 2, yRadius: t / 2).fill()
    }
}

func blurred(_ rep: NSBitmapImageRep, radius: Double) -> NSBitmapImageRep {
    let input = CIImage(bitmapImageRep: rep)!
    let out = input.clampedToExtent().applyingGaussianBlur(sigma: radius).cropped(to: input.extent)
    return NSBitmapImageRep(cgImage: CIContext().createCGImage(out, from: input.extent)!)
}
// A red glow only: the picked icon's glow came out red, as drawing green then red copied red over it.
let glow = blurred(redLayer, radius: 40)

func save(_ rep: NSBitmapImageRep, _ name: String) throws {
    try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(bundle)/Assets/\(name)"))
}
try FileManager.default.createDirectory(atPath: "\(bundle)/Assets", withIntermediateDirectories: true)
try save(greenLayer, "green.png")
try save(redLayer, "red.png")
try save(tickLayer, "tick.png")
try save(glow, "glow.png")

func layer(_ image: String, _ name: String, glass: Bool, opacity: Double = 1) -> [String: Any] {
    ["image-name": image, "name": name, "glass": glass, "opacity": opacity,
     "position": ["scale": 1, "translation-in-points": [0, 0]]]
}
let icon: [String: Any] = [
    "fill-specializations": [
        ["value": ["linear-gradient": ["srgb:0.16,0.17,0.2,1", "srgb:0.03,0.03,0.04,1"]]],
        ["appearance": "dark", "value": ["linear-gradient": ["srgb:0.11,0.11,0.13,1", "srgb:0.0,0.0,0.0,1"]]],
    ],
    // Icon Composer lists the front group first: the ticks, then the bars, then the glow under the glass.
    "groups": [
        ["layers": [layer("tick.png", "Pace ticks", glass: true)],
         "lighting": "combined", "shadow": ["kind": "neutral", "opacity": 0.5], "specular": true,
         "translucency": ["enabled": true, "value": 0.1]],
        ["layers": [layer("green.png", "Left", glass: true), layer("red.png", "Spent", glass: true)],
         "lighting": "individual", "shadow": ["kind": "neutral", "opacity": 0.55], "specular": true,
         "translucency": ["enabled": true, "value": 0.2], "blur-material": 0.5],
        ["layers": [layer("glow.png", "Glow", glass: false, opacity: 0.45)],
         "lighting": "individual", "shadow": ["kind": "none", "opacity": 0], "specular": false],
    ],
    "supported-platforms": ["squares": "shared"],
]
let json = try JSONSerialization.data(withJSONObject: icon, options: [.prettyPrinted, .sortedKeys])
try json.write(to: URL(fileURLWithPath: "\(bundle)/icon.json"))

// The flat bars the iPhone app draws in its headers: Glyph.imageset is the bars cropped to their ticks' reach,
// GlyphGlow.imageset the glow around them, padded by `glowPad` on every side (Design.swift's Glyph sizes it from that).
if args.count > 2 {
    let catalog = args[2]
    let left = bars.map(\.rect.minX).min()! - 10, right = bars.map(\.rect.maxX).max()! + 10
    let bottom = bars.map(\.rect.minY).min()!, top = bars.map(\.rect.maxY).max()!
    let tight = NSRect(x: left, y: bottom, width: right - left, height: top - bottom)
    let glowPad = 96.0
    // A pixel crop; r is in AppKit's coordinates (y up), CGImage's run from the top.
    func crop(_ rep: NSBitmapImageRep, _ r: NSRect) -> NSBitmapImageRep {
        let flipped = CGRect(x: r.minX, y: Double(size) - r.maxY, width: r.width, height: r.height)
        return NSBitmapImageRep(cgImage: rep.cgImage!.cropping(to: flipped)!)
    }
    let whole = NSRect(x: 0, y: 0, width: size, height: size)
    // sourceOver: an image rep's plain draw(in:) copies, so each layer would erase the one under it.
    let flat = crop(draw {
        for layer in [redLayer, greenLayer, tickLayer] {
            layer.draw(in: whole, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
        }
    }, tight)
    let halo = crop(glow, tight.insetBy(dx: -glowPad, dy: -glowPad))
    try flat.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(catalog)/Glyph.imageset/glyph.png"))
    try halo.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(catalog)/GlyphGlow.imageset/glow.png"))
}
