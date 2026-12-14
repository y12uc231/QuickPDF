import AppKit
import PDFKit

/// What the format bar should show for the current tool, selection or text being typed.
struct StyleState {
    enum Kind { case none, text, stroke, markup, note }
    var kind: Kind = .none
    var title = ""
    var color = Palette.black
    var text: TextStyle?
    var width: CGFloat?
    var shape: ShapeKind?
    var shapeChangeable = true
    var fill: NSColor?
    var showsFill = false
    var icon: PDFTextAnnotationIconType?
}

/// PDFView that owns the annotation tools, their mouse handling and undo.
final class EditorPDFView: PDFView, NSTextViewDelegate, NSPopoverDelegate {
    var tool: Tool = .select {
        didSet { if tool != oldValue { toolDidChange() } }
    }
    var colors: [Tool: NSColor] = Dictionary(uniqueKeysWithValues: Tool.allCases.map { ($0, $0.defaultColor) })
    /// The tool whose color the format bar edits (Select edits the highlight color).
    var colorTool: Tool { tool == .select ? .highlight : (tool == .editText ? .text : tool) }
    var currentColor: NSColor { colors[colorTool] ?? Palette.black }
    var strokeWidths: [Tool: CGFloat] = [.draw: 2, .shape: 2]
    var shapeKind: ShapeKind = .rectangle
    var shapeFill: NSColor?
    var textStyle = TextStyle()
    var noteIcon: PDFTextAnnotationIconType = .note
    /// Typing continues while focus is in this view (the format bar's size field).
    weak var formatBar: NSView?

    weak var docUndoManager: UndoManager?
    var onChange: (() -> Void)?
    var onPagesChanged: (() -> Void)?
    var onToolChange: ((Tool) -> Void)?
    var onAnnotationSelected: ((PDFAnnotation?) -> Void)?
    var onStyleChange: (() -> Void)?
    var onOpenURL: ((URL, String?) -> Void)?
    /// Finds the reference entry under a rect on a page (page index, rect) → key, label, status.
    var referenceAt: ((Int, CGRect) -> (key: String, label: String, status: VerifyStatus)?)?
    var onMarkReference: ((String, VerifyStatus) -> Void)?
    private var menuReferenceKey: String?

    private(set) var selectedAnnotation: PDFAnnotation?
    private let selectionBox = SelectionBox()
    private var drag: Drag?
    private var pendingMarkup: PDFAnnotation?
    private var stroke: Stroke?
    private var shaping: Shaping?
    private var textEdit: TextEdit?
    private var comment: CommentSession?
    private var menuTarget: PageAnnotation?
    /// Text boxes whose width the user fixed (resized, or replacing a paragraph); session only.
    private var fixedWidthBoxes = Set<ObjectIdentifier>()

    private struct Drag {
        enum Mode { case move, resize(corner: Int) }
        let annotation: PDFAnnotation
        let page: PDFPage
        let start: CGPoint
        let original: CGRect
        let mode: Mode
        var moved = false
    }

    private struct Stroke {
        let page: PDFPage
        var points: [CGPoint]
        let overlay: InkOverlay
    }

    private struct Shaping {
        let page: PDFPage
        let start: CGPoint
        var end: CGPoint
        let overlay: ShapeOverlay
    }

    private struct TextEdit {
        let page: PDFPage
        let view: InlineTextView
        var font: NSFont
        var color: NSColor
        var alignment: NSTextAlignment
        let topLeft: CGPoint
        let wrapWidth: CGFloat
        let fixedWidth: Bool
        let existing: PDFAnnotation?
        let replacing: (rect: CGRect, original: String, font: NSFont, color: NSColor)?
    }

    private struct CommentSession {
        let popover: NSPopover
        let editor: CommentEditor
        let annotation: PDFAnnotation
        let page: PDFPage
        let isNew: Bool
        var others: [PageAnnotation] = []
        var prefix = ""
        var original: String?
        var all: [PageAnnotation] { [(annotation, page)] + others }
    }

    static let replacePrefix = "Replace with: "

