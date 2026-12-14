import AppKit
import UniformTypeIdentifiers

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var welcome: WelcomeWindowController?
    private var texWindows: [TeXWindowController] = []
    private let recentMenu = NSMenu(title: "Open Recent")

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = buildMainMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if NSDocumentController.shared.documents.isEmpty && texWindows.isEmpty { showWelcome() }
    }

    /// PDFs open as documents; .tex files and folders open as LaTeX projects.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            if isDir.boolValue || ["tex", "ltx"].contains(url.pathExtension.lowercased()) {
                openProject(at: url)
            } else {
                Self.open([url])
            }
        }
    }

    @objc func openTeXProject(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.init(filenameExtension: "tex") ?? .plainText, .folder]
        panel.message = "Choose a LaTeX project folder or its main .tex file"
        panel.prompt = "Open"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openProject(at: url)
    }

    func openProject(at url: URL) {
        guard let project = TeXProject.open(url) else {
            let alert = NSAlert()
            alert.messageText = "No LaTeX file found"
            alert.informativeText = "\(url.lastPathComponent) doesn't contain a .tex file with \\documentclass."
            alert.runModal()
            return
        }
        if let existing = texWindows.first(where: { $0.project.root == project.root }) {
            existing.showWindow(nil)
            return
        }
        let wc = TeXWindowController(project: project)
        wc.onClose = { [weak self, weak wc] in self?.texWindows.removeAll { $0 === wc } }
        texWindows.append(wc)
        wc.showWindow(nil)
        hideWelcome()
        var recents = UserDefaults.standard.stringArray(forKey: "RecentTeXProjects") ?? []
        recents.removeAll { $0 == project.root.path }
        recents.insert(project.root.path, at: 0)
        UserDefaults.standard.set(Array(recents.prefix(8)), forKey: "RecentTeXProjects")
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag && texWindows.isEmpty { showWelcome() }
        return true
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    func showWelcome() {
        if welcome == nil { welcome = WelcomeWindowController() }
        welcome?.refreshRecents()
        welcome?.showWindow(nil)
        NSApp.activate()
    }

    func hideWelcome() { welcome?.close() }

    static func open(_ urls: [URL]) {
        for url in urls {
            NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
                if let error, (error as? CocoaError)?.code != .userCancelled { NSApp.presentError(error) }
            }
        }
    }

    @objc func showShortcuts(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "QuickPDF Shortcuts"
        alert.informativeText = """
        Tools (press the key while the page has focus)
          V  Select / move        H  Highlight
          U  Underline            K  Strikethrough
          N  Note (comment)       T  Text box
          D  Draw                 S  Shapes (box, oval, line, arrow)
          E  Edit existing text   Esc  Back to Select

        Text: the format bar sets font, size, bold/italic, alignment and color,
        live while typing.  ⌘B / ⌘I, ⇧⌘+ / ⇧⌘− change bold, italic and size.

        Citations (⌃⌘R): Y legit · X suspicious · U clear · O open in browser

        Annotations
          Double-click  Edit text or comment
          Delete  Remove selected annotation
          Arrow keys  Nudge (Shift = 10pt)
          Right-click  Color, font size, comment, delete

        ⌘S Save   ⌘Z Undo   ⌘F Find   ⌘L / ⌘R Rotate page
        ⌃⌘S Thumbnails   ⌃⌘I Annotations list   ⌥⌘G Go to page
        """
        alert.runModal()
    }

    // MARK: Menus

    private func item(_ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command, tag: Int = 0) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.keyEquivalentModifierMask = mods
        i.tag = tag
        return i
    }

    private func addMenu(_ title: String, to main: NSMenu, _ items: [NSMenuItem]) -> NSMenu {
        let menu = NSMenu(title: title)
        items.forEach(menu.addItem)
        let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        top.submenu = menu
        main.addItem(top)
        return menu
    }

    private func buildMainMenu() -> NSMenu {
        let main = NSMenu()

        let services = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        services.submenu = NSMenu(title: "Services")
        NSApp.servicesMenu = services.submenu
        _ = addMenu("QuickPDF", to: main, [
            item("About QuickPDF", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            .separator(),
            services,
            .separator(),
            item("Hide QuickPDF", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit QuickPDF", #selector(NSApplication.terminate(_:)), "q"),
        ])

        recentMenu.delegate = self
        let recent = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
        recent.submenu = recentMenu
        _ = addMenu("File", to: main, [
            item("Open…", #selector(NSDocumentController.openDocument(_:)), "o"),
            item("Open LaTeX Project…", #selector(openTeXProject(_:)), "o", [.command, .shift]),
            recent,
            .separator(),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
            item("Save", #selector(NSDocument.save(_:)), "s"),
            item("Save As…", #selector(NSDocument.saveAs(_:)), "s", [.command, .shift]),
            item("Revert to Saved", #selector(NSDocument.revertToSaved(_:))),
            .separator(),
            item("Print…", #selector(NSDocument.printDocument(_:)), "p"),
        ])

        _ = addMenu("Edit", to: main, [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
            item("Delete Annotation", #selector(EditorPDFView.deleteSelectedAnnotation(_:))),
            .separator(),
            item("Find…", #selector(EditorWindowController.focusSearch(_:)), "f"),
            item("Find Next", #selector(EditorWindowController.findNext(_:)), "g"),
            item("Find Previous", #selector(EditorWindowController.findPrevious(_:)), "g", [.command, .shift]),
        ])

        _ = addMenu("View", to: main, [
            item("Toggle Thumbnails", #selector(NSSplitViewController.toggleSidebar(_:)), "s", [.command, .control]),
            item("Annotations List", #selector(EditorWindowController.showAnnotationsList(_:)), "i", [.command, .control]),
            item("Check Citations", #selector(EditorWindowController.showCitations(_:)), "r", [.command, .control]),
            .separator(),
            item("Actual Size", #selector(EditorWindowController.qpActualSize(_:)), "0"),
            item("Zoom In", #selector(EditorWindowController.qpZoomIn(_:)), "="),
            item("Zoom Out", #selector(EditorWindowController.qpZoomOut(_:)), "-"),
            item("Zoom to Fit", #selector(EditorWindowController.qpZoomToFit(_:)), "9"),
            .separator(),
            item("Two Pages", #selector(EditorWindowController.qpToggleTwoPages(_:))),
            item("Go to Page…", #selector(EditorWindowController.goToPage(_:)), "g", [.command, .option]),
            .separator(),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ])

        _ = addMenu("Tools", to: main, Tool.allCases.map { t in
            let i = item("\(t.title)   (\(t.key.uppercased()))", #selector(EditorWindowController.chooseTool(_:)), tag: t.rawValue)
            i.image = NSImage(systemSymbolName: t.symbol, accessibilityDescription: nil)
            return i
        })

        _ = addMenu("Format", to: main, [
            item("Bold", #selector(EditorPDFView.qpBold(_:)), "b"),
            item("Italic", #selector(EditorPDFView.qpItalic(_:)), "i"),
            .separator(),
            item("Bigger", #selector(EditorPDFView.qpBigger(_:)), "+", [.command, .shift]),
            item("Smaller", #selector(EditorPDFView.qpSmaller(_:)), "-", [.command, .shift]),
            .separator(),
            item("Align Left", #selector(EditorPDFView.qpAlignLeft(_:)), "{"),
            item("Center", #selector(EditorPDFView.qpAlignCenter(_:)), "|"),
            item("Align Right", #selector(EditorPDFView.qpAlignRight(_:)), "}"),
        ])

        _ = addMenu("LaTeX", to: main, [
            item("Recompile", #selector(TeXWindowController.recompile(_:)), "\r"),
            item("Show in PDF", #selector(TeXWindowController.showInPDF(_:)), "j", [.command, .shift]),
            item("Go to Line…", #selector(TeXWindowController.goToLine(_:)), "g", [.control]),
            item("Toggle Comment", #selector(TeXTextView.toggleLineComment(_:)), "/"),
            .separator(),
            item("Add Comment", #selector(TeXWindowController.addComment(_:)), "m", [.command, .option]),
            item("Comments", #selector(TeXWindowController.showReviewTab(_:)), "1", [.command, .control], tag: 0),
            item("Changes", #selector(TeXWindowController.showReviewTab(_:)), "2", [.command, .control], tag: 1),
            item("History", #selector(TeXWindowController.showReviewTab(_:)), "3", [.command, .control], tag: 2),
            item("Citations", #selector(TeXWindowController.showReviewTab(_:)), "4", [.command, .control], tag: 3),
            .separator(),
            item("Bigger Editor Font", #selector(TeXWindowController.editorFontBigger(_:)), "=", [.command, .option]),
            item("Smaller Editor Font", #selector(TeXWindowController.editorFontSmaller(_:)), "-", [.command, .option]),
        ])

        _ = addMenu("Page", to: main, [
            item("Rotate Left", #selector(EditorWindowController.pageRotateLeft(_:)), "l"),
            item("Rotate Right", #selector(EditorWindowController.pageRotateRight(_:)), "r"),
            .separator(),
            item("Insert Blank Page", #selector(EditorWindowController.pageInsertBlank(_:))),
            item("Insert Pages from PDF…", #selector(EditorWindowController.pageInsertFromFile(_:))),
            .separator(),
            item("Move Page Up", #selector(EditorWindowController.pageMoveUp(_:))),
            item("Move Page Down", #selector(EditorWindowController.pageMoveDown(_:))),
            .separator(),
            item("Delete Page", #selector(EditorWindowController.pageDelete(_:))),
        ])

        let windowMenu = addMenu("Window", to: main, [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
            .separator(),
            item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))),
        ])
        NSApp.windowsMenu = windowMenu

        let help = addMenu("Help", to: main, [item("Keyboard Shortcuts", #selector(showShortcuts(_:)), "?")])
        NSApp.helpMenu = help
        return main
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === recentMenu else { return }
        menu.removeAllItems()
        let urls = NSDocumentController.shared.recentDocumentURLs
        for url in urls {
            let i = NSMenuItem(title: url.lastPathComponent, action: #selector(openRecent(_:)), keyEquivalent: "")
            i.representedObject = url
            i.target = self
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            icon.size = NSSize(width: 16, height: 16)
            i.image = icon
            menu.addItem(i)
        }
        if !urls.isEmpty { menu.addItem(.separator()) }
        menu.addItem(item("Clear Menu", #selector(NSDocumentController.clearRecentDocuments(_:))))
    }

    @objc private func openRecent(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { Self.open([url]) }
    }
}
