import AppKit
import PDFKit

// MARK: - Small helpers

func label(_ s: String, size: CGFloat = 12, weight: NSFont.Weight = .regular, color: NSColor = .labelColor, wraps: Bool = false) -> NSTextField {
    let f = wraps ? NSTextField(wrappingLabelWithString: s) : NSTextField(labelWithString: s)
    f.font = .systemFont(ofSize: size, weight: weight)
    f.textColor = color
    if !wraps { f.lineBreakMode = .byTruncatingTail }
    f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return f
}

func button(_ title: String, symbol: String? = nil, target: AnyObject?, action: Selector, small: Bool = true) -> NSButton {
    let b = NSButton(title: title, target: target, action: action)
    b.bezelStyle = .push
    b.controlSize = small ? .small : .regular
    if let symbol {
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        b.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
    }
    return b
}

func pin(_ v: NSView, in container: NSView, insets: NSEdgeInsets = NSEdgeInsets(), safeTop: Bool = false) {
    v.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(v)
    NSLayoutConstraint.activate([
        v.topAnchor.constraint(equalTo: safeTop ? container.safeAreaLayoutGuide.topAnchor : container.topAnchor, constant: insets.top),
        v.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -insets.bottom),
        v.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: insets.left),
        v.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -insets.right),
    ])
}

/// A vertical list of views inside a scroll view (for cards).
final class FlippedStackContainer: NSView {
    override var isFlipped: Bool { true }
}

func scrollingStack() -> (NSScrollView, NSStackView) {
    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 8
    stack.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 12, right: 10)
    stack.translatesAutoresizingMaskIntoConstraints = false
    let doc = FlippedStackContainer()
    doc.translatesAutoresizingMaskIntoConstraints = false
    doc.addSubview(stack)
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.drawsBackground = false
    scroll.documentView = doc
    NSLayoutConstraint.activate([
        stack.topAnchor.constraint(equalTo: doc.topAnchor),
        stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
        stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
        stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
        doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
    ])
    return (scroll, stack)
}

/// A rounded card background for list entries.
final class CardView: NSView {
    var onClick: (() -> Void)?
    var tint: NSColor? { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        (tint ?? NSColor.controlBackgroundColor).setFill()
        path.fill()
        NSColor.separatorColor.setStroke()
        path.stroke()
    }

    override func mouseDown(with event: NSEvent) { onClick?() }
}

// MARK: - Sidebar: files and outline