    private var undo: UndoManager? { docUndoManager ?? undoManager }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setUp()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setUp()
    }

    private func setUp() {
        clipsToBounds = true
        selectionBox.isHidden = true
        addSubview(selectionBox)
        registerForDraggedTypes([.fileURL])
        NotificationCenter.default.addObserver(self, selector: #selector(scaleChanged), name: .PDFViewScaleChanged, object: self)
    }

    /// Re-attach scroll tracking after the document changes.
    func observeScrolling() {
        NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        guard let clip = documentView?.enclosingScrollView?.contentView else { return }
        clip.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged), name: NSView.boundsDidChangeNotification, object: clip)
    }

    @objc private func scaleChanged() {
        commitEditing()
        updateOverlays()
    }

    @objc private func viewportChanged() { updateOverlays() }

    override func layout() {
        super.layout()
        updateOverlays()
    }

    var hasPendingEdit: Bool { textEdit != nil || comment != nil }
    var isEditingText: Bool { textEdit != nil }

    // MARK: Tools

    private func toolDidChange() {
        commitEditing()
        select(nil)
        stroke?.overlay.removeFromSuperview()
        stroke = nil
        shaping?.overlay.removeFromSuperview()
        shaping = nil
        if let sel = nonEmptySelection {
            if let type = tool.markupType {
                applyMarkup(type, color: currentColor, to: sel)
                clearSelection()
            } else if tool == .editText {
                beginReplace(sel)
            }
        }
        onToolChange?(tool)
        onStyleChange?()
    }

    private var nonEmptySelection: PDFSelection? {
        guard let sel = currentSelection, let s = sel.string,
              !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return sel
    }

    func applyMarkup(_ type: PDFAnnotationSubtype, color: NSColor, to sel: PDFSelection) {
        let items = Annot.markup(type, selection: sel, color: color)
        guard let first = items.first else { return }
        add(items, name: Annot.displayName(first.annotation))
    }

    // MARK: Style (driven by the format bar)

    var styleState: StyleState {
        var s = StyleState()
        if let e = textEdit {
            s.kind = .text
            s.title = e.replacing != nil ? "Edit Text" : "Text"
            s.color = e.color
            s.text = TextStyle(font: e.font, alignment: e.alignment)
            return s
        }
        if let a = selectedAnnotation {
            s.title = Annot.displayName(a)
            s.color = Annot.displayColor(a)
            switch Annot.kind(a) {
            case "FreeText":
                s.kind = .text
                s.text = TextStyle(font: a.font ?? textStyle.font, alignment: a.alignment)
            case "Ink":
                s.kind = .stroke
                s.width = a.border?.lineWidth ?? 1
            case "Square", "Circle":
                s.kind = .stroke
                s.width = a.border?.lineWidth ?? 1
                s.shape = Annot.isKind(a, .square) ? .rectangle : .oval
                s.shapeChangeable = false
                s.fill = a.interiorColor
                s.showsFill = true
            case "Line":
                s.kind = .stroke
                s.width = a.border?.lineWidth ?? 1
                s.shape = a.endLineStyle == .none ? .line : .arrow
            case "Text":
                s.kind = .note
                s.icon = a.iconType
            default:
                s.kind = Annot.isMarkup(a) ? .markup : .none
            }
            return s
        }
        s.title = tool.title
        s.color = currentColor
        switch tool {
        case .text, .editText:
            s.kind = .text
            s.text = textStyle
        case .draw:
            s.kind = .stroke
            s.width = strokeWidths[.draw]
        case .shape:
            s.kind = .stroke
            s.width = strokeWidths[.shape]
            s.shape = shapeKind
            s.fill = shapeFill
            s.showsFill = shapeKind == .rectangle || shapeKind == .oval
        case .highlight, .underline, .strike:
            s.kind = .markup
        case .note:
            s.kind = .note
            s.icon = noteIcon
        case .select:
            s.kind = .none
        }
        return s
    }

    func applyColor(_ color: NSColor) {
        if var e = textEdit {
            e.color = color
            textEdit = e
            e.view.textColor = color
        } else if let a = selectedAnnotation {
            recolor(a, color)
        } else {
            colors[colorTool] = color
        }
        onStyleChange?()
    }

    func applyTextStyle(_ change: (inout TextStyle) -> Void) {
        if var e = textEdit {
            var s = TextStyle(font: e.font, alignment: e.alignment)
            change(&s)
            e.font = s.font
            e.alignment = s.alignment
            textEdit = e
            e.view.alignment = s.alignment
            layoutEditor()
            if e.replacing == nil { textStyle = s }
        } else if let a = selectedAnnotation, Annot.isKind(a, .freeText), let page = a.page {
            var s = TextStyle(font: a.font ?? textStyle.font, alignment: a.alignment)
            change(&s)
            set(a, \.font, s.font, name: "Format Text")
            set(a, \.alignment, s.alignment, name: "Format Text")
            refit(a, on: page)
            textStyle = s
        } else {
            change(&textStyle)
        }
        onStyleChange?()
    }

    func applyStrokeWidth(_ width: CGFloat) {
        if let a = selectedAnnotation, ["Ink", "Square", "Circle", "Line"].contains(Annot.kind(a)) {
            let border = PDFBorder()
            border.lineWidth = width
            border.style = a.border?.style ?? .solid
            set(a, \.border, border, name: "Line Width")
        } else {
            strokeWidths[tool == .shape ? .shape : .draw] = width
        }
        onStyleChange?()
    }

    func applyShapeKind(_ kind: ShapeKind) {
        if let a = selectedAnnotation, Annot.isKind(a, .line) {
            if kind == .line || kind == .arrow {
                set(a, \.endLineStyle, kind == .arrow ? .openArrow : .none, name: "Arrow")
            }
        } else {
            shapeKind = kind
            if tool != .shape { tool = .shape }
        }
        onStyleChange?()
    }

    func applyFill(_ fill: NSColor?) {
        if let a = selectedAnnotation, Annot.isKind(a, .square) || Annot.isKind(a, .circle) {
            set(a, \.interiorColor, fill, name: "Fill")
        } else {
            shapeFill = fill
        }
        onStyleChange?()
    }

    func applyNoteIcon(_ icon: PDFTextAnnotationIconType) {
        if let a = selectedAnnotation, Annot.isKind(a, .text) {
            set(a, \.iconType, icon, name: "Note Icon")
        } else {
            noteIcon = icon
        }
        onStyleChange?()
    }

    /// Puts keyboard focus back in the text being typed (after using the format bar).
    func refocusEditor() {
        if let e = textEdit { window?.makeFirstResponder(e.view) }
    }

    static let fontSizes: [CGFloat] = [6, 7, 8, 9, 10, 11, 12, 13, 14, 16, 18, 20, 24, 28, 32, 36, 42, 48, 56, 64, 72]

    @objc func qpBold(_ sender: Any?) { applyTextStyle { $0.bold.toggle() } }
    @objc func qpItalic(_ sender: Any?) { applyTextStyle { $0.italic.toggle() } }
    @objc func qpBigger(_ sender: Any?) { applyTextStyle { s in s.size = Self.fontSizes.first { $0 > s.size + 0.01 } ?? s.size + 8 } }
    @objc func qpSmaller(_ sender: Any?) { applyTextStyle { s in s.size = Self.fontSizes.last { $0 < s.size - 0.01 } ?? max(4, s.size - 1) } }
    @objc func qpAlignLeft(_ sender: Any?) { applyTextStyle { $0.alignment = .left } }
    @objc func qpAlignCenter(_ sender: Any?) { applyTextStyle { $0.alignment = .center } }
    @objc func qpAlignRight(_ sender: Any?) { applyTextStyle { $0.alignment = .right } }

    // MARK: Mouse

    /// PDFKit's page views take clicks themselves; route mouse-downs over pages
    /// here so the tools see them (drags and mouse-ups follow the mouse-down view).
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        guard let type = NSApp.currentEvent?.type, type == .leftMouseDown || type == .rightMouseDown,
              let hit, let doc = documentView, hit === doc || hit.isDescendant(of: doc) else { return hit }
        return self
    }

    private func handle(at vp: NSPoint) -> Int? {
        guard tool == .select, let a = selectedAnnotation, Annot.isResizable(a), !selectionBox.isHidden else { return nil }
        return selectionBox.handleCenters.firstIndex { hypot($0.x - vp.x, $0.y - vp.y) <= SelectionBox.handleSize }
    }

    override func mouseDown(with event: NSEvent) {
        commitEditing()
        window?.makeFirstResponder(self)
        pendingMarkup = nil
        let vp = convert(event.locationInWindow, from: nil)
        if let corner = handle(at: vp), let a = selectedAnnotation, let page = a.page {
            drag = Drag(annotation: a, page: page, start: convert(vp, to: page), original: a.bounds, mode: .resize(corner: corner))
            return
        }
        guard let page = page(for: vp, nearest: false) else {
            select(nil)
            super.mouseDown(with: event)
            return
        }
        let pp = convert(vp, to: page)
        let hit = hitAnnotation(on: page, at: pp)

        switch tool {
        case .select:
            if let hit, Annot.isMovable(hit) {
                select(hit)
                if event.clickCount >= 2 {
                    edit(hit, on: page)
                } else {
                    drag = Drag(annotation: hit, page: page, start: pp, original: hit.bounds, mode: .move)
                }
                return
            }
            select(nil)
            if let hit, Annot.isMarkup(hit) { pendingMarkup = hit }
            passToPDFKit(event)

        case .highlight, .underline, .strike, .editText:
            select(nil)
            passToPDFKit(event)

        case .note, .text:
            let placing = tool
            tool = .select
            if let hit, Annot.isKind(hit, .text) || Annot.isKind(hit, .freeText) {
                select(hit)
                edit(hit, on: page)
            } else if placing == .note {
                let note = Annot.note(at: pp, color: colors[.note] ?? Palette.yellow)
                note.iconType = noteIcon
                page.addAnnotation(note)
                annotationsChanged(on: page)
                select(note)
                editComment(note, on: page, isNew: true)
            } else {
                beginNewTextBox(at: pp, on: page)
            }

        case .draw:
            select(nil)
            let overlay = InkOverlay(color: currentColor, width: (strokeWidths[.draw] ?? 2) * viewScale(on: page))
            overlay.frame = bounds
            overlay.autoresizingMask = [.width, .height]
            addSubview(overlay, positioned: .above, relativeTo: nil)
            overlay.add(vp)
            stroke = Stroke(page: page, points: [pp], overlay: overlay)

        case .shape:
            select(nil)
            let overlay = ShapeOverlay(kind: shapeKind, color: currentColor, width: (strokeWidths[.shape] ?? 2) * viewScale(on: page))
            overlay.frame = bounds
            overlay.autoresizingMask = [.width, .height]
            overlay.start = vp
            overlay.end = vp
            addSubview(overlay, positioned: .above, relativeTo: nil)
            shaping = Shaping(page: page, start: pp, end: pp, overlay: overlay)
        }
    }

    /// Shift makes squares/circles and snaps lines to 45°.
    private func constrained(_ p: CGPoint, from start: CGPoint, shift: Bool) -> CGPoint {
        guard shift else { return p }
        let dx = p.x - start.x, dy = p.y - start.y
        if shapeKind == .line || shapeKind == .arrow {
            let angle = (atan2(dy, dx) / (.pi / 4)).rounded() * (.pi / 4)
            let len = hypot(dx, dy)
            return CGPoint(x: start.x + len * cos(angle), y: start.y + len * sin(angle))
        }
        let side = max(abs(dx), abs(dy))
        return CGPoint(x: start.x + (dx < 0 ? -side : side), y: start.y + (dy < 0 ? -side : side))
    }

    override func mouseDragged(with event: NSEvent) {
        let vp = convert(event.locationInWindow, from: nil)
        if var d = drag {
            let pp = convert(vp, to: d.page)
            let dx = pp.x - d.start.x, dy = pp.y - d.start.y
            guard d.moved || hypot(dx, dy) > 2 else { return }
            d.moved = true
            drag = d
            switch d.mode {
            case .move:
                d.annotation.bounds = d.original.offsetBy(dx: dx, dy: dy)
            case .resize(let corner):
                d.annotation.bounds = resized(d.annotation, original: d.original, corner: corner, to: pp)
            }
            annotationsChanged(on: d.page)
            updateOverlays()
            return
        }
        if var s = stroke {
            s.points.append(convert(vp, to: s.page))
            stroke = s
            s.overlay.add(vp)
            return
        }
        if var s = shaping {
            s.end = constrained(convert(vp, to: s.page), from: s.start, shift: event.modifierFlags.contains(.shift))
            shaping = s
            s.overlay.end = convert(s.end, from: s.page)
            return
        }
        super.mouseDragged(with: event)
    }

    private func resized(_ a: PDFAnnotation, original o: CGRect, corner: Int, to p: CGPoint) -> CGRect {
        let fixedX = corner % 2 == 0 ? o.maxX : o.minX
        let fixedY = corner < 2 ? o.maxY : o.minY
        let minSize: CGFloat = 10
        let x0 = corner % 2 == 0 ? min(p.x, fixedX - minSize) : fixedX
        let x1 = corner % 2 == 0 ? fixedX : max(p.x, fixedX + minSize)
        var r = CGRect(x: x0, y: 0, width: x1 - x0, height: 0)
        if Annot.isKind(a, .freeText) {
            let top = corner < 2 ? o.maxY : max(p.y, o.minY + minSize)
            return Annot.textBounds(topLeft: CGPoint(x: r.minX, y: top), text: a.contents ?? "", font: a.font ?? textStyle.font,
                                    wrapWidth: r.width, fixedWidth: true)
        }
        let y0 = corner < 2 ? min(p.y, fixedY - minSize) : fixedY
        let y1 = corner < 2 ? fixedY : max(p.y, fixedY + minSize)
        r.origin.y = y0
        r.size.height = y1 - y0
        return r
    }

    override func mouseUp(with event: NSEvent) {
        if let d = drag {
            drag = nil
            if d.moved {
                let final = d.annotation.bounds
                d.annotation.bounds = d.original
                if case .resize = d.mode {
                    if Annot.isKind(d.annotation, .freeText) { fixedWidthBoxes.insert(ObjectIdentifier(d.annotation)) }
                    set(d.annotation, \.bounds, final, name: "Resize \(Annot.displayName(d.annotation))")
                } else {
                    set(d.annotation, \.bounds, final, name: "Move \(Annot.displayName(d.annotation))")
                }
            }
            return
        }
        if let s = stroke {
            stroke = nil
            s.overlay.removeFromSuperview()
            if let ink = Annot.ink(points: s.points, color: currentColor, width: strokeWidths[.draw] ?? 2) {
                add([(ink, s.page)], name: "Draw")
            }
            return
        }
        if let s = shaping {
            shaping = nil
            s.overlay.removeFromSuperview()
            let fill = shapeKind == .rectangle || shapeKind == .oval ? shapeFill : nil
            if let shape = Annot.shape(shapeKind, from: s.start, to: s.end, color: currentColor, fill: fill, width: strokeWidths[.shape] ?? 2) {
                add([(shape, s.page)], name: shapeKind.title)
            }
            return
        }
        super.mouseUp(with: event)
        finishClick(event)
    }

    /// PDFKit swallows the mouse-up of a plain click (no drag), so handle it here too.
    private func passToPDFKit(_ event: NSEvent) {
        super.mouseDown(with: event)
        if let up = NSApp.currentEvent, up.type == .leftMouseUp, up.timestamp >= event.timestamp {
            finishClick(up)
        }
    }

    private var lastFinishedClick: TimeInterval = -1

    private func finishClick(_ event: NSEvent) {
        guard event.timestamp != lastFinishedClick else { return }
        lastFinishedClick = event.timestamp
        let sel = nonEmptySelection
        switch tool {
        case .select:
            if let m = pendingMarkup, let page = m.page, sel == nil || event.clickCount >= 2 {
                clearSelection()
                select(m)
                if event.clickCount >= 2 { editComment(m, on: page, isNew: false) }
            }
        case .highlight, .underline, .strike:
            if let sel, let type = tool.markupType {
                applyMarkup(type, color: currentColor, to: sel)
                clearSelection()
            }
        case .editText:
            if let sel { beginReplace(sel) }
        default:
            break
        }
        pendingMarkup = nil
    }

    override func mouseMoved(with event: NSEvent) {
        if [.note, .text, .draw, .shape].contains(tool) {
            NSCursor.crosshair.set()
            return
        }
        super.mouseMoved(with: event)
    }

    private func hitAnnotation(on page: PDFPage, at p: CGPoint) -> PDFAnnotation? {
        page.annotations.reversed().first { a in
            Annot.isUser(a) && a.shouldDisplay && Annot.contains(a, p)
        }
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        if mods.isEmpty, let chars = event.charactersIgnoringModifiers?.lowercased(), let scalar = chars.unicodeScalars.first {
            let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
            switch Int(scalar.value) {
            case 0x7f, NSDeleteFunctionKey:
                if selectedAnnotation != nil { deleteSelectedAnnotation(nil); return }
            case 0x1b:
                if selectedAnnotation != nil { select(nil) } else { tool = .select }
                return
            case 0x0d, 0x03:
                if let a = selectedAnnotation, let p = a.page { edit(a, on: p); return }
            case NSLeftArrowFunctionKey: if nudge(dx: -step, dy: 0) { return }
            case NSRightArrowFunctionKey: if nudge(dx: step, dy: 0) { return }
            case NSUpArrowFunctionKey: if nudge(dx: 0, dy: step) { return }
            case NSDownArrowFunctionKey: if nudge(dx: 0, dy: -step) { return }
            default:
                if !event.modifierFlags.contains(.shift), let t = Tool.allCases.first(where: { $0.key == chars }) {
                    tool = t == tool ? .select : t
                    return
                }
            }
        }
        super.keyDown(with: event)
    }

    private func nudge(dx: CGFloat, dy: CGFloat) -> Bool {
        guard let a = selectedAnnotation, Annot.isMovable(a) else { return false }
        set(a, \.bounds, a.bounds.offsetBy(dx: dx, dy: dy), name: "Move \(Annot.displayName(a))")
        return true
    }

    @objc func deleteSelectedAnnotation(_ sender: Any?) {
        guard let a = selectedAnnotation, let p = a.page else { return }
        remove([(a, p)], name: "Delete \(Annot.displayName(a))")
    }

    // MARK: Selection

    func select(_ a: PDFAnnotation?) {
        guard a !== selectedAnnotation else { return }
        selectedAnnotation = a
        updateOverlays()
        onAnnotationSelected?(a)
        onStyleChange?()
    }

    func reveal(_ a: PDFAnnotation, on page: PDFPage) {
        commitEditing()
        go(to: a.bounds.insetBy(dx: -40, dy: -120), on: page)
        select(a)
    }

    private func updateOverlays() {
        if let a = selectedAnnotation, let page = a.page {
            let handles = tool == .select && Annot.isResizable(a)
            selectionBox.showsHandles = handles
            selectionBox.frame = convert(a.bounds, from: page).insetBy(dx: handles ? -6 : -3, dy: handles ? -6 : -3)
            selectionBox.isHidden = false
            if subviews.last !== selectionBox, textEdit == nil {
                addSubview(selectionBox, positioned: .above, relativeTo: nil)
            }
        } else {
            selectionBox.isHidden = true
        }
        if textEdit != nil { layoutEditor() }
    }

    private func viewScale(on page: PDFPage) -> CGFloat {
        let r = convert(CGRect(x: 0, y: 0, width: 100, height: 100), from: page)
        return sqrt(abs(r.width * r.height)) / 100
    }

    // MARK: Editing annotations

    func edit(_ a: PDFAnnotation, on page: PDFPage) {
        if Annot.isKind(a, .freeText) {
            beginEditTextBox(a, on: page)
        } else {
            editComment(a, on: page, isNew: false)
        }
    }

    func recolor(_ a: PDFAnnotation, _ color: NSColor) {
        if Annot.isKind(a, .freeText) {
            set(a, \.fontColor, color, name: "Change Color")
        } else {
            setColor(a, color)
        }
    }

    /// Like `set(_:\.color…)`, but safe for annotations that have no color.
    private func setColor(_ a: PDFAnnotation, _ color: NSColor) {
        let old = Annot.color(of: a) ?? .clear
        a.color = color
        if Annot.isKind(a, .line) { a.interiorColor = color }
        a.modificationDate = Date()
        undo?.registerUndo(withTarget: self) { $0.setColor(a, old) }
        undo?.setActionName("Change Color")
        if let p = a.page { didChange([(a, p)]) }
    }

    func editComment(_ a: PDFAnnotation, on page: PDFPage, isNew: Bool) {
        let contents = a.contents ?? ""
        let isReplace = contents.hasPrefix(Self.replacePrefix)
        openComment(on: a, page: page, isNew: isNew,
                    heading: isReplace ? "Replace with" : (Annot.isKind(a, .text) ? "Note" : "Comment on \(Annot.displayName(a).lowercased())"),
                    text: isReplace ? String(contents.dropFirst(Self.replacePrefix.count)) : contents,
                    prefix: isReplace ? Self.replacePrefix : "")
    }

    private func openComment(on a: PDFAnnotation, page: PDFPage, isNew: Bool, heading: String, text: String,
                             prefix: String = "", others: [PageAnnotation] = [], original: String? = nil) {
        commitComment()
        let editor = CommentEditor(text: text, heading: heading)
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = editor
        popover.delegate = self
        editor.onDone = { [weak popover] in popover?.performClose(nil) }
        editor.onDelete = { [weak self] in self?.deleteCommentTarget() }
        comment = CommentSession(popover: popover, editor: editor, annotation: a, page: page, isNew: isNew,
                                 others: others, prefix: prefix, original: original)
        popover.show(relativeTo: convert(a.bounds, from: page), of: self, preferredEdge: .maxX)
    }

    private enum Suggestion: Int { case comment, replace, delete }

    /// Review markup on selected text: a comment, a suggested replacement (strikethrough + new text) or a deletion.
    private func suggest(_ kind: Suggestion, on sel: PDFSelection) {
        let original = WebSearch.query(from: sel.string ?? "")
        let isHighlight = kind == .comment
        let items = Annot.markup(isHighlight ? .highlight : .strikeOut, selection: sel,
                                 color: isHighlight ? (colors[.highlight] ?? Palette.yellow) : Palette.red)
        guard let first = items.first else { return }
        clearSelection()
        if kind == .delete {
            first.annotation.contents = "Delete: “\(original)”"
            add(items, name: "Suggest Deletion")
            return
        }
        for (a, p) in items { p.addAnnotation(a) }
        for (_, p) in items { annotationsChanged(on: p) }
        select(first.annotation)
        openComment(on: first.annotation, page: first.page, isNew: true,
                    heading: kind == .replace ? "Replace “\(original.count > 40 ? String(original.prefix(40)) + "…" : original)” with" : "Comment",
                    text: kind == .replace ? original : "", prefix: kind == .replace ? Self.replacePrefix : "",
                    others: Array(items.dropFirst()), original: kind == .replace ? original : nil)
    }

    @objc private func menuSuggest(_ sender: NSMenuItem) {
        guard let kind = Suggestion(rawValue: sender.tag), let sel = nonEmptySelection else { return }
        suggest(kind, on: sel)
    }

    private func deleteCommentTarget() {
        guard let s = comment else { return }
        comment = nil
        s.popover.close()
        if s.isNew {
            for (a, p) in s.all { p.removeAnnotation(a); annotationsChanged(on: p) }
            if selectedAnnotation === s.annotation { select(nil) }
        } else {
            remove([(s.annotation, s.page)], name: "Delete \(Annot.displayName(s.annotation))")
        }
    }

    func popoverDidClose(_ notification: Notification) {
        guard let s = comment, (notification.object as? NSPopover) === s.popover else { return }
        commitComment()
    }

    @discardableResult
    private func commitComment() -> Bool {
        guard let s = comment else { return false }
        comment = nil
        if s.popover.isShown { s.popover.close() }
        let text = s.editor.text
        let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isNew {
            for (a, p) in s.all { p.removeAnnotation(a) }
            guard !empty, trimmed != s.original else {
                for (_, p) in s.all { annotationsChanged(on: p) }
                if selectedAnnotation === s.annotation { select(nil) }
                return false
            }
            s.annotation.contents = s.prefix + trimmed
            let name = s.original != nil ? "Suggest Replacement" : (Annot.isKind(s.annotation, .text) ? "Add Note" : "Add Comment")
            add(s.all, name: name)
            return true
        }
        let newContents = s.prefix + trimmed
        guard newContents != (s.annotation.contents ?? "") else { return false }
        set(s.annotation, \.contents, empty ? nil : newContents, name: "Edit Comment")
        return true
    }

    // MARK: Inline text editing

    private func beginNewTextBox(at p: CGPoint, on page: PDFPage) {
        let font = textStyle.font
        let pad = Annot.textPadding
        let topLeft = CGPoint(x: p.x - pad.width, y: p.y + font.pointSize * 0.7 + pad.height)
        let wrap = max(page.bounds(for: displayBox).maxX - topLeft.x - 18, 80)
        startEditor(TextEdit(page: page, view: makeTextView(), font: font, color: colors[.text] ?? Palette.black,
                             alignment: textStyle.alignment, topLeft: topLeft, wrapWidth: wrap, fixedWidth: false,
                             existing: nil, replacing: nil),
                    text: "", selectAll: false)
    }

    private func beginEditTextBox(_ a: PDFAnnotation, on page: PDFPage) {
        select(nil)
        let fixed = fixedWidthBoxes.contains(ObjectIdentifier(a))
        let topLeft = CGPoint(x: a.bounds.minX, y: a.bounds.maxY)
        let wrap = fixed ? a.bounds.width : max(page.bounds(for: displayBox).maxX - topLeft.x - 12, a.bounds.width)
        a.shouldDisplay = false
        annotationsChanged(on: page)
        startEditor(TextEdit(page: page, view: makeTextView(), font: a.font ?? textStyle.font, color: a.fontColor ?? Palette.black,
                             alignment: a.alignment, topLeft: topLeft, wrapWidth: wrap, fixedWidth: fixed, existing: a, replacing: nil),
                    text: a.contents ?? "", selectAll: false)
    }

    /// Edit Text: cover the selected words and type a replacement in a matching font.
    private func beginReplace(_ sel: PDFSelection) {
        guard let run = Annot.textRun(from: sel) else { return }
        clearSelection()
        let pad = Annot.textPadding
        let topLeft = CGPoint(x: run.rect.minX - pad.width, y: run.rect.maxY + pad.height)
        let multiLine = run.lineCount > 1
        let columnRight = Self.column(around: run.rect, on: run.page)?.maxX ?? run.page.bounds(for: displayBox).maxX - 12
        let wrap = multiLine ? run.rect.width + 2 * pad.width + 2 : max(columnRight - topLeft.x + pad.width, run.rect.width + 2 * pad.width)
        startEditor(TextEdit(page: run.page, view: makeTextView(), font: run.font, color: run.color, alignment: .left,
                             topLeft: topLeft, wrapWidth: wrap, fixedWidth: multiLine, existing: nil,
                             replacing: (run.rect, run.text, run.font, run.color)),
                    text: run.text, selectAll: true)
    }

    /// The text column a line belongs to: the union of nearby lines that overlap it horizontally.
    static func column(around rect: CGRect, on page: PDFPage) -> CGRect? {
        let lines = ReferenceExtractor.lines(of: page, index: 0).map(\.rect)
        let near = lines.filter { abs($0.midY - rect.midY) < max(rect.height, 8) * 6 && $0.minX < rect.maxX && $0.maxX > rect.minX }
        guard let first = near.first else { return nil }
        return near.dropFirst().reduce(first) { $0.union($1) }
    }

    private func makeTextView() -> InlineTextView {
        let tv = InlineTextView(usingTextLayoutManager: false)
        tv.isRichText = false
        tv.allowsUndo = false
        tv.importsGraphics = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isVerticallyResizable = false
        tv.isHorizontallyResizable = false
        tv.textContainer?.widthTracksTextView = false
        tv.textContainer?.heightTracksTextView = false
        tv.textContainer?.lineFragmentPadding = 0
        tv.drawsBackground = true
        tv.wantsLayer = true
        tv.layer?.borderWidth = 1
        tv.layer?.borderColor = NSColor.controlAccentColor.cgColor
        return tv
    }

    private func startEditor(_ edit: TextEdit, text: String, selectAll: Bool) {
        let tv = edit.view
        tv.string = text
        tv.textColor = edit.color
        tv.alignment = edit.alignment
        tv.backgroundColor = edit.replacing != nil ? .white : NSColor.white.withAlphaComponent(0.92)
        tv.delegate = self
        tv.onFinish = { [weak self] in self?.commitEditing() }
        textEdit = edit
        addSubview(tv, positioned: .above, relativeTo: nil)
        layoutEditor()
        window?.makeFirstResponder(tv)
        if selectAll {
            tv.selectAll(nil)
        } else {
            tv.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        }
        onStyleChange?()
    }

    private func layoutEditor() {
        guard let e = textEdit, let lm = e.view.layoutManager, let tc = e.view.textContainer else { return }
        let ratio = viewScale(on: e.page)
        let inset = NSSize(width: Annot.textPadding.width * ratio, height: Annot.textPadding.height * ratio)
        let font = NSFont(descriptor: e.font.fontDescriptor, size: e.font.pointSize * ratio) ?? e.font
        if e.view.font != font { e.view.font = font }
        e.view.textContainerInset = inset
        tc.containerSize = NSSize(width: max(e.wrapWidth * ratio - 2 * inset.width, 10), height: .greatestFiniteMagnitude)
        lm.ensureLayout(for: tc)
        let used = lm.usedRect(for: tc)
        let w = e.fixedWidth ? e.wrapWidth * ratio : max(used.width + 2 * inset.width + font.pointSize, 60)
        let h = max(used.height, lm.defaultLineHeight(for: font)) + 2 * inset.height
        let tl = convert(e.topLeft, from: e.page)
        e.view.frame = isFlipped
            ? NSRect(x: tl.x, y: tl.y, width: w, height: h)
            : NSRect(x: tl.x, y: tl.y - h, width: w, height: h)
    }

    func textDidChange(_ notification: Notification) { layoutEditor() }

    func textDidEndEditing(_ notification: Notification) {
        let view = notification.object as? NSTextView
        DispatchQueue.main.async { [weak self] in
            guard let self, self.textEdit?.view === view else { return }
            if let responder = self.window?.firstResponder as? NSView, responder === view || self.isInFormatBar(responder) { return }
            self.commitEditing()
        }
    }

    private func isInFormatBar(_ v: NSView) -> Bool {
        guard let bar = formatBar else { return false }
        if v.isDescendant(of: bar) { return true }
        if let tv = v as? NSTextView, tv.isFieldEditor, let owner = tv.delegate as? NSView { return owner.isDescendant(of: bar) }
        return false
    }

    /// Finishes any in-progress text box or comment. Returns true if the document changed.
    @discardableResult
    func commitEditing() -> Bool {
        let commented = commitComment()
        guard let e = textEdit else { return commented }
        textEdit = nil
        let text = e.view.string
        let hadFocus = window?.firstResponder === e.view
        e.view.delegate = nil
        e.view.removeFromSuperview()
        if hadFocus { window?.makeFirstResponder(self) }
        defer { onStyleChange?() }
        let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        if let a = e.existing {
            a.shouldDisplay = true
            annotationsChanged(on: e.page)
            if empty {
                remove([(a, e.page)], name: "Delete Text")
                return true
            }
            let styleChanged = a.font != e.font || a.fontColor != e.color || a.alignment != e.alignment
            guard text != (a.contents ?? "") || styleChanged else { return commented }
            set(a, \.contents, text, name: "Edit Text")
            set(a, \.font, e.font, name: "Edit Text")
            set(a, \.fontColor, e.color, name: "Edit Text")
            set(a, \.alignment, e.alignment, name: "Edit Text")
            set(a, \.bounds, Annot.textBounds(topLeft: e.topLeft, text: text, font: e.font, wrapWidth: e.wrapWidth, fixedWidth: e.fixedWidth), name: "Edit Text")
            return true
        }
        if let r = e.replacing {
            guard text != r.original || e.font != r.font || e.color != r.color || e.alignment != .left else { return commented }
            var items: [PageAnnotation] = [(Annot.whiteout(covering: r.rect), e.page)]
            if !empty {
                let box = Annot.textBox(topLeft: e.topLeft, text: text, font: e.font, color: e.color, wrapWidth: e.wrapWidth, fixedWidth: e.fixedWidth)
                box.alignment = e.alignment
                if e.fixedWidth { fixedWidthBoxes.insert(ObjectIdentifier(box)) }
                items.append((box, e.page))
            }
            add(items, name: "Edit Text")
            return true
        }
        guard !empty else { return commented }
        let box = Annot.textBox(topLeft: e.topLeft, text: text, font: e.font, color: e.color, wrapWidth: e.wrapWidth, fixedWidth: false)
        box.alignment = e.alignment
        add([(box, e.page)], name: "Add Text")
        return true
    }

    private func refit(_ a: PDFAnnotation, on page: PDFPage) {
        let topLeft = CGPoint(x: a.bounds.minX, y: a.bounds.maxY)
        let fixed = fixedWidthBoxes.contains(ObjectIdentifier(a))
        let wrap = fixed ? a.bounds.width : max(page.bounds(for: displayBox).maxX - topLeft.x - 12, 40)
        let b = Annot.textBounds(topLeft: topLeft, text: a.contents ?? "", font: a.font ?? textStyle.font, wrapWidth: wrap, fixedWidth: fixed)
        set(a, \.bounds, b, name: "Format Text")
    }

    // MARK: Undoable changes

    func add(_ items: [PageAnnotation], name: String) {
        guard !items.isEmpty else { return }
        for (a, p) in items { p.addAnnotation(a) }
        undo?.registerUndo(withTarget: self) { $0.remove(items, name: name) }
        undo?.setActionName(name)
        didChange(items)
    }

    func remove(_ items: [PageAnnotation], name: String) {
        guard !items.isEmpty else { return }
        for (a, p) in items { p.removeAnnotation(a) }
        if items.contains(where: { $0.annotation === selectedAnnotation }) { select(nil) }
        undo?.registerUndo(withTarget: self) { $0.add(items, name: name) }
        undo?.setActionName(name)
        didChange(items)
    }

    func set<T>(_ a: PDFAnnotation, _ key: ReferenceWritableKeyPath<PDFAnnotation, T>, _ value: T, name: String) {
        let old = a[keyPath: key]
        a[keyPath: key] = value
        a.modificationDate = Date()
        undo?.registerUndo(withTarget: self) { $0.set(a, key, old, name: name) }
        undo?.setActionName(name)
        if let p = a.page { didChange([(a, p)]) }
    }

    private func didChange(_ items: [PageAnnotation]) {
        var seen = Set<ObjectIdentifier>()
        for (_, p) in items where seen.insert(ObjectIdentifier(p)).inserted { annotationsChanged(on: p) }
        updateOverlays()
        onChange?()
        if items.contains(where: { $0.annotation === selectedAnnotation }) { onStyleChange?() }
    }

    // MARK: Pages

    func rotate(_ page: PDFPage, by degrees: Int) {
        page.rotation = (page.rotation + degrees + 360) % 360
        undo?.registerUndo(withTarget: self) { $0.rotate(page, by: -degrees) }
        undo?.setActionName("Rotate Page")
        pagesChanged()
    }

    func insert(_ pages: [PDFPage], at index: Int, name: String) {
        guard let doc = document, let first = pages.first else { return }
        for (i, p) in pages.enumerated() { doc.insert(p, at: min(index + i, doc.pageCount)) }
        undo?.registerUndo(withTarget: self) { $0.removePages(pages, name: name) }
        undo?.setActionName(name)
        pagesChanged()
        go(to: first)
    }

    func removePages(_ pages: [PDFPage], name: String) {
        guard let doc = document, let first = pages.first else { return }
        let index = doc.index(for: first)
        for p in pages.reversed() {
            let i = doc.index(for: p)
            if i != NSNotFound { doc.removePage(at: i) }
        }
        undo?.registerUndo(withTarget: self) { $0.insert(pages, at: index, name: name) }
        undo?.setActionName(name)
        pagesChanged()
    }

    func movePage(_ page: PDFPage, by delta: Int) {
        guard let doc = document else { return }
        let i = doc.index(for: page), j = i + delta
        guard i != NSNotFound, j >= 0, j < doc.pageCount else { NSSound.beep(); return }
        doc.exchangePage(at: i, withPageAt: j)
        undo?.registerUndo(withTarget: self) { $0.movePage(page, by: -delta) }
        undo?.setActionName("Move Page")
        pagesChanged()
        go(to: page)
    }

    private func pagesChanged() {
        commitEditing()
        select(nil)
        layoutDocumentView()
        onPagesChanged?()
        onChange?()
    }

    // MARK: Context menu

    override func menu(for event: NSEvent) -> NSMenu? {
        commitEditing()
        let vp = convert(event.locationInWindow, from: nil)
        let referenceItems = referenceMenuItems(at: vp)
        if let page = page(for: vp, nearest: false), let a = hitAnnotation(on: page, at: convert(vp, to: page)) {
            select(a)
            menuTarget = (a, page)
            let menu = annotationMenu(for: a)
            for (i, item) in referenceItems.enumerated() { menu.insertItem(item, at: i) }
            return menu
        }
        menuTarget = nil
        let menu = super.menu(for: event) ?? NSMenu()
        var top: [NSMenuItem] = referenceItems
        func urlItem(_ title: String, _ symbol: String, _ url: URL?, _ action: Selector = #selector(menuOpenURL(_:))) {
            guard let url else { return }
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            item.representedObject = url
            item.target = self
            top.append(item)
        }
        if let link = linkURL(at: vp) {
            urlItem("Open Link Beside Document", "sidebar.right", link)
            urlItem("Open Link in Browser", "safari", link, #selector(menuOpenExternal(_:)))
            urlItem("Copy Link", "doc.on.doc", link, #selector(menuCopyLink(_:)))
            top.append(.separator())
        }
        if let sel = nonEmptySelection {
            let query = WebSearch.query(from: sel.string ?? "")
            let short = query.count > 36 ? String(query.prefix(36)) + "…" : query
            if let link = WebSearch.link(in: query) {
                let shown = link.absoluteString.count > 40 ? String(link.absoluteString.prefix(40)) + "…" : link.absoluteString
                urlItem("Open \(shown)", "link", link)
            }
            urlItem("Search Google Scholar for “\(short)”", "graduationcap", WebSearch.scholar(query))
            urlItem("Search Google for “\(short)”", "magnifyingglass", WebSearch.google(query))
            top.append(.separator())
            for (title, symbol, kind) in [("Comment on Selection…", "text.bubble", Suggestion.comment),
                                          ("Suggest Replacement…", "pencil.line", .replace),
                                          ("Suggest Deletion", "strikethrough", .delete)] {
                let item = NSMenuItem(title: title, action: #selector(menuSuggest(_:)), keyEquivalent: "")
                item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                item.tag = kind.rawValue
                item.target = self
                top.append(item)
            }
            top.append(.separator())
            for t in [Tool.highlight, .underline, .strike, .editText] {
                let item = NSMenuItem(title: t == .editText ? "Edit Text…" : t.title, action: #selector(menuApplyTool(_:)), keyEquivalent: "")
                item.tag = t.rawValue
                item.target = self
                item.image = NSImage(systemSymbolName: t.symbol, accessibilityDescription: nil)
                top.append(item)
            }
            top.append(.separator())
        }
        for (i, item) in top.enumerated() { menu.insertItem(item, at: i) }
        return menu
    }

    /// "Mark [12] as Verified / Suspicious" when the click or selection is on a reference entry.
    private func referenceMenuItems(at vp: NSPoint) -> [NSMenuItem] {
        menuReferenceKey = nil
        guard let page = page(for: vp, nearest: false), let doc = document, let lookup = referenceAt else { return [] }
        let probe: CGRect
        if let sel = nonEmptySelection, sel.pages.contains(where: { $0 === page }) {
            probe = sel.bounds(for: page)
        } else {
            probe = CGRect(origin: convert(vp, to: page), size: .zero).insetBy(dx: -1, dy: -1)
        }
        guard let ref = lookup(doc.index(for: page), probe) else { return [] }
        menuReferenceKey = ref.key
        var items: [NSMenuItem] = []
        func add(_ title: String, _ symbol: String, _ status: VerifyStatus) {
            let item = NSMenuItem(title: title, action: #selector(menuMarkReference(_:)), keyEquivalent: "")
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            item.representedObject = ref.key
            item.tag = [VerifyStatus.unchecked, .verified, .suspicious].firstIndex(of: status) ?? 0
            item.state = status != .unchecked && ref.status == status ? .on : .off
            item.target = self
            items.append(item)
        }
        add("Mark Reference \(ref.label) as Verified", "checkmark.circle", .verified)
        add("Mark Reference \(ref.label) as Suspicious", "exclamationmark.triangle", .suspicious)
        if ref.status != .unchecked { add("Clear Mark on \(ref.label)", "xmark.circle", .unchecked) }
        items.append(.separator())
        return items
    }

    @objc private func menuMarkReference(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        let status = [VerifyStatus.unchecked, .verified, .suspicious][max(0, min(2, sender.tag))]
        clearSelection()
        onMarkReference?(key, status)
    }

    /// The web address of a PDF link under the point, if any.
    private func linkURL(at vp: NSPoint) -> URL? {
        guard let page = page(for: vp, nearest: false) else { return nil }
        let pp = convert(vp, to: page)
        for a in page.annotations.reversed() where Annot.kind(a) == "Link" && a.bounds.contains(pp) {
            if let u = a.url ?? (a.action as? PDFActionURL)?.url { return u }
        }
        return nil
    }

    @objc private func menuOpenURL(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { onOpenURL?(url, menuReferenceKey) }
    }

    @objc private func menuOpenExternal(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { NSWorkspace.shared.open(url) }
    }

    @objc private func menuCopyLink(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }

    private func annotationMenu(for a: PDFAnnotation) -> NSMenu {
        let menu = NSMenu()
        let isText = Annot.isKind(a, .freeText)
        let editTitle = isText ? "Edit Text" : ((a.contents ?? "").isEmpty ? "Add Comment…" : "Edit Comment…")
        menu.addItem(withTitle: editTitle, action: #selector(menuEdit(_:)), keyEquivalent: "").target = self

        let colorMenu = NSMenu()
        for (name, color) in Palette.all {
            let item = NSMenuItem(title: name, action: #selector(menuColor(_:)), keyEquivalent: "")
            item.image = Palette.swatch(color)
            item.representedObject = color
            item.target = self
            colorMenu.addItem(item)
        }
        let colorItem = NSMenuItem(title: "Color", action: nil, keyEquivalent: "")
        colorItem.submenu = colorMenu
        menu.addItem(colorItem)

        if isText {
            let sizeMenu = NSMenu()
            let current = Int((a.font?.pointSize ?? 0).rounded())
            for size in Self.fontSizes.map({ Int($0) }) {
                let item = NSMenuItem(title: "\(size) pt", action: #selector(menuFontSize(_:)), keyEquivalent: "")
                item.tag = size
                item.target = self
                item.state = size == current ? .on : .off
                sizeMenu.addItem(item)
            }
            let sizeItem = NSMenuItem(title: "Font Size", action: nil, keyEquivalent: "")
            sizeItem.submenu = sizeMenu
            menu.addItem(sizeItem)
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Delete \(Annot.displayName(a))", action: #selector(menuDelete(_:)), keyEquivalent: "").target = self
        return menu
    }

    @objc private func menuApplyTool(_ sender: NSMenuItem) {
        guard let t = Tool(rawValue: sender.tag), let sel = nonEmptySelection else { return }
        if let type = t.markupType {
            applyMarkup(type, color: colors[t] ?? t.defaultColor, to: sel)
            clearSelection()
        } else if t == .editText {
            beginReplace(sel)
        }
    }

    @objc private func menuEdit(_ sender: Any?) {
        guard let (a, page) = menuTarget else { return }
        edit(a, on: page)
    }

    @objc private func menuColor(_ sender: NSMenuItem) {
        guard let (a, _) = menuTarget, let color = sender.representedObject as? NSColor else { return }
        recolor(a, color)
        onAnnotationSelected?(a)
    }

    @objc private func menuFontSize(_ sender: NSMenuItem) {
        guard let (a, _) = menuTarget else { return }
        select(a)
        applyTextStyle { $0.size = CGFloat(sender.tag) }
    }

    @objc private func menuDelete(_ sender: Any?) {
        guard let (a, page) = menuTarget else { return }
        remove([(a, page)], name: "Delete \(Annot.displayName(a))")
    }

    // MARK: Drop PDFs to open them

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        DropZoneView.pdfURLs(sender).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = DropZoneView.pdfURLs(sender)
        AppDelegate.open(urls)
        return !urls.isEmpty
    }
}
