import Foundation

/// Maps text as it reads in the PDF back to the LaTeX that produced it, so edits made on the
/// PDF can be written into the source. Words are matched; commands, citations and math are kept.
enum TeXSourceMap {
    struct Token {
        let text: String
        let range: NSRange
    }

    enum Failure: Error, CustomStringConvertible {
        case notFound
        case touchesMarkup(String)

        var description: String {
            switch self {
            case .notFound: "Couldn't find this text in the LaTeX source."
            case .touchesMarkup(let s): "This edit would change LaTeX markup (\(s)). Make it in the source editor instead."
            }
        }
    }

    /// Commands whose arguments don't appear as text (citations, labels, file names…), with how many {…} to skip.
    private static let hiddenArgs: [String: Int] = [
        "cite": 1, "citep": 1, "citet": 1, "citealp": 1, "citealt": 1, "citeauthor": 1, "citeyear": 1, "citenum": 1, "nocite": 1,
        "ref": 1, "cref": 1, "Cref": 1, "autoref": 1, "eqref": 1, "pageref": 1, "label": 1, "input": 1, "include": 1,
        "includegraphics": 1, "url": 1, "bibliography": 1, "bibliographystyle": 1, "usepackage": 1, "documentclass": 1,
        "begin": 1, "end": 1, "hspace": 1, "vspace": 1, "setlength": 2, "addtolength": 2, "href": 1, "textcolor": 1,
        "color": 1, "colorbox": 1, "newcommand": 2, "renewcommand": 2, "hypersetup": 1, "todo": 1,
    ]

    private static func isWordChar(_ c: unichar) -> Bool {
        guard let s = Unicode.Scalar(c) else { return false }
        return CharacterSet.alphanumerics.contains(s) || c == 0x27 || c == 0x2019
    }

    private static let punctuation = Set(".,;:!?()[]/-–—\"'“”‘’`".utf16)

    static func normalize(_ s: String) -> String {
        var t = s.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
            .decomposedStringWithCompatibilityMapping.lowercased()
        t = t.replacingOccurrences(of: "’", with: "'")
        switch t {
        case "“", "”", "``", "''", "\"": return "\""
        case "‘", "`": return "'"
        case "--": return "–"
        case "---": return "—"
        default: return t
        }
    }

    /// Words and punctuation as they would read in the PDF, with their ranges in the LaTeX source.
    static func sourceTokens(_ source: String) -> [Token] {
        let s = source as NSString
        let n = s.length
        var out: [Token] = []
        var i = 0
        func skipSpaces() { while i < n, let u = Unicode.Scalar(s.character(at: i)), CharacterSet.whitespacesAndNewlines.contains(u) { i += 1 } }
        func skipGroup(open: unichar, close: unichar) {
            guard i < n, s.character(at: i) == open else { return }
            var depth = 0
            while i < n {
                let c = s.character(at: i)
                if c == 0x5C { i += 2; continue }
                if c == open { depth += 1 } else if c == close { depth -= 1; if depth == 0 { i += 1; return } }
                i += 1
            }
        }
        while i < n {
            let c = s.character(at: i)
            if c == 0x25 {  // % comment
                while i < n, s.character(at: i) != 0x0A { i += 1 }
            } else if c == 0x5C {  // backslash
                let start = i
                i += 1
                guard i < n else { break }
                if let u = Unicode.Scalar(s.character(at: i)), CharacterSet.letters.contains(u) {
                    while i < n, let u = Unicode.Scalar(s.character(at: i)), CharacterSet.letters.contains(u) { i += 1 }
                    let name = s.substring(with: NSRange(location: start + 1, length: i - start - 1))
                    if i < n, s.character(at: i) == 0x2A { i += 1 }
                    if let count = hiddenArgs[name] {
                        for _ in 0..<count {
                            skipSpaces()
                            while i < n, s.character(at: i) == 0x5B { skipGroup(open: 0x5B, close: 0x5D); skipSpaces() }
                            skipGroup(open: 0x7B, close: 0x7D)
                        }
                    }
                } else {
                    // \% \& \_ \# \$ print a symbol; other control symbols (\, \\ …) print space or nothing.
                    let ch = s.character(at: i)
                    if "%&_#$".utf16.contains(ch) {
                        out.append(Token(text: String(utf16CodeUnits: [ch], count: 1), range: NSRange(location: start, length: 2)))
                    }
                    i += 1
                }
            } else if c == 0x24 {  // $ math $
                let double = i + 1 < n && s.character(at: i + 1) == 0x24
                i += double ? 2 : 1
                while i < n {
                    let d = s.character(at: i)
                    if d == 0x5C { i += 2; continue }
                    if d == 0x24 { i += double ? 2 : 1; break }
                    i += 1
                }
            } else if isWordChar(c) {
                let start = i
                while i < n, isWordChar(s.character(at: i)) { i += 1 }
                let r = NSRange(location: start, length: i - start)
                out.append(Token(text: normalize(s.substring(with: r)), range: r))
            } else if punctuation.contains(c) {
                let start = i
                // TeX ligatures: -- – , --- — , `` “ , '' ”
                if c == 0x2D || c == 0x60 || c == 0x27 {
                    while i < n, s.character(at: i) == c, i - start < 3 { i += 1 }
                } else {
                    i += 1
                }
                let r = NSRange(location: start, length: i - start)
                out.append(Token(text: normalize(s.substring(with: r)), range: r))
            } else {
                i += 1
            }
        }
        return out
    }

