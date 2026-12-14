import AppKit
import PDFKit

extension NSToolbarItem.Identifier {
    static let texCompile = NSToolbarItem.Identifier("tex.compile")
    static let texStatus = NSToolbarItem.Identifier("tex.status")
    static let texAuto = NSToolbarItem.Identifier("tex.auto")
    static let texSync = NSToolbarItem.Identifier("tex.sync")
    static let texComments = NSToolbarItem.Identifier("tex.comments")
    static let texChanges = NSToolbarItem.Identifier("tex.changes")
    static let texHistory = NSToolbarItem.Identifier("tex.history")
    static let texCitations = NSToolbarItem.Identifier("tex.citations")
}

/// The LaTeX workspace: files, editor, PDF preview and the review panel.
final class TeXWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSTextViewDelegate, NSTextStorageDelegate {
    let project: TeXProject
    var onClose: (() -> Void)?

    private let textView = TeXTextView(usingTextLayoutManager: false)
    private let scroll = NSScrollView()
    private var ruler: LineNumberRuler!
    private let preview = TeXPreviewView()
    private let sidebar = TeXSidebarController()
    private let review = TeXReviewController()
    private let issues = TeXIssuesView(frame: .zero)
    private let fileLabel = label("", size: 12, weight: .medium)
    private let editorStack = NSView()
    private let editorHost = NSView()
    private var diffViewer: TeXDiffViewer?
    private let split = NSSplitViewController()
    private var reviewItem: NSSplitViewItem!
    private let spinner = NSProgressIndicator()
    private let statusLabel = label("", size: 11, color: .secondaryLabelColor)
    private let autoCompileBox = NSButton(checkboxWithTitle: "Auto-compile", target: nil, action: nil)

    private(set) var current: TeXBuffer?
    private let compiler = TeXCompiler()
    private var sync: SyncTeX?
    private var storagePaths: [ObjectIdentifier: String] = [:]
    private var autosaveWork: DispatchWorkItem?
    private var changesWork: DispatchWorkItem?
    private var pollTimer: Timer?
    private var lastSnapshot = Date.distantPast
    private var compileAgain = false
    private var conflictsShown = Set<String>()
    private var pendingInverseWord: String?
    let citations = CitationsController()
    private var bibTitles: [(key: String, norm: String)] = []
    private var verifiedKeys = Set<String>()
    private var commentOverlayIDs: [ObjectIdentifier: UUID] = [:]
    private var editPopover: NSPopover?

