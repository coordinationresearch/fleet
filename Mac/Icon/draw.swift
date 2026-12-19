import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Draws Fleet's icon for both the Mac and the iPhone: the Coordination Research mark redrawn as rings on a galaxy
// (the user picked it on 2026-12-19, replacing the twelve quota bars of 2026-12-14). Two big rings sit in the CR mark's
// spots on a circle of radius 222, orange at upper right (45°) and white at lower left (225°); between them eight smaller
// rings taper along the circle, four white over the top-left arc and four orange under the bottom-right arc, at the
// mark's 0.55 arc opacity. Every ring's hole is a third of its radius. All of it is Liquid Glass over a still of the
// landing page's blue galaxy (galaxy.png beside this file). Writes the Icon Composer bundle both apps build from, and
// with an asset catalog, the same rings flat for the iPhone app's own screens (its Glyph view: the Inbox and Fleet
// headers, the Welcome screen).
//
//   swift Mac/Icon/draw.swift Mac/Icon/AppIcon.icon Mac/Icon/galaxy.png Mac/FleetPhone/Assets.xcassets
//
// Render a preview with Icon Composer's ictool (Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables):
//   ictool <AppIcon.icon> --export-image --output-file out.png --platform macOS --rendition Default --width 1024 --height 1024 --scale 1
let size = 1024
let args = CommandLine.arguments
let bundle = args[1], galaxy = args[2]

struct Ring { let x: Double; let y: Double; let r: Double }  // In the mark's own coordinates: y runs down from the top.

let orange = (r: 255.0, g: 158.0, b: 71.0), white = (r: 255.0, g: 255.0, b: 255.0)  // #ff9e47 and white
let mid = Double(size) / 2, orbit = 222.0, bigR = 111.0, faint = 0.55

func onOrbit(_ degrees: Double, _ r: Double) -> Ring {
    let a = degrees * .pi / 180
    return Ring(x: mid + orbit * cos(a), y: mid - orbit * sin(a), r: r)
}
let bigOrange = onOrbit(45, bigR), bigWhite = onOrbit(225, bigR)
// The small white rings from the big white one toward the orange, shrinking as they go; the orange ones are the same
// four turned half a circle about the middle.
let smallWhite = [Ring(x: 291, y: 490.7, r: 64), Ring(x: 342.6, y: 368.5, r: 50),
                  Ring(x: 431.8, y: 305, r: 40), Ring(x: 522.7, y: 290.3, r: 32)]
let smallOrange = smallWhite.map { Ring(x: Double(size) - $0.x, y: Double(size) - $0.y, r: $0.r) }

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
func canvas() -> CGContext {
    CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

// Each ring a disc with its hole cut out (even-odd). CoreGraphics' y runs up, so the mark's y flips.
func paint(_ ctx: CGContext, _ rings: [Ring], _ c: (r: Double, g: Double, b: Double), alpha: Double = 1) {
    ctx.setFillColor(CGColor(colorSpace: srgb, components: [c.r / 255, c.g / 255, c.b / 255, alpha])!)
    for ring in rings {
        let y = Double(size) - ring.y
        let path = CGMutablePath()
        path.addEllipse(in: CGRect(x: ring.x - ring.r, y: y - ring.r, width: 2 * ring.r, height: 2 * ring.r))
        let hole = ring.r / 3
        path.addEllipse(in: CGRect(x: ring.x - hole, y: y - hole, width: 2 * hole, height: 2 * hole))
        ctx.addPath(path)
        ctx.fillPath(using: .evenOdd)
    }
}

func layer(_ rings: [Ring], _ c: (r: Double, g: Double, b: Double)) -> CGImage {
    let ctx = canvas()
    paint(ctx, rings, c)
    return ctx.makeImage()!
}

func save(_ image: CGImage, _ path: String) {
    let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    precondition(CGImageDestinationFinalize(dest), "couldn't write \(path)")
}

// The photo is decoded first and written again as PNG, whatever format it came in.
guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: galaxy) as CFURL, nil),
      let photo = CGImageSourceCreateImageAtIndex(source, 0, nil) else { fatalError("\(galaxy) isn't an image") }
