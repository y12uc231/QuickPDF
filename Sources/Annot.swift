import AppKit
import PDFKit

typealias PageAnnotation = (annotation: PDFAnnotation, page: PDFPage)

/// Builders and type checks for the annotations QuickPDF creates.
enum Annot {
    static let author = NSFullUserName()
    /// Where PDFKit draws a text box's text relative to its edges (measured), in page points.
    static let textPadding = CGSize(width: 2, height: 3.5)

    private static let markupKinds: Set<String> = ["Highlight", "Underline", "StrikeOut", "Squiggly"]
    private static let movableKinds: Set<String> = ["Text", "FreeText", "Ink", "Square", "Circle", "Line", "Stamp"]

    static func kind(_ a: PDFAnnotation) -> String {
        (a.type ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    static func isKind(_ a: PDFAnnotation, _ subtype: PDFAnnotationSubtype) -> Bool {
        kind(a) == subtype.rawValue.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    static func isMarkup(_ a: PDFAnnotation) -> Bool { markupKinds.contains(kind(a)) }
    static func isMovable(_ a: PDFAnnotation) -> Bool { movableKinds.contains(kind(a)) }
    static func isUser(_ a: PDFAnnotation) -> Bool { isMarkup(a) || isMovable(a) }

    /// Per-line rects in page space for markup; the bounds otherwise.
    static func lineRects(_ a: PDFAnnotation) -> [CGRect] {
        guard isMarkup(a), let quads = a.quadrilateralPoints, quads.count >= 4 else { return [a.bounds] }
        return stride(from: 0, through: quads.count - 4, by: 4).map { i in
            let pts = quads[i..<i + 4].map { $0.pointValue }
            let xs = pts.map(\.x), ys = pts.map(\.y)
            return CGRect(x: xs.min()! + a.bounds.minX, y: ys.min()! + a.bounds.minY,
                          width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        }
    }

    static func contains(_ a: PDFAnnotation, _ p: CGPoint) -> Bool {
        let tolerance = max(4, (a.border?.lineWidth ?? 1) + 3)
        if isKind(a, .line) {
            let o = a.bounds.origin
            return distance(p, CGPoint(x: o.x + a.startPoint.x, y: o.y + a.startPoint.y),
                            CGPoint(x: o.x + a.endPoint.x, y: o.y + a.endPoint.y)) <= tolerance
        }
        if isKind(a, .ink), let paths = a.paths, !paths.isEmpty {
            let local = CGPoint(x: p.x - a.bounds.minX, y: p.y - a.bounds.minY)
            return paths.contains { path in
                let pts = points(of: path)
                return zip(pts, pts.dropFirst()).contains { distance(local, $0, $1) <= tolerance } || pts.contains { hypot($0.x - local.x, $0.y - local.y) <= tolerance }
            }
        }
        return lineRects(a).contains { $0.insetBy(dx: -2, dy: -2).contains(p) }
    }

    private static func points(of path: NSBezierPath) -> [CGPoint] {
        var out: [CGPoint] = []
        var pts = [NSPoint](repeating: .zero, count: 3)
        for i in 0..<path.elementCount {
            switch path.element(at: i, associatedPoints: &pts) {
            case .moveTo, .lineTo: out.append(pts[0])
            case .curveTo, .cubicCurveTo: out.append(pts[2])
            case .quadraticCurveTo: out.append(pts[1])
            default: break
            }
        }
        return out
    }

    private static func distance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let len2 = dx * dx + dy * dy
        guard len2 > 0 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    /// White boxes laid down by Edit Text; hidden from the annotation list.
    static func isWhiteout(_ a: PDFAnnotation) -> Bool {
        isKind(a, .square) && (a.contents ?? "").isEmpty && (a.border?.lineWidth ?? 1) == 0 && a.interiorColor != nil
    }

    /// Boxes, ovals and text boxes can be resized with handles.
    static func isResizable(_ a: PDFAnnotation) -> Bool {
        ["Square", "Circle", "FreeText", "Stamp"].contains(kind(a)) && !isWhiteout(a)
    }

    /// `color` is declared non-optional but can be missing in files from other apps.
    static func color(of a: PDFAnnotation) -> NSColor? {
        a.value(forKey: "color") as? NSColor
    }

    static func displayName(_ a: PDFAnnotation) -> String {
        switch kind(a) {
        case "StrikeOut": (a.contents ?? "").hasPrefix("Replace with: ") ? "Suggested Edit" : "Strikethrough"
        case "Text": "Note"
        case "FreeText": "Text"
        case "Ink": "Drawing"
        case "Square": "Box"
        case "Circle": "Oval"
        case "Line": "Line"
        default: kind(a)
        }
    }

    static func displayColor(_ a: PDFAnnotation) -> NSColor {
        isKind(a, .freeText) ? (a.fontColor ?? Palette.black) : (color(of: a) ?? Palette.black)
    }

    private static func stamp(_ a: PDFAnnotation) {
        a.userName = author
        a.modificationDate = Date()
    }

    // MARK: Builders

    /// One markup annotation per page, with one quad per selected line.
    static func markup(_ type: PDFAnnotationSubtype, selection: PDFSelection, color: NSColor) -> [PageAnnotation] {
        var order: [PDFPage] = []
        var rects: [ObjectIdentifier: [CGRect]] = [:]
        for line in selection.selectionsByLine() {
            for page in line.pages {
                let r = line.bounds(for: page)
                guard r.width > 0.5, r.height > 0.5 else { continue }
                let id = ObjectIdentifier(page)
                if rects[id] == nil { order.append(page) }
                rects[id, default: []].append(r)
            }
        }
        return order.map { page in
            let lines = rects[ObjectIdentifier(page)]!
            let union = lines.dropFirst().reduce(lines[0]) { $0.union($1) }
            let a = PDFAnnotation(bounds: union, forType: type, withProperties: nil)
            a.color = color
            a.quadrilateralPoints = lines.flatMap { r -> [NSValue] in
                let x0 = r.minX - union.minX, x1 = r.maxX - union.minX
                let y0 = r.minY - union.minY, y1 = r.maxY - union.minY
                return [CGPoint(x: x0, y: y1), CGPoint(x: x1, y: y1), CGPoint(x: x0, y: y0), CGPoint(x: x1, y: y0)]
                    .map { NSValue(point: $0) }
            }
            stamp(a)
            return (a, page)
        }
    }

    static func note(at p: CGPoint, color: NSColor) -> PDFAnnotation {
        let s: CGFloat = 20
        let a = PDFAnnotation(bounds: CGRect(x: p.x - s / 2, y: p.y - s / 2, width: s, height: s), forType: .text, withProperties: nil)
        a.iconType = .note
        a.color = color
        stamp(a)
        return a
    }

    static func textBounds(topLeft: CGPoint, text: String, font: NSFont, wrapWidth: CGFloat, fixedWidth: Bool) -> CGRect {
        let inner = max(wrapWidth - 2 * textPadding.width, 10)
        let measured = ((text.isEmpty ? " " : text) as NSString).boundingRect(
            with: CGSize(width: inner, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font])
        let w = fixedWidth ? wrapWidth : ceil(measured.width) + 2 * textPadding.width + 2
        let h = ceil(measured.height) + 2 * textPadding.height
        return CGRect(x: topLeft.x, y: topLeft.y - h, width: w, height: h)
    }

    static func textBox(topLeft: CGPoint, text: String, font: NSFont, color: NSColor, wrapWidth: CGFloat, fixedWidth: Bool) -> PDFAnnotation {
        let bounds = textBounds(topLeft: topLeft, text: text, font: font, wrapWidth: wrapWidth, fixedWidth: fixedWidth)
        let a = PDFAnnotation(bounds: bounds, forType: .freeText, withProperties: nil)
        a.font = font
        a.fontColor = color
        a.color = .clear
        a.alignment = .left
        let border = PDFBorder()
        border.lineWidth = 0
        a.border = border
        a.contents = text
        stamp(a)
        return a
    }

    /// Ink paths are stored relative to the annotation's bounds origin.
    static func ink(points: [CGPoint], color: NSColor, width: CGFloat) -> PDFAnnotation? {
        guard let first = points.first else { return nil }
        let path = NSBezierPath()
        path.move(to: first)
        if points.count == 1 { path.line(to: CGPoint(x: first.x + 0.1, y: first.y)) }
        for p in points.dropFirst() { path.line(to: p) }
        let bounds = path.bounds.insetBy(dx: -width * 2, dy: -width * 2)
        path.transform(using: AffineTransform(translationByX: -bounds.minX, byY: -bounds.minY))
        path.lineWidth = width
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        let a = PDFAnnotation(bounds: bounds, forType: .ink, withProperties: nil)
        let border = PDFBorder()
        border.lineWidth = width
        a.border = border
        a.color = color
        a.add(path)
        stamp(a)
        return a
    }

    /// Covers a line box's glyphs without clipping descenders of the line above.
    static func shape(_ kind: ShapeKind, from a: CGPoint, to b: CGPoint, color: NSColor, fill: NSColor?, width: CGFloat) -> PDFAnnotation? {
        let border = PDFBorder()
        border.lineWidth = width
        let ann: PDFAnnotation
        switch kind {
        case .rectangle, .oval:
            let r = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
            guard r.width > 3, r.height > 3 else { return nil }
            ann = PDFAnnotation(bounds: r, forType: kind == .rectangle ? .square : .circle, withProperties: nil)
            ann.interiorColor = fill
        case .line, .arrow:
            guard hypot(b.x - a.x, b.y - a.y) > 4 else { return nil }
            let pad = width * 4 + 4
            let r = CGRect(x: min(a.x, b.x) - pad, y: min(a.y, b.y) - pad, width: abs(b.x - a.x) + 2 * pad, height: abs(b.y - a.y) + 2 * pad)
            ann = PDFAnnotation(bounds: r, forType: .line, withProperties: nil)
            ann.startPoint = CGPoint(x: a.x - r.minX, y: a.y - r.minY)
            ann.endPoint = CGPoint(x: b.x - r.minX, y: b.y - r.minY)
            ann.endLineStyle = kind == .arrow ? .openArrow : .none
        }
        ann.color = color
        ann.border = border
        stamp(ann)
        return ann
    }

    static func whiteout(covering rect: CGRect, color: NSColor = .white) -> PDFAnnotation {
        let cover = CGRect(x: rect.minX - 1, y: rect.minY, width: rect.width + 2, height: rect.height * 0.88)
        let a = PDFAnnotation(bounds: cover, forType: .square, withProperties: nil)
        a.color = color
        a.interiorColor = color
        let border = PDFBorder()
        border.lineWidth = 0
        a.border = border
        stamp(a)
        return a
    }

    // MARK: Reading existing text

    struct TextRun {
        let page: PDFPage
        let rect: CGRect
        let text: String
        let font: NSFont
        let color: NSColor
        let lineCount: Int
    }

    static func textRun(from selection: PDFSelection) -> TextRun? {
        guard let page = selection.pages.first else { return nil }
        let lines = selection.selectionsByLine().filter { $0.pages.first === page }
        let pairs = lines.map { ($0, $0.bounds(for: page)) }.filter { $0.1.width > 0.5 && $0.1.height > 0.5 }
        guard let first = pairs.first else { return nil }
        let rect = pairs.dropFirst().reduce(first.1) { $0.union($1.1) }
        let text = pairs.compactMap { $0.0.string?.trimmingCharacters(in: .newlines) }.joined(separator: "\n")
        var pdfFont: NSFont?
        var color = Palette.black
        if let attr = first.0.attributedString, attr.length > 0 {
            pdfFont = attr.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
            if let c = attr.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor {
                color = c.usingColorSpace(.sRGB) ?? color
            }
        }
        let lineHeight = first.1.height
        var size = pdfFont?.pointSize ?? 0
        if size < 4 || size > lineHeight * 2 { size = lineHeight / 1.2 }
        return TextRun(page: page, rect: rect, text: text, font: matchFont(pdfFont, size: size), color: color, lineCount: pairs.count)
    }

    /// Picks an installed font that looks like the PDF's (embedded fonts are often subsets).
    static func matchFont(_ font: NSFont?, size: CGFloat) -> NSFont {
        matchFontName(font?.fontName ?? "", size: size)
    }

    static func matchFontName(_ fontName: String, size: CGFloat) -> NSFont {
        var name = fontName
        if let plus = name.firstIndex(of: "+") { name = String(name[name.index(after: plus)...]) }
        if !name.isEmpty, let installed = NSFont(name: name, size: size) { return installed }
        let lower = name.lowercased()
        // Includes TeX names: cmr/cmbx/cmti (Computer Modern), sfrm (cm-super), lmroman (Latin Modern), nimbusrom, termes…
        let mono = ["mono", "courier", "consol", "code", "cmtt", "sftt", "nimbusmon"].contains { lower.contains($0) }
        let sans = ["sans", "cmss", "sfss", "helvet", "arial", "nimbussan", "heros"].contains { lower.contains($0) }
        let serif = !sans && ["times", "serif", "roman", "georgia", "garamond", "cambria", "minion", "palatino", "palladio", "book",
                              "cmr", "cmbx", "cmti", "cmsl", "sfrm", "sfbx", "sfti", "sfsl", "lmroman", "nimbusrom", "termes",
                              "libertine", "stix", "charter", "utopia", "pagella", "schola", "ptmr", "pplr"].contains { lower.contains($0) }
        var result = NSFont(name: mono ? "Courier" : serif ? "Times New Roman" : "Helvetica", size: size) ?? .systemFont(ofSize: size)
        var traits: NSFontTraitMask = []
        if ["bold", "black", "heavy", "semibold", "medi", "cmbx", "sfbx"].contains(where: { lower.contains($0) }) { traits.insert(.boldFontMask) }
        if ["italic", "oblique", "cmti", "sfti", "cmsl", "sfsl"].contains(where: { lower.contains($0) }) { traits.insert(.italicFontMask) }
        if !traits.isEmpty { result = NSFontManager.shared.convert(result, toHaveTrait: traits) }
        return result
    }

    /// The document text under a markup annotation.
    static func quotedText(_ a: PDFAnnotation, on page: PDFPage) -> String {
        lineRects(a)
            .compactMap { page.selection(for: $0.insetBy(dx: 0, dy: $0.height * 0.25))?.string }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
