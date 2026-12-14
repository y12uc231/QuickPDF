import AppKit
import PDFKit
import WebKit

enum LookupSource: Int, CaseIterable {
    case link, scholar, semantic, google

    var title: String { ["Link", "Scholar", "Semantic", "Google"][rawValue] }
    var hint: String {
        ["The DOI, arXiv ID or URL in the reference (or, if it has none, the paper Check All found)",
         "Google Scholar search for the title", "Semantic Scholar search for the title", "Google search for the exact title"][rawValue]
    }
}

/// Builds lookup URLs for selected text or references.
enum WebSearch {
    private static func encode(_ q: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?#")
        return String(q.prefix(300)).addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    static func scholar(_ q: String) -> URL? { URL(string: "https://scholar.google.com/scholar?q=\(encode(q))") }
    static func semantic(_ q: String) -> URL? { URL(string: "https://www.semanticscholar.org/search?q=\(encode(q))") }
    static func google(_ q: String, exact: Bool = false) -> URL? {
        URL(string: "https://www.google.com/search?q=" + (exact ? "%22\(encode(q))%22" : encode(q)))
    }

    /// A DOI, arXiv ID or URL mentioned in the text, as a web address.
    static func link(in text: String) -> URL? {
        if let doi = ReferenceExtractor.findDOI(text) { return URL(string: "https://doi.org/\(doi)") }
        if let id = ReferenceExtractor.findArxiv(text) { return URL(string: "https://arxiv.org/abs/\(id)") }
        return ReferenceExtractor.findURL(text)
    }

    /// Selected PDF text as a search query: lines joined, hyphenation undone, labels like "[12]" dropped.
    static func query(from selection: String) -> String {
        let lines = selection.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return ReferenceExtractor.fixAccents(ReferenceExtractor.join(lines))
            .replacingOccurrences(of: #"^\[[^\]]{1,12}\]\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}

/// Table that hands single key presses to its owner (verdict keys, Delete).
final class KeyTableView: NSTableView {
    var onKey: ((String) -> Bool)?

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
           let c = event.charactersIgnoringModifiers?.lowercased(), onKey?(c) == true { return }
        super.keyDown(with: event)
    }
}

/// Lists the paper's references with a browser beside them for checking each one is real.
final class CitationsController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, WKNavigationDelegate, WKUIDelegate, NSSplitViewDelegate {
    weak var pdfView: PDFView?
    /// Draws marks somewhere other than the PDF's own annotations (the LaTeX workspace overlays them).
    var markWriter: ((_ remove: [PageAnnotation], _ add: [PageAnnotation], _ name: String) -> Void)?
    /// Called after a reference is marked, e.g. to record it in the project.
    var onMark: ((Reference, VerifyStatus) -> Void)?
    /// A status known from outside this panel, such as the project's verified-keys file.
    var externalStatus: ((Reference) -> VerifyStatus?)?
    var documentURL: () -> URL? = { nil }

    private(set) var refs: [Reference] = []
    private var records: [String: CitationRecord] = [:]
    private var rows: [Int] = []
    private var checking: Set<String> = []
    private var checkTask: Task<Void, Never>?
    private weak var scannedDocument: PDFDocument?
    private var shownKey: String?
    private var source = LookupSource(rawValue: UserDefaults.standard.integer(forKey: "CitationLookupSource")) ?? .link

    private let table = KeyTableView()
    private let countLabel = NSTextField(labelWithString: "")
    private let progressLabel = NSTextField(labelWithString: "")
    private let checkButton = NSButton()
    private let moreButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private let filter = NSSegmentedControl(labels: ["All", "To review", "Flagged"], trackingMode: .selectOne, target: nil, action: nil)
    private let emptyLabel = NSTextField(wrappingLabelWithString: "")
    private let refText = NSTextField(wrappingLabelWithString: "")
    private let sourceControl = NSSegmentedControl(labels: LookupSource.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
    private let backButton = NSButton()
    private let forwardButton = NSButton()
    private let openButton = NSButton()
    private let webContainer = NSView()
    private let placeholder = NSTextField(labelWithString: "Select a citation to look it up")
    private let split = NSSplitView()
    private var webView: WKWebView?
    private var didSetDivider = false

    // MARK: Layout

    override func loadView() {
        let title = NSTextField(labelWithString: "Citations")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        countLabel.textColor = .secondaryLabelColor
        progressLabel.textColor = .secondaryLabelColor
        progressLabel.font = .systemFont(ofSize: 11)
        progressLabel.lineBreakMode = .byTruncatingTail
        progressLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        configure(checkButton, title: "Check All", symbol: "sparkle.magnifyingglass", action: #selector(checkAll))
        checkButton.toolTip = "Look up every reference in Crossref, OpenAlex and arXiv (sends the reference text to those services)"
        moreButton.bezelStyle = .push
        moreButton.addItem(withTitle: "")
        moreButton.item(at: 0)?.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "More")
        for (t, sel) in [("Re-check All", #selector(recheckAll)),
                         ("Copy Report", #selector(copyReport)), ("Reset Marks…", #selector(resetMarks)),
                         ("-", nil), ("OpenAlex API Key…", #selector(setOpenAlexKey)), ("Rescan References", #selector(rescan))] as [(String, Selector?)] {
            if t == "-" { moreButton.menu?.addItem(.separator()); continue }
            let item = NSMenuItem(title: t, action: sel, keyEquivalent: "")
            item.target = self
            moreButton.menu?.addItem(item)
        }
        let header = NSStackView(views: [title, countLabel, progressLabel, NSView(), checkButton, moreButton])
        header.orientation = .horizontal
        header.spacing = 6

        filter.selectedSegment = 1
        filter.target = self
        filter.action = #selector(filterChanged)
        filter.controlSize = .small

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ref"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .inset
        table.rowHeight = 62
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.onKey = { [weak self] key in self?.handleKey(key) ?? false }
        let tableScroll = NSScrollView()
        tableScroll.documentView = table
        tableScroll.hasVerticalScroller = true
        tableScroll.drawsBackground = false

        emptyLabel.alignment = .center
        emptyLabel.textColor = .secondaryLabelColor

        let top = NSView()
        for v in [header, filter, tableScroll, emptyLabel] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            top.addSubview(v)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: top.topAnchor, constant: 8),
            header.leadingAnchor.constraint(equalTo: top.leadingAnchor, constant: 14),
            header.trailingAnchor.constraint(equalTo: top.trailingAnchor, constant: -10),
            filter.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            filter.leadingAnchor.constraint(equalTo: top.leadingAnchor, constant: 14),
            tableScroll.topAnchor.constraint(equalTo: filter.bottomAnchor, constant: 6),
            tableScroll.leadingAnchor.constraint(equalTo: top.leadingAnchor),
            tableScroll.trailingAnchor.constraint(equalTo: top.trailingAnchor),
            tableScroll.bottomAnchor.constraint(equalTo: top.bottomAnchor),
            {
                // A wish, not a rule: a hard minimum here squashed the filter buttons to zero height.
                let c = tableScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 240)
                c.priority = .defaultLow
                return c
            }(),
            emptyLabel.centerYAnchor.constraint(equalTo: tableScroll.centerYAnchor),
            emptyLabel.leadingAnchor.constraint(equalTo: top.leadingAnchor, constant: 24),
            emptyLabel.trailingAnchor.constraint(equalTo: top.trailingAnchor, constant: -24),
        ])

        refText.font = .systemFont(ofSize: 11)
        refText.textColor = .secondaryLabelColor
        refText.isSelectable = true
        refText.maximumNumberOfLines = 4
        refText.cell?.truncatesLastVisibleLine = true
        refText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        sourceControl.target = self
        sourceControl.action = #selector(sourceChanged)
        sourceControl.controlSize = .small
        for s in LookupSource.allCases { sourceControl.setToolTip(s.hint, forSegment: s.rawValue) }
        configure(backButton, title: nil, symbol: "chevron.left", action: #selector(goBack))
        configure(forwardButton, title: nil, symbol: "chevron.right", action: #selector(goForward))
        configure(openButton, title: nil, symbol: "safari", action: #selector(openInBrowser))
        openButton.toolTip = "Open in your browser (O)"
        let sourceBar = NSStackView(views: [sourceControl, NSView(), backButton, forwardButton, openButton])
        sourceBar.orientation = .horizontal
        sourceBar.spacing = 4

        placeholder.textColor = .tertiaryLabelColor
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        webContainer.addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.centerXAnchor.constraint(equalTo: webContainer.centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: webContainer.centerYAnchor),
        ])

        let legit = NSButton()
        configure(legit, title: "Verified", symbol: "checkmark.circle.fill", action: #selector(markLegit))
        legit.contentTintColor = .systemGreen
        legit.toolTip = "Title and authors check out: mark it green in the PDF and go to the next one (Y)"
        let suspicious = NSButton()
        configure(suspicious, title: "Suspicious", symbol: "exclamationmark.triangle.fill", action: #selector(markSuspicious))
        suspicious.contentTintColor = .systemOrange
        suspicious.toolTip = "Couldn't confirm it: mark it red in the PDF and go to the next one (X)"
        let skip = NSButton()
        configure(skip, title: "Next", symbol: "arrow.down", action: #selector(selectNext))
        let keysHint = NSTextField(labelWithString: "Y verified · X suspicious · U clear · ↑↓ move")
        keysHint.font = .systemFont(ofSize: 10)
        keysHint.textColor = .tertiaryLabelColor
        let actions = NSStackView(views: [legit, suspicious, skip, NSView(), keysHint])
        actions.orientation = .horizontal
        actions.spacing = 6

        let bottom = NSView()
        for v in [refText, sourceBar, webContainer, actions] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            bottom.addSubview(v)
        }
        NSLayoutConstraint.activate([
            refText.topAnchor.constraint(equalTo: bottom.topAnchor, constant: 8),
            refText.leadingAnchor.constraint(equalTo: bottom.leadingAnchor, constant: 14),
            refText.trailingAnchor.constraint(equalTo: bottom.trailingAnchor, constant: -14),
            actions.topAnchor.constraint(equalTo: refText.bottomAnchor, constant: 8),
            actions.leadingAnchor.constraint(equalTo: bottom.leadingAnchor, constant: 10),
            actions.trailingAnchor.constraint(equalTo: bottom.trailingAnchor, constant: -10),
            sourceBar.topAnchor.constraint(equalTo: actions.bottomAnchor, constant: 8),
            sourceBar.leadingAnchor.constraint(equalTo: bottom.leadingAnchor, constant: 10),
            sourceBar.trailingAnchor.constraint(equalTo: bottom.trailingAnchor, constant: -10),
            webContainer.topAnchor.constraint(equalTo: sourceBar.bottomAnchor, constant: 6),
            webContainer.leadingAnchor.constraint(equalTo: bottom.leadingAnchor),
            webContainer.trailingAnchor.constraint(equalTo: bottom.trailingAnchor),
            webContainer.bottomAnchor.constraint(equalTo: bottom.bottomAnchor),
        ])

        for v in [header, filter] as [NSView] { v.setContentCompressionResistancePriority(.required, for: .vertical) }
        split.isVertical = false
        split.dividerStyle = .thin
        split.delegate = self
        split.addArrangedSubview(top)
        split.addArrangedSubview(bottom)
        split.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
        split.setHoldingPriority(.defaultLow, forSubviewAt: 1)
        split.translatesAutoresizingMaskIntoConstraints = false

        let root = NSView()
        root.addSubview(split)
        NSLayoutConstraint.activate([
            split.topAnchor.constraint(equalTo: root.topAnchor),
            split.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            split.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: root.trailingAnchor),
        ])
        view = root
        updateNavButtons()
    }

    private func configure(_ b: NSButton, title: String?, symbol: String, action: Selector) {
        b.bezelStyle = title == nil ? .texturedRounded : .push
        b.title = title ?? ""
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        b.imagePosition = title == nil ? .imageOnly : .imageLeading
        b.controlSize = .small
        b.target = self
        b.action = action
        b.refusesFirstResponder = true
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if table.selectedRow < 0, !rows.isEmpty { select(row: 0) }
        giveListRoom()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        if !didSetDivider, split.bounds.height > 300 {
            didSetDivider = true
            giveListRoom()
        }
    }

    /// The list (with its header and filter) and the browser each keep a usable height.
    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        max(proposedMinimumPosition, 200)
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        min(proposedMaximumPosition, splitView.bounds.height - 240)
    }

    /// About half the panel for the list, so more than a row or two is visible.
    private func giveListRoom() {
        guard split.bounds.height > 300, let top = split.arrangedSubviews.first, top.frame.height < split.bounds.height * 0.4 else { return }
        split.setPosition(max(320, split.bounds.height * 0.5), ofDividerAt: 0)
    }

    // MARK: Scanning

    func scanIfNeeded() {
        guard let doc = pdfView?.document, doc !== scannedDocument else { return }
        rescan()
    }

    @objc func rescan() {
        loadViewIfNeeded()
        guard let doc = pdfView?.document else { return }
        scannedDocument = doc
        let found = ReferenceExtractor.extract(from: doc)
        // A recompile with the same references keeps lookups running and the list where it was.
        if Set(found.map(\.key)) != Set(refs.map(\.key)) {
            checkTask?.cancel()
            checkTask = nil
            checking = []
        }
        let previous = shownKey
        let hadList = !refs.isEmpty
        refs = found
        records = CitationStore.load(for: documentURL())
        // References not seen before, once a list already existed, are new citations to review.
        let knownBefore = hadList || !records.isEmpty
        var added = false
        for r in refs where records[r.key] == nil {
            records[r.key] = CitationRecord(firstSeen: knownBefore ? Date() : nil)
            added = true
        }
        if let externalStatus {
            for r in refs where (records[r.key]?.status ?? .unchecked) == .unchecked {
                if let s = externalStatus(r) { records[r.key, default: CitationRecord()].status = s }
            }
        }
        for r in refs {
            let notes = markers(for: r, in: doc).compactMap { $0.annotation.contents }
            if notes.contains(where: { $0.hasPrefix(Self.verifiedNote) }) { records[r.key, default: CitationRecord()].status = .verified }
            if notes.contains(where: { $0.hasPrefix(Self.suspiciousNote) }) { records[r.key, default: CitationRecord()].status = .suspicious }
        }
        if added { save() }
        applyFilter(keeping: previous)
        if table.selectedRow < 0 {
            shownKey = nil
            if !rows.isEmpty, view.window != nil { select(row: 0) }
        }
        if markWriter != nil { reapplyMarks() }
        updateCounts()
    }

    private func save() { CitationStore.save(records, for: documentURL()) }

    func record(for ref: Reference) -> CitationRecord? { records[ref.key] }
    var isChecking: Bool { checkTask != nil }

    // MARK: Filtering & counts

    private func isFlagged(_ r: Reference) -> Bool {
        let rec = records[r.key]
        if rec?.status == .suspicious { return true }
        guard rec?.status != .verified, let v = rec?.check?.verdict else { return false }
        return v == .noMatch || v == .partial
    }

    private func passes(_ r: Reference) -> Bool {
        switch filter.selectedSegment {
        case 1: return (records[r.key]?.status ?? .unchecked) == .unchecked
        case 2: return isFlagged(r)
        default: return true
        }
    }

    func isNew(_ r: Reference) -> Bool {
        records[r.key]?.firstSeen != nil && (records[r.key]?.status ?? .unchecked) == .unchecked
    }

    private func applyFilter(keeping key: String?) {
        rows = refs.indices.filter { passes(refs[$0]) }
        if filter.selectedSegment == 1 {
            rows.sort { (isNew(refs[$0]) ? 0 : 1, $0) < (isNew(refs[$1]) ? 0 : 1, $1) }
        }
        table.reloadData()
        if refs.isEmpty {
            emptyLabel.stringValue = "No reference list found.\n\nQuickPDF looks for a “References” or “Bibliography” heading."
        } else {
            emptyLabel.stringValue = ["", "Nothing left to review: all \(refs.count) references are marked.", "Nothing flagged."][filter.selectedSegment]
        }
        emptyLabel.isHidden = !rows.isEmpty
        if let key, let row = rows.firstIndex(where: { refs[$0].key == key }) {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
    }

    @objc private func filterChanged() {
        applyFilter(keeping: shownKey)
        if table.selectedRow < 0, !rows.isEmpty { select(row: 0) }
    }

    private func updateCounts() {
        countLabel.stringValue = refs.isEmpty ? "" : "\(refs.count)"
        let verified = refs.filter { records[$0.key]?.status == .verified }.count
        let suspicious = refs.filter { records[$0.key]?.status == .suspicious }.count
        let notFound = refs.filter { records[$0.key]?.check?.verdict == .noMatch }.count
        var parts = ["\(verified) ✓", "\(suspicious) ⚠"]
        if notFound > 0 { parts.append("\(notFound) not found") }
        if !checking.isEmpty { parts.insert("checking \(refs.count - checking.count)/\(refs.count)…", at: 0) }
        progressLabel.stringValue = refs.isEmpty ? "" : parts.joined(separator: " · ")
        checkButton.title = checkTask == nil ? "Check All" : "Stop"
        let toReview = refs.filter { (records[$0.key]?.status ?? .unchecked) == .unchecked }.count
        let newCount = refs.filter(isNew).count
        filter.setLabel("All \(refs.count)", forSegment: 0)
        filter.setLabel("To review \(toReview)" + (newCount > 0 ? " (\(newCount) new)" : ""), forSegment: 1)
        filter.setLabel("Flagged \(refs.filter(isFlagged).count)", forSegment: 2)
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("citation")
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? CitationCell ?? {
            let c = CitationCell()
            c.identifier = id
            return c
        }()
        let ref = refs[rows[row]]
        cell.isNew = isNew(ref)
        cell.configure(ref, record: records[ref.key], checking: checking.contains(ref.key))
        let key = ref.key
        cell.onToggle = { [weak self] in
            guard let self else { return }
            self.mark(key: key, self.records[key]?.status == .verified ? .unchecked : .verified)
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) { showSelected() }

    private var selectedRef: Reference? {
        rows.indices.contains(table.selectedRow) ? refs[rows[table.selectedRow]] : nil
    }

    private func select(row: Int) {
        guard rows.indices.contains(row) else { return }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
        showSelected()
    }

    private func showDetails(_ ref: Reference) {
        shownKey = ref.key
        refText.stringValue = "\(ref.displayLabel) \(ref.text)"
        refText.toolTip = ref.text
        updateSourceControl(for: ref)
    }

    /// Shows any web page in the browser pane, selecting the reference it belongs to if there is one.
    func open(_ url: URL, reference key: String? = nil) {
        loadViewIfNeeded()
        if let row = rows.firstIndex(where: { refs[$0].key == key || refs[$0].url == url || refs[$0].linkURL == url }) {
            showDetails(refs[rows[row]])
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            table.scrollRowToVisible(row)
        }
        ensureWebView().load(URLRequest(url: url))
    }

    private func showSelected() {
        guard let ref = selectedRef, ref.key != shownKey else { return }
        showDetails(ref)
        load(ref)
        if let pdfView, let doc = pdfView.document, let sel = ref.selection(in: doc) {
            pdfView.setCurrentSelection(sel, animate: false)
            pdfView.go(to: sel)
        }
    }

    private func reloadRow(for key: String) {
        guard let row = rows.firstIndex(where: { refs[$0].key == key }) else { return }
        table.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 0))
    }

    // MARK: Verdicts

    private func handleKey(_ key: String) -> Bool {
        switch key {
        case "y": mark(.verified)
        case "x": mark(.suspicious)
        case "u": mark(.unchecked)
        case "o": openInBrowser()
        case "j", " ": selectNext()
        case "k": select(row: table.selectedRow - 1)
        default: return false
        }
        return true
    }

    @objc private func markLegit() { mark(.verified) }
    @objc private func markSuspicious() { mark(.suspicious) }
    @objc private func selectNext() { select(row: table.selectedRow + 1) }

    static let verifiedNote = "Citation verified ✓"
    static let suspiciousNote = "Citation could not be verified"

    /// The reference whose text lies under `rect` on a page (for right-clicks in the PDF).
    func reference(onPage page: Int, intersecting rect: CGRect) -> (key: String, label: String, status: VerifyStatus)? {
        scanIfNeeded()
        guard let r = refs.first(where: { $0.lines.contains { $0.page == page && $0.rect.insetBy(dx: -2, dy: -1).intersects(rect) } }) else { return nil }
        return (r.key, r.displayLabel, records[r.key]?.status ?? .unchecked)
    }

    /// Marks a reference without moving the list (right-click in the PDF, row checkbox).
    func mark(key: String, _ status: VerifyStatus) {
        guard let ref = refs.first(where: { $0.key == key }) else { return }
        apply(status, to: ref)
        applyFilter(keeping: shownKey)
        updateCounts()
    }

    private func apply(_ status: VerifyStatus, to ref: Reference) {
        records[ref.key, default: CitationRecord()].status = status
        save()
        syncPDFMark(ref, status)
        onMark?(ref, status)
    }

    /// Redraws every mark (after the PDF was recompiled and the old marks are gone).
    func reapplyMarks() {
        guard let doc = pdfView?.document else { return }
        for r in refs {
            let status = records[r.key]?.status ?? .unchecked
            if status != .unchecked, markers(for: r, in: doc).isEmpty { syncPDFMark(r, status) }
        }
    }

    private func markers(for ref: Reference, in doc: PDFDocument) -> [PageAnnotation] {
        var out: [PageAnnotation] = []
        for line in ref.lines {
            guard let page = doc.page(at: line.page) else { continue }
            for a in page.annotations where Annot.isKind(a, .highlight) && a.bounds.intersects(line.rect)
                && ((a.contents ?? "").hasPrefix(Self.verifiedNote) || (a.contents ?? "").hasPrefix(Self.suspiciousNote))
                && !out.contains(where: { $0.annotation === a }) {
                out.append((a, page))
            }
        }
        return out
    }

    /// Green highlight for verified, pink for suspicious, nothing when cleared.
    private func syncPDFMark(_ ref: Reference, _ status: VerifyStatus) {
        guard let pdfView, let doc = pdfView.document else { return }
        let old = markers(for: ref, in: doc)
        var new: [PageAnnotation] = []
        if status != .unchecked, let sel = ref.selection(in: doc) {
            let color = status == .verified ? NSColor(srgbRed: 0.55, green: 0.9, blue: 0.55, alpha: 1) : NSColor(srgbRed: 1, green: 0.6, blue: 0.6, alpha: 1)
            let note = status == .verified ? Self.verifiedNote : Self.suspiciousNote + (records[ref.key]?.check.map { ": \($0.detail)" } ?? ".")
            new = Annot.markup(.highlight, selection: sel, color: color)
            new.forEach { $0.annotation.contents = note }
        }
        let name = status == .verified ? "Mark Citation Verified" : (status == .suspicious ? "Mark Citation Suspicious" : "Clear Citation Mark")
        if let markWriter {
            markWriter(old, new, name)
        } else if let editor = pdfView as? EditorPDFView {
            if !old.isEmpty { editor.remove(old, name: name) }
            if !new.isEmpty { editor.add(new, name: name) }
        }
    }

    func mark(_ status: VerifyStatus) {
        guard let ref = selectedRef else { return }
        let row = table.selectedRow
        apply(status, to: ref)
        let stays = passes(ref)
        rows = refs.indices.filter { passes(refs[$0]) }
        table.reloadData()
        var next = status == .unchecked || !stays ? row : row + 1
        next = min(next, rows.count - 1)
        if next >= 0 {
            table.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
            table.scrollRowToVisible(next)
            showSelected()
        }
        updateCounts()
        view.window?.makeFirstResponder(table)
    }

    @objc private func resetMarks() {
        let alert = NSAlert()
        alert.messageText = "Clear all marks and lookup results for this document?"
        alert.addButton(withTitle: "Clear")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        for r in refs where (records[r.key]?.status ?? .unchecked) != .unchecked { syncPDFMark(r, .unchecked) }
        records = [:]
        save()
        applyFilter(keeping: shownKey)
        updateCounts()
    }

    // MARK: Automatic lookup

    @objc private func checkAll() {
        if checkTask != nil {
            checkTask?.cancel()
            checkTask = nil
            checking = []
            table.reloadData()
            updateCounts()
            return
        }
        let pending = refs.filter { records[$0.key]?.check == nil || records[$0.key]?.check?.verdict == .failed }
        runChecks(pending.isEmpty ? refs : pending)
    }

    @objc private func recheckAll() {
        checkTask?.cancel()
        checkTask = nil
        runChecks(refs)
    }

    func runChecks(_ todo: [Reference]) {
        guard !todo.isEmpty else { return }
        checking = Set(todo.map(\.key))
        table.reloadData()
        checkTask = Task { [weak self] in
            let ids = Array(Set(todo.compactMap(\.arxiv)))
            var known: [String: WorkCandidate?] = [:]
            if !ids.isEmpty, let found = try? await CitationChecker.arxivLookup(ids) {
                for id in ids { known[id] = found[id] }
            }
            let lookups = known
            await withTaskGroup(of: (String, CheckResult).self) { group in
                var queue = todo.makeIterator()
                for _ in 0..<4 {
                    guard let r = queue.next() else { break }
                    group.addTask { (r.key, await CitationChecker.check(r, arxivKnown: lookups)) }
                }
                while let (key, result) = await group.next() {
                    if Task.isCancelled { group.cancelAll(); break }
                    self?.finished(key, result)
                    if let r = queue.next() {
                        group.addTask { (r.key, await CitationChecker.check(r, arxivKnown: lookups)) }
                    }
                }
            }
            guard let self, !Task.isCancelled else { return }
            self.checkTask = nil
            self.checking = []
            self.updateCounts()
        }
        updateCounts()
    }

    private func finished(_ key: String, _ result: CheckResult) {
        checking.remove(key)
        records[key, default: CitationRecord()].check = result
        save()
        if filter.selectedSegment == 2 { applyFilter(keeping: shownKey) } else { reloadRow(for: key) }
        if key == shownKey, let ref = selectedRef { updateSourceControl(for: ref) }
        updateCounts()
    }

    @objc private func setOpenAlexKey() {
        let alert = NSAlert()
        alert.messageText = "OpenAlex API key"
        alert.informativeText = "Optional. Without a key, OpenAlex lookups share a small free daily budget with everyone on your network. Free keys: openalex.org/settings/api"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.stringValue = UserDefaults.standard.string(forKey: CitationChecker.openAlexKeyDefault) ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        UserDefaults.standard.set(field.stringValue.trimmingCharacters(in: .whitespaces), forKey: CitationChecker.openAlexKeyDefault)
    }

    // MARK: Reports

    func report() -> String {
        let name = documentURL()?.lastPathComponent ?? "Untitled"
        let verified = refs.filter { records[$0.key]?.status == .verified }
        let suspicious = refs.filter { records[$0.key]?.status == .suspicious }
        let unreviewedFlags = refs.filter { records[$0.key]?.status ?? .unchecked == .unchecked && isFlagged($0) }
        var out = "Citation check: \(name)\n\(refs.count) references, \(verified.count) verified, \(suspicious.count) suspicious, "
        out += "\(refs.count - verified.count - suspicious.count) not reviewed\n"
        func list(_ title: String, _ items: [Reference]) {
            guard !items.isEmpty else { return }
            out += "\n\(title)\n"
            for r in items {
                out += "\(r.displayLabel) \(r.text)\n"
                if let c = records[r.key]?.check { out += "    Lookup: \(c.detail)\n" }
            }
        }
        list("Suspicious:", suspicious)
        list("Not found by automatic lookup (not reviewed):", unreviewedFlags)
        return out
    }

    @objc private func copyReport() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report(), forType: .string)
    }

    // MARK: Browser

    private func query(for ref: Reference) -> String {
        ref.title.count >= 12 && ref.title.count <= 250 ? ref.title : String(ref.text.prefix(200))
    }

    private func url(for ref: Reference, _ s: LookupSource) -> URL? {
        let q = query(for: ref)
        switch s {
        case .link: return ref.linkURL ?? records[ref.key]?.check?.matchedURL.flatMap(URL.init(string:))
        case .scholar: return WebSearch.scholar(q)
        case .semantic: return WebSearch.semantic(q)
        case .google: return WebSearch.google(q, exact: true)
        }
    }

    private func effectiveSource(for ref: Reference) -> LookupSource {
        if url(for: ref, source) != nil { return source }
        return ref.linkURL != nil ? .link : .scholar
    }

    private func updateSourceControl(for ref: Reference) {
        for s in LookupSource.allCases { sourceControl.setEnabled(url(for: ref, s) != nil, forSegment: s.rawValue) }
        sourceControl.selectedSegment = effectiveSource(for: ref).rawValue
    }

    @objc private func sourceChanged() {
        source = LookupSource(rawValue: sourceControl.selectedSegment) ?? .scholar
        UserDefaults.standard.set(source.rawValue, forKey: "CitationLookupSource")
        if let ref = selectedRef { load(ref) }
        view.window?.makeFirstResponder(table)
    }

    private func load(_ ref: Reference) {
        guard let url = url(for: ref, effectiveSource(for: ref)) else { return }
        ensureWebView().load(URLRequest(url: url))
    }

    var currentURL: URL? { webView?.url }

    private func ensureWebView() -> WKWebView {
        if let webView { return webView }
        let wv = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        wv.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.allowsBackForwardNavigationGestures = true
        wv.translatesAutoresizingMaskIntoConstraints = false
        webContainer.addSubview(wv)
        NSLayoutConstraint.activate([
            wv.topAnchor.constraint(equalTo: webContainer.topAnchor),
            wv.bottomAnchor.constraint(equalTo: webContainer.bottomAnchor),
            wv.leadingAnchor.constraint(equalTo: webContainer.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: webContainer.trailingAnchor),
        ])
        placeholder.isHidden = true
        webView = wv
        return wv
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
        return nil
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { updateNavButtons() }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { updateNavButtons() }

    private func updateNavButtons() {
        backButton.isEnabled = webView?.canGoBack ?? false
        forwardButton.isEnabled = webView?.canGoForward ?? false
        openButton.isEnabled = webView?.url != nil
    }

    @objc private func goBack() { webView?.goBack() }
    @objc private func goForward() { webView?.goForward() }

    @objc private func openInBrowser() {
        if let url = webView?.url ?? selectedRef.flatMap({ url(for: $0, effectiveSource(for: $0)) }) {
            NSWorkspace.shared.open(url)
        }
    }
}

final class CitationCell: NSTableCellView {
    var onToggle: (() -> Void)?
    private let statusIcon = NSButton()
    var isNew = false
    private let titleLabel = NSTextField(labelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")
    private let checkLabel = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        titleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        metaLabel.font = .systemFont(ofSize: 11)
        metaLabel.textColor = .secondaryLabelColor
        checkLabel.font = .systemFont(ofSize: 11)
        for l in [titleLabel, metaLabel, checkLabel] {
            l.lineBreakMode = .byTruncatingTail
            l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        statusIcon.isBordered = false
        statusIcon.imageScaling = .scaleProportionallyUpOrDown
        statusIcon.refusesFirstResponder = true
        statusIcon.target = self
        statusIcon.action = #selector(toggleTapped)
        for v in [statusIcon, titleLabel, metaLabel, checkLabel] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            statusIcon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            statusIcon.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            statusIcon.widthAnchor.constraint(equalToConstant: 18),
            statusIcon.heightAnchor.constraint(equalToConstant: 18),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            titleLabel.leadingAnchor.constraint(equalTo: statusIcon.trailingAnchor, constant: 6),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            metaLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            metaLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            metaLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            checkLabel.topAnchor.constraint(equalTo: metaLabel.bottomAnchor, constant: 2),
            checkLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            checkLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func toggleTapped() { onToggle?() }

    func configure(_ ref: Reference, record: CitationRecord?, checking: Bool) {
        let (symbol, tint): (String, NSColor) = switch record?.status ?? .unchecked {
        case .unchecked: ("circle", .tertiaryLabelColor)
        case .verified: ("checkmark.circle.fill", .systemGreen)
        case .suspicious: ("exclamationmark.triangle.fill", .systemOrange)
        }
        statusIcon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        statusIcon.contentTintColor = tint
        statusIcon.toolTip = record?.status == .verified ? "Verified: click to clear" : "Click to mark verified"

        let title = NSMutableAttributedString()
        if isNew {
            title.append(NSAttributedString(string: "NEW  ", attributes: [.font: NSFont.systemFont(ofSize: 10, weight: .bold), .foregroundColor: NSColor.controlAccentColor]))
        }
        title.append(NSAttributedString(string: "\(ref.displayLabel)  \(ref.title)", attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.labelColor]))
        titleLabel.attributedStringValue = title
        var meta = [ref.authors, ref.year.map(String.init) ?? ""].filter { !$0.isEmpty }
        if let doi = ref.doi { meta.append("doi:\(doi)") } else if let a = ref.arxiv { meta.append("arXiv:\(a)") }
        metaLabel.stringValue = meta.joined(separator: " · ")

        if checking {
            checkLabel.stringValue = "Looking up…"
            checkLabel.textColor = .secondaryLabelColor
        } else if let c = record?.check {
            switch c.verdict {
            case .match:
                let year = c.matchedYear.map { " (\($0))" } ?? ""
                checkLabel.stringValue = "✓ \(c.detail): \(c.matchedTitle ?? "")\(year)"
                checkLabel.textColor = .systemGreen
            case .partial:
                checkLabel.stringValue = "≈ \(c.detail)"
                checkLabel.textColor = .systemOrange
            case .noMatch:
                checkLabel.stringValue = "✗ \(c.detail)"
                checkLabel.textColor = .systemRed
            case .failed:
                checkLabel.stringValue = c.detail
                checkLabel.textColor = .secondaryLabelColor
            }
        } else {
            checkLabel.stringValue = "Not looked up yet"
            checkLabel.textColor = .tertiaryLabelColor
        }
        toolTip = ref.text + (record?.check.map { "\n\n\($0.detail)" } ?? "")
    }
}
