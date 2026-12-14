import AppKit
import UniformTypeIdentifiers

/// Accepts dropped PDF files and opens them.
final class DropZoneView: NSView {
    private var targeted = false { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError() }

    static func pdfURLs(_ info: NSDraggingInfo) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true,
            .urlReadingContentsConformToTypes: [UTType.pdf.identifier],
        ]
        return info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        targeted = !Self.pdfURLs(sender).isEmpty
        return targeted ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { targeted = false }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        targeted = false
        let urls = Self.pdfURLs(sender)
        AppDelegate.open(urls)
        return !urls.isEmpty
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 16, dy: 16), xRadius: 16, yRadius: 16)
        path.lineWidth = 2
        path.setLineDash([8, 6], count: 2, phase: 0)
        if targeted {
            NSColor.controlAccentColor.withAlphaComponent(0.08).setFill()
            path.fill()
        }
        (targeted ? NSColor.controlAccentColor : NSColor.tertiaryLabelColor).setStroke()
        path.stroke()
    }
}

final class WelcomeWindowController: NSWindowController {
    private let recentStack = NSStackView()
    private var recentURLs: [URL] = []

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 440),
                              styleMask: [.titled, .closable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.title = "QuickPDF"
        super.init(window: window)

        let drop = DropZoneView(frame: .zero)
        window.contentView = drop

        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 88).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 88).isActive = true
        let title = NSTextField(labelWithString: "QuickPDF")
        title.font = .systemFont(ofSize: 24, weight: .bold)
        let subtitle = NSTextField(labelWithString: "Drop a PDF to review it, or open a LaTeX project to write")
        subtitle.textColor = .secondaryLabelColor
        let open = NSButton(title: "Open PDF…", target: nil, action: #selector(NSDocumentController.openDocument(_:)))
        open.bezelStyle = .push
        open.controlSize = .large
        open.keyEquivalent = "\r"

        recentStack.orientation = .vertical
        recentStack.alignment = .leading
        recentStack.spacing = 2

        let openTeX = NSButton(title: "Open LaTeX Project…", target: nil, action: #selector(AppDelegate.openTeXProject(_:)))
        openTeX.bezelStyle = .push
        openTeX.controlSize = .large
        let buttons = NSStackView(views: [open, openTeX])
        buttons.orientation = .horizontal
        let stack = NSStackView(views: [icon, title, subtitle, buttons, recentStack])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.setCustomSpacing(16, after: subtitle)
        stack.setCustomSpacing(22, after: buttons)
        stack.translatesAutoresizingMaskIntoConstraints = false
        drop.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: drop.centerXAnchor),
            stack.topAnchor.constraint(equalTo: drop.topAnchor, constant: 52),
            stack.widthAnchor.constraint(lessThanOrEqualTo: drop.widthAnchor, constant: -64),
        ])
        window.center()
    }

    required init?(coder: NSCoder) { fatalError() }

    func refreshRecents() {
        recentStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let projects = (UserDefaults.standard.stringArray(forKey: "RecentTeXProjects") ?? []).map { URL(fileURLWithPath: $0) }
        recentURLs = Array((projects.prefix(3) + NSDocumentController.shared.recentDocumentURLs).prefix(6))
        guard !recentURLs.isEmpty else { return }
        let header = NSTextField(labelWithString: "Recent")
        header.font = .systemFont(ofSize: 11, weight: .semibold)
        header.textColor = .secondaryLabelColor
        recentStack.addArrangedSubview(header)
        for (i, url) in recentURLs.enumerated() {
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            icon.size = NSSize(width: 16, height: 16)
            let b = NSButton(title: url.lastPathComponent, image: icon, target: self, action: #selector(openRecent(_:)))
            b.isBordered = false
            b.imagePosition = .imageLeading
            b.tag = i
            b.toolTip = url.path
            b.lineBreakMode = .byTruncatingMiddle
            recentStack.addArrangedSubview(b)
        }
    }

    @objc private func openRecent(_ sender: NSButton) {
        guard recentURLs.indices.contains(sender.tag) else { return }
        (NSApp.delegate as? AppDelegate)?.application(NSApp, open: [recentURLs[sender.tag]])
    }
}