    /// Words and punctuation of plain text (from the PDF, or typed by the user), with ranges.
    static func plainTokens(_ text: String) -> [Token] {
        let s = text as NSString
        let n = s.length
        var out: [Token] = []
        var i = 0
        while i < n {
            let c = s.character(at: i)
            if isWordChar(c) {
                let start = i
                while i < n, isWordChar(s.character(at: i)) { i += 1 }
                let r = NSRange(location: start, length: i - start)
                out.append(Token(text: normalize(s.substring(with: r)), range: r))
            } else if punctuation.contains(c) || "%&_#$".utf16.contains(c) {
                out.append(Token(text: normalize(s.substring(with: NSRange(location: i, length: 1))), range: NSRange(location: i, length: 1)))
                i += 1
            } else {
                i += 1
            }
        }
        return out
    }

    /// PDF selections break lines and hyphenate words at line ends; undo that.
    static func cleanPDFText(_ s: String) -> String {
        s.replacingOccurrences(of: #"(\p{L})-\s*\n\s*(\p{Ll})"#, with: "$1$2", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// Local alignment of PDF tokens inside source tokens. Returns, for each PDF token, the source token it matches.
    static func align(_ pdf: [Token], _ src: [Token]) -> [Int?]? {
        let n = pdf.count, m = src.count
        guard n > 0, m > 0, n * m < 6_000_000 else { return nil }
        let match = 3, mismatch = -2, gap = -1
        var score = [Int](repeating: 0, count: (n + 1) * (m + 1))
        var best = (value: 0, i: 0, j: 0)
        for i in 1...n {
            for j in 1...m {
                let diag = score[(i - 1) * (m + 1) + j - 1] + (pdf[i - 1].text == src[j - 1].text ? match : mismatch)
                let up = score[(i - 1) * (m + 1) + j] + gap
                let left = score[i * (m + 1) + j - 1] + gap
                let v = max(0, diag, up, left)
                score[i * (m + 1) + j] = v
                if v > best.value { best = (v, i, j) }
            }
        }
        var map = [Int?](repeating: nil, count: n)
        var i = best.i, j = best.j
        var matched = 0
        while i > 0, j > 0, score[i * (m + 1) + j] > 0 {
            let v = score[i * (m + 1) + j]
            let same = pdf[i - 1].text == src[j - 1].text
            if v == score[(i - 1) * (m + 1) + j - 1] + (same ? match : mismatch) {
                if same { map[i - 1] = j - 1; matched += 1 }
                i -= 1
                j -= 1
            } else if v == score[(i - 1) * (m + 1) + j] + gap {
                i -= 1
            } else {
                j -= 1
            }
        }
        let words = pdf.filter { $0.text.first?.isLetter == true }.count
        return matched >= min(3, max(words, 1)) && Double(matched) >= Double(max(words, 1)) * 0.5 ? map : nil
    }

    /// Source range covering the PDF selection (first to last matched token).
    static func sourceRange(of pdfText: String, in source: String) -> NSRange? {
        let p = plainTokens(cleanPDFText(pdfText)), s = sourceTokens(source)
        guard let map = align(p, s) else { return nil }
        let hits = map.compactMap { $0 }
        guard let lo = hits.min(), let hi = hits.max() else { return nil }
        return NSRange(location: s[lo].range.location, length: NSMaxRange(s[hi].range) - s[lo].range.location)
    }

    static func latexEscape(_ s: String) -> String {
        var out = ""
        for ch in s {
            switch ch {
            case "\\": out += "\\textbackslash{}"
            case "%", "&", "#", "_", "$", "{", "}": out += "\\\(ch)"
            case "~": out += "\\textasciitilde{}"
            case "^": out += "\\textasciicircum{}"
            default: out.append(ch)
            }
        }
        return out
    }

    /// Edits for changing `selection` (part of `context`, the full PDF lines around it) into `replacement`.
    /// Matching the whole lines pins down which occurrence in the source is meant.
    static func edits(context: String, selection: String, replacement: String, source: String) -> Result<[(range: NSRange, text: String)], Failure> {
        let ctx = cleanPDFText(context), sel = cleanPDFText(selection)
        guard !sel.isEmpty, let r = ctx.range(of: sel) else {
            return edits(pdfText: selection, newText: replacement, source: source)
        }
        var newContext = ctx
        newContext.replaceSubrange(r, with: cleanPDFText(replacement))
        return edits(pdfText: ctx, newText: newContext, source: source)
    }

    /// Source range for `selection` located via its surrounding PDF lines.
    static func sourceRange(context: String, selection: String, in source: String) -> NSRange? {
        let ctx = cleanPDFText(context), sel = cleanPDFText(selection)
        let p = plainTokens(ctx), s = sourceTokens(source)
        guard let r = ctx.range(of: sel), let map = align(p, s) else { return sourceRange(of: selection, in: source) }
        let selRange = NSRange(r, in: ctx)
        let hits = p.indices.filter { NSIntersectionRange(p[$0].range, selRange).length > 0 }.compactMap { map[$0] }
        guard let lo = hits.min(), let hi = hits.max() else { return nil }
        return NSRange(location: s[lo].range.location, length: NSMaxRange(s[hi].range) - s[lo].range.location)
    }

    /// Source edits that turn the PDF text `oldText` into `newText`, touching only the words that changed.
    static func edits(pdfText oldText: String, newText: String, source: String) -> Result<[(range: NSRange, text: String)], Failure> {
        let old = plainTokens(cleanPDFText(oldText))
        let newClean = cleanPDFText(newText)
        let new = plainTokens(newClean)
        let src = sourceTokens(source)
        guard let map = align(old, src) else { return .failure(.notFound) }
        let ns = source as NSString, newNS = newClean as NSString

        // Word-level LCS between the old and new PDF text.
        let a = old.map(\.text), b = new.map(\.text)
        var lcs = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        if !a.isEmpty && !b.isEmpty {
            for i in stride(from: a.count - 1, through: 0, by: -1) {
                for j in stride(from: b.count - 1, through: 0, by: -1) {
                    lcs[i][j] = a[i] == b[j] ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
                }
            }
        }
        var hunks: [(a: Range<Int>, b: Range<Int>)] = []
        var i = 0, j = 0
        var start: (Int, Int)?
        while i < a.count || j < b.count {
            if i < a.count, j < b.count, a[i] == b[j] {
                if let s = start { hunks.append((s.0..<i, s.1..<j)); start = nil }
                i += 1
                j += 1
            } else {
                if start == nil { start = (i, j) }
                if j < b.count, i == a.count || lcs[i][j + 1] >= lcs[i + 1][j] { j += 1 } else { i += 1 }
            }
        }
        if let s = start { hunks.append((s.0..<a.count, s.1..<b.count)) }

        var result: [(range: NSRange, text: String)] = []
        for h in hunks {
            let replacement = h.b.isEmpty ? "" : latexEscape(newNS.substring(with: NSRange(location: new[h.b.lowerBound].range.location,
                                                                                           length: NSMaxRange(new[h.b.upperBound - 1].range) - new[h.b.lowerBound].range.location)))
            let mapped = h.a.compactMap { map[$0] }
            if !h.a.isEmpty && mapped.count < h.a.count {
                // Part of what changed isn't in the source as text (a citation, a macro's output…).
                let missing = h.a.filter { map[$0] == nil }.map { old[$0].text }.joined(separator: " ")
                return .failure(.touchesMarkup("“\(missing)” comes from a command"))
            }
            if let lo = mapped.min(), let hi = mapped.max() {
                var range = NSRange(location: src[lo].range.location, length: NSMaxRange(src[hi].range) - src[lo].range.location)
                let covered = ns.substring(with: range)
                if covered.contains("\\") || covered.contains("$") {
                    if !(lo == hi && covered.hasPrefix("\\")) {
                        return .failure(.touchesMarkup(String(covered.prefix(60))))
                    }
                }
                if replacement.isEmpty {
                    // Deleting words: take one neighbouring space with them.
                    if NSMaxRange(range) < ns.length, ns.character(at: NSMaxRange(range)) == 0x20 {
                        range.length += 1
                    } else if range.location > 0, ns.character(at: range.location - 1) == 0x20 {
                        range.location -= 1
                        range.length += 1
                    }
                }
                result.append((range, replacement))
            } else {
                // Pure insertion: after the previous matched token, or before the next one.
                let prev = (0..<h.a.lowerBound).reversed().compactMap { map[$0] }.first
                let next = (h.a.upperBound..<old.count).compactMap { map[$0] }.first
                guard prev != nil || next != nil else { return .failure(.notFound) }
                let startsWithWord = replacement.first?.isLetter == true || replacement.first?.isNumber == true
                if let prev {
                    result.append((NSRange(location: NSMaxRange(src[prev].range), length: 0), (startsWithWord ? " " : "") + replacement))
                } else if let next {
                    result.append((NSRange(location: src[next].range.location, length: 0), replacement + " "))
                }
            }
        }
        return .success(result.sorted { $0.range.location > $1.range.location })
    }
}
