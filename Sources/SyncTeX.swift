import Foundation

/// Reads a .synctex(.gz) file to map source lines to PDF positions and back.
final class SyncTeX {
    /// A horizontal box: one line of typeset text, in PDF points (origin bottom-left).
    struct Box {
        let page: Int
        let file: Int32
        let line: Int32
        let rect: CGRect
    }

    private(set) var files: [Int32: String] = [:]
    private(set) var boxes: [Box] = []
    private var pageHeights: [Int: CGFloat]

    /// `pageHeights` maps 0-based page index to the page's height in PDF points.
    init?(url: URL, pageHeights: [Int: CGFloat]) {
        self.pageHeights = pageHeights
        guard let raw = try? Data(contentsOf: url) else { return nil }
        let data = url.pathExtension == "gz" ? Self.gunzip(raw) : raw
        guard let data else { return nil }
        parse(data)
        if boxes.isEmpty { return nil }
    }

    static func gunzip(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count > 18, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 8 else { return nil }
        let flags = bytes[3]
        var i = 10
        if flags & 4 != 0 { i += 2 + (Int(bytes[i]) | Int(bytes[i + 1]) << 8) }
        if flags & 8 != 0 { while i < bytes.count, bytes[i] != 0 { i += 1 }; i += 1 }
        if flags & 16 != 0 { while i < bytes.count, bytes[i] != 0 { i += 1 }; i += 1 }
        if flags & 2 != 0 { i += 2 }
        guard i < bytes.count - 8 else { return nil }
        return try? (Data(bytes[i..<(bytes.count - 8)]) as NSData).decompressed(using: .zlib) as Data
    }

    private static let spPerPoint: CGFloat = 65781.76

    private func parse(_ data: Data) {
        var unit: CGFloat = 1
        var page = -1
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            let p = buf.bindMemory(to: UInt8.self)
            let n = p.count
            var i = 0
            while i < n {
                var end = i
                while end < n, p[end] != 10 { end += 1 }
                let c = p[i]
                if c == 40 || c == 104 {  // "(" hbox start, "h" void hbox
                    if page >= 0, let rec = Self.record(p, i + 1, end) {
                        let h = pageHeights[page] ?? 792
                        let s = unit / Self.spPerPoint
                        let x = CGFloat(rec.x) * s, y = CGFloat(rec.y) * s
                        let w = CGFloat(rec.w) * s, ht = CGFloat(rec.h) * s, d = CGFloat(rec.d) * s
                        if w > 0.5, ht + d >= 2 {
                            boxes.append(Box(page: page, file: rec.tag, line: rec.line,
                                             rect: CGRect(x: x, y: h - y - d, width: w, height: max(ht + d, 1))))
                        }
                    }
                } else if c == 123 {  // "{" page start
                    page = Int(Self.int(p, i + 1, end).value) - 1
                } else if c == 73, end - i > 6, p[i + 1] == 110, p[i + 2] == 112 {  // "Input:tag:path"
                    let line = String(decoding: UnsafeBufferPointer(rebasing: p[(i + 6)..<end]), as: UTF8.self)
                    if let colon = line.firstIndex(of: ":"), let tag = Int32(line[..<colon]) {
                        let path = String(line[line.index(after: colon)...])
                        if !path.isEmpty { files[tag] = path }
                    }
                } else if c == 85, end - i > 5, p[i + 1] == 110, p[i + 2] == 105, p[i + 3] == 116 {  // "Unit:"
                    unit = CGFloat(Self.int(p, i + 5, end).value)
                }
                i = end + 1
            }
        }
    }

    private struct Record { var tag: Int32; var line: Int32; var x: Int; var y: Int; var w: Int; var h: Int; var d: Int }

    private static func int(_ p: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int) -> (value: Int, next: Int) {
        var i = start
        var neg = false
        if i < end, p[i] == 45 { neg = true; i += 1 }
        var v = 0
        while i < end, p[i] >= 48, p[i] <= 57 { v = v * 10 + Int(p[i] - 48); i += 1 }
        return (neg ? -v : v, i)
    }

    /// "tag,line:x,y:W,H,D"
    private static func record(_ p: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int) -> Record? {
        var vals: [Int] = []
        var i = start
        while i < end, vals.count < 7 {
            let (v, next) = int(p, i, end)
            guard next > i else { return nil }
            vals.append(v)
            i = next + 1
        }
        guard vals.count >= 4 else { return nil }
        while vals.count < 7 { vals.append(0) }
        return Record(tag: Int32(vals[0]), line: Int32(vals[1]), x: vals[2], y: vals[3], w: vals[4], h: vals[5], d: vals[6])
    }

    // MARK: Lookups

    private func tag(for path: String) -> Int32? {
        let target = URL(fileURLWithPath: path).standardizedFileURL.path
        return files.first { URL(fileURLWithPath: $0.value).standardizedFileURL.path == target }?.key
    }

    /// Where a source line was typeset: the page and the union of its boxes there.
    func forward(file path: String, line: Int) -> (page: Int, rect: CGRect)? {
        guard let tag = tag(for: path) else { return nil }
        let inFile = boxes.filter { $0.file == tag }
        guard !inFile.isEmpty else { return nil }
        // Exact line, else the nearest following line, else the nearest preceding one.
        let lines = Set(inFile.map(\.line))
        let target = Int32(line)
        let chosen = lines.filter { $0 >= target }.min() ?? lines.filter { $0 < target }.max()
        guard let chosen else { return nil }
        // Running heads and feet are tagged with whatever line was being read at shipout; skip them.
        let all = inFile.filter { $0.line == chosen }
        let body = all.filter { b in
            let h = pageHeights[b.page] ?? 792
            return b.rect.minY > h * 0.07 && b.rect.maxY < h * 0.93
        }
        let hits = body.isEmpty ? all : body
        guard let firstPage = hits.map(\.page).min() else { return nil }
        let onPage = hits.filter { $0.page == firstPage }
        // Keep the topmost cluster so a line split across columns doesn't make a huge box.
        let top = onPage.max { $0.rect.maxY < $1.rect.maxY }!
        let near = onPage.filter { abs($0.rect.midY - top.rect.midY) < 40 && abs($0.rect.midX - top.rect.midX) < 400 }
        let rect = near.dropFirst().reduce(near[0].rect) { $0.union($1.rect) }
        return (firstPage, rect)
    }

    /// The source file and line typeset at a point on a page.
    func inverse(page: Int, point: CGPoint) -> (file: String, line: Int)? {
        let onPage = boxes.filter { $0.page == page && files[$0.file] != nil }
        let containing = onPage.filter { $0.rect.insetBy(dx: -1, dy: -2).contains(point) }
        let best = containing.min { $0.rect.width * $0.rect.height < $1.rect.width * $1.rect.height }
            ?? onPage.min { dist($0.rect, point) < dist($1.rect, point) }
        guard let best, let path = files[best.file] else { return nil }
        return (path, Int(best.line))
    }

    private func dist(_ r: CGRect, _ p: CGPoint) -> CGFloat {
        let dx = max(r.minX - p.x, 0, p.x - r.maxX), dy = max(r.minY - p.y, 0, p.y - r.maxY)
        return hypot(dx, dy * 2)
    }
}
