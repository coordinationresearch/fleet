import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Draws Fleet's icon for both the Mac and the iPhone: seven bars flying as a V, the Quotas item's capsules as a fleet
// in formation (the user took this, option B of four renders, on 2026-12-20, "ok" to the recommendation). The leader
// at the top is the Coordination Research orange; three white wingmen fall back on each side, shrinking as the CR
// mark's small rings do. All of it is Liquid Glass over a still of the landing page's blue galaxy (galaxy.png beside
// this file). Before it: the CR mark's rings on the galaxy, and the twelve quota bars in a 6 by 2 grid. Writes the Icon Composer bundle both apps build from, and with an asset catalog, the same bars flat for
// the iPhone app's own screens (its Glyph view: the Inbox and Fleet headers, the Welcome screen).
//
//   swift Mac/Icon/draw.swift Mac/Icon/AppIcon.icon Mac/Icon/galaxy.png Mac/FleetPhone/Assets.xcassets
//
// Render a preview with Icon Composer's ictool (Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables):
//   ictool <AppIcon.icon> --export-image --output-file out.png --platform macOS --rendition Default --width 1024 --height 1024 --scale 1
let size = 1024
let args = CommandLine.arguments
let bundle = args[1], galaxy = args[2]

// A capsule standing upright, in the icon's own coordinates: y runs down from the top.
struct Bar { let x: Double; let y: Double; let length: Double; let width: Double }

let orange = (r: 255.0, g: 158.0, b: 71.0), white = (r: 255.0, g: 255.0, b: 255.0)  // #ff9e47 and white
let mid = Double(size) / 2
// Each wingman sits `spread` to the side and `fallBack` below the one ahead of it; the leader is centred with the
// whole formation a little below the middle.
let spread = 122.0, fallBack = 100.0
let sizes: [(length: Double, width: Double)] = [(260, 100), (200, 80), (150, 64), (110, 50)]
let leader = Bar(x: mid, y: mid - 1.5 * fallBack + 40, length: sizes[0].length, width: sizes[0].width)
let wing: [Bar] = (1...3).flatMap { k in
    [-1.0, 1.0].map { side in
        Bar(x: leader.x + side * spread * Double(k), y: leader.y + fallBack * Double(k),
            length: sizes[k].length, width: sizes[k].width)
    }
}
let wingOpacity = 0.85
let veil = 0.15  // black over the galaxy, so the white wingmen stand off its brightest clouds

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
func canvas() -> CGContext {
    CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

// CoreGraphics' y runs up, so each bar's y flips.
func paint(_ ctx: CGContext, _ bars: [Bar], _ c: (r: Double, g: Double, b: Double), alpha: Double = 1) {
    ctx.setFillColor(CGColor(colorSpace: srgb, components: [c.r / 255, c.g / 255, c.b / 255, alpha])!)
    for bar in bars {
        let rect = CGRect(x: bar.x - bar.width / 2, y: Double(size) - bar.y - bar.length / 2, width: bar.width, height: bar.length)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: bar.width / 2, cornerHeight: bar.width / 2, transform: nil))
    }
    ctx.fillPath()
}

func layer(_ bars: [Bar], _ c: (r: Double, g: Double, b: Double)) -> CGImage {
    let ctx = canvas()
    paint(ctx, bars, c)
    return ctx.makeImage()!
}

func save(_ image: CGImage, _ path: String) {
    let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    precondition(CGImageDestinationFinalize(dest), "couldn't write \(path)")
}

// The photo is decoded first and written again as PNG under its veil, whatever format it came in.
guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: galaxy) as CFURL, nil),
      let photo = CGImageSourceCreateImageAtIndex(source, 0, nil) else { fatalError("\(galaxy) isn't an image") }
let backdrop: CGImage = {
    let ctx = canvas()
    let whole = CGRect(x: 0, y: 0, width: size, height: size)
    ctx.draw(photo, in: whole)
    ctx.setFillColor(CGColor(gray: 0, alpha: veil))
    ctx.fill(whole)
    return ctx.makeImage()!
}()
// The whole bundle is written to a folder beside it and swapped in at the end, so a bad photo or a failed write leaves
// the old bundle whole, and no layer from an older icon stays behind.
let fm = FileManager.default
let bundleURL = URL(fileURLWithPath: bundle).standardizedFileURL
let staging = bundleURL.deletingLastPathComponent().appendingPathComponent(".\(bundleURL.lastPathComponent).new")
try? fm.removeItem(at: staging)
let assets = staging.appendingPathComponent("Assets").path
try fm.createDirectory(atPath: assets, withIntermediateDirectories: true)
save(layer([leader], orange), "\(assets)/leader.png")
// The wingmen are drawn solid: their layer carries the opacity, so the glass stays even across each bar.
save(layer(wing, white), "\(assets)/wing.png")
save(backdrop, "\(assets)/galaxy.png")

