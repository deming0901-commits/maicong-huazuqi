import AppKit
import CoreText
import Foundation

// Renders a tiny markdown subset to a paginated A4 PDF. Kept dependency-free
// so the release build still works with Command Line Tools alone.
//
// Supported: "# h1", "## h2", "- bullet", "1. item", "> note", "```code",
// empty lines, and **bold** inside body text.

let pageSize = CGSize(width: 595, height: 842)   // A4 at 72 dpi
let margin: CGFloat = 56
let contentWidth = pageSize.width - margin * 2

func font(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
    NSFont.systemFont(ofSize: size, weight: weight)
}

let paraStyle = NSMutableParagraphStyle()
paraStyle.lineSpacing = 4
paraStyle.paragraphSpacing = 8

func attributed(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
                color: NSColor = .labelColor, spacing: CGFloat = 8) -> NSAttributedString {
    let style = NSMutableParagraphStyle()
    style.lineSpacing = 4
    style.paragraphSpacing = spacing
    return NSAttributedString(
        string: text,
        attributes: [
            .font: font(size, weight),
            .foregroundColor: color,
            .paragraphStyle: style,
        ]
    )
}

/// Parses **bold** and `code` inside a body line.
func inlineBold(_ line: String, size: CGFloat, color: NSColor = .labelColor) -> NSAttributedString {
    let result = NSMutableAttributedString()
    var rest = Substring(line)
    // `code` first: a monospaced span keeps paths and file names readable.
    while let open = rest.range(of: "`"), let close = rest.range(of: "`", range: open.upperBound..<rest.endIndex) {
        if !rest[rest.startIndex..<open.lowerBound].isEmpty {
            result.append(inlineBoldOnly(String(rest[rest.startIndex..<open.lowerBound]), size: size, color: color))
        }
        let mono = NSFont.monospacedSystemFont(ofSize: size - 1, weight: .regular)
        result.append(NSAttributedString(
            string: String(rest[open.upperBound..<close.lowerBound]),
            attributes: [.font: mono, .foregroundColor: color]
        ))
        rest = rest[close.upperBound...]
    }
    if !rest.isEmpty { result.append(inlineBoldOnly(String(rest), size: size, color: color)) }
    return result
}

/// Parses **bold** only (no code spans).
func inlineBoldOnly(_ line: String, size: CGFloat, color: NSColor) -> NSAttributedString {
    let result = NSMutableAttributedString()
    var rest = Substring(line)
    while let open = rest.range(of: "**"), let close = rest.range(of: "**", range: open.upperBound..<rest.endIndex) {
        if !rest[rest.startIndex..<open.lowerBound].isEmpty {
            result.append(attributed(String(rest[rest.startIndex..<open.lowerBound]), size: size, color: color))
        }
        result.append(attributed(String(rest[open.upperBound..<close.lowerBound]), size: size, weight: .semibold, color: color))
        rest = rest[close.upperBound...]
    }
    if !rest.isEmpty { result.append(attributed(String(rest), size: size, color: color)) }
    return result
}

/// "1. text" / "12. text"
func isOrderedItem(_ line: String) -> Bool {
    let digits = line.prefix { $0.isNumber }
    return !digits.isEmpty && line.dropFirst(digits.count).hasPrefix(". ")
}

func render(_ markdown: String, to url: URL) throws {
    var blocks: [(NSAttributedString, CGFloat)] = []   // (content, spacing after)
    var inCode = false
    var codeBuffer: [String] = []

    func flushCode() {
        guard !codeBuffer.isEmpty else { return }
        let text = codeBuffer.joined(separator: "\n")
        let mono = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 2
        style.paragraphSpacing = 10
        style.firstLineHeadIndent = 10
        style.headIndent = 10
        blocks.append((NSAttributedString(string: text, attributes: [
            .font: mono,
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: style,
        ]), 10))
        codeBuffer.removeAll()
    }

    for raw in markdown.components(separatedBy: .newlines) {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("```") {
            if inCode { flushCode(); inCode = false } else { inCode = true }
            continue
        }
        if inCode { codeBuffer.append(raw); continue }
        if line.isEmpty { continue }

        if line.hasPrefix("### ") {
            blocks.append((attributed(String(line.dropFirst(4)), size: 11.5, weight: .semibold,
                                      color: .labelColor, spacing: 4), 4))
        } else if line.hasPrefix("## ") {
            blocks.append((attributed(String(line.dropFirst(3)), size: 14, weight: .semibold,
                                      color: .labelColor, spacing: 6), 6))
        } else if line.hasPrefix("# ") {
            blocks.append((attributed(String(line.dropFirst(2)), size: 26, weight: .bold,
                                      color: .labelColor, spacing: 6), 6))
        } else if line.hasPrefix("> ") {
            blocks.append((attributed(String(line.dropFirst(2)), size: 10.5,
                                      color: .secondaryLabelColor, spacing: 6), 6))
        } else if line.hasPrefix("- ") || isOrderedItem(line) {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 4
            style.paragraphSpacing = 4
            style.firstLineHeadIndent = 14
            style.headIndent = 26
            let bullet = line.hasPrefix("- ") ? "•  " + String(line.dropFirst(2)) : line
            let content = NSMutableAttributedString(attributedString: inlineBold(bullet, size: 11))
            content.addAttribute(
                .paragraphStyle, value: style,
                range: NSRange(location: 0, length: content.length)
            )
            blocks.append((content, 4))
        } else {
            blocks.append((inlineBold(line, size: 11), 8))
        }
    }
    flushCode()

    var mediaBox = CGRect(origin: .zero, size: pageSize)
    let consumer = CGDataConsumer(url: url as CFURL)!
    let pdf = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)!

    var y = pageSize.height - margin
    pdf.beginPDFPage(nil)

    func newPage() {
        pdf.endPDFPage()
        pdf.beginPDFPage(nil)
        y = pageSize.height - margin
    }

    for (content, gap) in blocks {
        let framesetter = CTFramesetterCreateWithAttributedString(content)
        var remaining = CFRange(location: 0, length: content.length)
        let total = content.length
        while remaining.length > 0 {
            let available = max(40, y - margin)
            let path = CGPath(rect: CGRect(x: margin, y: margin, width: contentWidth, height: available), transform: nil)
            let frame = CTFramesetterCreateFrame(framesetter, remaining, path, nil)
            let range = CTFrameGetVisibleStringRange(frame)
            if range.length == 0 { newPage(); continue }
            pdf.saveGState()
            CTFrameDraw(frame, pdf)
            pdf.restoreGState()
            let used = measureHeight(framesetter, remaining, width: contentWidth)
            y -= min(available, used)
            remaining.location += range.length
            remaining.length = total - remaining.location
            if remaining.length > 0 { newPage() }
        }
        y -= gap
        if y < margin + 40 { newPage() }
    }

    pdf.endPDFPage()
    pdf.closePDF()
}

func measureHeight(_ framesetter: CTFramesetter, _ range: CFRange, width: CGFloat) -> CGFloat {
    let size = CTFramesetterSuggestFrameSizeWithConstraints(
        framesetter, range, nil, CGSize(width: width, height: .greatestFiniteMagnitude), nil
    )
    return size.height
}

let arguments = CommandLine.arguments
guard arguments.count >= 3 else {
    FileHandle.standardError.write("usage: make-manual <input.md> <output.pdf>\n".data(using: .utf8)!)
    exit(2)
}
let input = try String(contentsOfFile: arguments[1], encoding: .utf8)
try render(input, to: URL(fileURLWithPath: arguments[2]))
print("wrote \(arguments[2])")