    private(set) var selectedCommentID: UUID?
    private(set) var baselineID: String?
    private var baseCache: [String: String] = [:]
    private var acceptedBase: [String: String] = [:]
    private var currentChanges: [TeXDiff.Change] = []
    var highlightChanges = UserDefaults.standard.object(forKey: "TeXHighlightChanges") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(highlightChanges, forKey: "TeXHighlightChanges")
            refreshDecorations()
        }
    }
    private var autoCompile: Bool {
        get { UserDefaults.standard.bool(forKey: "TeXAutoCompile") }
        set { UserDefaults.standard.set(newValue, forKey: "TeXAutoCompile") }
    }
    private var reviewStateURL: URL { TeXStorage.folder(for: project.root).appendingPathComponent("review.json") }

    init(project: TeXProject) {
        self.project = project
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1500, height: 920),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.delegate = self
        window.title = project.root.lastPathComponent
        window.subtitle = project.mainFile
        window.minSize = NSSize(width: 900, height: 560)
        window.toolbarStyle = .unified
        window.tabbingMode = .preferred
        buildLayout()
        let toolbar = NSToolbar(identifier: "QuickTeXToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.setFrameAutosaveName("QuickTeX-\(project.root.path)")
        if window.frame.width < 1000 { window.setContentSize(NSSize(width: 1500, height: 920)) }
        window.center()

        loadReviewState()
        configureCitations()
        open(path: project.mainFile)
        sidebar.reload(files: project.files, current: current?.path, text: current?.storage.string)
        project.history.snapshotAsync("Opened project") { [weak self] id in
            guard let self else { return }
            self.lastSnapshot = Date()
            if self.baselineID == nil {
                self.baselineID = id ?? self.project.history.versions(limit: 1).first?.id
                self.saveReviewState()
                self.scheduleChanges()
            }
            self.review.reload()
        }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.poll() }
        compile()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Layout

    private func buildLayout() {
        textView.isRichText = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.textContainerInset = NSSize(width: 6, height: 10)
        textView.backgroundColor = .textBackgroundColor
        textView.insertionPointColor = .controlAccentColor
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.delegate = self
        textView.typingAttributes = TeXHighlighter.base
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        ruler = LineNumberRuler(textView: textView)
        scroll.verticalRulerView = ruler
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true

        let header = NSStackView(views: [fileLabel, NSView()])
        header.orientation = .horizontal
        header.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        issues.onSelect = { [weak self] issue in
            guard let self, let file = issue.file else { return }
            self.open(path: file, line: issue.line)
        }
        for v in [header, scroll, issues] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            editorStack.addSubview(v)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: editorStack.topAnchor),
            header.heightAnchor.constraint(equalToConstant: 28),
            header.leadingAnchor.constraint(equalTo: editorStack.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: editorStack.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: editorStack.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: editorStack.trailingAnchor),
            issues.topAnchor.constraint(equalTo: scroll.bottomAnchor),
            issues.leadingAnchor.constraint(equalTo: editorStack.leadingAnchor),
            issues.trailingAnchor.constraint(equalTo: editorStack.trailingAnchor),
            issues.bottomAnchor.constraint(equalTo: editorStack.bottomAnchor),
        ])
        pin(editorStack, in: editorHost)
        let editorVC = NSViewController()
        let editorRoot = NSView()
        pin(editorHost, in: editorRoot, safeTop: true)
        editorVC.view = editorRoot

        preview.autoScales = true
        preview.displayMode = .singlePageContinuous
        preview.backgroundColor = .underPageBackgroundColor
        preview.onDoubleClick = { [weak self] page, point in self?.inverseSearch(page: page, point: point) }
        preview.contextItems = { [weak self] page, point in self?.previewMenuItems(page: page, point: point) ?? [] }
        preview.onOverlayClick = { [weak self] a in
            guard let self, let id = self.commentOverlayIDs[ObjectIdentifier(a)] else { return false }
            self.showReview(.comments)
            self.reveal(commentID: id)
            return true
        }
        let previewVC = NSViewController()
        let previewRoot = NSView()
        pin(preview, in: previewRoot, safeTop: true)
        previewVC.view = previewRoot

        sidebar.owner = self
        review.owner = self
        let sideItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sideItem.minimumThickness = 170
        sideItem.maximumThickness = 320
        let editorItem = NSSplitViewItem(viewController: editorVC)
        editorItem.minimumThickness = 360
        let previewItem = NSSplitViewItem(viewController: previewVC)
        previewItem.minimumThickness = 300
        reviewItem = NSSplitViewItem(inspectorWithViewController: review)
        reviewItem.minimumThickness = 300
        reviewItem.maximumThickness = 900
        reviewItem.isCollapsed = true
        split.splitViewItems = [sideItem, editorItem, previewItem, reviewItem]
        split.splitView.autosaveName = "QuickTeXSplit"
        window?.contentViewController = split
    }

    func focusEditor() { window?.makeFirstResponder(textView) }

    // MARK: Buffers

    func open(path: String, line: Int? = nil) {
        guard let b = project.buffer(for: path) else { NSSound.beep(); return }
        if diffViewer != nil { closeDiff() }
        if b !== current {
            if let c = current {
                c.selection = textView.selectedRange()
                c.scrollY = scroll.contentView.bounds.origin.y
            }
            if storagePaths[ObjectIdentifier(b.storage)] == nil {
                b.storage.delegate = self
                storagePaths[ObjectIdentifier(b.storage)] = b.path
            }
            current = b
            textView.layoutManager?.replaceTextStorage(b.storage)
            textView.typingAttributes = TeXHighlighter.base
            textView.setSelectedRange(NSRange(location: min(b.selection.location, b.storage.length), length: 0))
            scroll.contentView.scroll(to: NSPoint(x: 0, y: b.scrollY))
            scroll.reflectScrolledClipView(scroll.contentView)
            ruler.invalidate()
            updateHeader()
            sidebar.reload(files: project.files, current: path, text: b.storage.string)
            recomputeCurrentChanges()
        }
        if let line { textView.goTo(line: line) }
        window?.makeFirstResponder(textView)
    }

    func goTo(line: Int) {
        textView.goTo(line: line)
        window?.makeFirstResponder(textView)
    }

    private func updateHeader() {
        guard let b = current else { return }
        let s = NSMutableAttributedString(string: b.path, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium)])
        if b.isDirty { s.append(NSAttributedString(string: "  ● edited", attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])) }
        fileLabel.attributedStringValue = s
    }

    func undoManager(for view: NSTextView) -> UndoManager? { current?.undoManager }
    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { current?.undoManager }

    func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions, range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters), let path = storagePaths[ObjectIdentifier(textStorage)] else { return }
        TeXHighlighter.highlight(textStorage, in: editedRange, batch: false)
        project.comments.adjust(file: path, replaced: NSRange(location: editedRange.location, length: editedRange.length - delta), newLength: editedRange.length)
        DispatchQueue.main.async { [weak self] in self?.afterEdit() }
    }

    private func afterEdit() {
        updateHeader()
        autosaveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.autosave() }
        autosaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
        scheduleChanges()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard let b = current else { return }
        let loc = textView.selectedRange().location
        let hit = project.comments.comments(in: b.path).first { !$0.resolved && $0.length > 0 && NSLocationInRange(loc, $0.range) }
        if hit?.id != selectedCommentID {
            selectedCommentID = hit?.id
            refreshDecorations()
            if review.tab == .comments, !reviewItem.isCollapsed { review.reload() }
        }
    }

    // MARK: Saving, history, compiling

    private func autosave() {
        let saved = project.saveAll()
        guard !saved.isEmpty else { return }
        updateHeader()
        sidebar.reload(files: project.files, current: current?.path, text: current?.storage.string)
        snapshot("Edited {files}", coalesce: true)
        if autoCompile { compile() }
    }

    private func names(_ paths: [String]) -> String {
        let n = paths.map { ($0 as NSString).lastPathComponent }
        return n.prefix(3).joined(separator: ", ") + (n.count > 3 ? " +\(n.count - 3)" : "")
    }

    private func snapshot(_ message: String, coalesce: Bool = false) {
        lastSnapshot = Date()
        project.history.snapshotAsync(message, coalesce: coalesce) { [weak self] id in
            guard id != nil, let self, !self.reviewItem.isCollapsed else { return }
            self.review.reload()
        }
    }

    @objc(saveDocument:) func saveProject(_ sender: Any?) { recompile(sender) }

    @objc func recompile(_ sender: Any?) {
        autosaveWork?.cancel()
        let saved = project.saveAll()
        if !saved.isEmpty {
            updateHeader()
            sidebar.reload(files: project.files, current: current?.path, text: current?.storage.string)
        }
        snapshot("Saved {files}")
        compile()
    }

    func compile() {
        if compiler.isRunning {
            compileAgain = true
            return
        }
        spinner.startAnimation(nil)
        statusLabel.stringValue = "Compiling…"
        compiler.compile(root: project.root, main: project.mainFile, outDir: project.buildDir) { [weak self] result in
            self?.finished(result)
        }
    }

    private func finished(_ result: TeXCompileResult) {
        spinner.stopAnimation(nil)
        let time = String(format: "%.1f s", result.duration)
        statusLabel.stringValue = result.succeeded ? "Compiled in \(time)" : "Compile failed"
        issues.set(result.issues, status: result.succeeded ? "Compiled in \(time)" : "Compile failed")
        if let pdf = result.pdf, result.succeeded || preview.document == nil { loadPDF(pdf, synctex: result.synctex) }
        if compileAgain {
            compileAgain = false
            compile()
        }
    }

    private func loadPDF(_ url: URL, synctex: URL?) {
        guard let data = try? Data(contentsOf: url), let doc = PDFDocument(data: data) else { return }
        let dest = preview.currentDestination
        let pageIndex = dest?.page.flatMap { preview.document?.index(for: $0) }
        let point = dest?.point
        let wasAuto = preview.autoScales, scale = preview.scaleFactor
        preview.document = doc
        if !wasAuto { preview.scaleFactor = scale }
        if let pageIndex, let point, let page = doc.page(at: min(pageIndex, doc.pageCount - 1)) {
            preview.go(to: PDFDestination(page: page, at: point))
        }
        var heights: [Int: CGFloat] = [:]
        for i in 0..<doc.pageCount { heights[i] = doc.page(at: i)?.bounds(for: .mediaBox).height ?? 792 }
        loadBibliography()
        citations.rescan()
        guard let synctex else { sync = nil; refreshCommentOverlays(); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let parsed = SyncTeX(url: synctex, pageHeights: heights)
            DispatchQueue.main.async { [weak self] in
                self?.sync = parsed
                self?.refreshCommentOverlays()
            }
        }
    }

    // MARK: PDF ⟷ source

    @objc func showInPDF(_ sender: Any?) {
        guard let b = current, let sync, let doc = preview.document else { NSSound.beep(); return }
        let line = ruler.line(for: textView.selectedRange().location)
        guard let hit = sync.forward(file: project.url(for: b.path).path, line: line), let page = doc.page(at: hit.page) else { NSSound.beep(); return }
        preview.flash(hit.rect, on: page)
    }

    private func inverseSearch(page: Int, point: CGPoint) {
        guard let sync, let hit = sync.inverse(page: page, point: point) else { NSSound.beep(); return }
        let rel = project.relative(URL(fileURLWithPath: hit.file))
        guard project.files.contains(rel) || FileManager.default.fileExists(atPath: project.url(for: rel).path) else { NSSound.beep(); return }
        let word = preview.document?.page(at: page)?.selectionForWord(at: point)?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        open(path: rel, line: hit.line)
        // Narrow the selection to the double-clicked word when it appears on that line.
        if let word, word.count > 2 {
            let ns = textView.string as NSString
            let lineRange = ns.lineRange(for: textView.selectedRange())
            let r = ns.range(of: word, options: [.caseInsensitive], range: lineRange)
            if r.location != NSNotFound {
                textView.setSelectedRange(r)
                textView.showFindIndicator(for: r)
            }
        }
    }

    // MARK: Comments

    @objc func addComment(_ sender: Any?) {
        guard let b = current else { return }
        let sel = textView.selectedRange()
        guard sel.length > 0 else {
            showReview(.comments)
            NSSound.beep()
            return
        }
        showReview(.comments)
        review.comments.beginCompose(file: b.path, range: sel, anchor: (textView.string as NSString).substring(with: sel))
    }

    func commentsChanged() {
        refreshDecorations()
        refreshCommentOverlays()
        review.reload()
    }

    func reveal(commentID id: UUID) {
        guard let c = project.comments.comments.first(where: { $0.id == id }) else { return }
        open(path: c.file)
        selectedCommentID = id
        if c.length > 0, NSMaxRange(c.range) <= textView.string.utf16.count {
            textView.setSelectedRange(c.range)
            textView.centerOn(c.range)
            textView.showFindIndicator(for: c.range)
        }
        refreshDecorations()
        review.reload()
    }

    // MARK: Tracked changes

    private func loadReviewState() {
        guard let data = try? Data(contentsOf: reviewStateURL),
              let state = try? JSONDecoder().decode([String: String].self, from: data) else { return }
        baselineID = state["baseline"]
    }

    private func saveReviewState() {
        guard let baselineID else { return }
        try? JSONEncoder().encode(["baseline": baselineID]).write(to: reviewStateURL, options: .atomic)
    }

    func setBaseline(_ id: String) {
        baselineID = id
        baseCache = [:]
        acceptedBase = [:]
        saveReviewState()
        recomputeCurrentChanges()
        showReview(.changes)
    }

    private func baseText(_ path: String) -> String {
        if let t = acceptedBase[path] { return t }
        if let t = baseCache[path] { return t }
        guard let id = baselineID else { return currentText(path) }
        let t = project.history.content(of: path, at: id) ?? ""
        baseCache[path] = t
        return t
    }

    private func currentText(_ path: String) -> String {
        if let b = project.buffers[path] { return b.storage.string }
        return (try? String(contentsOf: project.url(for: path), encoding: .utf8)) ?? ""
    }

    private func scheduleChanges() {
        changesWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.recomputeCurrentChanges()
            self.sidebar.reloadOutline(self.current?.storage.string)
            if !self.reviewItem.isCollapsed, self.review.tab == .changes { self.review.reload() }
        }
        changesWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private func recomputeCurrentChanges() {
        guard let b = current, baselineID != nil else {
            currentChanges = []
            refreshDecorations()
            return
        }
        currentChanges = TeXDiff.changes(from: baseText(b.path), to: b.storage.string)
        refreshDecorations()
    }

    /// Changes in every source file since the baseline, in project order.
    func allChanges() -> [(file: String, line: Int, change: TeXDiff.Change)] {
        guard let base = baselineID else { return [] }
        var paths = Set(project.history.changedFiles(since: base))
        paths.formUnion(project.dirtyBuffers.map(\.path))
        paths.formUnion(acceptedBase.keys)
        var out: [(String, Int, TeXDiff.Change)] = []
        for path in paths.sorted(by: { (project.files.firstIndex(of: $0) ?? 999, $0) < (project.files.firstIndex(of: $1) ?? 999, $1) })
        where TeXProject.editableExtensions.contains((path as NSString).pathExtension.lowercased()) {
            let now = currentText(path)
            let ns = now as NSString
            for c in TeXDiff.changes(from: baseText(path), to: now) {
                let line = ns.substring(to: min(c.newRange.location, ns.length)).reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
                out.append((path, line, c))
            }
        }
        return out.map { (file: $0.0, line: $0.1, change: $0.2) }
    }

    func reveal(change: TeXDiff.Change, in path: String) {
        open(path: path)
        let len = textView.string.utf16.count
        let r = NSRange(location: min(change.newRange.location, len), length: min(change.newRange.length, max(0, len - change.newRange.location)))
        textView.setSelectedRange(r)
        textView.centerOn(r)
        if r.length > 0 { textView.showFindIndicator(for: r) }
    }

    func accept(_ change: TeXDiff.Change, in path: String) {
        let base = NSMutableString(string: baseText(path))
        guard NSMaxRange(change.oldRange) <= base.length else { return }
        base.replaceCharacters(in: change.oldRange, with: change.newText)
        acceptedBase[path] = base as String
        recomputeCurrentChanges()
        review.reload()
    }

    func reject(_ change: TeXDiff.Change, in path: String) {
        open(path: path)
        let r = change.newRange
        guard NSMaxRange(r) <= textView.string.utf16.count, textView.shouldChangeText(in: r, replacementString: change.oldText) else { return }
        textView.replaceCharacters(in: r, with: change.oldText)
        textView.didChangeText()
        current?.undoManager.setActionName("Reject Change")
        recomputeCurrentChanges()
        review.reload()
    }

    func acceptAllChanges() {
        recompile(nil)
        project.history.snapshotAsync("Accepted all changes") { [weak self] id in
            guard let self else { return }
            self.setBaseline(id ?? self.project.history.versions(limit: 1).first?.id ?? "")
        }
    }

    func rejectAllChanges() {
        let rows = allChanges()
        guard !rows.isEmpty, let window else { return }
        let alert = NSAlert()
        alert.messageText = "Reject all \(rows.count) changes?"
        alert.informativeText = "Every file goes back to the version you're tracking changes against. You can undo this per file (⌘Z), and the current state is kept in History."
        alert.addButton(withTitle: "Reject All")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            self.snapshot("Before rejecting all changes")
            for path in Set(rows.map(\.file)) {
                self.open(path: path)
                let full = NSRange(location: 0, length: self.textView.string.utf16.count)
                let base = self.baseText(path)
                if self.textView.shouldChangeText(in: full, replacementString: base) {
                    self.textView.replaceCharacters(in: full, with: base)
                    self.textView.didChangeText()
                }
            }
            self.recomputeCurrentChanges()
            self.review.reload()
        }
    }

    /// Yellow for open comments; green for added text and red underline where text was deleted.
    func refreshDecorations() {
        guard let lm = textView.layoutManager, let b = current else { return }
        let length = b.storage.length
        let full = NSRange(location: 0, length: length)
        lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: full)
        lm.removeTemporaryAttribute(.underlineStyle, forCharacterRange: full)
        lm.removeTemporaryAttribute(.underlineColor, forCharacterRange: full)
        var marks: [Int: NSColor] = [:]
        if highlightChanges {
            for c in currentChanges {
                if c.newRange.length > 0, NSMaxRange(c.newRange) <= length {
                    lm.addTemporaryAttribute(.backgroundColor, value: NSColor.systemGreen.withAlphaComponent(0.22), forCharacterRange: c.newRange)
                    marks[ruler.line(for: c.newRange.location)] = .systemGreen
                } else if length > 0 {
                    let at = NSRange(location: max(0, min(c.newRange.location, length) - 1), length: 1)
                    lm.addTemporaryAttribute(.underlineStyle, value: NSUnderlineStyle.thick.rawValue, forCharacterRange: at)
                    lm.addTemporaryAttribute(.underlineColor, value: NSColor.systemRed, forCharacterRange: at)
                    marks[ruler.line(for: at.location)] = .systemRed
                }
            }
        }
        for c in project.comments.comments(in: b.path) where !c.resolved && c.length > 0 && NSMaxRange(c.range) <= length {
            let alpha = c.id == selectedCommentID ? 0.55 : 0.3
            lm.addTemporaryAttribute(.backgroundColor, value: NSColor.systemYellow.withAlphaComponent(alpha), forCharacterRange: c.range)
            marks[ruler.line(for: c.location)] = .systemYellow
        }
        ruler.marks = marks
    }

    // MARK: History

    func showVersion(_ v: TeXHistory.Version, compareToNow: Bool) {
        let textFiles = { (paths: [String]) in paths.filter { TeXProject.editableExtensions.contains(($0 as NSString).pathExtension.lowercased()) } }
        var files = textFiles(v.files.map(\.path))
        if compareToNow {
            files = textFiles(Array(Set(project.history.changedFiles(since: v.id)).union(project.dirtyBuffers.map(\.path))).sorted())
        }
        if files.isEmpty { files = [current?.path ?? project.mainFile] }
        let df = DateFormatter()
        df.dateStyle = .medium
        df.timeStyle = .short
        let name = v.label.map { "“\($0)”" } ?? df.string(from: v.date)
        let viewer = diffViewer ?? TeXDiffViewer(frame: .zero)
        let render = { [weak self, weak viewer] (file: String) in
            guard let self, let viewer else { return }
            let old = compareToNow ? (self.project.history.content(of: file, at: v.id) ?? "") : (self.project.history.content(of: file, at: v.id + "^") ?? "")
            let new = compareToNow ? self.currentText(file) : (self.project.history.content(of: file, at: v.id) ?? "")
            viewer.show(title: compareToNow ? "\(name) → now" : "Changes in \(name)", files: files, file: file, old: old, new: new)
        }
        viewer.onFileChange = render
        viewer.onClose = { [weak self] in self?.closeDiff() }
        viewer.onRestoreVersion = { [weak self] in self?.restore(v, file: nil) }
        viewer.onRestoreFile = { [weak self] file in self?.restore(v, file: file) }
        if diffViewer == nil {
            diffViewer = viewer
            editorStack.removeFromSuperview()
            pin(viewer, in: editorHost)
        }
        render(files.contains(current?.path ?? "") ? current!.path : files[0])
    }

    private func closeDiff() {
        diffViewer?.removeFromSuperview()
        diffViewer = nil
        pin(editorStack, in: editorHost)
        focusEditor()
    }

    func restore(_ v: TeXHistory.Version, file: String?) {
        guard let window else { return }
        let df = DateFormatter()
        df.dateStyle = .medium
        df.timeStyle = .short
        let name = v.label.map { "“\($0)”" } ?? df.string(from: v.date)
        let alert = NSAlert()
        alert.messageText = file.map { "Restore \($0) to \(name)?" } ?? "Restore the project to \(name)?"
        alert.informativeText = "Your current files are saved as a version first, so you can come back to them from History."
        alert.addButton(withTitle: "Restore")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            self.project.saveAll()
            _ = self.project.history.restore(v.id, files: file.map { [$0] })
            self.lastSnapshot = Date()
            _ = self.project.reloadExternalChanges()
            self.baseCache = [:]
            self.closeDiff()
            self.ruler.invalidate()
            self.sidebar.reload(files: self.project.files, current: self.current?.path, text: self.current?.storage.string)
            self.recomputeCurrentChanges()
            self.review.reload()
            self.compile()
        }
    }

    // MARK: Files changed outside the app

    private func poll() {
        let (reloaded, conflicts) = project.reloadExternalChanges()
        if !reloaded.isEmpty {
            for path in reloaded { project.buffers[path]?.undoManager.removeAllActions() }
            ruler.invalidate()
            updateHeader()
            sidebar.reload(files: project.files, current: current?.path, text: current?.storage.string)
            snapshot("Changed outside the editor: \(names(reloaded))")
            scheduleChanges()
            if autoCompile { compile() }
        }
        for path in conflicts where !conflictsShown.contains(path) {
            conflictsShown.insert(path)
            askAboutConflict(path)
        }
    }

    private func askAboutConflict(_ path: String) {
        guard let window, let b = project.buffers[path] else { return }
        let alert = NSAlert()
        alert.messageText = "\(path) changed on disk while you were editing it"
        alert.informativeText = "Another program (git, a script, or another editor) saved this file. Keep your version, or load the one on disk? Either way, both are kept in History."
        alert.addButton(withTitle: "Keep Mine")
        alert.addButton(withTitle: "Load Disk Version")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.conflictsShown.remove(path)
            if response == .alertSecondButtonReturn, let text = try? String(contentsOf: b.url, encoding: .utf8) {
                b.diskText = text
                self.project.replaceText(of: b, with: text)
            } else {
                self.project.saveAll()
            }
            self.snapshot("Resolved change to \(path)")
            self.updateHeader()
        }
    }

    // MARK: PDF → LaTeX

    /// Right-click items for the compiled PDF: edit or comment on selected text, search it, mark a reference.
    private func previewMenuItems(page: PDFPage, point: CGPoint) -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        func add(_ title: String, _ symbol: String, _ action: Selector, _ object: Any? = nil, tag: Int = 0) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            item.target = self
            item.representedObject = object
            item.tag = tag
            items.append(item)
        }
        let sel = preview.currentSelection
        let text = sel?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let sel, !text.isEmpty, sel.pages.contains(where: { $0 === page }) {
            add("Edit Text…", "pencil", #selector(menuEditFromPDF(_:)))
            add("Comment…", "text.bubble", #selector(menuCommentFromPDF(_:)))
            add("Show in Source", "chevron.left.forwardslash.chevron.right", #selector(menuShowInSource(_:)))
            items.append(.separator())
            let query = WebSearch.query(from: text)
            let short = query.count > 32 ? String(query.prefix(32)) + "…" : query
            if let link = WebSearch.link(in: query) { add("Open \(link.host ?? link.absoluteString)", "link", #selector(menuOpenBeside(_:)), link) }
            if let u = WebSearch.scholar(query) { add("Search Google Scholar for “\(short)”", "graduationcap", #selector(menuOpenBeside(_:)), u) }
            if let u = WebSearch.google(query) { add("Search Google for “\(short)”", "magnifyingglass", #selector(menuOpenBeside(_:)), u) }
        }
        if let doc = preview.document {
            let probe: CGRect
            if let sel, !text.isEmpty, sel.pages.contains(where: { $0 === page }) { probe = sel.bounds(for: page) } else { probe = CGRect(origin: point, size: .zero).insetBy(dx: -1, dy: -1) }
            if let ref = citations.reference(onPage: doc.index(for: page), intersecting: probe) {
                if !items.isEmpty { items.append(.separator()) }
                add("Mark Reference \(ref.label) as Verified", "checkmark.circle", #selector(menuMarkReference(_:)), ref.key, tag: 1)
                add("Mark Reference \(ref.label) as Suspicious", "exclamationmark.triangle", #selector(menuMarkReference(_:)), ref.key, tag: 2)
                if ref.status != .unchecked { add("Clear Mark on \(ref.label)", "xmark.circle", #selector(menuMarkReference(_:)), ref.key, tag: 0) }
                add("Look Up in Citations Panel", "sidebar.right", #selector(menuLookUpReference(_:)), ref.key)
            }
        }
        return items
    }

    @objc private func menuMarkReference(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        citations.mark(key: key, [VerifyStatus.unchecked, .verified, .suspicious][max(0, min(2, sender.tag))])
        preview.clearSelection()
    }

    @objc private func menuLookUpReference(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String, let ref = citations.refs.first(where: { $0.key == key }) else { return }
        showReview(.citations)
        if let url = ref.linkURL ?? WebSearch.scholar(ref.title) { citations.open(url, reference: key) }
    }

    @objc private func menuOpenBeside(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        showReview(.citations)
        citations.open(url)
    }

    /// Where a PDF selection comes from: its source file, the text of that file, and a window of lines around it.
    private func sourceOf(_ sel: PDFSelection) -> (path: String, line: Int, window: NSRange, text: String)? {
        guard let sync, let doc = preview.document, let page = sel.pages.first,
              let first = sel.selectionsByLine().first?.bounds(for: page),
              let hit = sync.inverse(page: doc.index(for: page), point: CGPoint(x: first.midX, y: first.midY)) else { return nil }
        let url = URL(fileURLWithPath: hit.file)
        if url.pathExtension == "bbl" {
            openBibEntry(bbl: url, line: hit.line)
            return nil
        }
        let rel = project.relative(url)
        guard let buffer = project.buffer(for: rel) else { return nil }
        let text = buffer.storage.string
        let ns = text as NSString
        var starts = [0]
        for (i, ch) in text.utf16.enumerated() where ch == 10 { starts.append(i + 1) }
        let lo = starts[max(0, min(starts.count - 1, hit.line - 26))]
        let hi = hit.line + 25 < starts.count ? starts[hit.line + 25] : ns.length
        return (rel, hit.line, NSRange(location: lo, length: hi - lo), text)
    }

    /// Bibliography text comes from refs.bib through the .bbl; open the entry it came from.
    private func openBibEntry(bbl: URL, line: Int) {
        guard let text = try? String(contentsOf: bbl, encoding: .utf8) else { return }
        let lines = text.components(separatedBy: "\n").prefix(line)
        let re = try! NSRegularExpression(pattern: #"\\bibitem(?:\[[^\n]*)?\{([^}]+)\}"#)
        var key: String?
        for l in lines.reversed() {
            if let m = re.firstMatch(in: l, range: NSRange(location: 0, length: (l as NSString).length)) {
                key = (l as NSString).substring(with: m.range(at: 1))
                break
            }
            if l.contains("\\bibitem") { break }
        }
        let bibs = project.files.filter { $0.hasSuffix(".bib") }
        for bib in bibs {
            guard let key, let b = project.buffer(for: bib) else { continue }
            let ns = b.storage.string as NSString
            let r = ns.range(of: "{\(key),")
            if r.location != NSNotFound {
                let lineNo = ns.substring(to: r.location).reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
                open(path: bib, line: lineNo)
                return
            }
        }
        NSSound.beep()
    }

    @objc private func menuEditFromPDF(_ sender: Any?) {
        guard let sel = preview.currentSelection?.copy() as? PDFSelection, let page = sel.pages.first, let text = sel.string else { return }
        let editor = CommentEditor(text: TeXSourceMap.cleanPDFText(text), heading: "Edit text — the change is made in your LaTeX", primary: "Apply", secondary: "Cancel")
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = editor
        editor.onDone = { [weak self, weak popover, weak editor] in
            popover?.close()
            guard let self, let editor else { return }
            self.applyPDFEdit(sel, newText: editor.text)
        }
        editor.onDelete = { [weak popover] in popover?.close() }
        editPopover = popover
        popover.show(relativeTo: preview.convert(sel.bounds(for: page), from: page), of: preview, preferredEdge: .maxX)
    }

    func applyPDFEdit(_ sel: PDFSelection, newText: String) {
        guard let src = sourceOf(sel), let old = sel.string else { return }
        if TeXSourceMap.cleanPDFText(old) == TeXSourceMap.cleanPDFText(newText) { return }
        let context = (sel.copy() as? PDFSelection).map { s -> String in s.extendForLineBoundaries(); return s.string ?? old } ?? old
        let window = (src.text as NSString).substring(with: src.window)
        switch TeXSourceMap.edits(context: context, selection: old, replacement: newText, source: window) {
        case .failure(let error):
            let alert = NSAlert()
            alert.messageText = "Couldn't make this change from the PDF"
            alert.informativeText = error.description
            alert.addButton(withTitle: "Show in Source")
            alert.addButton(withTitle: "Cancel")
            if let window = self.window {
                alert.beginSheetModal(for: window) { [weak self] r in
                    if r == .alertFirstButtonReturn { self?.open(path: src.path, line: src.line) }
                }
            }
        case .success(let edits):
            open(path: src.path)
            guard let um = current?.undoManager else { return }
            um.beginUndoGrouping()
            var last: NSRange?
            for e in edits {
                let r = NSRange(location: src.window.location + e.range.location, length: e.range.length)
                guard NSMaxRange(r) <= textView.string.utf16.count, textView.shouldChangeText(in: r, replacementString: e.text) else { continue }
                textView.replaceCharacters(in: r, with: e.text)
                textView.didChangeText()
                last = NSRange(location: r.location, length: (e.text as NSString).length)
            }
            um.endUndoGrouping()
            um.setActionName("Edit from PDF")
            if let last {
                textView.setSelectedRange(last)
                textView.centerOn(last)
                if last.length > 0 { textView.showFindIndicator(for: last) }
            }
            recompile(nil)
        }
    }

    /// The source range a PDF selection came from, or nil.
    private func sourceRange(of sel: PDFSelection) -> (path: String, range: NSRange)? {
        guard let src = sourceOf(sel), let text = sel.string else { return nil }
        let context = (sel.copy() as? PDFSelection).map { s -> String in s.extendForLineBoundaries(); return s.string ?? text } ?? text
        let window = (src.text as NSString).substring(with: src.window)
        guard let r = TeXSourceMap.sourceRange(context: context, selection: text, in: window) else { return nil }
        return (src.path, NSRange(location: src.window.location + r.location, length: r.length))
    }

    @objc private func menuCommentFromPDF(_ sender: Any?) {
        guard let sel = preview.currentSelection else { return }
        guard let found = sourceRange(of: sel) else {
            let alert = NSAlert()
            alert.messageText = "Couldn't find this text in your LaTeX"
            alert.informativeText = "It may come from a macro, a table generated by a script, or the bibliography."
            alert.runModal()
            return
        }
        open(path: found.path)
        textView.setSelectedRange(found.range)
        textView.centerOn(found.range)
        addComment(nil)
    }

    @objc private func menuShowInSource(_ sender: Any?) {
        guard let sel = preview.currentSelection else { return }
        if let found = sourceRange(of: sel) {
            open(path: found.path)
            textView.setSelectedRange(found.range)
            textView.centerOn(found.range)
            textView.showFindIndicator(for: found.range)
        } else if let src = sourceOf(sel) {
            open(path: src.path, line: src.line)
        }
    }

    /// Yellow highlights in the PDF for open comments; clicking one opens it.
    private func refreshCommentOverlays() {
        preview.removeOverlays(TeXPreviewView.commentOverlay)
        commentOverlayIDs = [:]
        guard let doc = preview.document else { return }
        for c in project.comments.comments where !c.resolved && c.length > 0 {
            let words = TeXSourceMap.sourceTokens(c.anchor).filter { $0.text.first?.isLetter == true }
            guard !words.isEmpty else { continue }
            let phrase = words.prefix(4).map(\.text).joined(separator: " ")
            let found = doc.findString(phrase, withOptions: [.caseInsensitive])
            var hint: Int?
            if let sync, let text = project.buffers[c.file]?.storage.string ?? (try? String(contentsOf: project.url(for: c.file), encoding: .utf8)) {
                let line = (text as NSString).substring(to: min(c.location, (text as NSString).length)).reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
                hint = sync.forward(file: project.url(for: c.file).path, line: line)?.page
            }
            guard let sel = found.first(where: { s in hint == nil || s.pages.first.map { doc.index(for: $0) } == hint }) ?? found.first else { continue }
            let visible = words.map(\.text.count).reduce(0, +) + words.count - 1
            if visible > phrase.count { sel.extend(atEnd: visible - phrase.count) }
            for (a, page) in Annot.markup(.highlight, selection: sel, color: Palette.yellow) {
                a.userName = TeXPreviewView.commentOverlay
                a.contents = c.text
                page.addAnnotation(a)
                commentOverlayIDs[ObjectIdentifier(a)] = c.id
            }
        }
    }

    // MARK: Citations in the workspace

    private func configureCitations() {
        citations.pdfView = preview
        citations.documentURL = { [weak self] in self.map { $0.project.url(for: $0.project.mainFile) } }
        citations.markWriter = { [weak self] remove, add, _ in
            for (a, p) in remove { p.removeAnnotation(a) }
            for (a, p) in add {
                a.userName = TeXPreviewView.citationOverlay
                p.addAnnotation(a)
            }
            self?.preview.needsDisplay = true
        }
        citations.onMark = { [weak self] ref, status in
            guard let self, let key = self.bibKey(for: ref) else { return }
            self.setVerified(key, status == .verified)
        }
        citations.externalStatus = { [weak self] ref in
            guard let self, let key = self.bibKey(for: ref), self.verifiedKeys.contains(key) else { return nil }
            return .verified
        }
        review.citations = citations
    }

    private static func norm(_ s: String) -> String {
        s.decomposedStringWithCompatibilityMapping.lowercased().unicodeScalars
            .filter { CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789").contains($0) }
            .map(String.init).joined()
    }

    /// Titles of the compiled bibliography (.bbl), to match references in the PDF to their bib keys.
    private func loadBibliography() {
        verifiedKeys = readVerifiedKeys()
        let bbl = project.buildDir.appendingPathComponent((project.mainFile as NSString).deletingPathExtension + ".bbl")
        guard let text = try? String(contentsOf: bbl, encoding: .utf8) else { bibTitles = []; return }
        let ns = text as NSString
        let re = try! NSRegularExpression(pattern: #"\\bibitem\s*(?:\[(?:[^\[\]]|\[[^\]]*\])*\])?\s*\{([^}]+)\}"#)
        let matches = re.matches(in: text, range: NSRange(location: 0, length: ns.length))
        bibTitles = matches.enumerated().map { i, m in
            let end = i + 1 < matches.count ? matches[i + 1].range.location : ns.length
            let body = ns.substring(with: NSRange(location: NSMaxRange(m.range), length: end - NSMaxRange(m.range)))
            let blocks = body.components(separatedBy: "\\newblock")
            let title = blocks.count > 1 ? blocks[1] : body
            let plain = title.replacingOccurrences(of: #"\\[A-Za-z]+"#, with: "", options: .regularExpression)
            return (ns.substring(with: m.range(at: 1)), Self.norm(plain))
        }
    }

    private func bibKey(for ref: Reference) -> String? {
        let text = Self.norm(ref.text)
        return bibTitles.first { $0.norm.count >= 10 && text.contains($0.norm) }?.key
    }

    private var verifiedKeysURL: URL { project.root.appendingPathComponent("review/verified_keys.json") }

    private func readVerifiedKeys() -> Set<String> {
        guard let data = try? Data(contentsOf: verifiedKeysURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let keys = root["keys"] as? [String: Any] else { return [] }
        return Set(keys.keys)
    }

    /// Records a verification in review/verified_keys.json when the project keeps one (your build re-highlights
    /// those references in main.pdf), written in the same layout as Python's json.dump(indent=1).
    private func setVerified(_ key: String, _ on: Bool) {
        guard let data = try? Data(contentsOf: verifiedKeysURL), let original = String(data: data, encoding: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any], root.count == 1,
              var keys = root["keys"] as? [String: Any] else { return }
        var order: [String] = []
        let re = try! NSRegularExpression(pattern: #"^  "((?:[^"\\]|\\.)*)": \{"#, options: [.anchorsMatchLines])
        for m in re.matches(in: original, range: NSRange(location: 0, length: (original as NSString).length)) {
            order.append((original as NSString).substring(with: m.range(at: 1)))
        }
        for k in keys.keys where !order.contains(k) { order.append(k) }
        if on {
            guard keys[key] == nil else { return }
            keys[key] = ["source": "QuickPDF"]
            order.append(key)
        } else {
            guard keys[key] != nil else { return }
            keys[key] = nil
            order.removeAll { $0 == key }
        }
        func json(_ v: Any) -> String {
            String(data: (try? JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data(), encoding: .utf8) ?? "\"\""
        }
        let entries = order.compactMap { k -> String? in
            guard let v = keys[k] as? [String: Any] else { return nil }
            let fields = v.keys.sorted().map { "   \(json($0)): \(json(v[$0]!))" }.joined(separator: ",\n")
            return "  \(json(k)): {\n\(fields)\n  }"
        }
        var out = entries.isEmpty ? "{\n \"keys\": {}\n}" : "{\n \"keys\": {\n" + entries.joined(separator: ",\n") + "\n }\n}"
        if original.hasSuffix("\n") { out += "\n" }
        try? out.write(to: verifiedKeysURL, atomically: true, encoding: .utf8)
        verifiedKeys = Set(keys.keys)
    }

    // MARK: Menu actions

    @objc func showReviewTab(_ sender: NSMenuItem) { toggleReview(TeXReviewController.Tab(rawValue: sender.tag) ?? .comments) }
    @objc private func toolbarReview(_ sender: NSToolbarItem) { toggleReview(TeXReviewController.Tab(rawValue: sender.tag) ?? .comments) }

    private func toggleReview(_ tab: TeXReviewController.Tab) {
        if !reviewItem.isCollapsed && review.tab == tab {
            reviewItem.animator().isCollapsed = true
        } else {
            showReview(tab)
        }
    }

    func showReview(_ tab: TeXReviewController.Tab) {
        reviewItem.isCollapsed = false
        review.show(tab)
        let sv = split.splitView
        sv.layoutSubtreeIfNeeded()
        let width: CGFloat = tab == .citations ? 620 : 340
        if review.view.frame.width < width - 1 || (tab != .citations && review.view.frame.width > 560) {
            sv.setPosition(sv.bounds.width - width - sv.dividerThickness, ofDividerAt: split.splitViewItems.count - 2)
        }
    }

    @objc func goToLine(_ sender: Any?) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Go to Line"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: "Go")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] r in
            if r == .alertFirstButtonReturn, let n = Int(field.stringValue.trimmingCharacters(in: .whitespaces)) { self?.goTo(line: n) }
        }
    }

    @objc func editorFontBigger(_ sender: Any?) { setFontSize(TeXHighlighter.fontSize + 1) }
    @objc func editorFontSmaller(_ sender: Any?) { setFontSize(max(9, TeXHighlighter.fontSize - 1)) }

    private func setFontSize(_ size: CGFloat) {
        TeXHighlighter.fontSize = size
        UserDefaults.standard.set(Double(size), forKey: "TeXFontSize")
        for b in project.buffers.values { TeXHighlighter.highlight(b.storage, in: NSRange(location: 0, length: b.storage.length)) }
        textView.typingAttributes = TeXHighlighter.base
        ruler.invalidate()
        refreshDecorations()
    }

    @objc func qpZoomIn(_ sender: Any?) { preview.zoomIn(nil) }
    @objc func qpZoomOut(_ sender: Any?) { preview.zoomOut(nil) }
    @objc func qpActualSize(_ sender: Any?) { preview.scaleFactor = 1 }
    @objc func qpZoomToFit(_ sender: Any?) { preview.autoScales = true }

    @objc private func autoCompileToggled() { autoCompile = autoCompileBox.state == .on }

    // MARK: Window

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let saved = project.saveAll()
        if !saved.isEmpty { _ = project.history.snapshot("Saved \(names(saved))") }
        return true
    }

    func windowWillClose(_ notification: Notification) {
        pollTimer?.invalidate()
        compiler.cancel()
        onClose?()
    }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .texCompile, .texStatus, .flexibleSpace, .texAuto, .texSync,
         .inspectorTrackingSeparator, .texComments, .texChanges, .texHistory, .texCitations]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.space]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        func symbol(_ name: String, _ label: String, _ tip: String, _ action: Selector, tag: Int = 0) -> NSToolbarItem {
            item.image = NSImage(systemSymbolName: name, accessibilityDescription: label)
            item.label = label
            item.toolTip = tip
            item.target = self
            item.action = action
            item.tag = tag
            item.isBordered = true
            return item
        }
        switch id {
        case .texCompile: return symbol("play.fill", "Recompile", "Save and recompile (⌘S or ⌘↩)", #selector(recompile(_:)))
        case .texSync: return symbol("doc.text.magnifyingglass", "Show in PDF", "Show the cursor's line in the PDF (⇧⌘J). Double-click the PDF to jump back.", #selector(showInPDF(_:)))
        case .texComments: return symbol("text.bubble", "Comments", "Comments (⌥⌘M to add)", #selector(toolbarReview(_:)), tag: 0)
        case .texChanges: return symbol("plusminus", "Changes", "Tracked changes", #selector(toolbarReview(_:)), tag: 1)
        case .texHistory: return symbol("clock.arrow.circlepath", "History", "Version history", #selector(toolbarReview(_:)), tag: 2)
        case .texCitations: return symbol("checkmark.seal", "Citations", "Check citations (right-click a reference in the PDF to mark it)", #selector(toolbarReview(_:)), tag: 3)
        case .texStatus:
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.isDisplayedWhenStopped = false
            let stack = NSStackView(views: [spinner, statusLabel])
            stack.spacing = 6
            statusLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
            item.view = stack
            item.label = "Status"
            return item
        case .texAuto:
            autoCompileBox.state = autoCompile ? .on : .off
            autoCompileBox.target = self
            autoCompileBox.action = #selector(autoCompileToggled)
            autoCompileBox.toolTip = "Recompile automatically after each autosave"
            item.view = autoCompileBox
            item.label = "Auto-compile"
            return item
        default:
            return nil
        }
    }
}
