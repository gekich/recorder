import AppKit

// Recorder app icon — rendered headlessly with pure AppKit / Core Graphics
// (no design tools, no external assets). Run via ./make-icon.sh, which executes
// this to produce Recorder-1024.png and then packs every size into Recorder.icns.
//
// Design: a "record" ring split into two halves on a deep near-black squircle,
// mirroring the stereo file the app writes: the blue left half holds a speaker
// (system audio, left channel), the red right half a microphone (right channel).

let S = 1024.0
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(S), pixelsHigh: Int(S),
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
let ctx = NSGraphicsContext(bitmapImageRep: rep)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = ctx
let cg = ctx.cgContext
let cs = CGColorSpaceCreateDeviceRGB()

func rgb(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor {
    NSColor(srgbRed: r, green: g, blue: b, alpha: a).cgColor
}

let rect = NSRect(x: 0, y: 0, width: S, height: S)
let radius = S * 0.2237   // full-bleed macOS squircle corner
NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).addClip()

// ---- Background: deep navy / near-black, subtle vertical gradient ----
let bg = CGGradient(colorsSpace: cs, colors: [rgb(0.13, 0.16, 0.24), rgb(0.04, 0.05, 0.09)] as CFArray,
    locations: [0, 1])!
cg.drawLinearGradient(bg, start: CGPoint(x: 0, y: S), end: CGPoint(x: 0, y: 0), options: [])

let center = CGPoint(x: S / 2, y: S / 2)

// ---- Split ring: left half = system audio (blue), right half = microphone (red) ----
let ringRadius = S * 0.33
let ringLineWidth = S * 0.06
let gap = 0.12   // radians left open at the top and bottom between the halves

/// Strokes one half of the ring with a top-to-bottom gradient and a drop shadow.
func half(from start: Double, to end: Double, top: CGColor, bottom: CGColor) {
    let arc = CGMutablePath()
    arc.addArc(center: center, radius: ringRadius, startAngle: start, endAngle: end, clockwise: false)
    let stroked = arc.copy(strokingWithWidth: ringLineWidth, lineCap: .round, lineJoin: .round, miterLimit: 10)

    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: rgb(0, 0, 0, 0.55))
    cg.addPath(stroked)
    cg.setFillColor(bottom)
    cg.fillPath()
    cg.restoreGState()

    cg.saveGState()
    cg.addPath(stroked)
    cg.clip()
    let grad = CGGradient(colorsSpace: cs, colors: [top, bottom] as CFArray, locations: [0, 1])!
    cg.drawLinearGradient(grad, start: CGPoint(x: 0, y: center.y + ringRadius),
        end: CGPoint(x: 0, y: center.y - ringRadius), options: [])
    cg.restoreGState()
}

half(from: .pi / 2 + gap, to: 3 * .pi / 2 - gap, top: rgb(0.42, 0.74, 1.0), bottom: rgb(0.16, 0.48, 0.92))
half(from: -.pi / 2 + gap, to: .pi / 2 - gap, top: rgb(1.0, 0.38, 0.42), bottom: rgb(0.80, 0.12, 0.20))

// ---- White speaker (left) and microphone (right) inside the ring ----
func symbol(_ name: String, pointSize: Double, centeredAt p: CGPoint) {
    let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
    guard let sym = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(cfg) else { return }
    let z = sym.size
    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -6), blur: 16, color: rgb(0, 0, 0, 0.45))
    sym.draw(at: NSPoint(x: p.x - z.width / 2, y: p.y - z.height / 2),
        from: .zero, operation: .sourceOver, fraction: 1.0)
    cg.restoreGState()
}

symbol("speaker.wave.2.fill", pointSize: S * 0.17, centeredAt: CGPoint(x: S * 0.385, y: S / 2))
symbol("mic.fill", pointSize: S * 0.20, centeredAt: CGPoint(x: S * 0.625, y: S / 2))

// ---- Subtle top inner highlight on the squircle for depth ----
let topGlow = CGGradient(colorsSpace: cs, colors: [rgb(1, 1, 1, 0.10), rgb(1, 1, 1, 0)] as CFArray,
    locations: [0, 1])!
cg.drawLinearGradient(topGlow, start: CGPoint(x: 0, y: S), end: CGPoint(x: 0, y: S * 0.72), options: [])

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "Recorder-1024.png"))
print("wrote Recorder-1024.png")
