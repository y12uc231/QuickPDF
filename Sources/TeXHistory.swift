import CryptoKit
import Foundation

/// Per-project app data (history, comments, build output), kept outside the project folder.
enum TeXStorage {
    static func folder(for root: URL, in base: FileManager.SearchPathDirectory = .applicationSupportDirectory) -> URL {
        let digest = SHA256.hash(data: Data(root.standardizedFileURL.path.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
        let dir = FileManager.default.urls(for: base, in: .userDomainMask)[0]
            .appendingPathComponent("QuickPDF/TeX/\(root.lastPathComponent)-\(digest)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

/// Version history in a private git repository whose work tree is the project folder.
/// It never touches the project's own .git or adds files to the project.
final class TeXHistory {
    struct FileStat {
        let path: String
        let added: Int
        let removed: Int
    }

    struct Version {
        let id: String
        let date: Date
        let message: String
        let files: [FileStat]
        var label: String?
        var shortID: String { String(id.prefix(7)) }
    }

    let root: URL
    let gitDir: URL
    private let labelsURL: URL
    private(set) var labels: [String: String] = [:]
    private let queue = DispatchQueue(label: "QuickPDF.history")

    init(root: URL) {
        self.root = root
        let store = TeXStorage.folder(for: root)
        gitDir = store.appendingPathComponent("history.git", isDirectory: true)
        labelsURL = store.appendingPathComponent("labels.json")
        labels = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: labelsURL))) ?? [:]
    }

    private static let excludes = """
    # QuickPDF history tracks project sources only.
    *
    !*/
    !*.tex
    !*.ltx
    !*.bib
    !*.sty
    !*.cls
    !*.bst
    !*.bbx
    !*.cbx
    !*.cfg
    !*.def
    !*.png
    !*.jpg
    !*.jpeg
    !*.eps
    !*.svg
    !*.tikz
    !*.pgf
    !fig*/**/*.pdf
    !figure*/**/*.pdf
    !image*/**/*.pdf
    !img/**/*.pdf
    .git/
    .venv/
    node_modules/
    """

    @discardableResult
    func git(_ args: [String], input: String? = nil) -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["--git-dir", gitDir.path, "--work-tree", root.path, "-c", "core.quotepath=false", "-c", "core.autocrlf=false"] + args
        p.currentDirectoryURL = root
        var env = ProcessInfo.processInfo.environment
        for (k, v) in ["GIT_AUTHOR_NAME": "QuickPDF History", "GIT_AUTHOR_EMAIL": "history@quickpdf.local",
                       "GIT_COMMITTER_NAME": "QuickPDF History", "GIT_COMMITTER_EMAIL": "history@quickpdf.local",
                       "GIT_TERMINAL_PROMPT": "0", "GIT_OPTIONAL_LOCKS": "0"] { env[k] = v }
        p.environment = env
        let out = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        if input != nil { p.standardInput = inp }
        do { try p.run() } catch { return (-1, "") }
        if let input {
            inp.fileHandleForWriting.write(Data(input.utf8))
            try? inp.fileHandleForWriting.close()
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private func ensureRepo() {
        guard !FileManager.default.fileExists(atPath: gitDir.appendingPathComponent("HEAD").path) else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["init", "--bare", "--quiet", gitDir.path]
        try? p.run()
        p.waitUntilExit()
        try? FileManager.default.createDirectory(at: gitDir.appendingPathComponent("info"), withIntermediateDirectories: true)
        try? Self.excludes.write(to: gitDir.appendingPathComponent("info/exclude"), atomically: true, encoding: .utf8)
        git(["config", "core.bare", "false"])
        git(["config", "gc.auto", "256"])
    }

    private var sessionCommit: (id: String, started: Date)?

    /// Records the project's current state. Returns the new version id, or nil when nothing changed.
    /// "{files}" in the message is replaced with the changed file names. With `coalesce`, autosaves
    /// within five minutes of each other fold into one "editing session" version.
    @discardableResult
    func snapshot(_ message: String, coalesce: Bool = false) -> String? {
        queue.sync {
            ensureRepo()
            git(["add", "-A", "."])
            let head = git(["rev-parse", "--verify", "--quiet", "HEAD"])
            let headID = head.out.trimmingCharacters(in: .whitespacesAndNewlines)
            if head.status == 0 && git(["diff", "--cached", "--quiet"]).status == 0 { return nil }
            let amend = coalesce && sessionCommit?.id == headID && labels[headID] == nil
                && Date().timeIntervalSince(sessionCommit!.started) < 300
            let base = amend ? "HEAD^" : (head.status == 0 ? "HEAD" : nil)
            var text = message
            if text.contains("{files}") {
                let names = base.map { git(["diff", "--cached", "--name-only", $0]).out } ?? git(["diff", "--cached", "--name-only", "--root"]).out
                let list = names.split(separator: "\n").map { ($0 as NSString).lastPathComponent }
                text = text.replacingOccurrences(of: "{files}", with: list.prefix(3).joined(separator: ", ") + (list.count > 3 ? " +\(list.count - 3)" : ""))
            }
            guard git(["commit", "--quiet", "--no-verify"] + (amend ? ["--amend"] : []) + ["-m", text]).status == 0 else { return nil }
            let id = git(["rev-parse", "HEAD"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
            sessionCommit = coalesce ? (id, amend ? sessionCommit!.started : Date()) : nil
            return id
        }
    }

    func snapshotAsync(_ message: String, coalesce: Bool = false, completion: ((String?) -> Void)? = nil) {
        DispatchQueue.global(qos: .utility).async {
            let id = self.snapshot(message, coalesce: coalesce)
            DispatchQueue.main.async { completion?(id) }
        }
    }

    func versions(limit: Int = 400) -> [Version] {
        queue.sync {
            ensureRepo()
            let out = git(["log", "-n", "\(limit)", "--format=%x1e%H%x1f%at%x1f%s", "--numstat"]).out
            return out.split(separator: "\u{1e}").compactMap { rec -> Version? in
                let lines = rec.split(separator: "\n", omittingEmptySubsequences: true)
                guard let head = lines.first else { return nil }
                let f = head.split(separator: "\u{1f}", omittingEmptySubsequences: false)
                guard f.count >= 3, let ts = Double(f[1]) else { return nil }
                let stats = lines.dropFirst().compactMap { l -> FileStat? in
                    let parts = l.split(separator: "\t", maxSplits: 2)
                    guard parts.count == 3 else { return nil }
                    return FileStat(path: String(parts[2]), added: Int(parts[0]) ?? 0, removed: Int(parts[1]) ?? 0)
                }
                let id = String(f[0])
                return Version(id: id, date: Date(timeIntervalSince1970: ts), message: String(f[2]), files: stats, label: labels[id])
            }
        }
    }

    /// File contents at a version, or nil if the file didn't exist then.
    func content(of path: String, at version: String) -> String? {
        queue.sync {
            let r = git(["show", "\(version):\(path)"])
            return r.status == 0 ? r.out : nil
        }
    }

    /// Paths that differ between a version and the current files on disk.
    func changedFiles(since version: String) -> [String] {
        queue.sync {
            git(["add", "-A", "--dry-run", "."])
            return git(["diff", "--name-only", version, "--", "."]).out.split(separator: "\n").map(String.init)
        }
    }

    func setLabel(_ label: String?, for version: String) {
        labels[version] = (label?.isEmpty ?? true) ? nil : label
        try? JSONEncoder().encode(labels).write(to: labelsURL, options: .atomic)
    }

    /// Puts files back the way they were at a version, after saving the current state as its own version.
    func restore(_ version: String, files: [String]? = nil) -> Bool {
        snapshot("Before restoring \(String(version.prefix(7)))")
        let ok = queue.sync { git(["checkout", version, "--"] + (files ?? ["."])).status == 0 }
        if ok {
            let name = labels[version].map { "“\($0)”" } ?? String(version.prefix(7))
            snapshot(files.map { "Restored \($0.joined(separator: ", ")) from \(name)" } ?? "Restored \(name)")
        }
        return ok
    }
}
