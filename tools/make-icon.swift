import AppKit
import CoreGraphics
import Foundation

// Draws the 1024 pt app icon: a chubby whale hugging the MCHOSE logo.
//
// Everything is vector-drawn with Core Graphics so the build stays
// dependency-free (Command Line Tools only). The MCHOSE wordmark is the
// user's own SVG, rasterised by NSImage's SVG representation.

let size = 1024.0

func color(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor {
    CGColor(red: r, green: g, blue: b, alpha: a)
}

let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext
ctx.setAllowsAntialiasing(true)
ctx.interpolationQuality = .high
ctx.setLineCap(.round)
ctx.setLineJoin(.round)

func rounded(_ rect: CGRect, _ radius: CGFloat, fill: CGColor) {
    ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
    ctx.setFillColor(fill)
    ctx.fillPath()
}

func ellipse(_ rect: CGRect, fill: CGColor) {
    ctx.addEllipse(in: rect)
    ctx.setFillColor(fill)
    ctx.fillPath()
}

// MARK: - Background

let base = CGRect(x: 0, y: 0, width: size, height: size)
rounded(base, 224, fill: color(0.039, 0.067, 0.118))

ctx.saveGState()
ctx.addPath(CGPath(roundedRect: base, cornerWidth: 224, cornerHeight: 224, transform: nil))
ctx.clip()
ctx.drawRadialGradient(
    CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceRGB(),
        colors: [color(0.12, 0.35, 0.63, 0.55), color(0.04, 0.08, 0.16, 0)] as CFArray,
        locations: [0, 1]
    )!,
    startCenter: CGPoint(x: 520, y: 620), startRadius: 30,
    endCenter: CGPoint(x: 520, y: 620), endRadius: 620,
    options: []
)
ctx.restoreGState()

// MARK: - Palette

let whaleBody = color(0.169, 0.459, 0.898)
let whaleDeep = color(0.098, 0.302, 0.647)
let whaleBelly = color(0.616, 0.835, 0.996)
let whaleInk = color(0.051, 0.078, 0.137)
let armFront = color(0.125, 0.380, 0.796)

// MARK: - Tail

ctx.saveGState()
ctx.translateBy(x: 330, y: 438)
ctx.rotate(by: 0.26)
ctx.beginPath()
ctx.move(to: CGPoint(x: 12, y: 0))
ctx.addCurve(to: CGPoint(x: -186, y: 104), control1: CGPoint(x: -44, y: 30), control2: CGPoint(x: -146, y: 22))
ctx.addCurve(to: CGPoint(x: -138, y: -30), control1: CGPoint(x: -206, y: 64), control2: CGPoint(x: -184, y: -4))
ctx.addCurve(to: CGPoint(x: -186, y: -150), control1: CGPoint(x: -178, y: -50), control2: CGPoint(x: -206, y: -100))
ctx.addCurve(to: CGPoint(x: 12, y: -10), control1: CGPoint(x: -146, y: -72), control2: CGPoint(x: -44, y: -62))
ctx.closePath()
ctx.setFillColor(whaleDeep)
ctx.fillPath()
ctx.restoreGState()

// MARK: - Body

let bodyRect = CGRect(x: 226, y: 214, width: 580, height: 512)
ctx.addEllipse(in: bodyRect)
ctx.setFillColor(whaleBody)
ctx.fillPath()

// Belly: large and clean, no seam across the middle.
ctx.saveGState()
ctx.addEllipse(in: bodyRect)
ctx.clip()
ellipse(CGRect(x: 252, y: 200, width: 540, height: 372), fill: whaleBelly)
ctx.restoreGState()

// Head dome, blended into the body.
ellipse(CGRect(x: 240, y: 556, width: 292, height: 192), fill: whaleBody)

// Top highlight.
ctx.saveGState()
ctx.addEllipse(in: bodyRect)
ctx.clip()
ctx.drawLinearGradient(
    CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceRGB(),
        colors: [color(1, 1, 1, 0.15), color(1, 1, 1, 0)] as CFArray,
        locations: [0, 1]
    )!,
    start: CGPoint(x: 512, y: 730),
    end: CGPoint(x: 512, y: 606),
    options: []
)
ctx.restoreGState()

// Blowhole spout.
ctx.setStrokeColor(color(0.84, 0.95, 1.0, 0.9))
ctx.setLineWidth(15)
ctx.beginPath()
ctx.move(to: CGPoint(x: 512, y: 716))
ctx.addCurve(to: CGPoint(x: 532, y: 852), control1: CGPoint(x: 486, y: 764), control2: CGPoint(x: 548, y: 806))
ctx.strokePath()
for (cx, cy, r) in [(488.0, 884.0, 19.0), (536.0, 906.0, 14.0), (576.0, 874.0, 11.0)] {
    ellipse(CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2), fill: color(0.84, 0.95, 1.0, 0.75))
}