// The whole bundle is written to a folder beside it and swapped in at the end, so a bad photo or a failed write leaves
// the old bundle whole, and no layer from an older icon stays behind.
let fm = FileManager.default
let bundleURL = URL(fileURLWithPath: bundle).standardizedFileURL
let staging = bundleURL.deletingLastPathComponent().appendingPathComponent(".\(bundleURL.lastPathComponent).new")
try? fm.removeItem(at: staging)
let assets = staging.appendingPathComponent("Assets").path
try fm.createDirectory(atPath: assets, withIntermediateDirectories: true)
save(layer([bigOrange], orange), "\(assets)/big-orange.png")
save(layer([bigWhite], white), "\(assets)/big-white.png")
// The small rings are drawn solid: their layers carry the 0.55, so the glass stays even across each ring.
save(layer(smallOrange, orange), "\(assets)/small-orange.png")
save(layer(smallWhite, white), "\(assets)/small-white.png")
save(photo, "\(assets)/galaxy.png")

func glassLayer(_ image: String, _ name: String, glass: Bool = true, opacity: Double = 1) -> [String: Any] {
    ["image-name": image, "name": name, "glass": glass, "opacity": opacity,
     "position": ["scale": 1, "translation-in-points": [0, 0]]]
}
let icon: [String: Any] = [
    // Night blue under the galaxy, for any edge the photo doesn't cover.
    "fill": ["solid": "srgb:0.012,0.016,0.043,1"],
    // Icon Composer lists the front group first: the big rings, then the small ones, then the galaxy under the glass.
    "groups": [
        ["layers": [glassLayer("big-orange.png", "Orange ring"), glassLayer("big-white.png", "White ring")],
         "lighting": "individual", "shadow": ["kind": "neutral", "opacity": 0.5], "specular": true,
         "translucency": ["enabled": true, "value": 0.15]],
        ["layers": [glassLayer("small-orange.png", "Small orange rings", opacity: faint),
                    glassLayer("small-white.png", "Small white rings", opacity: faint)],
         "lighting": "individual", "shadow": ["kind": "neutral", "opacity": 0.35], "specular": true,
         "translucency": ["enabled": true, "value": 0.3]],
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

// The flat rings the iPhone app draws in its headers, on a clear ground: Glyph.imageset is the mark cropped to its
// rings, GlyphGlow.imageset a soft glow of the same rings, padded by `glowPad` on every side (Design.swift's Glyph
// sizes it from that).
if args.count > 3 {
    let catalog = args[3]
    let ctx = canvas()
    paint(ctx, smallWhite, white, alpha: faint)
    paint(ctx, smallOrange, orange, alpha: faint)
    paint(ctx, [bigOrange], orange)
    paint(ctx, [bigWhite], white)
    let flat = ctx.makeImage()!

    let all = [bigOrange, bigWhite] + smallWhite + smallOrange
    let left = all.map { $0.x - $0.r }.min()!.rounded(.down), right = all.map { $0.x + $0.r }.max()!.rounded(.up)
    let top = all.map { $0.y - $0.r }.min()!.rounded(.down), bottom = all.map { $0.y + $0.r }.max()!.rounded(.up)
    // CGImage crops run from the top, as the mark's y does.
    let tight = CGRect(x: left, y: top, width: right - left, height: bottom - top)
    let glowPad = 96.0

    let input = CIImage(cgImage: flat)
    let blurred = input.clampedToExtent().applyingGaussianBlur(sigma: 40).cropped(to: input.extent)
    let glow = CIContext().createCGImage(blurred, from: input.extent, format: .RGBA8, colorSpace: srgb)!

    save(flat.cropping(to: tight)!, "\(catalog)/Glyph.imageset/glyph.png")
    save(glow.cropping(to: tight.insetBy(dx: -glowPad, dy: -glowPad))!, "\(catalog)/GlyphGlow.imageset/glow.png")
    print("Glyph \(Int(tight.width)) x \(Int(tight.height)), glow \(Int(tight.width + 2 * glowPad)) x \(Int(tight.height + 2 * glowPad))")
}
