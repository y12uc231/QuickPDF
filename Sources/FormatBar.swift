import AppKit
import PDFKit

/// Context-sensitive style controls shown above the page: text formatting, stroke, colors.
final class FormatBar: NSView, NSComboBoxDelegate {
    weak var pdfView: EditorPDFView?

    private let titleLabel = NSTextField(labelWithString: "")
    private let hint = NSTextField(labelWithString: "Pick a tool, or select an annotation to change its style")
    private var swatches: [NSButton] = []
    private let colorWell = NSColorWell(style: .minimal)

    private let fontPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let sizeBox = NSComboBox()
    private let traitControl = NSSegmentedControl()
    private let alignControl = NSSegmentedControl()

    private let widthPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let shapeControl = NSSegmentedControl()
    private let fillPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let iconPopup = NSPopUpButton(frame: .zero, pullsDown: false)

    private var colorGroup: NSStackView!
    private var textGroup: NSStackView!
    private var strokeGroup: NSStackView!
    private var noteGroup: NSStackView!
    private var currentPalette: [NSColor] = []

    private static let families = ["Helvetica", "Helvetica Neue", "Arial", "Avenir Next", "Gill Sans", "Times New Roman",
                                   "Georgia", "Palatino", "Courier New", "Menlo"]
    private static let widths: [CGFloat] = [0.5, 1, 1.5, 2, 3, 4, 6, 8, 12]
    private static let fills: [(String, NSColor?)] = [("No Fill", nil), ("White", .white),
                                                      ("Light Gray", NSColor(white: 0.9, alpha: 1)),
                                                      ("Light Yellow", NSColor(srgbRed: 1, green: 0.97, blue: 0.75, alpha: 1)),
                                                      ("Light Blue", NSColor(srgbRed: 0.85, green: 0.92, blue: 1, alpha: 1))]
    private static let icons: [(String, PDFTextAnnotationIconType)] = [("Note", .note), ("Comment", .comment), ("Help", .help),
                                                                     ("Key", .key), ("Insert", .insert), ("Paragraph", .paragraph)]
    private static let markupColors = [Palette.yellow, Palette.green, Palette.blue, Palette.pink, Palette.orange, Palette.purple]
    private static let inkColors = [Palette.black, Palette.red, Palette.blue, Palette.green, Palette.orange, Palette.purple]

