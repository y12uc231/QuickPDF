import AppKit
import CryptoKit
import PDFKit

struct Reference {
    let number: Int
    let label: String
    let text: String
    let lines: [(page: Int, rect: CGRect)]
    let title: String
    let authors: String
    let year: Int?
    let doi: String?
    let arxiv: String?
    let url: URL?
    let key: String

    var displayLabel: String { label.isEmpty ? "\(number)." : label }

    var linkURL: URL? {
        if let doi { return URL(string: "https://doi.org/\(doi)") }
        if let arxiv { return URL(string: "https://arxiv.org/abs/\(arxiv)") }
        return url
    }

    func selection(in doc: PDFDocument) -> PDFSelection? {
        var result: PDFSelection?
        for line in lines {
            guard let page = doc.page(at: line.page), let s = page.selection(for: line.rect.insetBy(dx: 0, dy: line.rect.height * 0.2)) else { continue }
            if let r = result { r.add(s) } else { result = s }
        }
        return result
    }
}

enum VerifyStatus: String, Codable {
    case unchecked, verified, suspicious
}

struct CheckResult: Codable {
    enum Verdict: String, Codable { case match, partial, noMatch, failed }
    var verdict: Verdict
    var detail: String
    var matchedTitle: String?
    var matchedYear: Int?
    var matchedURL: String?
}

struct CitationRecord: Codable {
    var status: VerifyStatus = .unchecked
    var check: CheckResult?
    /// When a reference first appeared after the list was already known (a newly added citation).
    var firstSeen: Date?
}

/// Per-document marks and lookup results, kept in Application Support so they survive relaunches.
enum CitationStore {
    private static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("QuickPDF/citations", isDirectory: true)
    }

    private static func file(for doc: URL) -> URL {
        let digest = SHA256.hash(data: Data(doc.standardizedFileURL.path.utf8))
        return folder.appendingPathComponent(digest.prefix(12).map { String(format: "%02x", $0) }.joined() + ".json")
    }

    static func load(for doc: URL?) -> [String: CitationRecord] {
        guard let doc, let data = try? Data(contentsOf: file(for: doc)) else { return [:] }
        return (try? JSONDecoder().decode([String: CitationRecord].self, from: data)) ?? [:]
    }

    static func clear(for doc: URL?) {
        guard let doc else { return }
        try? FileManager.default.removeItem(at: file(for: doc))
    }

    static func save(_ records: [String: CitationRecord], for doc: URL?) {
        guard let doc else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(records).write(to: file(for: doc), options: .atomic)
    }
}

/// Finds the reference list in a PDF and splits it into entries.
enum ReferenceExtractor {
    struct Line {
        let page: Int
        var text: String
        var rect: CGRect
        var column = 0
    }

    static func extract(from doc: PDFDocument) -> [Reference] {
        guard let start = findStart(doc) else { return [] }
        let lines = collect(doc, start: start)
        return segment(lines).enumerated().compactMap { i, entry in
            makeReference(number: i + 1, lines: entry, doc: doc)
        }
    }

    // MARK: Lines

