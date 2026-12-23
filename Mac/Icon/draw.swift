import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Draws Fleet's icon for both the Mac and the iPhone: three sails running right, a regatta, the nearest biggest. The
// lead sail orange, the two behind it white and grey, flat fills on black, in see-through Liquid
// Glass with its shine.
// Writes the Icon Composer bundle both apps build from, and with an asset catalog, the same sails flat for the iPhone
// app's own screens (its Glyph view: the Inbox and Fleet headers, the Welcome screen).
//
//   swift Mac/Icon/draw.swift Mac/Icon/AppIcon.icon Mac/FleetPhone/Assets.xcassets
//
// Render a preview with Icon Composer's ictool (Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables):
//   ictool <AppIcon.icon> --export-image --output-file out.png --platform macOS --rendition Default --width 1024 --height 1024 --scale 1
let size = 1024
let args = CommandLine.arguments
let bundle = args[1]

// A sail: a straight mast on the left from `top` to `foot`, a straight foot running `reach` to the right, and a
// leading edge curving out between them. In the icon's own coordinates, y running down.
struct Sail { let mast: Double; let top: Double; let foot: Double; let reach: Double; let colors: [String] }
// One flat color each, no gradient.
let back = Sail(mast: 232, top: 360, foot: 672, reach: 150, colors: ["#8a8a92", "#8a8a92"])
let middle = Sail(mast: 330, top: 290, foot: 724, reach: 220, colors: ["#ffffff", "#ffffff"])
let lead = Sail(mast: 452, top: 210, foot: 790, reach: 330, colors: ["#ff8a2a", "#ff8a2a"])
let all = [back, middle, lead]

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ hex: String, _ alpha: Double = 1) -> CGColor {
    let v = Int(hex.dropFirst(), radix: 16)!
    return CGColor(colorSpace: srgb, components: [Double((v >> 16) & 255) / 255, Double((v >> 8) & 255) / 255, Double(v & 255) / 255, alpha])!
}
func canvas() -> CGContext {
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.translateBy(x: 0, y: Double(size))
    ctx.scaleBy(x: 1, y: -1)  // y down, as the sails are given
    return ctx
}
func path(_ s: Sail) -> CGPath {
    let p = CGMutablePath()
    p.move(to: CGPoint(x: s.mast, y: s.top))
    p.addQuadCurve(to: CGPoint(x: s.mast + s.reach, y: s.foot), control: CGPoint(x: s.mast + s.reach * 0.9, y: s.top + (s.foot - s.top) * 0.38))
    p.addLine(to: CGPoint(x: s.mast, y: s.foot))
    p.closeSubpath()
    return p
}
// Each sail shades from its first color at the masthead to its second at the clew; the same color twice fills it flat.
func paint(_ ctx: CGContext, _ s: Sail, alpha: Double = 1) {
    ctx.saveGState()
    ctx.addPath(path(s))
    ctx.clip()
    let g = CGGradient(colorsSpace: srgb, colors: s.colors.map { color($0, alpha) } as CFArray, locations: nil)!
    ctx.drawLinearGradient(g, start: CGPoint(x: s.mast, y: s.top), end: CGPoint(x: s.mast + s.reach, y: s.foot), options: [])
    ctx.restoreGState()
}
func layer(_ s: Sail) -> CGImage {
    let ctx = canvas()
    paint(ctx, s)
    return ctx.makeImage()!
}
func save(_ image: CGImage, _ path: String) {
    let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    precondition(CGImageDestinationFinalize(dest), "couldn't write \(path)")
}
// Plain black.
let backdrop: CGImage = {
    let ctx = canvas()
    let g = CGGradient(colorsSpace: srgb, colors: [color("#000000"), color("#000000")] as CFArray, locations: nil)!
    ctx.drawLinearGradient(g, start: .zero, end: CGPoint(x: 0, y: size), options: [])
    return ctx.makeImage()!
}()

// The whole bundle is written to a folder beside it and swapped in at the end, so a failed write leaves the old bundle
// whole, and no layer from an older icon stays behind.
let fm = FileManager.default
let bundleURL = URL(fileURLWithPath: bundle).standardizedFileURL
let staging = bundleURL.deletingLastPathComponent().appendingPathComponent(".\(bundleURL.lastPathComponent).new")
try? fm.removeItem(at: staging)
let assets = staging.appendingPathComponent("Assets").path
try fm.createDirectory(atPath: assets, withIntermediateDirectories: true)
save(layer(lead), "\(assets)/lead.png")
save(layer(middle), "\(assets)/middle.png")
save(layer(back), "\(assets)/back.png")
save(backdrop, "\(assets)/ground.png")

func glassLayer(_ image: String, _ name: String, glass: Bool = true, opacity: Double = 1, tinted: Double? = nil) -> [String: Any] {
    var l: [String: Any] = ["image-name": image, "name": name, "glass": glass, "opacity": opacity,
                            "position": ["scale": 1, "translation-in-points": [0, 0]]]
    // In the tinted and clear looks iOS draws each layer by its brightness, which would leave the orange lead sail
    // darker than the white one behind it; there each sail is a grey that fades toward the back.
    if let t = tinted { l["fill-specializations"] = [["appearance": "tinted", "value": ["solid": "srgb:\(t),\(t),\(t),1"]]] }
    return l
}
func group(_ layer: [String: Any], shadow: Double) -> [String: Any] {
    // See-through glass with its shine.
    ["layers": [layer], "lighting": "individual", "shadow": ["kind": "neutral", "opacity": shadow], "specular": true,
     "translucency": ["enabled": true, "value": 0.25]]
}
let icon: [String: Any] = [
    "fill": ["solid": "srgb:0,0,0,1"],
    // Icon Composer lists the front group first: the lead sail, the two behind it, then the ground under the glass.
    "groups": [
        group(glassLayer("lead.png", "Lead", tinted: 1), shadow: 0.4),
        group(glassLayer("middle.png", "Middle", tinted: 0.6), shadow: 0.4),
        group(glassLayer("back.png", "Back", tinted: 0.4), shadow: 0.4),
        ["layers": [glassLayer("ground.png", "Ground", glass: false)],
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

// The flat sails the iPhone app draws in its headers, on a clear ground: Glyph.imageset is the regatta cropped to its
// sails, GlyphGlow.imageset a soft glow of the same sails, padded by `glowPad` on every side (Design.swift's Glyph
// sizes it from that).
// Found by its extension, so the older form with the galaxy photo before the catalog still works.
if let catalog = args.dropFirst(2).first(where: { URL(fileURLWithPath: $0).pathExtension == "xcassets" }) {
    let ctx = canvas()
    paint(ctx, back, alpha: 0.8)
    paint(ctx, middle, alpha: 0.9)
    paint(ctx, lead)
    let flat = ctx.makeImage()!

    let left = all.map(\.mast).min()!.rounded(.down), right = all.map { $0.mast + $0.reach }.max()!.rounded(.up)
    let top = all.map(\.top).min()!.rounded(.down), bottom = all.map(\.foot).max()!.rounded(.up)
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
