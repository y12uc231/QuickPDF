import Foundation

struct TeXIssue: Equatable {
    enum Level { case error, warning }
    let level: Level
    let file: String?
    let line: Int?
    let message: String
}

struct TeXCompileResult {
    let succeeded: Bool
    let pdf: URL?
    let synctex: URL?
    let issues: [TeXIssue]
    let output: String
    let duration: TimeInterval
}

/// Runs Tectonic on a project, writing output to a build folder outside the project.
final class TeXCompiler {
    private var process: Process?
    private(set) var isRunning = false

    static let tectonic: String? = {
        let candidates = ["/opt/homebrew/bin/tectonic", "/usr/local/bin/tectonic", NSHomeDirectory() + "/.cargo/bin/tectonic"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }()

    func cancel() {
        process?.terminate()
        process = nil
        isRunning = false
    }

    func compile(root: URL, main: String, outDir: URL, completion: @escaping (TeXCompileResult) -> Void) {
        cancel()
        guard let tectonic = Self.tectonic else {
            completion(TeXCompileResult(succeeded: false, pdf: nil, synctex: nil,
                                        issues: [TeXIssue(level: .error, file: nil, line: nil, message: "Tectonic isn't installed. Install it with: brew install tectonic")],
                                        output: "", duration: 0))
            return
        }
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tectonic)
        p.arguments = ["-X", "compile", "--synctex", "--keep-logs", "--keep-intermediates", "--outdir", outDir.path, main]
        p.currentDirectoryURL = root
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        let start = Date()
        var collected = Data()
        let lock = NSLock()
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            lock.lock(); collected.append(d); lock.unlock()
        }
        p.terminationHandler = { [weak self] proc in
            pipe.fileHandleForReading.readabilityHandler = nil
            let rest = pipe.fileHandleForReading.readDataToEndOfFile()
            lock.lock(); collected.append(rest); let all = collected; lock.unlock()
            let output = String(decoding: all, as: UTF8.self)
            let base = (main as NSString).deletingPathExtension
            let pdf = outDir.appendingPathComponent(base + ".pdf")
            let sync = outDir.appendingPathComponent(base + ".synctex.gz")
            let ok = proc.terminationStatus == 0 && FileManager.default.fileExists(atPath: pdf.path)
            let result = TeXCompileResult(succeeded: ok, pdf: FileManager.default.fileExists(atPath: pdf.path) ? pdf : nil,
                                          synctex: FileManager.default.fileExists(atPath: sync.path) ? sync : nil,
                                          issues: Self.parseIssues(output, root: root), output: output,
                                          duration: Date().timeIntervalSince(start))
            DispatchQueue.main.async {
                guard let self, self.process === proc else { return }
                self.process = nil
                self.isRunning = false
                completion(result)
            }
        }
        do {
            try p.run()
            process = p
            isRunning = true
        } catch {
            completion(TeXCompileResult(succeeded: false, pdf: nil, synctex: nil,
                                        issues: [TeXIssue(level: .error, file: nil, line: nil, message: "Couldn't run Tectonic: \(error.localizedDescription)")],
                                        output: "", duration: 0))
        }
    }

    private static let issuePattern = try! NSRegularExpression(pattern: #"^(error|warning): (?:([^:\n]+?):(\d+): )?(.*)$"#, options: [.anchorsMatchLines])

    /// Tectonic reports "error: sections/intro:12: message"; file names may lack the .tex extension.
    static func parseIssues(_ output: String, root: URL) -> [TeXIssue] {
        let ns = output as NSString
        var seen = Set<String>()
        var out: [TeXIssue] = []
        for m in issuePattern.matches(in: output, range: NSRange(location: 0, length: ns.length)) {
            func g(_ i: Int) -> String? { m.range(at: i).location == NSNotFound ? nil : ns.substring(with: m.range(at: i)) }
            var file = g(2)
            if let f = file, (f as NSString).pathExtension.isEmpty,
               FileManager.default.fileExists(atPath: root.appendingPathComponent(f + ".tex").path) {
                file = f + ".tex"
            }
            let message = (g(4) ?? "").trimmingCharacters(in: .whitespaces)
            guard !message.isEmpty || file != nil else { continue }
            let issue = TeXIssue(level: g(1) == "error" ? .error : .warning, file: file, line: g(3).flatMap { Int($0) },
                                 message: message.isEmpty ? "(no message)" : message)
            let key = "\(issue.level)|\(issue.file ?? "")|\(issue.line ?? 0)|\(issue.message)"
            if seen.insert(key).inserted { out.append(issue) }
        }
        return out.sorted { ($0.level == .error ? 0 : 1) < ($1.level == .error ? 0 : 1) }
    }
}
