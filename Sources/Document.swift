import AppKit
import PDFKit

@objc(PDFDoc)
final class PDFDoc: NSDocument {
    private(set) var pdf = PDFDocument()

    override class var autosavesInPlace: Bool { false }

    private var editors: [EditorWindowController] { windowControllers.compactMap { $0 as? EditorWindowController } }

    override func makeWindowControllers() {
        addWindowController(EditorWindowController(document: self))
        (NSApp.delegate as? AppDelegate)?.hideWelcome()
    }

    override func read(from data: Data, ofType typeName: String) throws {
        guard let doc = PDFDocument(data: data) else { throw CocoaError(.fileReadCorruptFile) }
        if doc.isLocked && !Self.unlock(doc) { throw CocoaError(.userCancelled) }
        pdf = doc
    }

    override func data(ofType typeName: String) throws -> Data {
        commitPendingEdits()
        guard let data = pdf.dataRepresentation() else { throw CocoaError(.fileWriteUnknown) }
        return data
    }

    override func revert(toContentsOf url: URL, ofType typeName: String) throws {
        try super.revert(toContentsOf: url, ofType: typeName)
        editors.forEach { $0.documentReloaded() }
    }

    override func printOperation(withSettings printSettings: [NSPrintInfo.AttributeKey: Any]) throws -> NSPrintOperation {
        commitPendingEdits()
        guard let op = pdf.printOperation(for: printInfo, scalingMode: .pageScaleToFit, autoRotate: true) else {
            throw CocoaError(.featureUnsupported)
        }
        return op
    }

    // An open text box is committed first; saving waits one run-loop pass so the
    // change lands in the undo stack before the document is marked clean.
    @discardableResult
    func commitPendingEdits() -> Bool {
        editors.reduce(false) { $1.pdfView.commitEditing() || $0 }
    }

    override func save(_ sender: Any?) {
        if commitPendingEdits() {
            perform(#selector(saveAfterCommit(_:)), with: sender, afterDelay: 0)
        } else {
            super.save(sender)
        }
    }

    @objc private func saveAfterCommit(_ sender: Any?) { super.save(sender) }

    override func saveAs(_ sender: Any?) {
        if commitPendingEdits() {
            perform(#selector(saveAsAfterCommit(_:)), with: sender, afterDelay: 0)
        } else {
            super.saveAs(sender)
        }
    }

    @objc private func saveAsAfterCommit(_ sender: Any?) { super.saveAs(sender) }

    override func canClose(withDelegate delegate: Any, shouldClose shouldCloseSelector: Selector?, contextInfo: UnsafeMutableRawPointer?) {
        if commitPendingEdits() { updateChangeCount(.changeDone) }
        super.canClose(withDelegate: delegate, shouldClose: shouldCloseSelector, contextInfo: contextInfo)
    }

    private static func unlock(_ doc: PDFDocument) -> Bool {
        var prompt = "Enter the password to open this PDF."
        while true {
            let alert = NSAlert()
            alert.messageText = "This PDF is password protected"
            alert.informativeText = prompt
            let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
            alert.accessoryView = field
            alert.addButton(withTitle: "Open")
            alert.addButton(withTitle: "Cancel")
            alert.window.initialFirstResponder = field
            guard alert.runModal() == .alertFirstButtonReturn else { return false }
            if doc.unlock(withPassword: field.stringValue) { return true }
            prompt = "That password didn't work. Try again."
        }
    }
}
