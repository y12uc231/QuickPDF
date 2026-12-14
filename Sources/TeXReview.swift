import AppKit

/// A label that wraps to whatever width layout gives it.
final class WrapLabel: NSTextField {
    convenience init(_ s: String, size: CGFloat = 12, color: NSColor = .labelColor, italic: Bool = false, lines: Int = 0) {
        self.init(wrappingLabelWithString: s)
        font = italic ? NSFontManager.shared.convert(.systemFont(ofSize: size), toHaveTrait: .italicFontMask) : .systemFont(ofSize: size)
        textColor = color
        maximumNumberOfLines = lines
        cell?.truncatesLastVisibleLine = lines > 0
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if abs(preferredMaxLayoutWidth - newSize.width) > 0.5 {
            preferredMaxLayoutWidth = newSize.width
            invalidateIntrinsicContentSize()
        }
    }
}

/// Right-hand panel: Comments, Changes and History.
final class TeXReviewController: NSViewController {
    enum Tab: Int { case comments, changes, history, citations }

    weak var owner: TeXWindowController? {
        didSet {
            comments.owner = owner
            changes.owner = owner
            history.owner = owner
        }
    }
    private(set) var tab: Tab = .comments
    let comments = TeXCommentsPane()
    let changes = TeXChangesPane()
    let history = TeXHistoryPane()
    var citations: CitationsController?
    private let tabs = NSSegmentedControl(labels: ["Comments", "Changes", "History", "Citations"], trackingMode: .selectOne, target: nil, action: nil)
    private let content = NSView()

    override func loadView() {
        tabs.target = self
        tabs.action = #selector(tabChanged)
        tabs.selectedSegment = 0
        let root = NSView()
        for v in [tabs, content] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        NSLayoutConstraint.activate([
            tabs.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 8),
            tabs.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            content.topAnchor.constraint(equalTo: tabs.bottomAnchor, constant: 6),
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        view = root
        show(.comments)
    }

    func show(_ t: Tab) {
        loadViewIfNeeded()
        tab = t
        tabs.selectedSegment = t.rawValue
        content.subviews.forEach { $0.removeFromSuperview() }
        if t == .citations, let citations {
            if citations.parent == nil { addChild(citations) }
            pin(citations.view, in: content)
        } else {
            pin([comments, changes, history][min(t.rawValue, 2)], in: content)
        }
        reload()
    }

    func reload() {
        switch tab {
        case .comments: comments.reload()
        case .changes: changes.reload()
        case .history: history.reload()
        case .citations: citations?.scanIfNeeded()
        }
    }

    @objc private func tabChanged() { show(Tab(rawValue: tabs.selectedSegment) ?? .comments) }
}

// MARK: - Comments

final class TeXCommentsPane: NSView, NSTextViewDelegate {
    weak var owner: TeXWindowController?
    private let filter = NSSegmentedControl(labels: ["Open", "Resolved", "All"], trackingMode: .selectOne, target: nil, action: nil)
    private let addButton = NSButton()
    private let composer = NSStackView()
    private let quote = WrapLabel("", size: 11, color: .secondaryLabelColor, italic: true, lines: 3)
    private let input = NSTextView()
    private var pending: (file: String, range: NSRange, anchor: String)?
    private let (scroll, list) = scrollingStack()
    private var replyTarget: UUID?

