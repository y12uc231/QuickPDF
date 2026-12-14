import AppKit
import PDFKit
import UniformTypeIdentifiers

extension NSToolbarItem.Identifier {
    static let qpTools = NSToolbarItem.Identifier("qp.tools")
    static let qpCitations = NSToolbarItem.Identifier("qp.citations")
    static let qpZoom = NSToolbarItem.Identifier("qp.zoom")
    static let qpSearch = NSToolbarItem.Identifier("qp.search")
}

final class EditorWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSMenuItemValidation, PDFViewDelegate {
    let pdfView = EditorPDFView(frame: .zero)
    private let thumbnails = PDFThumbnailView()
    private let commentsList = CommentsListController()
    private let citationsList = CitationsController()
    private lazy var inspector = InspectorController(annotations: commentsList, citations: citationsList)
    private var inspectorItem: NSSplitViewItem!
    private var sidebarItem: NSSplitViewItem!
    private let formatBar = FormatBar(frame: .zero)
    private let split = NSSplitViewController()
    private var toolGroup: NSToolbarItemGroup?
    private var searchItem: NSSearchToolbarItem?
    private var search = (query: "", results: [PDFSelection](), index: 0)
    private var reloadScheduled = false
    private weak var pdfDoc: PDFDoc?

    init(document: PDFDoc) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 840),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        super.init(window: window)
        pdfDoc = document
        window.delegate = self
        window.minSize = NSSize(width: 640, height: 420)
        window.toolbarStyle = .unified
        shouldCascadeWindows = true

        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.displaysPageBreaks = true
        pdfView.backgroundColor = .underPageBackgroundColor
        pdfView.docUndoManager = document.undoManager
        pdfView.onChange = { [weak self] in self?.scheduleReload() }
        pdfView.onPagesChanged = { [weak self] in self?.refreshThumbnails() }
        pdfView.onToolChange = { [weak self] t in self?.toolChanged(t) }
        pdfView.onAnnotationSelected = { [weak self] a in self?.annotationSelected(a) }
        pdfView.onStyleChange = { [weak self] in self?.formatBar.refresh() }
        pdfView.onOpenURL = { [weak self] url, key in self?.openBeside(url, reference: key) }
        pdfView.referenceAt = { [weak self] page, rect in self?.citationsList.reference(onPage: page, intersecting: rect) }
        pdfView.onMarkReference = { [weak self] key, status in self?.citationsList.mark(key: key, status) }
        pdfView.delegate = self
        pdfView.formatBar = formatBar
        formatBar.pdfView = pdfView

        thumbnails.thumbnailSize = NSSize(width: 104, height: 134)
        thumbnails.backgroundColor = .clear
        thumbnails.allowsMultipleSelection = false
        commentsList.pdfView = pdfView
        commentsList.documentName = { [weak self] in self?.pdfDoc?.displayName ?? "Untitled" }
        citationsList.pdfView = pdfView
        citationsList.documentURL = { [weak self] in self?.pdfDoc?.fileURL }
        inspector.onTabChange = { [weak self] tab in if tab == .citations { self?.makeRoomForCitations() } }

        let sideVC = NSViewController()
        sideVC.view = Self.pinned(thumbnails)
        let mainVC = NSViewController()
        mainVC.view = mainContainer()
        sidebarItem = NSSplitViewItem(sidebarWithViewController: sideVC)
        sidebarItem.minimumThickness = 130
        sidebarItem.maximumThickness = 240
        inspectorItem = NSSplitViewItem(inspectorWithViewController: inspector)
        inspectorItem.minimumThickness = 260
        inspectorItem.maximumThickness = 1100
        inspectorItem.isCollapsed = true
        split.splitViewItems = [sidebarItem, NSSplitViewItem(viewController: mainVC), inspectorItem]
        window.contentViewController = split
        window.setContentSize(NSSize(width: 1200, height: 840))
        window.center()
        window.setFrameAutosaveName("QuickPDFEditor")

        let toolbar = NSToolbar(identifier: "QuickPDFToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar

        NotificationCenter.default.addObserver(self, selector: #selector(pageChanged), name: .PDFViewPageChanged, object: pdfView)
        documentReloaded()
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func pinned(_ view: NSView) -> NSView {
        let container = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        let safe = container.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: safe.topAnchor),
            view.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
        ])
        return container
    }

    /// Format bar on top, page view below.
    private func mainContainer() -> NSView {
        let container = NSView()
        for v in [formatBar, pdfView] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(v)
        }
        let safe = container.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            formatBar.topAnchor.constraint(equalTo: safe.topAnchor),
            formatBar.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            formatBar.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            pdfView.topAnchor.constraint(equalTo: formatBar.bottomAnchor),
            pdfView.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
            pdfView.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            pdfView.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
        ])
        return container
    }

    func documentReloaded() {
        guard let doc = pdfDoc else { return }
        pdfView.document = doc.pdf
        pdfView.observeScrolling()
        refreshThumbnails()
        commentsList.reload()
        if inspector.tab == .citations && !inspectorItem.isCollapsed { citationsList.rescan() }
        formatBar.refresh()
        updateSubtitle()
    }

    private func refreshThumbnails() {
        thumbnails.pdfView = nil
        thumbnails.pdfView = pdfView
    }

    private func scheduleReload() {
        guard !reloadScheduled else { return }
        reloadScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reloadScheduled = false
            self.commentsList.reload()
            self.updateSubtitle()
        }
    }

    @objc private func pageChanged() { updateSubtitle() }

    private func updateSubtitle() {
        guard let doc = pdfView.document, let page = pdfView.currentPage else { window?.subtitle = ""; return }
        var s = "Page \(doc.index(for: page) + 1) of \(doc.pageCount)"
        if !search.query.isEmpty {
            s += search.results.isEmpty ? "  ·  No matches" : "  ·  Match \(search.index + 1) of \(search.results.count)"
        }
        window?.subtitle = s
    }

    // MARK: Window

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { pdfDoc?.undoManager }

    func windowWillClose(_ notification: Notification) { pdfView.commitEditing() }

    // MARK: Tools & color

    private func toolChanged(_ tool: Tool) {
        toolGroup?.selectedIndex = tool.rawValue
    }

    private func annotationSelected(_ a: PDFAnnotation?) {
        commentsList.highlight(a)
    }

    /// Picking the tool that's already active turns it off (back to Select), like Preview.
    private func pick(_ tool: Tool) {
        pdfView.tool = tool == pdfView.tool ? .select : tool
        toolGroup?.selectedIndex = pdfView.tool.rawValue
        window?.makeFirstResponder(pdfView)
    }

    @objc private func toolGroupChanged(_ sender: NSToolbarItemGroup) {
        pick(Tool(rawValue: sender.selectedIndex) ?? .select)
    }

    @objc func chooseTool(_ sender: NSMenuItem) {
        pick(Tool(rawValue: sender.tag) ?? .select)
    }

    // MARK: Inspector

    @objc func showCitations(_ sender: Any?) { toggleInspector(.citations) }
    @objc func showAnnotationsList(_ sender: Any?) { toggleInspector(.annotations) }

    private func toggleInspector(_ tab: InspectorController.Tab) {
        if !inspectorItem.isCollapsed && inspector.tab == tab {
            inspectorItem.animator().isCollapsed = true
            return
        }
        showInspector(tab)
    }

    private func showInspector(_ tab: InspectorController.Tab) {
        inspectorItem.isCollapsed = false
        inspector.show(tab)
    }

    /// Web pages open in the browser pane next to the PDF; other links (mailto: etc.) go to the system.
    func openBeside(_ url: URL, reference key: String? = nil) {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            NSWorkspace.shared.open(url)
            return
        }
        showInspector(.citations)
        citationsList.open(url, reference: key)
    }

    func pdfViewWillClick(onLink sender: PDFView, with url: URL) { openBeside(url) }

    /// The citation browser needs width: widen the panel and tuck the thumbnails away on smaller windows.
    private func makeRoomForCitations() {
        let sv = split.splitView
        sv.layoutSubtreeIfNeeded()
        let total = sv.bounds.width
        if total < 1500, !sidebarItem.isCollapsed { sidebarItem.isCollapsed = true }
        sv.layoutSubtreeIfNeeded()
        let target = max(560, total * 0.46)
        guard inspector.view.frame.width < target - 1 else { return }
        sv.setPosition(total - target - sv.dividerThickness, ofDividerAt: split.splitViewItems.count - 2)
    }

    @objc func goToPage(_ sender: Any?) {
        guard let window, let doc = pdfView.document else { return }
        let alert = NSAlert()
        alert.messageText = "Go to Page"
        alert.informativeText = "Enter a page number (1–\(doc.pageCount))."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: "Go")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let n = Int(field.stringValue.trimmingCharacters(in: .whitespaces)),
                  let page = doc.page(at: min(max(n, 1), doc.pageCount) - 1) else { return }
            self?.pdfView.go(to: page)
        }
    }

    // MARK: Zoom & view

    @objc private func zoomGroup(_ sender: NSToolbarItemGroup) {
        sender.selectedIndex == 0 ? pdfView.zoomOut(nil) : pdfView.zoomIn(nil)
    }

    @objc func qpZoomIn(_ sender: Any?) { pdfView.zoomIn(nil) }
    @objc func qpZoomOut(_ sender: Any?) { pdfView.zoomOut(nil) }
    @objc func qpActualSize(_ sender: Any?) { pdfView.scaleFactor = 1 }
    @objc func qpZoomToFit(_ sender: Any?) { pdfView.autoScales = true }

    @objc func qpToggleTwoPages(_ sender: Any?) {
        pdfView.displayMode = pdfView.displayMode == .twoUpContinuous ? .singlePageContinuous : .twoUpContinuous
    }

    // MARK: Search

    @objc func focusSearch(_ sender: Any?) { searchItem?.beginSearchInteraction() }
    @objc func findNext(_ sender: Any?) { find(searchItem?.searchField.stringValue ?? "", backwards: false) }
    @objc func findPrevious(_ sender: Any?) { find(searchItem?.searchField.stringValue ?? "", backwards: true) }
    @objc private func searchAction(_ sender: NSSearchField) { find(sender.stringValue, backwards: false) }

    private func find(_ query: String, backwards: Bool) {
        guard let doc = pdfView.document else { return }
        if query.isEmpty {
            search = ("", [], 0)
            pdfView.highlightedSelections = nil
            updateSubtitle()
            return
        }
        if query != search.query {
            let results = doc.findString(query, withOptions: [.caseInsensitive, .diacriticInsensitive])
            results.forEach { $0.color = Palette.yellow.withAlphaComponent(0.45) }
            search = (query, results, 0)
            pdfView.highlightedSelections = results
        } else if !search.results.isEmpty {
            search.index = (search.index + (backwards ? -1 : 1) + search.results.count) % search.results.count
        }
        if search.results.indices.contains(search.index) {
            pdfView.setCurrentSelection(search.results[search.index], animate: true)
            pdfView.scrollSelectionToVisible(nil)
        } else {
            NSSound.beep()
        }
        updateSubtitle()
    }

    // MARK: Pages

    private var currentPage: PDFPage? { pdfView.currentPage }

    @objc func pageRotateLeft(_ sender: Any?) { if let p = currentPage { pdfView.rotate(p, by: -90) } }
    @objc func pageRotateRight(_ sender: Any?) { if let p = currentPage { pdfView.rotate(p, by: 90) } }
    @objc func pageMoveUp(_ sender: Any?) { if let p = currentPage { pdfView.movePage(p, by: -1) } }
    @objc func pageMoveDown(_ sender: Any?) { if let p = currentPage { pdfView.movePage(p, by: 1) } }

    @objc func pageDelete(_ sender: Any?) {
        guard let p = currentPage, (pdfView.document?.pageCount ?? 0) > 1 else { NSSound.beep(); return }
        pdfView.removePages([p], name: "Delete Page")
    }

    @objc func pageInsertBlank(_ sender: Any?) {
        guard let doc = pdfView.document else { return }
        let page = PDFPage()
        page.setBounds(currentPage?.bounds(for: .mediaBox) ?? CGRect(x: 0, y: 0, width: 612, height: 792), for: .mediaBox)
        pdfView.insert([page], at: insertionIndex(in: doc), name: "Insert Page")
    }

    @objc func pageInsertFromFile(_ sender: Any?) {
        guard let window, let doc = pdfView.document else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = true
        panel.prompt = "Insert"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self else { return }
            var pages: [PDFPage] = []
            for url in panel.urls {
                guard let other = PDFDocument(url: url) else { continue }
                for i in 0..<other.pageCount {
                    if let copy = other.page(at: i)?.copy() as? PDFPage { pages.append(copy) }
                }
            }
            self.pdfView.insert(pages, at: self.insertionIndex(in: doc), name: "Insert Pages")
        }
    }

    private func insertionIndex(in doc: PDFDocument) -> Int {
        guard let p = currentPage else { return doc.pageCount }
        return doc.index(for: p) + 1
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(chooseTool(_:)):
            item.state = item.tag == pdfView.tool.rawValue ? .on : .off
        case #selector(qpToggleTwoPages(_:)):
            item.state = pdfView.displayMode == .twoUpContinuous ? .on : .off
        case #selector(pageDelete(_:)), #selector(pageMoveUp(_:)), #selector(pageMoveDown(_:)):
            return (pdfView.document?.pageCount ?? 0) > 1
        default:
            break
        }
        return true
    }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .qpTools, .flexibleSpace, .qpZoom, .qpSearch,
         .inspectorTrackingSeparator, .qpCitations, .toggleInspector]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.space]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch id {
        case .qpTools:
            let images = Tool.allCases.map { NSImage(systemSymbolName: $0.symbol, accessibilityDescription: $0.title) ?? NSImage() }
            let group = NSToolbarItemGroup(itemIdentifier: id, images: images, selectionMode: .selectOne,
                                           labels: Tool.allCases.map(\.title), target: self, action: #selector(toolGroupChanged(_:)))
            group.label = "Tools"
            group.controlRepresentation = .expanded
            group.selectedIndex = pdfView.tool.rawValue
            for (i, sub) in group.subitems.enumerated() { sub.toolTip = Tool(rawValue: i)?.hint }
            toolGroup = group
            return group
        case .qpCitations:
            let item = NSToolbarItem(itemIdentifier: id)
            item.image = NSImage(systemSymbolName: "checkmark.seal", accessibilityDescription: "Check Citations")
            item.label = "Citations"
            item.toolTip = "Check the paper's citations (⌃⌘R)"
            item.target = self
            item.action = #selector(showCitations(_:))
            item.isBordered = true
            return item
        case .qpZoom:
            let images = ["minus.magnifyingglass", "plus.magnifyingglass"].map { NSImage(systemSymbolName: $0, accessibilityDescription: nil) ?? NSImage() }
            let group = NSToolbarItemGroup(itemIdentifier: id, images: images, selectionMode: .momentary,
                                           labels: ["Zoom Out", "Zoom In"], target: self, action: #selector(zoomGroup(_:)))
            group.label = "Zoom"
            return group
        case .qpSearch:
            let item = NSSearchToolbarItem(itemIdentifier: id)
            item.searchField.placeholderString = "Search"
            item.searchField.sendsWholeSearchString = true
            item.searchField.target = self
            item.searchField.action = #selector(searchAction(_:))
            searchItem = item
            return item
        default:
            return nil
        }
    }
}
