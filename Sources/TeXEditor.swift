import AppKit

/// LaTeX syntax colors, applied to the lines around each edit.
enum TeXHighlighter {
    static var fontSize: CGFloat = {
        let s = UserDefaults.standard.double(forKey: "TeXFontSize")
        return s > 0 ? s : 13
    }()
    static var font: NSFont { .monospacedSystemFont(ofSize: fontSize, weight: .regular) }
    static var boldFont: NSFont { .monospacedSystemFont(ofSize: fontSize, weight: .bold) }
    static var base: [NSAttributedString.Key: Any] {
        let p = NSMutableParagraphStyle()
        p.lineHeightMultiple = 1.15
        return [.font: font, .foregroundColor: NSColor.textColor, .paragraphStyle: p]
    }

    private static func re(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: [.anchorsMatchLines]) }
    private static let command = re(#"\\(?:[A-Za-z@]+\*?|.)"#)
    private static let math = re(#"(?<!\\)\$(?:\\.|[^$\\\n])+\$"#)
    private static let argument = re(#"\\(?:[A-Za-z]*cite[A-Za-z]*|[cC]?ref|eqref|autoref|label|input|include|includegraphics|bibliography|usepackage|documentclass)\*?(?:\[[^\]\n]*\])*\{([^}\n]*)\}"#)
    private static let environment = re(#"\\(?:begin|end)\{([^}\n]*)\}"#)
    private static let heading = re(#"\\(?:part|chapter|section|subsection|subsubsection|paragraph)\*?(?:\[[^\]\n]*\])?\{([^\n]*)\}"#)
    private static let comment = re(#"(?<!\\)%.*$"#)

    static func highlight(_ ts: NSTextStorage, in range: NSRange, batch: Bool = true) {
        let ns = ts.string as NSString
        guard ns.length > 0 else { return }
        let r = ns.lineRange(for: NSRange(location: min(range.location, ns.length), length: min(range.length, ns.length - min(range.location, ns.length))))
        let s = ts.string
        if batch { ts.beginEditing() }
        ts.setAttributes(base, range: r)
        func color(_ regex: NSRegularExpression, group: Int = 0, _ attrs: [NSAttributedString.Key: Any]) {
            regex.enumerateMatches(in: s, range: r) { m, _, _ in
                guard let m, m.range(at: group).location != NSNotFound else { return }
                ts.addAttributes(attrs, range: m.range(at: group))
            }
        }
        color(command, [.foregroundColor: NSColor.systemBlue])
        color(math, [.foregroundColor: NSColor.systemTeal])
        color(heading, group: 1, [.font: boldFont])
        color(argument, group: 1, [.foregroundColor: NSColor.systemOrange])
        color(environment, group: 1, [.foregroundColor: NSColor.systemPink])
        color(comment, [.foregroundColor: NSColor.secondaryLabelColor])
        if batch { ts.endEditing() }
    }
}

/// The LaTeX source view: keeps indentation on Return and toggles % comments with ⌘/.
final class TeXTextView: NSTextView {
    var onCommentShortcut: (() -> Void)?

    override func insertNewline(_ sender: Any?) {
        let ns = string as NSString
        let line = ns.lineRange(for: NSRange(location: selectedRange().location, length: 0))
        let current = ns.substring(with: line)
        let indent = String(current.prefix { $0 == " " || $0 == "\t" })
        super.insertNewline(sender)
        if !indent.isEmpty { insertText(indent, replacementRange: selectedRange()) }
    }

    @objc func toggleLineComment(_ sender: Any?) {
        let ns = string as NSString
        let lines = ns.lineRange(for: selectedRange())
        let text = ns.substring(with: lines)
        var parts = text.components(separatedBy: "\n")
        let hadTrailingNewline = text.hasSuffix("\n")
        if hadTrailingNewline { parts.removeLast() }
        let allCommented = parts.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .allSatisfy { $0.trimmingCharacters(in: .whitespaces).hasPrefix("%") }
        let changed = parts.map { line -> String in
            if line.trimmingCharacters(in: .whitespaces).isEmpty { return line }
            if allCommented, let r = line.range(of: "%") {
                var l = line
                l.removeSubrange(r)
                if l[r.lowerBound...].hasPrefix(" ") { l.remove(at: r.lowerBound) }
                return l
            }
            return "% " + line
        }.joined(separator: "\n") + (hadTrailingNewline ? "\n" : "")
        guard shouldChangeText(in: lines, replacementString: changed) else { return }
        replaceCharacters(in: lines, with: changed)
        didChangeText()
        setSelectedRange(NSRange(location: lines.location, length: (changed as NSString).length))
    }

    func goTo(line: Int, highlight: Bool = true) {
        let ns = string as NSString
        var loc = 0, n = 1
        while n < line, loc < ns.length {
            loc = NSMaxRange(ns.lineRange(for: NSRange(location: loc, length: 0)))
            n += 1
        }
        let r = ns.lineRange(for: NSRange(location: min(loc, ns.length), length: 0))
        let target = NSRange(location: r.location, length: max(0, r.length - (ns.substring(with: r).hasSuffix("\n") ? 1 : 0)))
        setSelectedRange(NSRange(location: target.location, length: 0))
        scrollRangeToVisible(target)
        centerOn(target)
        if highlight, target.length > 0 { showFindIndicator(for: target) }
    }

    func centerOn(_ range: NSRange) {
        guard let lm = layoutManager, let tc = textContainer, let clip = enclosingScrollView?.contentView else { return }
        let glyphs = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let rect = lm.boundingRect(forGlyphRange: glyphs, in: tc)
        let y = max(0, rect.midY + textContainerInset.height - clip.bounds.height / 2)
        clip.scroll(to: NSPoint(x: 0, y: y))
        enclosingScrollView?.reflectScrolledClipView(clip)
    }
}

/// Line numbers, with colored marks for comments (yellow) and tracked changes (green/red).
final class LineNumberRuler: NSRulerView {
    weak var textView: NSTextView?
    var marks: [Int: NSColor] = [:] { didSet { needsDisplay = true } }
    private var lineStarts: [Int] = [0]
    private var linesValid = false

    init(textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: textView.enclosingScrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = 46
        NotificationCenter.default.addObserver(self, selector: #selector(textChanged), name: NSText.didChangeNotification, object: textView)
    }

    required init(coder: NSCoder) { fatalError() }

    @objc func textChanged() {
        linesValid = false
        needsDisplay = true
    }

    func invalidate() { textChanged() }

    private func computeLines() {
        guard !linesValid, let tv = textView else { return }
        let ns = tv.string as NSString
        var starts = [0]
        var i = 0
        while i < ns.length {
            let r = ns.lineRange(for: NSRange(location: i, length: 0))
            i = NSMaxRange(r)
            if i < ns.length || ns.substring(with: r).hasSuffix("\n") { starts.append(i) }
        }
        lineStarts = starts
        linesValid = true
        let digits = max(3, String(starts.count).count)
        let width = CGFloat(digits) * 8 + 18
        if abs(width - ruleThickness) > 1 { ruleThickness = width }
    }

    func line(for charIndex: Int) -> Int {
        computeLines()
        var lo = 0, hi = lineStarts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if lineStarts[mid] <= charIndex { lo = mid } else { hi = mid - 1 }
        }
        return lo + 1
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let tv = textView, let lm = tv.layoutManager, let tc = tv.textContainer else { return }
        computeLines()
        NSColor.textBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: bounds.maxX - 1, y: bounds.minY, width: 1, height: bounds.height).fill()

        let visible = tv.visibleRect
        let glyphs = lm.glyphRange(forBoundingRect: visible, in: tc)
        let chars = lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: max(9, TeXHighlighter.fontSize - 2), weight: .regular),
                                                    .foregroundColor: NSColor.tertiaryLabelColor]
        let ns = tv.string as NSString
        var lineNo = line(for: chars.location)
        var idx = lineStarts[lineNo - 1]
        while lineNo <= lineStarts.count {
            let lineRect: NSRect
            if idx >= ns.length {
                lineRect = lm.extraLineFragmentRect.isEmpty ? .zero : lm.extraLineFragmentRect
                if lineRect == .zero && ns.length > 0 { break }
            } else {
                lineRect = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: idx), effectiveRange: nil)
            }
            let y = convert(NSPoint(x: 0, y: lineRect.minY + tv.textContainerInset.height), from: tv).y
            if y > bounds.maxY + 20 { break }
            if let c = marks[lineNo] {
                c.setFill()
                NSRect(x: 0, y: y, width: 3, height: lineRect.height).fill()
            }
            let label = "\(lineNo)" as NSString
            let size = label.size(withAttributes: attrs)
            label.draw(at: NSPoint(x: ruleThickness - size.width - 8, y: y + (lineRect.height - size.height) / 2), withAttributes: attrs)
            if idx >= ns.length { break }
            idx = NSMaxRange(ns.lineRange(for: NSRange(location: idx, length: 0)))
            lineNo += 1
            if idx > NSMaxRange(chars) + 1 && idx < ns.length { break }
        }
    }
}