// MARK: - MCHOSE logo

// Assets live next to this script so the icon can be rebuilt anywhere.
let scriptDirectory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
let logoURL = scriptDirectory.appendingPathComponent("assets/迈从logo.svg")
var logoImage: NSImage?
if let data = try? Data(contentsOf: logoURL) {
    logoImage = NSImage(data: data)
}
let logoWidth = 330.0
var logoRect = CGRect(x: (size - logoWidth) / 2, y: 466, width: logoWidth, height: logoWidth * 25 / 106)
if let logoImage {
    logoRect.size.height = logoWidth * logoImage.size.height / logoImage.size.width
}

// Pale plate so the black wordmark stays legible on the blue belly.
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 34, color: color(0, 0, 0, 0.32))
rounded(logoRect.insetBy(dx: -52, dy: -40), 46, fill: color(0.98, 0.992, 1.0, 0.98))
ctx.restoreGState()

if let logoImage {
    NSGraphicsContext.current?.imageInterpolation = .high
    logoImage.draw(in: logoRect, from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: false, hints: nil)
}

// MARK: - Hugging arms

// The plate sits against the whale's chest; two short arms reach forward
// from the sides of the body and their palms clasp the plate's lower corners,
// plus one flipper curled over the top edge. Palms overlap the plate, so the
// logo reads as held rather than pasted on.

let plate = logoRect.insetBy(dx: -52, dy: -40)
let plateBottom = plate.minY
let plateTop = plate.maxY
let plateLeft = plate.minX
let plateRight = plate.maxX

/// A short arm: a tapered limb plus a rounded palm.
func limb(from: CGPoint, to: CGPoint, width: CGFloat, palm: CGFloat, fill: CGColor) {
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 20, color: color(0, 0, 0, 0.30))
    ctx.setStrokeColor(fill)
    ctx.setLineWidth(width)
    ctx.beginPath()
    ctx.move(to: from)
    ctx.addLine(to: to)
    ctx.strokePath()
    ellipse(
        CGRect(x: to.x - palm / 2, y: to.y - palm / 2, width: palm, height: palm),
        fill: fill
    )
    ctx.restoreGState()
}

// Left arm from the belly up to the plate's lower-left corner. The palm sits
// on the corner (not over the wordmark) so the letters stay readable.
limb(
    from: CGPoint(x: 306, y: 352),
    to: CGPoint(x: plateLeft + 16, y: plateBottom + 26),
    width: 56, palm: 84, fill: armFront
)
// Right arm, mirrored.
limb(
    from: CGPoint(x: 720, y: 344),
    to: CGPoint(x: plateRight - 16, y: plateBottom + 24),
    width: 54, palm: 82, fill: whaleDeep
)
// A flipper curled over the top edge: the second thing that "holds" it.
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 16, color: color(0, 0, 0, 0.26))
ctx.setStrokeColor(armFront)
ctx.setLineWidth(46)
ctx.beginPath()
ctx.move(to: CGPoint(x: plateRight + 6, y: plateTop + 40))
ctx.addCurve(
    to: CGPoint(x: plateRight - 128, y: plateTop + 8),
    control1: CGPoint(x: plateRight - 14, y: plateTop + 62),
    control2: CGPoint(x: plateRight - 82, y: plateTop + 52)
)
ctx.strokePath()
ctx.restoreGState()

// MARK: - Face

ellipse(CGRect(x: 330, y: 634, width: 64, height: 40), fill: color(1.0, 0.60, 0.64, 0.46))
ellipse(CGRect(x: 312, y: 654, width: 48, height: 48), fill: whaleInk)
ellipse(CGRect(x: 324, y: 666, width: 16, height: 16), fill: color(1, 1, 1, 0.95))
ellipse(CGRect(x: 346, y: 688, width: 8, height: 8), fill: color(1, 1, 1, 0.55))

ctx.setStrokeColor(whaleInk.copy(alpha: 0.48)!)
ctx.setLineWidth(8)
ctx.beginPath()
ctx.addArc(center: CGPoint(x: 338, y: 632), radius: 40, startAngle: Double.pi * 1.14, endAngle: Double.pi * 1.68, clockwise: false)
ctx.strokePath()

_ = plate

NSGraphicsContext.restoreGraphicsState()
let png = rep.representation(using: .png, properties: [:])!
try png.write(to: URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"))
