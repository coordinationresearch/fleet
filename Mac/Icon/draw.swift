// Draws Fleet's icon: seven bars like the menu bar's, each red for what's
// spent over green for what's left, with a white pace tick, on a dark tile.
//   swift Mac/Icon/draw.swift <out.png> [size]
import AppKit

let out = CommandLine.arguments[1]
let size = CommandLine.arguments.count > 2 ? Double(CommandLine.arguments[2])! : 1024
let s = size / 1024

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

func rgb(_ hex: Int, _ a: Double = 1) -> NSColor {
    NSColor(srgbRed: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255, alpha: a)
}

// The tile: Apple's grid puts an 824 body inside 1024 with a 185 corner radius.
let tile = NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
let shape = NSBezierPath(roundedRect: tile, xRadius: 185 * s, yRadius: 185 * s)
NSGraphicsContext.current!.saveGraphicsState()
let shadow = NSShadow()
shadow.shadowColor = .black.withAlphaComponent(0.35)
shadow.shadowBlurRadius = 24 * s
shadow.shadowOffset = NSSize(width: 0, height: -10 * s)
shadow.set()
rgb(0x16181d).setFill()
shape.fill()
NSGraphicsContext.current!.restoreGraphicsState()
NSGradient(starting: rgb(0x262a33), ending: rgb(0x111318))!.draw(in: shape, angle: -90)
rgb(0xffffff, 0.08).setStroke()
shape.lineWidth = 3 * s
shape.stroke()

// Seven bars, green share left in each, like a fleet partway through its week.
let left: [Double] = [0.92, 0.78, 0.64, 0.5, 0.38, 0.22, 0.08]
let pace: [Double] = [0.55, 0.55, 0.55, 0.55, 0.55, 0.55, 0.55]
let barW = 70 * s, gap = 28 * s
let total = Double(left.count) * barW + Double(left.count - 1) * gap
let x0 = tile.midX - total / 2
let barH = 520 * s
let y0 = tile.midY - barH / 2
let red = rgb(0xff453a), green = rgb(0x32d74b)
for (i, l) in left.enumerated() {
    let x = x0 + Double(i) * (barW + gap)
    let r = barW / 2.6
    let full = NSBezierPath(roundedRect: NSRect(x: x, y: y0, width: barW, height: barH), xRadius: r, yRadius: r)
    NSGraphicsContext.current!.saveGraphicsState()
    full.addClip()
    NSGradient(starting: red, ending: red.blended(withFraction: 0.25, of: .black)!)!.draw(in: full, angle: -90)
    let g = NSRect(x: x, y: y0, width: barW, height: barH * l)
    NSGradient(starting: green.blended(withFraction: 0.2, of: .white)!, ending: green)!.draw(in: g, angle: -90)
    NSGraphicsContext.current!.restoreGraphicsState()
    // The pace tick, where even use through the week would put this bar.
    NSColor.white.withAlphaComponent(0.95).setFill()
    let ty = y0 + barH * pace[i]
    NSBezierPath(roundedRect: NSRect(x: x - 8 * s, y: ty - 7 * s, width: barW + 16 * s, height: 14 * s), xRadius: 7 * s, yRadius: 7 * s).fill()
}

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