final class TeXSidebarController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    weak var owner: TeXWindowController?
    private let filesTable = NSTableView()
    private let outlineTable = NSTableView()
    private var files: [String] = []
    private var outline: [(level: Int, title: String, line: Int)] = []
    private var currentFile: String?

    override func loadView() {
        func table(_ t: NSTableView, _ id: String) -> NSScrollView {
            t.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id)))
            t.headerView = nil
            t.style = .sourceList
            t.rowHeight = 22
            t.dataSource = self
            t.delegate = self
            t.target = self
            t.action = #selector(clicked(_:))
            t.backgroundColor = .clear
            let s = NSScrollView()
            s.documentView = t
            s.hasVerticalScroller = true
            s.drawsBackground = false
            return s
        }
        let filesHeader = label("FILES", size: 11, weight: .semibold, color: .secondaryLabelColor)
        let outlineHeader = label("OUTLINE", size: 11, weight: .semibold, color: .secondaryLabelColor)
        let filesScroll = table(filesTable, "files"), outlineScroll = table(outlineTable, "outline")
        let top = NSView(), bottom = NSView()
        for (container, header, scroll) in [(top, filesHeader, filesScroll), (bottom, outlineHeader, outlineScroll)] {
            for v in [header, scroll] as [NSView] {
                v.translatesAutoresizingMaskIntoConstraints = false
                container.addSubview(v)
            }
            NSLayoutConstraint.activate([
                header.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
                header.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
                scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
                scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
        }
        let split = NSSplitView()
        split.isVertical = false
        split.dividerStyle = .thin
        split.addArrangedSubview(top)
        split.addArrangedSubview(bottom)
        let root = NSView()
        pin(split, in: root, safeTop: true)
        view = root
        DispatchQueue.main.async { split.setPosition(max(160, split.bounds.height * 0.45), ofDividerAt: 0) }
    }

    func reload(files: [String], current: String?, text: String?) {
        loadViewIfNeeded()
        self.files = files
        currentFile = current
        filesTable.reloadData()
        if let current, let i = files.firstIndex(of: current) {
            filesTable.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
        }
        reloadOutline(text)
    }

    func reloadOutline(_ text: String?) {
        outline = []
        if let text {
            let re = try! NSRegularExpression(pattern: #"^[ \t]*\\(part|chapter|section|subsection|subsubsection)\*?(?:\[[^\]\n]*\])?\{([^\n]*?)\}"#, options: [.anchorsMatchLines])
            let ns = text as NSString
            let levels = ["part": 0, "chapter": 0, "section": 0, "subsection": 1, "subsubsection": 2]
            var lineCache = (offset: 0, line: 1)
            for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let start = m.range.location
                var line = lineCache.line
                var i = lineCache.offset
                while i < start {
                    if ns.character(at: i) == 10 { line += 1 }
                    i += 1
                }
                lineCache = (start, line)
                let title = ns.substring(with: m.range(at: 2)).replacingOccurrences(of: #"\\[A-Za-z]+\{?|[{}]"#, with: "", options: .regularExpression)
                outline.append((levels[ns.substring(with: m.range(at: 1))] ?? 0, title, line))
            }
        }
        outlineTable.reloadData()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { tableView === filesTable ? files.count : outline.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = NSTableCellView()
        let text: NSTextField
        if tableView === filesTable {
            let path = files[row]
            let name = (path as NSString).lastPathComponent
            let folder = (path as NSString).deletingLastPathComponent
            let dirty = owner?.project.buffers[path]?.isDirty == true
            let s = NSMutableAttributedString(string: name, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: path == owner?.project.mainFile ? .semibold : .regular)])
            if !folder.isEmpty { s.append(NSAttributedString(string: "  \(folder)", attributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.tertiaryLabelColor])) }
            if dirty { s.append(NSAttributedString(string: "  ●", attributes: [.font: NSFont.systemFont(ofSize: 8), .foregroundColor: NSColor.controlAccentColor])) }
            text = NSTextField(labelWithAttributedString: s)
            let icon = NSImageView(image: NSImage(systemSymbolName: Self.symbol(for: path), accessibilityDescription: nil) ?? NSImage())
            icon.contentTintColor = .secondaryLabelColor
            icon.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(icon)
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 14),
            ])
            text.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(text)
            NSLayoutConstraint.activate([
                text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
                text.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor),
                text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            text.lineBreakMode = .byTruncatingTail
            text.maximumNumberOfLines = 1
            text.cell?.wraps = false
            text.cell?.truncatesLastVisibleLine = true
            text.toolTip = path
        } else {
            let item = outline[row]
            text = label(item.title, size: item.level == 0 ? 12 : 11, weight: item.level == 0 ? .medium : .regular,
                         color: item.level == 0 ? .labelColor : .secondaryLabelColor)
            text.maximumNumberOfLines = 1
            text.cell?.wraps = false
            text.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(text)
            NSLayoutConstraint.activate([
                text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4 + CGFloat(item.level) * 12),
                text.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor),
                text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
        }
        return cell
    }

    static func symbol(for path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "bib": "books.vertical"
        case "sty", "cls", "bst": "gearshape"
        case "md", "txt": "doc.plaintext"
        default: "doc.text"
        }
    }

    @objc private func clicked(_ sender: NSTableView) {
        let row = sender.clickedRow
        if sender === filesTable, files.indices.contains(row) {
            owner?.open(path: files[row])
        } else if sender === outlineTable, outline.indices.contains(row) {
            owner?.goTo(line: outline[row].line)
        }
    }
}

// MARK: - Compile issues (below the editor)

