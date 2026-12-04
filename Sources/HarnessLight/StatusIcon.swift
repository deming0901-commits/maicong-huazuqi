import AppKit
import HarnessLightCore

/// The menu-bar dot.
///
/// The dot speaks its own fixed vocabulary instead of mirroring the keyboard's
/// colours, because the menu bar has a handful of pixels and needs to answer
/// "is anything happening?" at a glance:
///
/// | state      | colour | motion                        |
/// |------------|--------|-------------------------------|
/// | idle       | grey   | steady                        |
/// | executing  | blue   | slow breathing (~2.4 s)       |
/// | waiting    | amber  | tight breathing (~0.9 s)      |
/// | done       | green  | steady                        |
///
/// The circle's highlight breathes on top of that, so the dot never looks
/// frozen even in the two steady states.
///
/// Everything is drawn at 2x into a bitmap rep: an 18 pt status item is
/// rendered on a Retina screen, and a 1x bitmap would look soft next to the
/// system's own icons.
enum StatusIcon {
    static let size = NSSize(width: 18, height: 18)

    private static let dot = NSRect(x: 1.5, y: 1.5, width: 15, height: 15)
    /// Half-point slices: one device pixel each at 2x, so gradients are clean.
    private static let columns = 30

    /// Every state breathes at least the highlight, so the dot is redrawn on
    /// the display timer -- except in official mode, which is a steady ring.
    static func isAnimated(_ aggregate: AggregateState, preferences: Preferences) -> Bool {
        !preferences.officialMode
    }

    /// The dot's own palette, deliberately not the user's light-bar colours.
    struct DotLook {
        let color: SignalColor
        /// Full cycle in seconds, or nil for a steady fill.
        let period: TimeInterval?
        /// How far the fill falls at the trough (0 = no dimming).
        let depth: Double
    }

    static func look(for kind: SignalKind?) -> DotLook {
        switch kind {
        case .execution?:
            // Slow and deep enough to read as breathing, not as flicker.
            return DotLook(color: SignalColor(red: 0, green: 140, blue: 255), period: 2.4, depth: 0.55)
        case .attention?:
            // Tight cycle so it draws the eye; the trough stops well short of
            // brown so the amber stays amber.
            return DotLook(color: SignalColor(red: 255, green: 179, blue: 0), period: 1.0, depth: 0.5)
        case .completion?:
            return DotLook(color: SignalColor(red: 52, green: 199, blue: 89), period: nil, depth: 0)
        case nil:
            return DotLook(color: SignalColor(red: 142, green: 142, blue: 147), period: nil, depth: 0)
        }
    }

    static func image(
        for aggregate: AggregateState,
        preferences: Preferences,
        time: TimeInterval,
        appearance: NSAppearance? = nil,
        scale: CGFloat = 2
    ) -> NSImage {
        let image = NSImage(size: size)
        guard let rep = bitmap(scale: scale) else { return image }

        // The menu bar has its own appearance (it can be dark while the app is
        // light), and the plate/rim use dynamic colours — resolve them against
        // the button's appearance, not the app's.
        func render() {
            NSGraphicsContext.saveGraphicsState()
            if let context = NSGraphicsContext(bitmapImageRep: rep) {
                context.cgContext.clear(
                    CGRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh)
                )
                NSGraphicsContext.current = context
                context.cgContext.scaleBy(x: scale, y: scale)
                draw(aggregate: aggregate, preferences: preferences, time: time)
                context.flushGraphics()
            }
            NSGraphicsContext.restoreGraphicsState()
        }

        if let appearance {
            appearance.performAsCurrentDrawingAppearance { render() }
        } else {
            render()
        }