    override init(frame: NSRect) {
        super.init(frame: frame)
        filter.selectedSegment = 0
        filter.controlSize = .small
        filter.target = self
        filter.action = #selector(reloadAction)
        addButton.title = "Comment"
        addButton.image = NSImage(systemSymbolName: "plus.bubble", accessibilityDescription: nil)
        addButton.imagePosition = .imageLeading
        addButton.bezelStyle = .push
        addButton.controlSize = .small
        addButton.target = self
        addButton.action = #selector(addTapped)
        addButton.toolTip = "Comment on the selected text (⌥⌘M)"
        let header = NSStackView(views: [filter, NSView(), addButton])
        header.orientation = .horizontal

        input.isRichText = false
        input.font = .systemFont(ofSize: 13)
        input.textContainerInset = NSSize(width: 4, height: 6)
        input.delegate = self
        let inputScroll = NSScrollView()
        inputScroll.documentView = input
        inputScroll.hasVerticalScroller = true
        inputScroll.borderType = .bezelBorder
        input.autoresizingMask = [.width]
        inputScroll.heightAnchor.constraint(equalToConstant: 70).isActive = true
        let cancel = button("Cancel", target: self, action: #selector(cancelCompose))
        let post = button("Comment", target: self, action: #selector(submit))
        post.keyEquivalent = "\r"
        post.keyEquivalentModifierMask = .command
        let buttons = NSStackView(views: [NSView(), cancel, post])
        buttons.orientation = .horizontal
        for v in [quote, inputScroll, buttons] as [NSView] { composer.addArrangedSubview(v) }
        composer.orientation = .vertical
        composer.alignment = .leading
        composer.spacing = 6
        composer.isHidden = true
        for v in [quote, inputScroll, buttons] as [NSView] { v.widthAnchor.constraint(equalTo: composer.widthAnchor).isActive = true }

        for v in [header, composer, scroll] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            composer.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            composer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            composer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            scroll.topAnchor.constraint(equalTo: composer.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func beginCompose(file: String, range: NSRange, anchor: String) {
        pending = (file, range, anchor)
        replyTarget = nil
        quote.stringValue = "“\(anchor.count > 200 ? String(anchor.prefix(200)) + "…" : anchor)”"
        quote.isHidden = false
        input.string = ""
        composer.isHidden = false
        window?.makeFirstResponder(input)
    }

    private func beginReply(_ id: UUID) {
        pending = nil
        replyTarget = id
        quote.stringValue = "Reply"
        input.string = ""
        composer.isHidden = false
        window?.makeFirstResponder(input)
    }

    @objc private func addTapped() { owner?.addComment(nil) }

    @objc private func cancelCompose() {
        composer.isHidden = true
        pending = nil
        replyTarget = nil
        owner?.focusEditor()
    }

    @objc private func submit() {
        let text = input.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let owner else { cancelCompose(); return }
        if let p = pending {
            owner.project.comments.add(TeXComment(file: p.file, location: p.range.location, length: p.range.length, anchor: p.anchor, text: text))
        } else if let id = replyTarget {
            owner.project.comments.update(id) { $0.replies.append(.init(text: text, date: Date())) }
        }
        composer.isHidden = true
        pending = nil
        replyTarget = nil
        owner.commentsChanged()
        owner.focusEditor()
    }

    @objc private func reloadAction() { reload() }

    func reload() {
        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let owner else { return }
        let all = owner.project.comments.comments
        let shown = all.filter { filter.selectedSegment == 2 || $0.resolved == (filter.selectedSegment == 1) }
        if shown.isEmpty {
            let empty = WrapLabel(all.isEmpty ? "No comments yet.\n\nSelect some LaTeX in the editor and press ⌥⌘M (or the Comment button) to comment on it."
                                              : "Nothing here.", size: 12, color: .secondaryLabelColor)
            empty.alignment = .center
            list.addArrangedSubview(empty)
            empty.widthAnchor.constraint(equalTo: list.widthAnchor, constant: -20).isActive = true
            return
        }
        let order = owner.project.files
        let grouped = Dictionary(grouping: shown, by: \.file)
        for file in grouped.keys.sorted(by: { (order.firstIndex(of: $0) ?? 999) < (order.firstIndex(of: $1) ?? 999) }) {
            let header = label(file, size: 11, weight: .semibold, color: .secondaryLabelColor)
            list.addArrangedSubview(header)
            for c in grouped[file]!.sorted(by: { $0.location < $1.location }) {
                let card = card(for: c)
                list.addArrangedSubview(card)
                card.widthAnchor.constraint(equalTo: list.widthAnchor, constant: -20).isActive = true
            }
        }
    }

    private func card(for c: TeXComment) -> NSView {
        let card = CardView()
        card.tint = c.id == owner?.selectedCommentID ? NSColor.systemYellow.withAlphaComponent(0.18) : nil
        let id = c.id
        card.onClick = { [weak self] in self?.owner?.reveal(commentID: id) }
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5
        let anchor = WrapLabel(c.isDetached ? "Text was deleted: “\(c.anchor)”" : "“\(c.anchor)”", size: 11, color: c.isDetached ? .systemRed : .secondaryLabelColor, italic: true, lines: 3)
        let body = WrapLabel(c.text, size: 13)
        let df = DateFormatter()
        df.dateStyle = .short
        df.timeStyle = .short
        var views: [NSView] = [anchor, body]
        for r in c.replies {
            let reply = WrapLabel("↳ \(r.text)", size: 12)
            views.append(reply)
        }
        let date = label(df.string(from: c.created), size: 10, color: .tertiaryLabelColor)
        let reply = button("Reply", target: self, action: #selector(replyTapped(_:)))
        let resolve = button(c.resolved ? "Reopen" : "Resolve", symbol: c.resolved ? "arrow.uturn.backward" : "checkmark", target: self, action: #selector(resolveTapped(_:)))
        let delete = button("", symbol: "trash", target: self, action: #selector(deleteTapped(_:)))
        delete.toolTip = "Delete comment"
        for b in [reply, resolve, delete] { b.identifier = NSUserInterfaceItemIdentifier(id.uuidString) }
        let footer = NSStackView(views: [date, NSView(), reply, resolve, delete])
        footer.orientation = .horizontal
        views.append(footer)
        for v in views {
            stack.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        pin(stack, in: card, insets: NSEdgeInsets(top: 10, left: 12, bottom: 8, right: 10))
        return card
    }

    private func commentID(_ sender: NSButton) -> UUID? { sender.identifier.flatMap { UUID(uuidString: $0.rawValue) } }

    @objc private func replyTapped(_ sender: NSButton) { if let id = commentID(sender) { beginReply(id) } }

    @objc private func resolveTapped(_ sender: NSButton) {
        guard let id = commentID(sender), let owner else { return }
        owner.project.comments.update(id) { $0.resolved.toggle() }
        owner.commentsChanged()
    }

    @objc private func deleteTapped(_ sender: NSButton) {
        guard let id = commentID(sender), let owner else { return }
        owner.project.comments.remove(id)
        owner.commentsChanged()
    }
}

// MARK: - Tracked changes

final class TeXChangesPane: NSView {
    weak var owner: TeXWindowController?
    private let basePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let highlight = NSButton(checkboxWithTitle: "Highlight in editor", target: nil, action: nil)
    private let summary = label("", size: 11, color: .secondaryLabelColor)
    private let (scroll, list) = scrollingStack()
    private var versions: [TeXHistory.Version] = []
    private var rows: [(file: String, line: Int, change: TeXDiff.Change)] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        basePopup.controlSize = .small
        basePopup.target = self
        basePopup.action = #selector(baseChanged)
        highlight.controlSize = .small
        highlight.target = self
        highlight.action = #selector(highlightToggled)
        let acceptAll = button("Accept All", symbol: "checkmark.circle", target: self, action: #selector(acceptAll))
        let rejectAll = button("Reject All", symbol: "xmark.circle", target: self, action: #selector(rejectAll))
        let since = label("Changes since", size: 11, color: .secondaryLabelColor)
        let row1 = NSStackView(views: [since, basePopup])
        row1.orientation = .horizontal
        let row2 = NSStackView(views: [highlight, NSView(), acceptAll, rejectAll])
        row2.orientation = .horizontal
        for v in [row1, row2, summary, scroll] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            row1.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            row1.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            row1.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            basePopup.widthAnchor.constraint(lessThanOrEqualToConstant: 260),
            row2.topAnchor.constraint(equalTo: row1.bottomAnchor, constant: 6),
            row2.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            row2.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            summary.topAnchor.constraint(equalTo: row2.bottomAnchor, constant: 6),
            summary.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            summary.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            scroll.topAnchor.constraint(equalTo: summary.bottomAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func reload() {
        guard let owner else { return }
        highlight.state = owner.highlightChanges ? .on : .off
        versions = owner.project.history.versions(limit: 200)
        basePopup.removeAllItems()
        let df = DateFormatter()
        df.dateStyle = .short
        df.timeStyle = .short
        for v in versions {
            basePopup.addItem(withTitle: (v.label.map { "★ \($0) · " } ?? "") + df.string(from: v.date) + " · " + v.message)
            basePopup.lastItem?.representedObject = v.id
        }
        if let base = owner.baselineID, let i = versions.firstIndex(where: { $0.id == base }) { basePopup.selectItem(at: i) }

        rows = owner.allChanges()
        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let files = Set(rows.map(\.file)).count
        summary.stringValue = rows.isEmpty ? "No changes since this version." : "\(rows.count) change\(rows.count == 1 ? "" : "s") in \(files) file\(files == 1 ? "" : "s")"
        var lastFile: String?
        for (i, r) in rows.prefix(400).enumerated() {
            if r.file != lastFile {
                list.addArrangedSubview(label(r.file, size: 11, weight: .semibold, color: .secondaryLabelColor))
                lastFile = r.file
            }
            let card = changeCard(r, index: i)
            list.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: list.widthAnchor, constant: -20).isActive = true
        }
    }

    private func excerpt(_ s: String) -> String {
        let t = s.replacingOccurrences(of: "\n", with: "⏎ ")
        return t.count > 220 ? String(t.prefix(220)) + "…" : t
    }

    private func changeCard(_ r: (file: String, line: Int, change: TeXDiff.Change), index: Int) -> NSView {
        let card = CardView()
        card.onClick = { [weak self] in self?.owner?.reveal(change: r.change, in: r.file) }
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        var views: [NSView] = []
        let kind = r.change.isInsertion ? "Added" : (r.change.isDeletion ? "Deleted" : "Replaced")
        views.append(label("\(kind) · line \(r.line)", size: 10, weight: .medium, color: .tertiaryLabelColor))
        if !r.change.oldText.isEmpty {
            let old = WrapLabel("", size: 12, lines: 4)
            old.attributedStringValue = NSAttributedString(string: excerpt(r.change.oldText), attributes: [
                .foregroundColor: NSColor.systemRed, .strikethroughStyle: NSUnderlineStyle.single.rawValue, .font: TeXHighlighter.font])
            views.append(old)
        }
        if !r.change.newText.isEmpty {
            let new = WrapLabel("", size: 12, lines: 4)
            new.attributedStringValue = NSAttributedString(string: excerpt(r.change.newText), attributes: [
                .backgroundColor: NSColor.systemGreen.withAlphaComponent(0.22), .font: TeXHighlighter.font])
            views.append(new)
        }
        let accept = button("Accept", symbol: "checkmark", target: self, action: #selector(acceptOne(_:)))
        let reject = button("Reject", symbol: "xmark", target: self, action: #selector(rejectOne(_:)))
        accept.tag = index
        reject.tag = index
        let footer = NSStackView(views: [NSView(), accept, reject])
        footer.orientation = .horizontal
        views.append(footer)
        for v in views {
            stack.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        pin(stack, in: card, insets: NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 10))
        return card
    }

    @objc private func baseChanged() {
        guard let id = basePopup.selectedItem?.representedObject as? String else { return }
        owner?.setBaseline(id)
    }

    @objc private func highlightToggled() { owner?.highlightChanges = highlight.state == .on }

    @objc private func acceptOne(_ sender: NSButton) {
        guard rows.indices.contains(sender.tag) else { return }
        owner?.accept(rows[sender.tag].change, in: rows[sender.tag].file)
    }

    @objc private func rejectOne(_ sender: NSButton) {
        guard rows.indices.contains(sender.tag) else { return }
        owner?.reject(rows[sender.tag].change, in: rows[sender.tag].file)
    }

    @objc private func acceptAll() { owner?.acceptAllChanges() }
    @objc private func rejectAll() { owner?.rejectAllChanges() }
}

// MARK: - History

final class TeXHistoryPane: NSView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    weak var owner: TeXWindowController?
    private let table = NSTableView()
    private var versions: [TeXHistory.Version] = []
    private let df: DateFormatter = {
        let f = DateFormatter()
        f.doesRelativeDateFormatting = true
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    override init(frame: NSRect) {
        super.init(frame: frame)
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("v")))
        table.headerView = nil
        table.rowHeight = 50
        table.style = .inset
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(viewChanges)
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let view = button("View Changes", symbol: "eye", target: self, action: #selector(viewChanges))
        let compare = button("Compare to Now", symbol: "arrow.left.arrow.right", target: self, action: #selector(compare))
        let labelB = button("Label…", symbol: "tag", target: self, action: #selector(labelVersion))
        let restore = button("Restore…", symbol: "clock.arrow.circlepath", target: self, action: #selector(restore))
        let bar1 = NSStackView(views: [view, compare])
        bar1.orientation = .horizontal
        let bar2 = NSStackView(views: [labelB, restore])
        bar2.orientation = .horizontal
        let hint = label("Every save is a version. Double-click to see what changed.", size: 11, color: .secondaryLabelColor)
        for v in [hint, scroll, bar1, bar2] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            hint.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            hint.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            hint.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            scroll.topAnchor.constraint(equalTo: hint.bottomAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            bar1.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 8),
            bar1.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            bar2.topAnchor.constraint(equalTo: bar1.bottomAnchor, constant: 6),
            bar2.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            bar2.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func reload() {
        guard let owner else { return }
        let selected = selectedVersion?.id
        versions = owner.project.history.versions()
        table.reloadData()
        if let selected, let i = versions.firstIndex(where: { $0.id == selected }) {
            table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
        }
    }

    private var selectedVersion: TeXHistory.Version? {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        return versions.indices.contains(row) ? versions[row] : nil
    }

    func numberOfRows(in tableView: NSTableView) -> Int { versions.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let v = versions[row]
        let cell = NSTableCellView()
        let title = NSMutableAttributedString()
        if let l = v.label {
            title.append(NSAttributedString(string: "★ \(l)  ", attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.controlAccentColor]))
        }
        title.append(NSAttributedString(string: df.string(from: v.date), attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium)]))
        let added = v.files.reduce(0) { $0 + $1.added }, removed = v.files.reduce(0) { $0 + $1.removed }
        let names = v.files.map { ($0.path as NSString).lastPathComponent }
        let detail = "\(v.message)  ·  +\(added) −\(removed)" + (names.isEmpty ? "" : "  ·  " + names.prefix(3).joined(separator: ", ") + (names.count > 3 ? "…" : ""))
        let t = NSTextField(labelWithAttributedString: title)
        let d = label(detail, size: 11, color: .secondaryLabelColor)
        let stack = NSStackView(views: [t, d])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
            stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            d.widthAnchor.constraint(lessThanOrEqualTo: cell.widthAnchor, constant: -8),
        ])
        return cell
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard selectedVersion != nil else { return }
        for (t, s) in [("View Changes", #selector(viewChanges)), ("Compare to Now", #selector(compare)), ("Label This Version…", #selector(labelVersion)),
                       ("Track Changes Since This Version", #selector(useAsBaseline)), ("Restore This Version…", #selector(restore))] {
            menu.addItem(withTitle: t, action: s, keyEquivalent: "").target = self
        }
    }

    @objc private func viewChanges() { if let v = selectedVersion { owner?.showVersion(v, compareToNow: false) } }
    @objc private func compare() { if let v = selectedVersion { owner?.showVersion(v, compareToNow: true) } }
    @objc private func useAsBaseline() { if let v = selectedVersion { owner?.setBaseline(v.id) } }
    @objc private func restore() { if let v = selectedVersion { owner?.restore(v, file: nil) } }

    @objc private func labelVersion() {
        guard let v = selectedVersion, let owner, let window else { return }
        let alert = NSAlert()
        alert.messageText = "Label this version"
        alert.informativeText = "For example “Sent to co-author” or “Submitted”. Leave empty to remove the label."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = v.label ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            owner.project.history.setLabel(field.stringValue.trimmingCharacters(in: .whitespaces), for: v.id)
            self?.reload()
        }
    }
}