func glassLayer(_ image: String, _ name: String, glass: Bool = true, opacity: Double = 1) -> [String: Any] {
    ["image-name": image, "name": name, "glass": glass, "opacity": opacity,
     "position": ["scale": 1, "translation-in-points": [0, 0]]]
}
let icon: [String: Any] = [
    // Night blue under the galaxy, for any edge the photo doesn't cover.
    "fill": ["solid": "srgb:0.012,0.016,0.043,1"],
    // Icon Composer lists the front group first: the leader, then the wingmen, then the galaxy under the glass.
    "groups": [
        // In the tinted and clear looks iOS draws each layer by its brightness, which left the orange leader the
        // darkest bar; there it's white and the wingmen grey, so the leader stays the brightest.
        ["layers": [glassLayer("leader.png", "Leader")
                        .merging(["fill-specializations": [["appearance": "tinted", "value": ["solid": "srgb:1,1,1,1"]]]]) { $1 }],
         "lighting": "individual", "shadow": ["kind": "neutral", "opacity": 0.5], "specular": true,
         "translucency": ["enabled": true, "value": 0.12]],
        ["layers": [glassLayer("wing.png", "Wingmen", opacity: wingOpacity)
                        .merging(["fill-specializations": [["appearance": "tinted", "value": ["solid": "srgb:0.45,0.45,0.45,1"]]]]) { $1 }],
         "lighting": "individual", "shadow": ["kind": "neutral", "opacity": 0.4], "specular": true,
         "translucency": ["enabled": true, "value": 0.25]],
        ["layers": [glassLayer("galaxy.png", "Galaxy", glass: false)],
         "lighting": "individual", "shadow": ["kind": "none", "opacity": 0], "specular": false],
    ],
    "supported-platforms": ["squares": "shared"],
]
let json = try JSONSerialization.data(withJSONObject: icon, options: [.prettyPrinted, .sortedKeys])
try json.write(to: staging.appendingPathComponent("icon.json"))
if fm.fileExists(atPath: bundleURL.path) {
    _ = try fm.replaceItemAt(bundleURL, withItemAt: staging)
} else {
    try fm.moveItem(at: staging, to: bundleURL)
}

// The flat bars the iPhone app draws in its headers, on a clear ground: Glyph.imageset is the formation cropped to its
// bars, GlyphGlow.imageset a soft glow of the same bars, padded by `glowPad` on every side (Design.swift's Glyph
// sizes it from that).
if args.count > 3 {
    let catalog = args[3]
    let ctx = canvas()
    paint(ctx, wing, white, alpha: wingOpacity)
    paint(ctx, [leader], orange)
    let flat = ctx.makeImage()!

    let all = [leader] + wing
    let left = all.map { $0.x - $0.width / 2 }.min()!.rounded(.down), right = all.map { $0.x + $0.width / 2 }.max()!.rounded(.up)
    let top = all.map { $0.y - $0.length / 2 }.min()!.rounded(.down), bottom = all.map { $0.y + $0.length / 2 }.max()!.rounded(.up)
    // CGImage crops run from the top, as the icon's y does.
    let tight = CGRect(x: left, y: top, width: right - left, height: bottom - top)
    let glowPad = 96.0

    let input = CIImage(cgImage: flat)
    let blurred = input.clampedToExtent().applyingGaussianBlur(sigma: 40).cropped(to: input.extent)
    let glow = CIContext().createCGImage(blurred, from: input.extent, format: .RGBA8, colorSpace: srgb)!

    save(flat.cropping(to: tight)!, "\(catalog)/Glyph.imageset/glyph.png")
    save(glow.cropping(to: tight.insetBy(dx: -glowPad, dy: -glowPad))!, "\(catalog)/GlyphGlow.imageset/glow.png")
    print("Glyph \(Int(tight.width)) x \(Int(tight.height)), glow \(Int(tight.width + 2 * glowPad)) x \(Int(tight.height + 2 * glowPad))")
}