        rep.size = size
        image.addRepresentation(rep)
        image.isTemplate = false
        return image
    }

    // MARK: - Lookup

    /// Development aid: every look blown up 6x, twice (0 s and +0.33 s), so the
    /// shapes and the motion can be checked without staring at the menu bar.
    static func sheet(preferences: Preferences, time: TimeInterval) -> NSImage {
        let looks: [(String, AggregateState)] = [
            ("idle", .off),
            ("exec", .signal(.execution, preferences.appearance(for: .execution))),
            ("wait", .signal(.attention, preferences.appearance(for: .attention))),
            ("done", .signal(.completion, preferences.appearance(for: .completion))),
        ]
        let cell = NSSize(width: 132, height: 128)
        let sheet = NSImage(size: NSSize(
            width: cell.width * CGFloat(looks.count),
            height: cell.height * 2
        ))
        sheet.lockFocus()
        NSColor(white: 0.17, alpha: 1).setFill()
        NSRect(origin: .zero, size: sheet.size).fill()

        for (row, offset) in [0.0, 0.33].enumerated() {
            for (column, look) in looks.enumerated() {
                // Render against a dark appearance: that is what the menu bar
                // button resolves its dynamic plate/rim colours against.
                let big = image(
                    for: look.1, preferences: preferences, time: time + offset,
                    appearance: NSAppearance(named: .darkAqua), scale: 6
                )
                let origin = NSPoint(
                    x: cell.width * CGFloat(column) + 12,
                    y: cell.height * CGFloat(1 - row) + 26
                )
                big.draw(in: NSRect(x: origin.x, y: origin.y, width: 108, height: 108))
                let caption = (row == 0 ? look.0 : look.0 + " +0.33s") as NSString
                caption.draw(at: NSPoint(x: origin.x + 4, y: origin.y - 18), withAttributes: [
                    .font: NSFont.systemFont(ofSize: 11),
                    .foregroundColor: NSColor(white: 0.85, alpha: 1),
                ])
            }
        }
        sheet.unlockFocus()
        return sheet
    }

    // MARK: - Lookup

    private static func appearance(
        for aggregate: AggregateState,
        preferences: Preferences
    ) -> SignalAppearance {
        switch aggregate {
        case .signal(_, let appearance): return appearance
        case .off: return preferences.idle
        }
    }

    private static func kind(of aggregate: AggregateState) -> SignalKind? {
        aggregate.kind
    }

    // MARK: - Canvas

    private static func bitmap(scale: CGFloat) -> NSBitmapImageRep? {
        NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width * scale),
            pixelsHigh: Int(size.height * scale),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
    }

    private static func draw(
        aggregate: AggregateState,
        preferences: Preferences,
        time: TimeInterval
    ) {
        // Official mode: the bar belongs to the keyboard, so the menu-bar dot
        // is the only place the mode can be shown. A hollow ring reads as
        // "handed over" at a glance, and is unmistakable next to the filled dot.
        if preferences.officialMode {
            let ring = NSBezierPath(ovalIn: dot.insetBy(dx: 2.2, dy: 2.2))
            ring.lineWidth = 2.0
            NSColor.labelColor.withAlphaComponent(0.55).setStroke()
            ring.stroke()
            return
        }

        let look = look(for: kind(of: aggregate))
        let circle = NSBezierPath(ovalIn: dot)

        // Fill level: a steady state sits at 1, a breathing one falls to
        // `1 - depth` at the trough of its own period.
        let wave: Double
        if let period = look.period {
            wave = (sin(time / period * 2 * .pi - .pi / 2) + 1) / 2
        } else {
            wave = 1
        }
        let level = 1 - look.depth * (1 - wave)

        NSGraphicsContext.saveGraphicsState()
        circle.addClip()

        // Neutral plate: keeps the dot readable over any menu-bar wallpaper.
        NSColor.labelColor.withAlphaComponent(0.13).setFill()
        dot.fill()

        fill(dim(look.color, by: level), alpha: 1)

        // Highlight: a soft sheen in the upper half that breathes on its own
        // slower cycle, so even the steady grey/green states look alive.
        let sheen = 0.35 + 0.45 * ((sin(time / 3.2 * 2 * .pi - .pi / 2) + 1) / 2)
        let gloss = NSBezierPath(ovalIn: NSRect(
            x: dot.minX + 1.6, y: dot.minY + dot.height * 0.5,
            width: dot.width - 3.2, height: dot.height * 0.44
        ))
        NSGraphicsContext.saveGraphicsState()
        gloss.addClip()
        NSColor.white.withAlphaComponent(0.22 * sheen).setFill()
        dot.fill()
        NSGraphicsContext.restoreGraphicsState()

        NSGraphicsContext.restoreGraphicsState()

        let rim = NSBezierPath(ovalIn: dot.insetBy(dx: 0.3, dy: 0.3))
        rim.lineWidth = 0.6
        NSColor.labelColor.withAlphaComponent(0.32).setStroke()
        rim.stroke()
    }

    /// Scales a colour's brightness without changing its hue.
    private static func dim(_ color: SignalColor, by level: Double) -> SignalColor {
        let k = min(1, max(0.05, level))
        return SignalColor(
            red: UInt8(clamping: Int(Double(color.red) * k)),
            green: UInt8(clamping: Int(Double(color.green) * k)),
            blue: UInt8(clamping: Int(Double(color.blue) * k))
        )
    }

    private static func paint(_ look: SignalAppearance, kind: SignalKind?, time: TimeInterval) {
        switch look.effect {
        case .solid:
            fill(.init(red: look.color.red, green: look.color.green, blue: look.color.blue),
                 alpha: 1)
        case .breathe:
            breathing(look, kind: kind, time: time)
        case .progress:
            progress(look, time: time)
        case .flow:
            flowing(look, time: time)
        case .neon:
            neon(look, time: time)
        }
    }

    // MARK: - Paints

    private static func breathing(_ look: SignalAppearance, kind: SignalKind?, time: TimeInterval) {
        let wave = look.breatheWave(at: time)
        // The trough stays bright enough to read as the colour, not as a grey
        // dot; only the peak is allowed to blow out a little.
        let level = 0.28 + 0.72 * wave
        // Pale → vivid: the trough is washed out with white, the peak is the
        // pure configured colour. Completion leans on it hardest (淡绿 → 亮绿),
        // waiting amber a little, everything else stays legible.
        let wash: Double
        switch kind {
        case .completion? where look.color.green > look.color.red && look.color.green > look.color.blue:
            wash = 0.5
        case .attention?:
            wash = 0.15
        default:
            wash = 0.3
        }
        fill(blend(look.color, toWhite: wash * (1 - wave)), alpha: level)
    }

    private static func progress(_ look: SignalAppearance, time: TimeInterval) {
        let head = look.sweepPosition(at: time)
        let brightness = Double(look.brightness) / 100

        // Track: the un-filled part, just visible.
        fill(look.color, alpha: 0.16)

        for index in 0..<columns {
            let unit = (Double(index) + 0.5) / Double(columns)
            guard unit <= head else { break }
            // Deep at the tail, bright at the head → a real gradient fill
            // instead of a flat block.
            let depth = head <= 0.0001 ? 1 : unit / head
            let level = (0.45 + 0.55 * depth) * brightness
            column(index, color: rgb(blend(look.color, toWhite: 0.14 * depth), alpha: level))
        }

        // Leading edge: a short bright cap, the "write head" of the bar.
        let step = dot.width / CGFloat(columns)
        let edgeX = dot.minX + CGFloat(head) * dot.width
        rgb(blend(look.color, toWhite: 0.72), alpha: min(1, brightness * 1.05)).setFill()
        NSRect(x: edgeX - step * 1.5, y: dot.minY, width: step * 1.8, height: dot.height).fill()
    }

    private static func flowing(_ look: SignalAppearance, time: TimeInterval) {
        let head = look.sweepPosition(at: time)
        let brightness = Double(look.brightness) / 100

        for index in 0..<columns {
            let unit = (Double(index) + 0.5) / Double(columns)
            // Bright head with a fading tail — the shape the firmware's 流光
            // draws, travelling in `direction`. The tail trails *behind* the
            // head, so the part the head has not reached yet stays dark and it
            // reads as a gradient bar filling left → right.
            let position = look.direction == 1 ? unit : 1 - unit
            var gap = head - position
            if gap < 0 { gap += 1 }
            let trail = max(0, 1 - gap / 0.5)
            let level = 0.06 + 0.94 * pow(trail, 1.2)

            if look.randomPalette {
                // 流光多彩: the hue drifts along the strip and through time, so
                // colours flow instead of sitting still — the same thing the
                // firmware does with its random palette. The value floor is
                // kept high: a dimmed hue reads as muddy brown, and the point
                // of the palette is that every colour stays recognisable.
                let hue = (position * 0.9 + time * 0.3).truncatingRemainder(dividingBy: 1)
                column(index, color: NSColor(
                    calibratedHue: hue, saturation: 0.86,
                    brightness: min(1, (0.58 + 0.42 * level) * brightness), alpha: 1
                ))
            } else {
                column(index, color: rgb(look.color, alpha: level * brightness))
            }
        }
    }

    private static func neon(_ look: SignalAppearance, time: TimeInterval) {
        let brightness = Double(look.brightness) / 100
        let phase = time.truncatingRemainder(dividingBy: look.sweepPeriod) / look.sweepPeriod
        for index in 0..<columns {
            let unit = Double(index) / Double(columns)
            let hue = (unit * 0.9 + phase).truncatingRemainder(dividingBy: 1)
            column(index, color: NSColor(
                calibratedHue: hue, saturation: 0.85,
                brightness: min(1, 0.95 * brightness), alpha: 1
            ))
        }
    }

    // MARK: - Primitives

    private static func column(_ index: Int, color: NSColor) {
        let step = dot.width / CGFloat(columns)
        color.setFill()
        // Half-pixel of overlap on each side so adjacent slices never seam.
        NSRect(x: dot.minX + CGFloat(index) * step - 0.25, y: dot.minY,
               width: step + 0.5, height: dot.height).fill()
    }

    private static func fill(_ color: SignalColor, alpha: Double) {
        rgb(color, alpha: alpha).setFill()
        dot.fill()
    }

    private static func rgb(_ color: SignalColor, alpha: Double) -> NSColor {
        NSColor(
            srgbRed: CGFloat(color.red) / 255,
            green: CGFloat(color.green) / 255,
            blue: CGFloat(color.blue) / 255,
            alpha: CGFloat(min(1, max(0, alpha)))
        )
    }

    /// Mixes toward white, keeping the hue. Used for the pale half of a
    /// breathing look and for the bright edge of the progress fill.
    private static func blend(_ color: SignalColor, toWhite amount: Double) -> SignalColor {
        let k = min(1, max(0, amount))
        func mix(_ value: UInt8) -> UInt8 {
            UInt8(clamping: Int(Double(value) + (255 - Double(value)) * k))
        }
        return SignalColor(red: mix(color.red), green: mix(color.green), blue: mix(color.blue))
    }
}