final class TeXIssuesView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    var onSelect: ((TeXIssue) -> Void)?
    private var issues: [TeXIssue] = []
    private let toggle = NSButton()
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private var heightConstraint: NSLayoutConstraint!
    private(set) var expanded = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        toggle.bezelStyle = .inline
        toggle.isBordered = false
        toggle.target = self
        toggle.action = #selector(toggleList)
        toggle.alignment = .left
        toggle.font = .systemFont(ofSize: 11, weight: .medium)
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("issue")))
        table.headerView = nil
        table.rowHeight = 20
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        table.usesAlternatingRowBackgroundColors = true
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        for v in [toggle, scroll] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        heightConstraint = heightAnchor.constraint(equalToConstant: 26)
        NSLayoutConstraint.activate([
            heightConstraint,
            toggle.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            toggle.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            toggle.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            scroll.topAnchor.constraint(equalTo: topAnchor, constant: 26),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        set([], status: "Not compiled yet: press ⌘S or ⌘↩")
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
    }

    override var isFlipped: Bool { true }

    func set(_ issues: [TeXIssue], status: String) {
        self.issues = issues
        table.reloadData()
        let errors = issues.filter { $0.level == .error }.count
        let warnings = issues.count - errors
        var parts = [status]
        if errors > 0 { parts.append("\(errors) error\(errors == 1 ? "" : "s")") }
        if warnings > 0 { parts.append("\(warnings) warning\(warnings == 1 ? "" : "s")") }
        let symbol = errors > 0 ? "xmark.octagon.fill" : (warnings > 0 ? "exclamationmark.triangle" : "checkmark.circle")
        toggle.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        toggle.contentTintColor = errors > 0 ? .systemRed : (warnings > 0 ? .secondaryLabelColor : .systemGreen)
        toggle.imagePosition = .imageLeading
        toggle.title = (issues.isEmpty ? "" : (expanded ? "▾ " : "▸ ")) + parts.joined(separator: "  ·  ")
        if errors > 0 && !expanded { toggleList() }
    }

    @objc func toggleList() {
        guard !issues.isEmpty || expanded else { return }
        expanded.toggle()
        heightConstraint.constant = expanded ? 180 : 26
        toggle.title = (expanded ? "▾ " : "▸ ") + toggle.title.dropFirst(2)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { issues.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let i = issues[row]
        let where_ = i.file.map { "\($0)\(i.line.map { ":\($0)" } ?? "")  " } ?? ""
        let s = NSMutableAttributedString(string: i.level == .error ? "✕ " : "⚠ ",
                                          attributes: [.foregroundColor: i.level == .error ? NSColor.systemRed : NSColor.systemOrange, .font: NSFont.systemFont(ofSize: 11)])
        s.append(NSAttributedString(string: where_, attributes: [.foregroundColor: NSColor.secondaryLabelColor, .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)]))
        s.append(NSAttributedString(string: i.message, attributes: [.font: NSFont.systemFont(ofSize: 11)]))
        let f = NSTextField(labelWithAttributedString: s)
        f.lineBreakMode = .byTruncatingTail
        f.toolTip = i.message
        return f
    }

    @objc private func clicked() {
        guard issues.indices.contains(table.clickedRow) else { return }
        onSelect?(issues[table.clickedRow])
    }
}

// MARK: - PDF preview with double-click → source

final class TeXPreviewView: PDFView {
    var onDoubleClick: ((Int, CGPoint) -> Void)?
    /// Extra right-click items for a point on a page (edit, comment, mark citation…).
    var contextItems: ((PDFPage, CGPoint) -> [NSMenuItem])?
    /// A click on one of the app's overlay highlights (comments).
    var onOverlayClick: ((PDFAnnotation) -> Bool)?
    static let commentOverlay = "QuickTeX comment"
    static let citationOverlay = "QuickTeX citation"

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        guard let type = NSApp.currentEvent?.type, type == .leftMouseDown || type == .rightMouseDown,
              let hit, let doc = documentView, hit === doc || hit.isDescendant(of: doc) else { return hit }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        let vp = convert(event.locationInWindow, from: nil)
        if event.clickCount == 2, let page = page(for: vp, nearest: true), let doc = document {
            onDoubleClick?(doc.index(for: page), convert(vp, to: page))
            return
        }
        if event.clickCount == 1, let page = page(for: vp, nearest: false) {
            let pp = convert(vp, to: page)
            if let a = page.annotations.reversed().first(where: { $0.userName == Self.commentOverlay && $0.bounds.contains(pp) }),
               onOverlayClick?(a) == true { return }
        }
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        let vp = convert(event.locationInWindow, from: nil)
        guard let page = page(for: vp, nearest: false), let items = contextItems?(page, convert(vp, to: page)), !items.isEmpty else { return menu }
        for (i, item) in (items + [.separator()]).enumerated() { menu.insertItem(item, at: i) }
        return menu
    }

    /// Removes the app's overlay highlights of one kind from every page.
    func removeOverlays(_ tag: String) {
        guard let doc = document else { return }
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { continue }
            for a in page.annotations where a.userName == tag { page.removeAnnotation(a) }
        }
    }

    func flash(_ rect: CGRect, on page: PDFPage) {
        go(to: rect.insetBy(dx: -20, dy: -60), on: page)
        if let sel = page.selection(for: rect) {
            sel.color = NSColor.systemYellow.withAlphaComponent(0.55)
            setCurrentSelection(sel, animate: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                if self?.currentSelection === sel { self?.clearSelection() }
            }
        }
    }
}

