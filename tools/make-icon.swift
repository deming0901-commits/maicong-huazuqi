import AppKit
import CoreGraphics

// Draws the 1024 pt app icon: a dark keyboard with a 12-LED light bar, the
// same motif the menu-bar dot uses. Kept dependency-free so the build works
// with Command Line Tools alone.

let size = 1024.0
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

func rounded(_ rect: CGRect, _ radius: CGFloat, fill: CGColor) {
    let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.addPath(path)
    ctx.setFillColor(fill)
    ctx.fillPath()
}

let base = CGRect(x: 0, y: 0, width: size, height: size)
rounded(base, 224, fill: CGColor(red: 0.043, green: 0.071, blue: 0.125, alpha: 1))

// Body
let bodyRect = CGRect(x: 132, y: 176, width: 760, height: 608)
let body = CGGradient(
    colorsSpace: CGColorSpaceCreateDeviceRGB(),
    colors: [
        CGColor(red: 0.084, green: 0.122, blue: 0.196, alpha: 1),
        CGColor(red: 0.047, green: 0.071, blue: 0.117, alpha: 1),
    ] as CFArray,
    locations: [0, 1]
)!
ctx.saveGState()
ctx.addPath(CGPath(roundedRect: bodyRect, cornerWidth: 88, cornerHeight: 88, transform: nil))
ctx.clip()
ctx.drawLinearGradient(body, start: CGPoint(x: bodyRect.minX, y: bodyRect.maxY), end: CGPoint(x: bodyRect.maxX, y: bodyRect.minY), options: [])
ctx.restoreGState()
ctx.addPath(CGPath(roundedRect: bodyRect, cornerWidth: 88, cornerHeight: 88, transform: nil))
ctx.setStrokeColor(CGColor(red: 0.145, green: 0.196, blue: 0.290, alpha: 1))
ctx.setLineWidth(8)
ctx.strokePath()

// Light bar: 12 LEDs with a glow, blue at the left fading to green at the right.
let ledCount = 12
let barY = bodyRect.maxY - 128
let barLeft = bodyRect.minX + 64
let ledWidth = 42.0
let gap = (bodyRect.width - 128 - Double(ledCount) * ledWidth) / Double(ledCount - 1)
for index in 0..<ledCount {
    let t = Double(index) / Double(ledCount - 1)
    let red = 0.0
    let green = 0.55 + 0.45 * t
    let blue = 1.0 - 0.62 * t
    let x = barLeft + Double(index) * (ledWidth + gap)
    let rect = CGRect(x: x, y: barY, width: ledWidth, height: 26)
    let glow = CGColor(red: red, green: green, blue: blue, alpha: 0.24)
    rounded(rect.insetBy(dx: -10, dy: -12), 14, fill: glow)
    rounded(rect, 8, fill: CGColor(red: red, green: green, blue: blue, alpha: 1))
}

// Key grid
let rows: [[CGFloat]] = [
    [1, 1, 1, 1, 1, 1, 1, 1, 1, 1],
    [1.25, 1, 1, 1, 1, 1, 1, 1, 1.25],
    [1.6, 1, 1, 1, 1, 1, 1, 1.6],
    [1, 1, 1, 6, 1, 1, 1],
]
let keyGap: CGFloat = 18
let keyHeight: CGFloat = 74
let gridLeft = bodyRect.minX + 72
let gridTop = barY - 96
var y = gridTop
for row in rows {
    let totalUnits = row.reduce(0, +)
    let available = bodyRect.width - 144 - keyGap * CGFloat(row.count - 1)
    let unit = available / totalUnits
    var x = gridLeft
    for widthUnits in row {
        let width = unit * widthUnits
        let rect = CGRect(x: x, y: y, width: width, height: keyHeight)
        rounded(rect, 14, fill: CGColor(red: 0.173, green: 0.239, blue: 0.361, alpha: 1))
        rounded(rect.insetBy(dx: 0, dy: 4), 12, fill: CGColor(red: 0.145, green: 0.200, blue: 0.310, alpha: 1))
        x += width + keyGap
    }
    y -= keyHeight + keyGap
}

NSGraphicsContext.restoreGraphicsState()
let png = rep.representation(using: .png, properties: [:])!
try png.write(to: URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"))
