import AppKit

/// Dashed outline around the selected annotation, with corner handles when it can be resized.
/// Never intercepts clicks; the PDF view hit-tests the handles itself.
final class SelectionBox: NSView {
    static let handleSize: CGFloat = 8
    var showsHandles = false { didSet { needsDisplay = true } }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Corner centers in the superview's coordinates: bottom-left, bottom-right, top-left, top-right.
    var handleCenters: [NSPoint] {
        let r = frame.insetBy(dx: Self.handleSize / 2, dy: Self.handleSize / 2)
        return [NSPoint(x: r.minX, y: r.minY), NSPoint(x: r.maxX, y: r.minY), NSPoint(x: r.minX, y: r.maxY), NSPoint(x: r.maxX, y: r.maxY)]
    }

    override func draw(_ dirtyRect: NSRect) {
        let inset = showsHandles ? Self.handleSize / 2 : 1
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: inset, dy: inset), xRadius: 3, yRadius: 3)
        path.lineWidth = 1.5
        path.setLineDash([4, 3], count: 2, phase: 0)
        NSColor.controlAccentColor.setStroke()
        path.stroke()
        guard showsHandles else { return }
        let s = Self.handleSize
        for c in [NSPoint(x: s / 2, y: s / 2), NSPoint(x: bounds.maxX - s / 2, y: s / 2),
                  NSPoint(x: s / 2, y: bounds.maxY - s / 2), NSPoint(x: bounds.maxX - s / 2, y: bounds.maxY - s / 2)] {
            let handle = NSBezierPath(ovalIn: NSRect(x: c.x - s / 2 + 0.5, y: c.y - s / 2 + 0.5, width: s - 1, height: s - 1))
            NSColor.white.setFill()
            handle.fill()
            handle.lineWidth = 1.5
            NSColor.controlAccentColor.setStroke()
            handle.stroke()
        }
    }
}

/// Live preview of a shape being dragged out, in the PDF view's coordinates.
final class ShapeOverlay: NSView {
    var kind: ShapeKind
    var start = NSPoint.zero
    var end = NSPoint.zero { didSet { needsDisplay = true } }
    private let color: NSColor
    private let width: CGFloat

    init(kind: ShapeKind, color: NSColor, width: CGFloat) {
        self.kind = kind
        self.color = color
        self.width = width
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let r = NSRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y))
        let path: NSBezierPath
        switch kind {
        case .rectangle: path = NSBezierPath(rect: r)
        case .oval: path = NSBezierPath(ovalIn: r)
        case .line, .arrow:
            path = NSBezierPath()
            path.move(to: start)
            path.line(to: end)
            if kind == .arrow, hypot(end.x - start.x, end.y - start.y) > 1 {
                let angle = atan2(end.y - start.y, end.x - start.x)
                let len = max(10, width * 4)
                for side in [-1.0, 1.0] {
                    path.move(to: end)
                    path.line(to: NSPoint(x: end.x - len * cos(angle + side * .pi / 6), y: end.y - len * sin(angle + side * .pi / 6)))
                }
            }
        }
        path.lineWidth = width
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        color.setStroke()
        path.stroke()
    }
}

/// Live preview of a freehand stroke, drawn in the PDF view's coordinates.
final class InkOverlay: NSView {
    private var points: [NSPoint] = []
    private let color: NSColor
    private let width: CGFloat

    init(color: NSColor, width: CGFloat) {
        self.color = color
        self.width = width
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func add(_ p: NSPoint) {
        points.append(p)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let first = points.first else { return }
        let path = NSBezierPath()
        path.move(to: first)
        for p in points.dropFirst() { path.line(to: p) }
        path.lineWidth = width
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        color.setStroke()
        path.stroke()
    }
}

/// Text view used to type into a text box in place. Esc or ⌘Return finishes.
final class InlineTextView: NSTextView {
    var onFinish: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 || (event.keyCode == 36 && event.modifierFlags.contains(.command)) {
            onFinish?()
            return
        }
        super.keyDown(with: event)
    }
}

/// Popover content for writing a note or a comment on a markup.
final class CommentEditor: NSViewController {
    var onDone: (() -> Void)?
    var onDelete: (() -> Void)?
    private let initialText: String
    private let heading: String
    private let primaryTitle: String
    private let secondaryTitle: String
    private var textView: NSTextView!

    var text: String { textView?.string ?? initialText }

    init(text: String, heading: String, primary: String = "Done", secondary: String = "Delete") {
        initialText = text
        self.heading = heading
        primaryTitle = primary
        secondaryTitle = secondary
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let title = NSTextField(labelWithString: heading)
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.textColor = .secondaryLabelColor

        let scroll = NSTextView.scrollableTextView()
        textView = scroll.documentView as? NSTextView
        textView.string = initialText
        textView.font = .systemFont(ofSize: 13)
        textView.isRichText = false
        textView.allowsUndo = false
        textView.textContainerInset = NSSize(width: 4, height: 6)
        scroll.borderType = .noBorder
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 6

        let delete = NSButton(title: secondaryTitle, target: self, action: #selector(deleteTapped))
        delete.bezelStyle = .push
        if secondaryTitle == "Delete" { delete.contentTintColor = .systemRed }
        let done = NSButton(title: primaryTitle, target: self, action: #selector(doneTapped))
        done.bezelStyle = .push
        done.keyEquivalent = "\r"
        done.keyEquivalentModifierMask = .command
        done.toolTip = "⌘Return"
        let buttons = NSStackView(views: [delete, NSView(), done])
        buttons.orientation = .horizontal

        let stack = NSStackView(views: [title, scroll, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let root = NSView()
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.widthAnchor.constraint(equalToConstant: 280),
            scroll.heightAnchor.constraint(equalToConstant: 120),
            buttons.widthAnchor.constraint(equalTo: scroll.widthAnchor),
        ])
        view = root
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
    }

    @objc private func doneTapped() { onDone?() }
    @objc private func deleteTapped() { onDelete?() }
}
