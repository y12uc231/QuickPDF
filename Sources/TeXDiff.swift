import Foundation

/// Word-level diff between two texts (Myers' O(ND) algorithm), used for tracked changes and history views.
enum TeXDiff {
    /// One difference. Ranges are UTF-16 offsets (NSString) into the old and new text.
    struct Change: Equatable {
        let oldRange: NSRange
        let newRange: NSRange
        let oldText: String
        let newText: String

        var isInsertion: Bool { oldRange.length == 0 }
        var isDeletion: Bool { newRange.length == 0 }
    }

    private struct Token {
        let id: Int
        let range: NSRange
    }

    /// Words, LaTeX commands, whitespace runs and single punctuation marks.
    private static let tokenPattern = try! NSRegularExpression(pattern: #"\\[A-Za-z@]+|[\p{L}\p{N}_]+|\s+|."#, options: [.dotMatchesLineSeparators])

    private static func tokens(_ s: String, ids: inout [String: Int], lines: Bool) -> [Token] {
        let ns = s as NSString
        var out: [Token] = []
        func add(_ r: NSRange) {
            let piece = ns.substring(with: r)
            let id = ids[piece] ?? { let n = ids.count; ids[piece] = n; return n }()
            out.append(Token(id: id, range: r))
        }
        if lines {
            var i = 0
            while i < ns.length {
                let r = ns.lineRange(for: NSRange(location: i, length: 0))
                add(r)
                i = NSMaxRange(r)
            }
        } else {
            for m in tokenPattern.matches(in: s, range: NSRange(location: 0, length: ns.length)) { add(m.range) }
        }
        return out
    }

    /// Changes from `old` to `new`. Falls back to whole lines when the texts differ too much for a word diff.
    static func changes(from old: String, to new: String) -> [Change] {
        if old == new { return [] }
        var ids: [String: Int] = [:]
        let a = tokens(old, ids: &ids, lines: false), b = tokens(new, ids: &ids, lines: false)
        if let script = myers(a.map(\.id), b.map(\.id), maxD: 3000) {
            return group(script, a, b, old, new)
        }
        var lineIDs: [String: Int] = [:]
        let la = tokens(old, ids: &lineIDs, lines: true), lb = tokens(new, ids: &lineIDs, lines: true)
        let script = myers(la.map(\.id), lb.map(\.id), maxD: .max) ?? []
        return group(script, la, lb, old, new)
    }

    private enum Op { case equal, insert, delete }

    /// Edit script as (op, index in a, index in b), in order.
    private static func myers(_ a: [Int], _ b: [Int], maxD: Int) -> [(Op, Int, Int)]? {
        // Trim the common prefix and suffix; edits are usually local.
        var start = 0
        while start < a.count, start < b.count, a[start] == b[start] { start += 1 }
        var endA = a.count, endB = b.count
        while endA > start, endB > start, a[endA - 1] == b[endB - 1] { endA -= 1; endB -= 1 }
        let n = endA - start, m = endB - start
        var middle: [(Op, Int, Int)] = []

        if n == 0 || m == 0 {
            for i in 0..<n { middle.append((.delete, start + i, start)) }
            for j in 0..<m { middle.append((.insert, start, start + j)) }
        } else {
            let maxSteps = min(n + m, maxD)
            let offset = n + m + 1
            var v = [Int](repeating: 0, count: 2 * (n + m) + 3)
            var trace: [[Int]] = []
            var found = false
            outer: for d in 0...maxSteps {
                trace.append(Array(v[(offset - d)...(offset + d)]))
                for k in stride(from: -d, through: d, by: 2) {
                    var x = (k == -d || (k != d && v[offset + k - 1] < v[offset + k + 1])) ? v[offset + k + 1] : v[offset + k - 1] + 1
                    var y = x - k
                    while x < n, y < m, a[start + x] == b[start + y] { x += 1; y += 1 }
                    v[offset + k] = x
                    if x >= n, y >= m { found = true; break outer }
                }
            }
            guard found else { return nil }
            var x = n, y = m
            for d in stride(from: trace.count - 1, through: 0, by: -1) {
                let snap = trace[d]
                func val(_ k: Int) -> Int { snap[k + d] }
                let k = x - y
                let prevK = (k == -d || (k != d && val(k - 1) < val(k + 1))) ? k + 1 : k - 1
                let prevX = d == 0 ? 0 : val(prevK)
                let prevY = prevX - prevK
                while x > prevX, y > prevY {
                    middle.append((.equal, start + x - 1, start + y - 1))
                    x -= 1
                    y -= 1
                }
                if d > 0 {
                    if x == prevX { middle.append((.insert, start + x, start + y - 1)) } else { middle.append((.delete, start + x - 1, start + y)) }
                    x = prevX
                    y = prevY
                }
            }
            middle.reverse()
        }
        var script: [(Op, Int, Int)] = (0..<start).map { (.equal, $0, $0) }
        script += middle
        script += (0..<(a.count - endA)).map { (.equal, endA + $0, endB + $0) }
        return script
    }

    /// Turns the edit script into changes, merging edits separated only by a single whitespace token.
    private static func group(_ script: [(Op, Int, Int)], _ a: [Token], _ b: [Token], _ old: String, _ new: String) -> [Change] {
        struct Hunk { var aLo: Int; var aHi: Int; var bLo: Int; var bHi: Int }
        let oldText = old as NSString
        var hunks: [Hunk] = []
        var current: Hunk?
        var gap: [(Int, Int)] = []
        var ai = 0, bj = 0
        for (op, i, j) in script {
            switch op {
            case .equal:
                if current != nil { gap.append((i, j)) }
                ai = i + 1
                bj = j + 1
            case .delete, .insert:
                if var h = current, !gap.isEmpty {
                    let blank = gap.count == 1 && oldText.substring(with: a[gap[0].0].range).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    if blank {
                        h.aHi = gap[0].0 + 1
                        h.bHi = gap[0].1 + 1
                        current = h
                    } else {
                        hunks.append(h)
                        current = nil
                    }
                    gap = []
                }
                if current == nil { current = Hunk(aLo: ai, aHi: ai, bLo: bj, bHi: bj) }
                if op == .delete {
                    current!.aHi = i + 1
                    ai = i + 1
                } else {
                    current!.bHi = j + 1
                    bj = j + 1
                }
            }
        }
        if let h = current { hunks.append(h) }

        let oldNS = old as NSString, newNS = new as NSString
        func span(_ toks: [Token], _ lo: Int, _ hi: Int, _ textLength: Int) -> NSRange {
            if lo < hi { return NSRange(location: toks[lo].range.location, length: NSMaxRange(toks[hi - 1].range) - toks[lo].range.location) }
            let at = lo < toks.count ? toks[lo].range.location : textLength
            return NSRange(location: at, length: 0)
        }
        return hunks.map { h in
            let ra = span(a, h.aLo, h.aHi, oldNS.length), rb = span(b, h.bLo, h.bHi, newNS.length)
            return Change(oldRange: ra, newRange: rb, oldText: oldNS.substring(with: ra), newText: newNS.substring(with: rb))
        }
    }
}
