import AppKit
import PDFKit

/// Inspector listing every annotation in the document.
final class CommentsListController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    weak var pdfView: EditorPDFView?
    var documentName: () -> String = { "Untitled" }
    private var items: [(annotation: PDFAnnotation, page: PDFPage, pageIndex: Int)] = []
    private let table = KeyTableView()
    /// True while the list follows the page's selection, so it doesn't jump the page back.
    private var syncing = false
    private let countLabel = NSTextField(labelWithString: "")
    private let emptyLabel = NSTextField(wrappingLabelWithString: "No annotations yet.\n\nSelect text and press H to highlight, or N to drop a note.")

    override func loadView() {
        let title = NSTextField(labelWithString: "Annotations")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        countLabel.textColor = .secondaryLabelColor
        let export = NSPopUpButton(frame: .zero, pullsDown: true)
        export.bezelStyle = .push
        export.controlSize = .small
        export.addItem(withTitle: "Export")
        for (t, sel) in [("Copy All Comments", #selector(copyComments)), ("Save as Markdown…", #selector(saveMarkdown))] {
            let item = NSMenuItem(title: t, action: sel, keyEquivalent: "")
            item.target = self
            export.menu?.addItem(item)
        }
        export.toolTip = "Export every annotation and comment as a review summary"
        let header = NSStackView(views: [title, countLabel, NSView(), export])
        header.orientation = .horizontal
        header.spacing = 6

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .inset
        table.rowHeight = 58
        table.backgroundColor = .clear
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked)
        table.doubleAction = #selector(rowDoubleClicked)
        table.onKey = { [weak self] key in
            guard key == "\u{7f}" || key.unicodeScalars.first?.value == UInt32(NSDeleteFunctionKey) else { return false }
            self?.deleteRow(self?.table.selectedRow ?? -1)
            return true
        }
        let rowMenu = NSMenu()
        rowMenu.delegate = self
        table.menu = rowMenu

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false

        emptyLabel.alignment = .center
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.font = .systemFont(ofSize: 12)

        let root = NSView()
        for v in [header, scroll, emptyLabel] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        let safe = root.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: safe.topAnchor, constant: 10),
            header.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
            header.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor, constant: -40),
            emptyLabel.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 24),
            emptyLabel.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -24),
        ])
        view = root
    }

    private func collect() -> [(annotation: PDFAnnotation, page: PDFPage, pageIndex: Int)] {
        guard let doc = pdfView?.document else { return [] }
        var out: [(annotation: PDFAnnotation, page: PDFPage, pageIndex: Int)] = []
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { continue }
            for a in page.annotations where Annot.isUser(a) && !Annot.isWhiteout(a) {
                out.append((a, page, i))
            }
        }
        return out
    }

    func reload() {
        loadViewIfNeeded()
        syncing = true
        defer { syncing = false }
        items = collect()
        table.reloadData()
        countLabel.stringValue = items.isEmpty ? "" : "\(items.count)"
        emptyLabel.isHidden = !items.isEmpty
        highlight(pdfView?.selectedAnnotation)
    }

    /// Review summary grouped by page, for pasting into an email or review form.
    func markdown() -> String {
        let all = collect()
        var out = "# Review comments: \(documentName())\n"
        guard !all.isEmpty else { return out + "\n_No annotations._\n" }
        var lastPage = -1
        for item in all {
            if item.pageIndex != lastPage {
                out += "\n## Page \(item.pageIndex + 1)\n\n"
                lastPage = item.pageIndex
            }
            let a = item.annotation
            let comment = (a.contents ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var line = "- **\(Annot.displayName(a))**"
            if comment.hasPrefix(EditorPDFView.replacePrefix) {
                line = "- **Replace** “\(Annot.quotedText(a, on: item.page))” → “\(comment.dropFirst(EditorPDFView.replacePrefix.count))”"
            } else if Annot.isMarkup(a) {
                line += " “\(Annot.quotedText(a, on: item.page))”"
                if !comment.isEmpty { line += " — \(comment)" }
            } else if Annot.isKind(a, .freeText) {
                line += ": “\(comment)”"
            } else if !comment.isEmpty {
                line += ": \(comment)"
            }
            out += line.replacingOccurrences(of: "\n", with: " ") + "\n"
        }
        return out
    }

    @objc private func copyComments() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown(), forType: .string)
    }

    @objc private func saveMarkdown() {
        guard let window = view.window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.init(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = (documentName() as NSString).deletingPathExtension + " – comments.md"
        let text = markdown()
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            do { try text.write(to: url, atomically: true, encoding: .utf8) } catch { NSApp.presentError(error) }
        }
    }

    func highlight(_ a: PDFAnnotation?) {
        syncing = true
        defer { syncing = false }
        guard let a, let row = items.firstIndex(where: { $0.annotation === a }) else {
            table.deselectAll(nil)
            return
        }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    @objc private func rowClicked() { revealRow(table.clickedRow) }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if !syncing { revealRow(table.selectedRow) }
    }

    private func revealRow(_ row: Int) {
        guard items.indices.contains(row) else { return }
        pdfView?.reveal(items[row].annotation, on: items[row].page)
    }

    func deleteRow(_ row: Int) {
        guard items.indices.contains(row), let pdfView else { return }
        let item = items[row]
        pdfView.remove([(item.annotation, item.page)], name: "Delete \(Annot.displayName(item.annotation))")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = table.clickedRow
        guard items.indices.contains(row) else { return }
        let a = items[row].annotation
        let entries: [(String, Selector)] = [
            ("Go to Page \(items[row].pageIndex + 1)", #selector(menuReveal(_:))),
            (Annot.isKind(a, .freeText) ? "Edit Text" : ((a.contents ?? "").isEmpty ? "Add Comment…" : "Edit Comment…"), #selector(menuEdit(_:))),
            ("Delete \(Annot.displayName(a))", #selector(menuDelete(_:))),
        ]
        for (title, action) in entries {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.tag = row
            item.target = self
            menu.addItem(item)
        }
    }

    @objc private func menuReveal(_ sender: NSMenuItem) { revealRow(sender.tag) }
    @objc private func menuDelete(_ sender: NSMenuItem) { deleteRow(sender.tag) }

    @objc private func menuEdit(_ sender: NSMenuItem) {
        guard items.indices.contains(sender.tag) else { return }
        let item = items[sender.tag]
        pdfView?.reveal(item.annotation, on: item.page)
        pdfView?.edit(item.annotation, on: item.page)
    }

    @objc private func rowDoubleClicked() {
        guard items.indices.contains(table.clickedRow) else { return }
        let item = items[table.clickedRow]
        pdfView?.reveal(item.annotation, on: item.page)
        pdfView?.edit(item.annotation, on: item.page)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("cell")
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? AnnotationCell ?? {
            let c = AnnotationCell()
            c.identifier = id
            return c
        }()
        let item = items[row]
        cell.configure(item.annotation, page: item.page, pageIndex: item.pageIndex)
        let annotation = item.annotation
        cell.onDelete = { [weak self] in
            guard let self, let i = self.items.firstIndex(where: { $0.annotation === annotation }) else { return }
            self.deleteRow(i)
        }
        return cell
    }
}

final class AnnotationCell: NSTableCellView {
    var onDelete: (() -> Void)?
    private let deleteButton = NSButton()
    private let swatch = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let bodyLabel = NSTextField(wrappingLabelWithString: "")

    init() {
        super.init(frame: .zero)
        titleLabel.font = .systemFont(ofSize: 11, weight: .medium)
        titleLabel.textColor = .secondaryLabelColor
        bodyLabel.font = .systemFont(ofSize: 12)
        bodyLabel.maximumNumberOfLines = 2
        bodyLabel.cell?.truncatesLastVisibleLine = true
        bodyLabel.lineBreakMode = .byTruncatingTail
        bodyLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        deleteButton.image = NSImage(systemSymbolName: "trash", accessibilityDescription: "Delete")
        deleteButton.isBordered = false
        deleteButton.contentTintColor = .secondaryLabelColor
        deleteButton.toolTip = "Delete this annotation"
        deleteButton.refusesFirstResponder = true
        deleteButton.target = self
        deleteButton.action = #selector(deleteTapped)
        for v in [swatch, titleLabel, bodyLabel, deleteButton] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            swatch.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            swatch.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            swatch.widthAnchor.constraint(equalToConstant: 10),
            swatch.heightAnchor.constraint(equalToConstant: 10),
            titleLabel.leadingAnchor.constraint(equalTo: swatch.trailingAnchor, constant: 6),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: deleteButton.leadingAnchor, constant: -4),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            bodyLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            bodyLabel.trailingAnchor.constraint(equalTo: deleteButton.leadingAnchor, constant: -4),
            deleteButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            deleteButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            deleteButton.widthAnchor.constraint(equalToConstant: 22),
            bodyLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func deleteTapped() { onDelete?() }

    func configure(_ a: PDFAnnotation, page: PDFPage, pageIndex: Int) {
        swatch.image = Palette.swatch(Annot.displayColor(a), size: 10)
        titleLabel.stringValue = "\(Annot.displayName(a)) · Page \(pageIndex + 1)"
        let contents = (a.contents ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !contents.isEmpty {
            bodyLabel.stringValue = contents
            bodyLabel.textColor = .labelColor
        } else if Annot.isMarkup(a) {
            bodyLabel.stringValue = "“\(Annot.quotedText(a, on: page))”"
            bodyLabel.textColor = .secondaryLabelColor
        } else {
            bodyLabel.stringValue = Annot.isKind(a, .text) ? "Empty note" : "—"
            bodyLabel.textColor = .tertiaryLabelColor
        }
    }
}