    static func lines(of page: PDFPage, index: Int) -> [Line] {
        let box = page.bounds(for: .cropBox)
        guard let sel = page.selection(for: box) else { return [] }
        var out: [Line] = []
        for l in sel.selectionsByLine() {
            guard let s = l.string?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { continue }
            out.append(Line(page: index, text: s, rect: l.bounds(for: page)))
        }
        let rightHalf = out.filter { $0.rect.minX >= box.midX - 10 }.count
        let narrow = out.filter { $0.rect.width < box.width * 0.55 }.count
        if rightHalf >= 3, narrow > out.count / 2 {
            for i in out.indices where out[i].rect.minX >= box.midX - 10 { out[i].column = 1 }
        }
        out.sort { ($0.column, -$0.rect.midY, $0.rect.minX) < ($1.column, -$1.rect.midY, $1.rect.minX) }

        // Merge pieces PDFKit reports separately on the same baseline (e.g. "[12]" and its text).
        var merged: [Line] = []
        for l in out {
            if var last = merged.last, last.column == l.column,
               abs(last.rect.midY - l.rect.midY) < min(last.rect.height, l.rect.height) * 0.5 {
                last.text += " " + l.text
                last.rect = last.rect.union(l.rect)
                merged[merged.count - 1] = last
            } else {
                merged.append(l)
            }
        }
        return merged.filter { l in
            let y = (l.rect.midY - box.minY) / box.height
            let pageNumber = l.text.range(of: #"^(\d{1,4}|[ivxlc]{1,6}|page \d+.*)$"#, options: [.regularExpression, .caseInsensitive]) != nil
            return !pageNumber && !((y < 0.07 || y > 0.94) && l.text.count < 90)
        }
    }

    private static let headingWords: Set<String> = ["references", "bibliography", "referencesandnotes", "workscited", "literaturecited", "citedliterature"]

    static func isReferencesHeading(_ s: String) -> Bool {
        guard s.count <= 40 else { return false }
        let stripped = s.replacingOccurrences(of: #"^((\d+|[IVXLC]+)(\.|\s))\s*"#, with: "", options: .regularExpression)
        return headingWords.contains(stripped.lowercased().filter(\.isLetter))
    }

    /// The last "References" heading in the document (page, line index, that page's lines).
    static func findStart(_ doc: PDFDocument) -> (page: Int, line: Int, lines: [Line])? {
        for p in stride(from: doc.pageCount - 1, through: 0, by: -1) {
            guard let page = doc.page(at: p), let s = page.string?.lowercased(),
                  s.contains("eferences") || s.contains("ibliography") || s.contains("cited") else { continue }
            let ls = lines(of: page, index: p)
            if let i = ls.lastIndex(where: { isReferencesHeading($0.text) }) { return (p, i, ls) }
        }
        return nil
    }

    private static func isAppendixHeading(_ s: String) -> Bool {
        s.count < 60 && s.range(of: #"^(appendix|appendices|supplementary|supplemental|neurips paper checklist|checklist)\b"#,
                                options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func isSectionHeading(_ l: Line, bodyHeight: CGFloat) -> Bool {
        guard l.text.count < 70, l.text.filter(\.isLetter).count >= 3, l.rect.height > bodyHeight * 1.15, let first = l.text.first,
              first.isUppercase || first.isNumber, !l.text.hasSuffix("."), !l.text.hasSuffix(",") else { return false }
        return l.text.split(separator: " ").count <= 9
    }

    static func collect(_ doc: PDFDocument, start: (page: Int, line: Int, lines: [Line])) -> [Line] {
        var out: [Line] = []
        var bodyHeight: CGFloat?
        for p in start.page..<doc.pageCount {
            let pageLines = p == start.page ? Array(start.lines.dropFirst(start.line + 1)) : lines(of: doc.page(at: p)!, index: p)
            for l in pageLines {
                if isAppendixHeading(l.text) { return out }
                if let h = bodyHeight, isSectionHeading(l, bodyHeight: h) { return out }
                out.append(l)
                if out.count == 8 { bodyHeight = median(out.map(\.rect.height)) }
            }
        }
        return out
    }

    // MARK: Splitting into entries

    private static let bracketLabel = #"^\[(\d{1,3}|[A-Z][A-Za-z+\-]{0,12}\d{2}[a-z]?)\]"#

    static func segment(_ lines: [Line]) -> [[Line]] {
        guard !lines.isEmpty else { return [] }

        // [12] or [Vas17] labels
        var expected: Int?
        var starts: [Int] = []
        for (i, l) in lines.enumerated() {
            guard let m = l.text.range(of: bracketLabel, options: .regularExpression) else { continue }
            let inner = l.text[m].dropFirst().dropLast()
            if let n = Int(inner) {
                if expected == nil || (n >= expected! && n <= expected! + 3) { starts.append(i); expected = n + 1 }
            } else {
                starts.append(i)
            }
        }
        if starts.count >= 3 { return split(lines, at: starts) }

        // "12." numbering, accepted only in sequence
        starts = []
        var next = 1
        for (i, l) in lines.enumerated() where leadingNumber(l.text) == next {
            starts.append(i)
            next += 1
        }
        if starts.count >= 3 { return split(lines, at: starts) }

        return split(lines, at: layoutStarts(lines))
    }

    private static func leadingNumber(_ s: String) -> Int? {
        guard let m = s.range(of: #"^\d{1,3}(?=\.?\s+\S)"#, options: .regularExpression) else { return nil }
        return Int(s[m])
    }

    /// Author-year lists: entries start at a hanging indent, or after extra vertical space.
    private static func layoutStarts(_ lines: [Line]) -> [Int] {
        var left: [Int: CGFloat] = [:]
        for l in lines { left[l.column] = min(left[l.column] ?? .greatestFiniteMagnitude, l.rect.minX) }
        let indents = lines.map { $0.rect.minX - left[$0.column]! }
        let flush = indents.filter { $0 <= 2.5 }.count
        let hanging = indents.filter { $0 > 4 && $0 < 40 }.count
        if lines.count >= 4, flush >= 3, hanging >= lines.count / 5 {
            return lines.indices.filter { indents[$0] <= 2.5 }
        }

        var pitches: [CGFloat] = []
        for i in lines.indices.dropFirst() where sameBlock(lines[i - 1], lines[i]) {
            let pitch = lines[i - 1].rect.minY - lines[i].rect.minY
            if pitch > 0 { pitches.append(pitch) }
        }
        let typical = median(pitches)
        let right = lines.map(\.rect.maxX).max() ?? 0
        var starts = [0]
        for i in lines.indices.dropFirst() {
            let prev = lines[i - 1], cur = lines[i]
            if sameBlock(prev, cur) {
                if prev.rect.minY - cur.rect.minY > typical * 1.3 { starts.append(i) }
            } else if prev.text.hasSuffix("."), prev.rect.maxX < (prev.column == cur.column ? right : prev.rect.maxX + 1) - 20 {
                starts.append(i)
            }
        }
        return starts
    }

    private static func sameBlock(_ a: Line, _ b: Line) -> Bool { a.page == b.page && a.column == b.column }

    private static func split(_ lines: [Line], at starts: [Int]) -> [[Line]] {
        let s = starts.sorted()
        return s.enumerated().map { k, i in Array(lines[i..<(k + 1 < s.count ? s[k + 1] : lines.count)]) }
    }

    private static func median(_ xs: [CGFloat]) -> CGFloat {
        guard !xs.isEmpty else { return 0 }
        return xs.sorted()[xs.count / 2]
    }

    // MARK: Fields

    static func makeReference(number: Int, lines: [Line], doc: PDFDocument) -> Reference? {
        var text = fixAccents(join(lines.map(\.text)))
        var label = ""
        if let m = text.range(of: bracketLabel, options: .regularExpression) {
            label = String(text[m])
            text = String(text[m.upperBound...])
        } else if let m = text.range(of: #"^\d{1,3}\.?(?=\s)"#, options: .regularExpression), lines.count > 0 {
            label = text[m].hasSuffix(".") ? String(text[m]) : String(text[m]) + "."
            text = String(text[m.upperBound...])
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 15 else { return nil }

        var links: [URL] = []
        for line in lines {
            guard let page = doc.page(at: line.page) else { continue }
            for a in page.annotations where Annot.kind(a) == "Link" && a.bounds.intersects(line.rect) {
                if let u = a.url ?? (a.action as? PDFActionURL)?.url, let scheme = u.scheme, scheme.hasPrefix("http"), !links.contains(u) {
                    links.append(u)
                }
            }
        }
        let linkText = links.map(\.absoluteString).joined(separator: " ")
        let doi = findDOI(text) ?? findDOI(linkText)
        let arxiv = findArxiv(text) ?? findArxiv(linkText)
        let segments = sentenceSegments(text)
        let normalized = text.lowercased().filter { $0.isLetter || $0.isNumber }
        let key = SHA256.hash(data: Data(normalized.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
        return Reference(number: number, label: label, text: text, lines: lines.map { ($0.page, $0.rect) },
                         title: guessTitle(text, segments: segments), authors: guessAuthors(segments.first ?? text),
                         year: findYear(text), doi: doi, arxiv: arxiv, url: links.first ?? findURL(text), key: key)
    }

    /// Joins wrapped lines: undoes hyphenation and keeps URLs that wrap intact.
    static func join(_ parts: [String]) -> String {
        var out = ""
        for p in parts {
            guard !out.isEmpty else { out = p; continue }
            let lastToken = out.split(separator: " ").last.map(String.init) ?? ""
            let isURL = lastToken.contains("://") || lastToken.hasPrefix("doi") || lastToken.hasPrefix("10.")
            if isURL, let last = out.last, "/-_.=?&#%~:".contains(last) {
                out += p
            } else if out.hasSuffix("-"), let next = p.first, next.isLowercase, !lastToken.dropLast().contains("-") {
                out.removeLast()
                out += p
            } else {
                out += " " + p
            }
        }
        return out
    }

    /// LaTeX accents often extract as a spacing mark plus letter ("Daum´ e"); recombine them.
    static func fixAccents(_ s: String) -> String {
        let marks: [Character: String] = ["´": "\u{301}", "`": "\u{300}", "¨": "\u{308}", "ˆ": "\u{302}", "˜": "\u{303}", "¸": "\u{327}", "ˇ": "\u{30C}"]
        guard s.contains(where: { marks[$0] != nil }) else { return s }
        var out = ""
        var pending: String?
        for ch in s {
            if let m = marks[ch] { pending = m; continue }
            if let m = pending {
                if ch == " " { continue }
                out.append(ch)
                if ch.isLetter { out += m }
                pending = nil
            } else {
                out.append(ch)
            }
        }
        return out.precomposedStringWithCanonicalMapping
    }

    private static func firstMatch(_ pattern: String, in s: String, group: Int = 0) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
              let r = Range(m.range(at: group), in: s) else { return nil }
        return String(s[r])
    }

    static func findDOI(_ s: String) -> String? {
        guard var doi = firstMatch(#"10\.\d{4,9}/[^\s"<>]+"#, in: s) else { return nil }
        while let last = doi.last, ".,;)]}".contains(last) { doi.removeLast() }
        return doi
    }

    static func findArxiv(_ s: String) -> String? {
        firstMatch(#"arxiv(?:\.org/(?:abs|pdf))?[:/\s]*(?:preprint\s*)?(?:arxiv:)?\s*(\d{4}\.\d{4,5})"#, in: s, group: 1)
            ?? firstMatch(#"\babs/(\d{4}\.\d{4,5})"#, in: s, group: 1)
            ?? firstMatch(#"arxiv[:\s]*((?:[a-z\-]+)(?:\.[A-Z]{2})?/\d{7})"#, in: s, group: 1)
    }

    static func findURL(_ s: String) -> URL? {
        guard var u = firstMatch(#"https?://[^\s<>"]+"#, in: s) else { return nil }
        while let last = u.last, ".,;)]}".contains(last) { u.removeLast() }
        return URL(string: u)
    }

    static func findYear(_ s: String) -> Int? {
        firstMatch(#"(?<![\d.])(19[5-9]\d|20[0-4]\d)(?![\d])(?!\.\d)"#, in: s).flatMap { Int($0) }
    }

    /// Splits at sentence ends, but not after author initials ("J. Smith") unless a title follows.
    static func sentenceSegments(_ text: String) -> [String] {
        let ns = text as NSString
        let re = try! NSRegularExpression(pattern: #"[.?!]\s+"#)
        let skip: Set<String> = ["vs", "eds", "ed", "pp", "vol", "no", "jr", "st", "proc", "conf", "int", "intl",
                                 "assoc", "comput", "ling", "trans", "dept", "univ", "inc", "e.g", "i.e", "fig", "sec"]
        var segs: [String] = []
        var start = 0
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let piece = ns.substring(with: NSRange(location: start, length: m.range.location + 1 - start))
            let lastWord = piece.dropLast().split(whereSeparator: { " -,(".contains($0) }).last.map(String.init) ?? ""
            let after = ns.substring(from: m.range.location + m.range.length)
            if skip.contains(lastWord.lowercased()) { continue }
            if isInitial(lastWord), !looksLikeTitleStart(after) { continue }
            segs.append(piece.trimmingCharacters(in: .whitespaces))
            start = m.range.location + m.range.length
        }
        if start < ns.length { segs.append(ns.substring(from: start).trimmingCharacters(in: .whitespaces)) }
        return segs.map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }.filter { !$0.isEmpty }
    }

    /// "J", "d" (as in "H. P. d. O."), "R.S".
    private static func isInitial(_ w: String) -> Bool {
        let letters = w.filter(\.isLetter)
        return letters.count == 1 || (w.contains(".") && letters.count <= 3 && letters.allSatisfy(\.isUppercase))
    }

    private static func looksLikeTitleStart(_ s: String) -> Bool {
        let words = s.split(separator: " ").prefix(2).map(String.init)
        guard words.count == 2, let w1 = words.first else { return false }
        if w1.hasSuffix(",") || w1.hasSuffix(".") || w1.hasPrefix("(") { return false }
        if w1.count >= 2, w1 == w1.uppercased(), w1.contains(where: \.isLetter) { return true }
        let w2 = words[1]
        if w2.hasSuffix(",") { return false }
        if ["and", "&", "van", "von", "de", "der", "la", "le", "da", "di", "del"].contains(w2.lowercased()) { return false }
        return w2.first?.isLowercase == true || w1.hasSuffix(":")
    }

    static func guessTitle(_ text: String, segments: [String]) -> String {
        if let q = firstMatch(#"[“"]([^”"]{8,})[”"]"#, in: text, group: 1) {
            return q.trimmingCharacters(in: CharacterSet(charactersIn: " ,."))
        }
        guard segments.count > 1 else { return String(text.prefix(160)) }
        var i = 1
        if segments[i].range(of: #"^\(?(19|20)\d{2}[a-z]?\)?$"#, options: .regularExpression) != nil, segments.count > 2 { i = 2 }
        return segments[i]
            .replacingOccurrences(of: #"^In:?\s+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #",?\s*((January|February|March|April|May|June|July|August|September|October|November|December)\s+)?(19|20)\d{2}[a-z]?$"#,
                                  with: "", options: .regularExpression)
    }

    static func guessAuthors(_ authorSegment: String) -> String {
        let cleaned = authorSegment.replacingOccurrences(of: #"\s*\(?(19|20)\d{2}[a-z]?\)?\s*$"#, with: "", options: .regularExpression)
        let firstAuthor = cleaned.components(separatedBy: " and ")[0]
        let chunks = firstAuthor.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let first = chunks.first else { return "" }
        var surname = first.split(separator: " ").last.map(String.init) ?? first
        if first.split(separator: " ").count == 1 { surname = first }
        if surname.hasPrefix("and ") { surname = String(surname.dropFirst(4)) }
        let many = cleaned.components(separatedBy: ",").count > 2 || cleaned.contains(" and ") || cleaned.contains("&") || cleaned.contains("et al")
        return String(surname.prefix(30)) + (many ? " et al." : "")
    }
}
