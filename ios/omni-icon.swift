import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let N = 1024
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: N, height: N, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
func rgb(_ h: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: cs, components: [CGFloat((h >> 16) & 255) / 255, CGFloat((h >> 8) & 255) / 255, CGFloat(h & 255) / 255, a])!
}
let c = CGPoint(x: 512, y: 512)

// Background: deep blue-black, lighter at the top, soft glow in the middle.
let bg = CGGradient(colorsSpace: cs, colors: [rgb(0x1E2133), rgb(0x0A0B11)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 1024), end: CGPoint(x: 512, y: 0), options: [])
let glow = CGGradient(colorsSpace: cs, colors: [rgb(0x5B63C9, 0.30), rgb(0x5B63C9, 0)] as CFArray, locations: [0, 1])!
ctx.drawRadialGradient(glow, startCenter: c, startRadius: 0, endCenter: c, endRadius: 470, options: [])

// The three agents: Claude (coral), Codex (indigo), OpenCode (silver), woven into one O.
// Each band overlaps the next; every band's head lies over the next band's tail, so they interlock all the way round.
let agents: [(UInt32, UInt32)] = [(0xF59A76, 0xE06E4C), (0x98A1FF, 0x6E73F4), (0xFAFAFD, 0xC9CCD8)]
let R: CGFloat = 300, W: CGFloat = 132
let overlap: CGFloat = 26 * .pi / 180
let base: CGFloat = .pi / 2 + .pi / 6

func band(_ i: Int) -> (CGFloat, CGFloat) {
    let a0 = base + CGFloat(i) * 2 * .pi / 3
    return (a0, a0 + 2 * .pi / 3 + overlap)
}

func drawPiece(_ i: Int, from: CGFloat, to: CGFloat, cap: CGLineCap, shadow: Bool) {
    let (light, dark) = agents[i]
    let (a0, a1) = band(i)
    let p = CGMutablePath()
    p.addArc(center: c, radius: R, startAngle: from, endAngle: to, clockwise: false)
    let stroked = p.copy(strokingWithWidth: W, lineCap: cap, lineJoin: .round, miterLimit: 10)
    if shadow {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 34, color: rgb(0x000000, 0.6))
        ctx.addPath(stroked); ctx.setFillColor(rgb(dark)); ctx.fillPath()
        ctx.restoreGState()
    }
    ctx.saveGState()
    ctx.addPath(stroked); ctx.clip()
    // Light at the band's head, deeper toward its tail.
    let g = CGGradient(colorsSpace: cs, colors: [rgb(dark), rgb(light)] as CFArray, locations: [0, 1])!
    let s = CGPoint(x: c.x + cos(a0) * R, y: c.y + sin(a0) * R)
    let e = CGPoint(x: c.x + cos(a1) * R, y: c.y + sin(a1) * R)
    ctx.drawLinearGradient(g, start: s, end: e, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    // Rounded, tube-like shading across the band.
    let tube = CGGradient(colorsSpace: cs,
        colors: [rgb(0x000000, 0.22), rgb(0xFFFFFF, 0.0), rgb(0xFFFFFF, 0.18), rgb(0x000000, 0.18)] as CFArray,
        locations: [0, 0.35, 0.62, 1])!
    ctx.drawRadialGradient(tube, startCenter: c, startRadius: R - W / 2, endCenter: c, endRadius: R + W / 2, options: [])
    ctx.restoreGState()
}

// Soft colored glow under the whole ring.
for i in 0..<3 {
    let (a0, a1) = band(i)
    let p = CGMutablePath(); p.addArc(center: c, radius: R, startAngle: a0, endAngle: a1, clockwise: false)
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 70, color: rgb(agents[i].1, 0.55))
    ctx.addPath(p.copy(strokingWithWidth: W, lineCap: .round, lineJoin: .round, miterLimit: 10))
    ctx.setFillColor(rgb(agents[i].1)); ctx.fillPath()
    ctx.restoreGState()
}
// Tails first (each band's first half), then heads (second half) on top, so each head crosses over the next tail.
for i in 0..<3 {
    let (a0, a1) = band(i)
    drawPiece(i, from: a0, to: (a0 + a1) / 2 + 0.02, cap: .butt, shadow: false)
}
for i in 0..<3 {
    let (a0, a1) = band(i)
    drawPiece(i, from: (a0 + a1) / 2, to: a1, cap: .round, shadow: true)
}

let img = ctx.makeImage()!
let out = URL(fileURLWithPath: CommandLine.arguments[1])
let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, img, nil)
CGImageDestinationFinalize(dest)
print("wrote", out.path)
