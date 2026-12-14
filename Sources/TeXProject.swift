import AppKit

/// One open source file.
final class TeXBuffer {
    let path: String
    let url: URL
    let storage = NSTextStorage()
    let undoManager = UndoManager()
    var diskText: String
    var diskDate: Date?
    var selection = NSRange(location: 0, length: 0)
    var scrollY: CGFloat = 0

    var isDirty: Bool { storage.string != diskText }

    init(path: String, url: URL, text: String, date: Date?) {
        self.path = path
        self.url = url
        diskText = text
        diskDate = date
        storage.setAttributedString(NSAttributedString(string: text, attributes: TeXHighlighter.base))
        TeXHighlighter.highlight(storage, in: NSRange(location: 0, length: storage.length))
    }
}

/// A LaTeX project: its folder, main file, open buffers, history, comments and build folder.
final class TeXProject {
    let root: URL
    var mainFile: String
    private(set) var files: [String] = []
    private(set) var buffers: [String: TeXBuffer] = [:]
    let history: TeXHistory
    let comments: TeXCommentStore
    let buildDir: URL

    static let editableExtensions: Set<String> = ["tex", "ltx", "bib", "sty", "cls", "bst", "cfg", "def", "txt", "md"]
    private static let skippedFolders: Set<String> = [".git", ".venv", "node_modules", "__pycache__", "build", "out", ".quicktex"]

    init(root: URL, mainFile: String) {
        self.root = root.standardizedFileURL
        self.mainFile = mainFile
        history = TeXHistory(root: self.root)
        comments = TeXCommentStore(root: self.root)
        buildDir = TeXStorage.folder(for: self.root, in: .cachesDirectory).appendingPathComponent("build", isDirectory: true)
        scanFiles()
    }

    /// The project for a .tex file or a folder: the folder, and the file that has \documentclass (preferring main.tex).
    static func open(_ url: URL) -> TeXProject? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }
        let start = isDir.boolValue ? url : url.deletingLastPathComponent()
        if !isDir.boolValue, isRoot(url) { return TeXProject(root: start, mainFile: url.lastPathComponent) }
        // A section file: look in its folder and up to three parents for the file with \documentclass.
        var dir = start
        for _ in 0..<(isDir.boolValue ? 1 : 4) {
            let candidates = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
                .filter { $0.hasSuffix(".tex") }
                .sorted { ($0 == "main.tex" ? 0 : 1, $0) < ($1 == "main.tex" ? 0 : 1, $1) }
            if let main = candidates.first(where: { isRoot(dir.appendingPathComponent($0)) }) {
                return TeXProject(root: dir, mainFile: main)
            }
            if dir.path == "/" { break }
            dir = dir.deletingLastPathComponent()
        }
        if !isDir.boolValue { return TeXProject(root: start, mainFile: url.lastPathComponent) }
        let any = ((try? FileManager.default.contentsOfDirectory(atPath: start.path)) ?? []).filter { $0.hasSuffix(".tex") }.sorted()
        return any.first.map { TeXProject(root: start, mainFile: $0) }
    }

    private static func isRoot(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        let head = String(decoding: (try? h.read(upToCount: 20000)) ?? Data(), as: UTF8.self)
        return head.range(of: #"(?m)^\s*\\documentclass"#, options: .regularExpression) != nil
    }

    func scanFiles() {
        var out: [String] = []
        let fm = FileManager.default
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return }
        for case let url as URL in e {
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                if Self.skippedFolders.contains(url.lastPathComponent) || e.level > 6 { e.skipDescendants() }
                continue
            }
            guard Self.editableExtensions.contains(url.pathExtension.lowercased()) else { continue }
            out.append(relative(url))
        }
        files = out.sorted { a, b in
            if a == mainFile { return true }
            if b == mainFile { return false }
            return a.localizedStandardCompare(b) == .orderedAscending
        }
    }

    func relative(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        let base = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : path
    }

    func url(for path: String) -> URL { root.appendingPathComponent(path) }

    private func modDate(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    func buffer(for path: String) -> TeXBuffer? {
        if let b = buffers[path] { return b }
        let url = url(for: path)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        let b = TeXBuffer(path: path, url: url, text: text, date: modDate(url))
        buffers[path] = b
        comments.reanchor(file: path, text: text)
        return b
    }

    var dirtyBuffers: [TeXBuffer] { buffers.values.filter(\.isDirty) }

    /// Writes changed buffers to disk. Returns the paths written.
    @discardableResult
    func saveAll() -> [String] {
        var saved: [String] = []
        for b in dirtyBuffers {
            let text = b.storage.string
            do {
                try text.write(to: b.url, atomically: true, encoding: .utf8)
                b.diskText = text
                b.diskDate = modDate(b.url)
                comments.refreshAnchors(file: b.path, text: text)
                saved.append(b.path)
            } catch {
                NSApp.presentError(error)
            }
        }
        return saved
    }

    /// Files changed on disk by something else (git, scripts, another editor). Clean buffers are reloaded;
    /// returns the reloaded paths and the paths that changed while also edited here.
    func reloadExternalChanges() -> (reloaded: [String], conflicts: [String]) {
        var reloaded: [String] = [], conflicts: [String] = []
        for b in buffers.values {
            guard let date = modDate(b.url), date != b.diskDate else { continue }
            guard let data = try? Data(contentsOf: b.url) else { continue }
            let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
            b.diskDate = date
            guard text != b.diskText else { continue }
            if b.isDirty {
                conflicts.append(b.path)
                continue
            }
            b.diskText = text
            replaceText(of: b, with: text)
            comments.reanchor(file: b.path, text: text)
            reloaded.append(b.path)
        }
        let before = Set(files)
        scanFiles()
        if Set(files) != before { reloaded.append(contentsOf: []) }
        return (reloaded, conflicts)
    }

    /// Replaces a buffer's text in one undoable edit, keeping the changed region minimal.
    func replaceText(of b: TeXBuffer, with text: String) {
        let changes = TeXDiff.changes(from: b.storage.string, to: text)
        b.storage.beginEditing()
        for c in changes.reversed() { b.storage.replaceCharacters(in: c.oldRange, with: c.newText) }
        b.storage.endEditing()
    }
}
