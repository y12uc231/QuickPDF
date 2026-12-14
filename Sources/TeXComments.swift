import Foundation

/// A comment thread on a range of LaTeX source.
struct TeXComment: Codable, Identifiable {
    struct Reply: Codable {
        var text: String
        var date: Date
    }

    var id = UUID()
    var file: String
    var location: Int
    var length: Int
    var anchor: String
    var text: String
    var replies: [Reply] = []
    var resolved = false
    var created = Date()

    var range: NSRange { NSRange(location: location, length: length) }
    var isDetached: Bool { length == 0 }
}

/// Comment threads for one project, stored privately in Application Support.
final class TeXCommentStore {
    private let url: URL
    private(set) var comments: [TeXComment] = []

    init(root: URL) {
        url = TeXStorage.folder(for: root).appendingPathComponent("comments.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        comments = (try? decoder.decode([TeXComment].self, from: Data(contentsOf: url))) ?? []
    }

    func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(comments).write(to: url, options: .atomic)
    }

    func comments(in file: String) -> [TeXComment] { comments.filter { $0.file == file } }

    func add(_ c: TeXComment) {
        comments.append(c)
        save()
    }

    func update(_ id: UUID, _ change: (inout TeXComment) -> Void) {
        guard let i = comments.firstIndex(where: { $0.id == id }) else { return }
        change(&comments[i])
        save()
    }

    func remove(_ id: UUID) {
        comments.removeAll { $0.id == id }
        save()
    }

    /// Keeps ranges on the same text while the file is edited. `old` is the replaced range, `newLength` its new length.
    func adjust(file: String, replaced old: NSRange, newLength: Int) {
        let delta = newLength - old.length
        for i in comments.indices where comments[i].file == file {
            var s = comments[i].location, e = s + comments[i].length
            let os = old.location, oe = NSMaxRange(old)
            if oe <= s {
                s += delta
                e += delta
            } else if os >= e {
                continue
            } else if os <= s && oe >= e {
                s = os
                e = os
            } else if os >= s && oe <= e {
                e += delta
            } else if os < s {
                s = os + newLength
                e += delta
            } else {
                e = os
            }
            comments[i].location = max(0, s)
            comments[i].length = max(0, e - s)
        }
    }

    /// After loading a file: put each comment back on its text, searching near the old spot if the text moved.
    func reanchor(file: String, text: String) {
        let ns = text as NSString
        for i in comments.indices where comments[i].file == file && !comments[i].anchor.isEmpty {
            let c = comments[i]
            if NSMaxRange(c.range) <= ns.length, c.length > 0, ns.substring(with: c.range) == c.anchor { continue }
            var best: NSRange?
            var search = NSRange(location: 0, length: ns.length)
            while true {
                let r = ns.range(of: c.anchor, options: [], range: search)
                guard r.location != NSNotFound else { break }
                if best == nil || abs(r.location - c.location) < abs(best!.location - c.location) { best = r }
                search = NSRange(location: NSMaxRange(r), length: ns.length - NSMaxRange(r))
            }
            comments[i].location = best?.location ?? min(c.location, ns.length)
            comments[i].length = best?.length ?? 0
        }
    }

    /// Before saving: remember the current text under each comment so it can be found again later.
    func refreshAnchors(file: String, text: String) {
        let ns = text as NSString
        for i in comments.indices where comments[i].file == file && comments[i].length > 0 && NSMaxRange(comments[i].range) <= ns.length {
            comments[i].anchor = ns.substring(with: comments[i].range)
        }
        save()
    }
}