    override init(frame: NSRect) {
        super.init(frame: frame)
        build()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 38) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    }

    private func build() {
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        hint.font = .systemFont(ofSize: 12)
        hint.textColor = .tertiaryLabelColor
        hint.lineBreakMode = .byTruncatingTail
        hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for i in 0..<6 {
            let b = NSButton(image: NSImage(), target: self, action: #selector(swatchClicked(_:)))
            b.isBordered = false
            b.tag = i
            b.refusesFirstResponder = true
            b.widthAnchor.constraint(equalToConstant: 20).isActive = true
            swatches.append(b)
        }
        colorWell.target = self
        colorWell.action = #selector(colorWellChanged)
        colorWell.toolTip = "More colors"
        colorGroup = group(swatches + [colorWell], spacing: 3)

        let available = Set(NSFontManager.shared.availableFontFamilies)
        for family in Self.families where available.contains(family) {
            fontPopup.addItem(withTitle: family)
            fontPopup.lastItem?.attributedTitle = NSAttributedString(string: family, attributes: [.font: NSFont(name: family, size: 13) ?? NSFont.systemFont(ofSize: 13)])
        }
        fontPopup.target = self
        fontPopup.action = #selector(fontChanged)
        fontPopup.controlSize = .small
        fontPopup.toolTip = "Font"
        fontPopup.widthAnchor.constraint(equalToConstant: 150).isActive = true

        sizeBox.addItems(withObjectValues: EditorPDFView.fontSizes.map { Self.format($0) })
        sizeBox.numberOfVisibleItems = 14
        sizeBox.completes = false
        sizeBox.controlSize = .small
        sizeBox.target = self
        sizeBox.action = #selector(sizeChanged)
        sizeBox.delegate = self
        sizeBox.toolTip = "Font size in points (⇧⌘+ / ⇧⌘− to step)"
        sizeBox.widthAnchor.constraint(equalToConstant: 64).isActive = true
        let pt = NSTextField(labelWithString: "pt")
        pt.textColor = .secondaryLabelColor
        pt.font = .systemFont(ofSize: 11)

        traitControl.segmentCount = 2
        traitControl.trackingMode = .selectAny
        traitControl.setImage(NSImage(systemSymbolName: "bold", accessibilityDescription: "Bold"), forSegment: 0)
        traitControl.setImage(NSImage(systemSymbolName: "italic", accessibilityDescription: "Italic"), forSegment: 1)
        traitControl.setToolTip("Bold (⌘B)", forSegment: 0)
        traitControl.setToolTip("Italic (⌘I)", forSegment: 1)
        traitControl.controlSize = .small
        traitControl.target = self
        traitControl.action = #selector(traitsChanged)

        alignControl.segmentCount = 3
        alignControl.trackingMode = .selectOne
        for (i, (symbol, tip)) in [("text.alignleft", "Align Left"), ("text.aligncenter", "Center"), ("text.alignright", "Align Right")].enumerated() {
            alignControl.setImage(NSImage(systemSymbolName: symbol, accessibilityDescription: tip), forSegment: i)
            alignControl.setToolTip(tip, forSegment: i)
        }
        alignControl.controlSize = .small
        alignControl.target = self
        alignControl.action = #selector(alignChanged)
        textGroup = group([fontPopup, sizeBox, pt, traitControl, alignControl], spacing: 6)

        for w in Self.widths {
            widthPopup.addItem(withTitle: "\(Self.format(w)) pt")
            widthPopup.lastItem?.image = Self.lineImage(width: w)
            widthPopup.lastItem?.representedObject = w
        }
        widthPopup.controlSize = .small
        widthPopup.target = self
        widthPopup.action = #selector(widthChanged)
        widthPopup.toolTip = "Line width"

        shapeControl.segmentCount = ShapeKind.allCases.count
        shapeControl.trackingMode = .selectOne
        for k in ShapeKind.allCases {
            shapeControl.setImage(NSImage(systemSymbolName: k.symbol, accessibilityDescription: k.title), forSegment: k.rawValue)
            shapeControl.setToolTip(k.title, forSegment: k.rawValue)
        }
        shapeControl.controlSize = .small
        shapeControl.target = self
        shapeControl.action = #selector(shapeChanged)

        for (name, color) in Self.fills {
            fillPopup.addItem(withTitle: name)
            fillPopup.lastItem?.image = color.map { Palette.swatch($0, size: 12) } ?? NSImage(systemSymbolName: "circle.slash", accessibilityDescription: nil)
        }
        fillPopup.controlSize = .small
        fillPopup.target = self
        fillPopup.action = #selector(fillChanged)
        fillPopup.toolTip = "Fill"
        strokeGroup = group([shapeControl, widthPopup, fillPopup], spacing: 6)

        for (name, _) in Self.icons { iconPopup.addItem(withTitle: name) }
        iconPopup.controlSize = .small
        iconPopup.target = self
        iconPopup.action = #selector(iconChanged)
        iconPopup.toolTip = "Note icon"
        noteGroup = group([NSTextField(labelWithString: "Icon"), iconPopup], spacing: 4)

        let row = NSStackView(views: [titleLabel, colorGroup, textGroup, strokeGroup, noteGroup, hint, NSView()])
        row.orientation = .horizontal
        row.spacing = 14
        row.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        row.translatesAutoresizingMaskIntoConstraints = false
        row.setClippingResistancePriority(.defaultLow, for: .horizontal)
        row.setVisibilityPriority(.detachOnlyIfNecessary, for: hint)
        row.setVisibilityPriority(.detachOnlyIfNecessary, for: titleLabel)
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    private func group(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .horizontal
        s.spacing = spacing
        return s
    }

    static func format(_ v: CGFloat) -> String {
        v.rounded() == v ? String(Int(v)) : String(format: "%.1f", v)
    }

    private static func lineImage(width: CGFloat) -> NSImage {
        let img = NSImage(size: NSSize(width: 28, height: 12), flipped: false) { r in
            NSColor.labelColor.setFill()
            NSRect(x: 2, y: r.midY - min(width, 10) / 2, width: r.width - 4, height: max(min(width, 10), 0.75)).fill()
            return true
        }
        img.isTemplate = true
        return img
    }

    private static func ring(_ color: NSColor, selected: Bool) -> NSImage {
        NSImage(size: NSSize(width: 20, height: 20), flipped: false) { r in
            let dot = NSBezierPath(ovalIn: r.insetBy(dx: 4, dy: 4))
            color.setFill()
            dot.fill()
            NSColor.black.withAlphaComponent(0.2).setStroke()
            dot.lineWidth = 0.75
            dot.stroke()
            if selected {
                let ring = NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1))
                ring.lineWidth = 1.5
                NSColor.controlAccentColor.setStroke()
                ring.stroke()
            }
            return true
        }
    }

    private static func same(_ a: NSColor, _ b: NSColor) -> Bool {
        guard let x = a.usingColorSpace(.sRGB), let y = b.usingColorSpace(.sRGB) else { return false }
        return abs(x.redComponent - y.redComponent) < 0.02 && abs(x.greenComponent - y.greenComponent) < 0.02 && abs(x.blueComponent - y.blueComponent) < 0.02
    }

    // MARK: Sync from the editor

    func refresh() {
        guard let pdfView else { return }
        let state = pdfView.styleState
        titleLabel.stringValue = state.kind == .none ? "" : state.title
        titleLabel.isHidden = state.kind == .none
        let modeHint: String? = switch (pdfView.selectedAnnotation, pdfView.tool) {
        case (nil, .highlight), (nil, .underline), (nil, .strike):
            "\(pdfView.tool.title) mode is on: anything you select gets marked. Click the tool again or press Esc to stop."
        case (nil, .editText): "Select existing text to replace it. Click the tool again or press Esc to stop."
        default: nil
        }
        hint.stringValue = modeHint ?? "Select text, or pick a tool from the toolbar. Right-click selected text to search or highlight it."
        hint.textColor = modeHint == nil ? .tertiaryLabelColor : .controlAccentColor
        hint.isHidden = state.kind != .none && modeHint == nil
        colorGroup.isHidden = state.kind == .none
        textGroup.isHidden = state.kind != .text
        strokeGroup.isHidden = state.kind != .stroke
        noteGroup.isHidden = state.kind != .note

        currentPalette = state.kind == .markup || state.kind == .note ? Self.markupColors : Self.inkColors
        for (i, b) in swatches.enumerated() {
            b.image = Self.ring(currentPalette[i], selected: Self.same(currentPalette[i], state.color))
            b.toolTip = Palette.all.first { Self.same($0.1, currentPalette[i]) }?.0
        }
        colorWell.color = state.color

        if let t = state.text {
            if fontPopup.item(withTitle: t.family) == nil {
                fontPopup.insertItem(withTitle: t.family, at: 0)
            }
            fontPopup.selectItem(withTitle: t.family)
            if sizeBox.currentEditor() == nil { sizeBox.stringValue = Self.format(t.size) }
            traitControl.setSelected(t.bold, forSegment: 0)
            traitControl.setSelected(t.italic, forSegment: 1)
            alignControl.selectedSegment = t.alignment == .center ? 1 : (t.alignment == .right ? 2 : 0)
        }
        if let w = state.width {
            let i = Self.widths.enumerated().min { abs($0.element - w) < abs($1.element - w) }?.offset ?? 0
            widthPopup.selectItem(at: i)
        }
        shapeControl.isHidden = state.shape == nil
        if let shape = state.shape {
            shapeControl.selectedSegment = shape.rawValue
            for k in ShapeKind.allCases {
                let lineKinds: Set<ShapeKind> = [.line, .arrow]
                let enabled = state.shapeChangeable || (lineKinds.contains(shape) && lineKinds.contains(k))
                shapeControl.setEnabled(enabled && (pdfView.selectedAnnotation == nil || lineKinds.contains(k) || k == shape), forSegment: k.rawValue)
            }
        }
        fillPopup.isHidden = !state.showsFill
        if state.showsFill {
            let i = Self.fills.firstIndex { pair in
                switch (pair.1, state.fill) {
                case (nil, nil): true
                case let (a?, b?): Self.same(a, b)
                default: false
                }
            }
            fillPopup.selectItem(at: i ?? 0)
        }
        if let icon = state.icon, let i = Self.icons.firstIndex(where: { $0.1 == icon }) { iconPopup.selectItem(at: i) }
    }

    // MARK: Actions

    @objc private func swatchClicked(_ sender: NSButton) {
        pdfView?.applyColor(currentPalette[sender.tag])
        pdfView?.refocusEditor()
    }

    @objc private func colorWellChanged() {
        pdfView?.applyColor(colorWell.color.usingColorSpace(.sRGB) ?? colorWell.color)
    }

    @objc private func fontChanged() {
        guard let family = fontPopup.titleOfSelectedItem else { return }
        pdfView?.applyTextStyle { $0.family = family }
        pdfView?.refocusEditor()
    }

    @objc private func sizeChanged() {
        let text = sizeBox.stringValue.replacingOccurrences(of: "pt", with: "").trimmingCharacters(in: .whitespaces)
        guard let v = Double(text), v >= 4, v <= 300 else { refresh(); return }
        pdfView?.applyTextStyle { $0.size = CGFloat(v) }
        pdfView?.refocusEditor()
    }

    func comboBoxSelectionDidChange(_ notification: Notification) {
        guard sizeBox.indexOfSelectedItem >= 0 else { return }
        sizeBox.stringValue = sizeBox.itemObjectValue(at: sizeBox.indexOfSelectedItem) as? String ?? sizeBox.stringValue
        sizeChanged()
    }

    @objc private func traitsChanged() {
        let bold = traitControl.isSelected(forSegment: 0), italic = traitControl.isSelected(forSegment: 1)
        pdfView?.applyTextStyle { $0.bold = bold; $0.italic = italic }
        pdfView?.refocusEditor()
    }

    @objc private func alignChanged() {
        let a: NSTextAlignment = [.left, .center, .right][max(0, alignControl.selectedSegment)]
        pdfView?.applyTextStyle { $0.alignment = a }
        pdfView?.refocusEditor()
    }

    @objc private func widthChanged() {
        guard let w = widthPopup.selectedItem?.representedObject as? CGFloat else { return }
        pdfView?.applyStrokeWidth(w)
    }

    @objc private func shapeChanged() {
        guard let k = ShapeKind(rawValue: shapeControl.selectedSegment) else { return }
        pdfView?.applyShapeKind(k)
    }

    @objc private func fillChanged() {
        pdfView?.applyFill(Self.fills[max(0, fillPopup.indexOfSelectedItem)].1)
    }

    @objc private func iconChanged() {
        pdfView?.applyNoteIcon(Self.icons[max(0, iconPopup.indexOfSelectedItem)].1)
    }
}