// MARK: - Version diff shown in place of the editor

final class TeXDiffViewer: NSView {
    var onClose: (() -> Void)?
    var onRestoreVersion: (() -> Void)?
    var onRestoreFile: ((String) -> Void)?
    var onFileChange: ((String) -> Void)?
    private let titleLabel = label("", size: 12, weight: .semibold)
    private let filePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let textView = NSTextView(usingTextLayoutManager: false)
    private let summary = label("", size: 11, color: .secondaryLabelColor)

    override init(frame: NSRect) {
        super.init(frame: frame)
        filePopup.controlSize = .small
        filePopup.target = self
        filePopup.action = #selector(fileChanged)
        let restoreFile = button("Restore This File", symbol: "doc.badge.clock", target: self, action: #selector(restoreFile))
        let restoreAll = button("Restore This Version", symbol: "clock.arrow.circlepath", target: self, action: #selector(restoreVersion))
        let close = button("Back to Editor", symbol: "xmark", target: self, action: #selector(close))
        titleLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        let titleRow = NSStackView(views: [titleLabel, summary, NSView()])
        titleRow.orientation = .horizontal
        titleRow.spacing = 10
        let controls = NSStackView(views: [filePopup, NSView(), restoreFile, restoreAll, close])
        controls.orientation = .horizontal
        controls.spacing = 8
        let bar = NSStackView(views: [titleRow, controls])
        bar.orientation = .vertical
        bar.alignment = .leading
        bar.spacing = 6
        bar.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 6, right: 10)
        for row in [titleRow, controls] { row.widthAnchor.constraint(equalTo: bar.widthAnchor, constant: -20).isActive = true }
        textView.isEditable = false
        textView.isRichText = true
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.backgroundColor = .textBackgroundColor
        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = true
        textView.textContainer?.widthTracksTextView = true
        for v in [bar, scroll] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: bar.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Shows `new` with insertions in green and deletions struck through in red.
    func show(title: String, files: [String], file: String, old: String, new: String) {
        titleLabel.stringValue = title
        filePopup.removeAllItems()
        filePopup.addItems(withTitles: files)
        filePopup.selectItem(withTitle: file)
        let changes = TeXDiff.changes(from: old, to: new)
        let body = NSMutableAttributedString()
        let base: [NSAttributedString.Key: Any] = [.font: TeXHighlighter.font, .foregroundColor: NSColor.textColor]
        let newNS = new as NSString
        var cursor = 0
        var firstChange: Int?
        var added = 0, removed = 0
        for c in changes {
            body.append(NSAttributedString(string: newNS.substring(with: NSRange(location: cursor, length: c.newRange.location - cursor)), attributes: base))
            if firstChange == nil { firstChange = body.length }
            if !c.oldText.isEmpty {
                removed += c.oldText.split(whereSeparator: \.isWhitespace).count
                body.append(NSAttributedString(string: c.oldText, attributes: base.merging([
                    .foregroundColor: NSColor.systemRed, .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                    .backgroundColor: NSColor.systemRed.withAlphaComponent(0.12)]) { $1 }))
            }
            if !c.newText.isEmpty {
                added += c.newText.split(whereSeparator: \.isWhitespace).count
                body.append(NSAttributedString(string: c.newText, attributes: base.merging([
                    .backgroundColor: NSColor.systemGreen.withAlphaComponent(0.25)]) { $1 }))
            }
            cursor = NSMaxRange(c.newRange)
        }
        body.append(NSAttributedString(string: newNS.substring(from: cursor), attributes: base))
        textView.textStorage?.setAttributedString(body)
        summary.stringValue = changes.isEmpty ? "No changes in this file" : "\(changes.count) change\(changes.count == 1 ? "" : "s") · +\(added) / −\(removed) words"
        if let firstChange {
            textView.scrollRangeToVisible(NSRange(location: firstChange, length: 0))
        } else {
            textView.scrollToBeginningOfDocument(nil)
        }
    }

    @objc private func fileChanged() { if let f = filePopup.titleOfSelectedItem { onFileChange?(f) } }
    @objc private func restoreFile() { if let f = filePopup.titleOfSelectedItem { onRestoreFile?(f) } }
    @objc private func restoreVersion() { onRestoreVersion?() }
    @objc private func close() { onClose?() }
}
