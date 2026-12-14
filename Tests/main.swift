import AppKit
import PDFKit

// Self-test: builds every annotation type through the app's own code, saves,
// reloads, renders PNGs, and snapshots the editor window. Usage: selftest <outdir>
setvbuf(stdout, nil, _IONBF, 0)
let out = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func check(_ ok: Bool, _ msg: String) {
    print(ok ? "PASS" : "FAIL", msg)
    if !ok { failures += 1 }
}
var failures = 0

func makePDF(_ url: URL) {
    var box = CGRect(x: 0, y: 0, width: 612, height: 792)
    let ctx = CGContext(url as CFURL, mediaBox: &box, nil)!
    for n in 1...2 {
        ctx.beginPDFPage(nil)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        ("QuickPDF Test Document, page \(n)" as NSString).draw(at: NSPoint(x: 72, y: 700),
            withAttributes: [.font: NSFont(name: "Helvetica-Bold", size: 20)!])
        let body = "Hello world, this is a sample paragraph used to test highlighting, underlining and strikethrough. The quick brown fox jumps over the lazy dog. Pack my box with five dozen liquor jugs. Sphinx of black quartz, judge my vow."
        (body as NSString).draw(in: NSRect(x: 72, y: 500, width: 468, height: 180),
            withAttributes: [.font: NSFont(name: "Times New Roman", size: 14)!])
        if n == 2 {
            ("References" as NSString).draw(at: NSPoint(x: 72, y: 420), withAttributes: [.font: NSFont(name: "Times New Roman Bold", size: 16)!])
            let refs = [
                "[1] Ashish Vaswani, Noam Shazeer, Niki Parmar, Jakob Uszkoreit, Llion Jones, Aidan N. Gomez, Lukasz Kaiser, and Illia Polosukhin. Attention is all you need. In Advances in Neural Information Processing Systems, 2017.",
                "[2] Jacob Devlin, Ming-Wei Chang, Kenton Lee, and Kristina Toutanova. BERT: Pre-training of deep bidirectional transformers for language understanding. In Proceedings of NAACL, 2019.",
                "[3] Kaiming He, Xiangyu Zhang, Shaoqing Ren, and Jian Sun. Deep residual learning for image recognition. In CVPR, 2016.",
                "[4] Jonathan Smith and Priya Kumar. Recursive gradient folding for sparse quantum transformers. In Advances in Neural Information Processing Systems, 2021.",
            ]
            var y: CGFloat = 400
            for r in refs {
                let rect = NSRect(x: 72, y: y - 48, width: 468, height: 48)
                (r as NSString).draw(in: rect, withAttributes: [.font: NSFont(name: "Times New Roman", size: 10)!])
                y -= 52
            }
        }
        ctx.endPDFPage()
    }
    ctx.closePDF()
}

func renderPNG(_ page: PDFPage, _ url: URL, scale: CGFloat = 2) -> NSBitmapImageRep {
    let b = page.bounds(for: .mediaBox)
    let w = Int(b.width * scale), h = Int(b.height * scale)
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(.white)
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    ctx.scaleBy(x: scale, y: scale)
    page.draw(with: .mediaBox, to: ctx)
    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    try! rep.representation(using: .png, properties: [:])!.write(to: url)
    return rep
}

func pixel(_ rep: NSBitmapImageRep, _ p: CGPoint, scale: CGFloat = 2, pageHeight: CGFloat = 792) -> NSColor {
    rep.colorAt(x: Int(p.x * scale), y: Int((pageHeight - p.y) * scale))!.usingColorSpace(.sRGB)!
}

let src = out.appendingPathComponent("input.pdf")
makePDF(src)
let doc = PDFDocument(url: src)!
let page = doc.page(at: 0)!

// Markup
let hl = doc.findString("sample paragraph", withOptions: [])[0]
let hlItems = Annot.markup(.highlight, selection: hl, color: Palette.yellow)
let ul = Annot.markup(.underline, selection: doc.findString("quick brown fox", withOptions: [])[0], color: Palette.blue)
let st = Annot.markup(.strikeOut, selection: doc.findString("lazy dog", withOptions: [])[0], color: Palette.red)
// Multi-line highlight
let multi = doc.findString("strikethrough. The quick", withOptions: [])
check(!multi.isEmpty, "found multi-word span")
for (a, p) in hlItems + ul + st { p.addAnnotation(a) }
hlItems[0].annotation.contents = "Highlight comment"

let note = Annot.note(at: CGPoint(x: 520, y: 710), color: Palette.yellow)
note.contents = "Check this section"
page.addAnnotation(note)

let box = Annot.textBox(topLeft: CGPoint(x: 72, y: 420), text: "Added text box\nsecond line", font: NSFont(name: "Helvetica", size: 14)!,
                        color: Palette.red, wrapWidth: 400, fixedWidth: false)
page.addAnnotation(box)

let wave = (0...60).map { i in CGPoint(x: 300 + CGFloat(i) * 3, y: 330 + sin(CGFloat(i) / 6) * 20) }
let ink = Annot.ink(points: wave, color: Palette.blue, width: 3)!
page.addAnnotation(ink)

let run = Annot.textRun(from: doc.findString("Hello world", withOptions: [])[0])!
print("textRun font:", run.font.fontName, run.font.pointSize, "rect:", run.rect)
check(abs(run.font.pointSize - 14) < 2, "edit-text font size ≈ 14 (got \(run.font.pointSize))")
let pad = Annot.textPadding
page.addAnnotation(Annot.whiteout(covering: run.rect))
page.addAnnotation(Annot.textBox(topLeft: CGPoint(x: run.rect.minX - pad.width, y: run.rect.maxY + pad.height), text: "Goodbye world",
                                 font: run.font, color: run.color, wrapWidth: 400, fixedWidth: false))

_ = renderPNG(page, out.appendingPathComponent("page_inmemory.png"))

// Save → reload
let saved = out.appendingPathComponent("annotated.pdf")
try doc.dataRepresentation()!.write(to: saved)
let re = PDFDocument(url: saved)!
let rp = re.page(at: 0)!
let kinds = rp.annotations.map(Annot.kind).sorted()
print("reloaded kinds:", kinds)
for k in ["FreeText", "Highlight", "Ink", "Square", "StrikeOut", "Text", "Underline"] {
    check(kinds.contains(k), "saved+reloaded \(k)")
}
check(rp.annotations.first { Annot.isKind($0, .highlight) }?.contents == "Highlight comment", "highlight comment persisted")
check(rp.annotations.first { Annot.isKind($0, .text) }?.contents == "Check this section", "note text persisted")
let rh = rp.annotations.first { Annot.isKind($0, .highlight) }!
print("highlight bounds:", rh.bounds, "quads:", rh.quadrilateralPoints?.map { $0.pointValue } ?? [])
check(Annot.quotedText(rh, on: rp).contains("sample paragraph"), "quoted text = '\(Annot.quotedText(rh, on: rp))'")

let rep = renderPNG(rp, out.appendingPathComponent("page_reloaded.png"))
let hlRect = hlItems[0].annotation.bounds
let c = pixel(rep, CGPoint(x: hlRect.midX, y: hlRect.minY + 2))
print("highlight pixel:", c)
check(c.redComponent > 0.9 && c.blueComponent < 0.5, "highlight renders yellow at its location")
let inkPx = pixel(rep, wave[30])
print("ink pixel:", inkPx)
check(inkPx.blueComponent > 0.6 && inkPx.redComponent < 0.5, "ink renders at drawn location")

// Second save/reload cycle keeps everything (no duplication)
try re.dataRepresentation()!.write(to: out.appendingPathComponent("annotated2.pdf"))
let re2 = PDFDocument(url: out.appendingPathComponent("annotated2.pdf"))!
check(re2.page(at: 0)!.annotations.count == rp.annotations.count, "annotation count stable across re-save (\(rp.annotations.count))")

// MARK: UI flow through the real window and view

let app = NSApplication.shared
app.setActivationPolicy(.regular)
app.finishLaunching()
let pdfDoc = PDFDoc()
try pdfDoc.read(from: try Data(contentsOf: src), ofType: "com.adobe.pdf")
pdfDoc.makeWindowControllers()
let wc = pdfDoc.windowControllers[0] as! EditorWindowController
wc.window!.setFrameOrigin(NSPoint(x: 40, y: 40))
wc.showWindow(nil)
var sentinelSeen = false
func pump() {
    guard let e = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) else { return }
    if e.type == .applicationDefined && e.data1 == 4242 { sentinelSeen = true; return }
    NSApp.sendEvent(e)
}
func spin(_ s: Double) {
    let end = Date().addingTimeInterval(s)
    while Date() < end { pump() }
}
spin(1.0)
let view = wc.pdfView
let upage = view.document!.page(at: 0)!

func snapView(_ v: NSView, _ name: String) {
    guard let r = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
    v.cacheDisplay(in: v.bounds, to: r)
    try? r.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent(name))
}

func snapshot(_ name: String) {
    let v = wc.window!.contentView!.superview!
    let r = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
    v.cacheDisplay(in: v.bounds, to: r)
    try! r.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent(name))
}

var calib = (ax: CGFloat(1), bx: CGFloat(0), ay: CGFloat(1), by: CGFloat(0))

func rawEvent(_ type: NSEvent.EventType, window wp: NSPoint, clicks: Int = 1, number: Int = 0) -> NSEvent {
    NSEvent.mouseEvent(with: type, location: wp, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                       windowNumber: wc.window!.windowNumber, context: nil, eventNumber: number, clickCount: clicks, pressure: 1)!
}

func event(_ type: NSEvent.EventType, at pagePoint: CGPoint, clicks: Int = 1) -> NSEvent {
    let wp = view.convert(view.convert(pagePoint, from: upage), to: nil)
    return rawEvent(type, window: NSPoint(x: (wp.x - calib.bx) / calib.ax, y: (wp.y - calib.by) / calib.ay), clicks: clicks)
}

// Highlight via tool + existing selection (toolbar path)
view.setCurrentSelection(view.document!.findString("five dozen", withOptions: [])[0], animate: false)
view.tool = .highlight
check(upage.annotations.contains { Annot.isKind($0, .highlight) }, "tool switch highlights current selection")
check(pdfDoc.undoManager?.canUndo == true, "highlight is undoable")

// Highlight via a mouse drag dispatched through the window, like a real click
DispatchQueue.global().asyncAfter(deadline: .now() + 90) { print("TIMEOUT"); exit(2) }
// Pretend the window is key/active so AppKit delivers first clicks (test only).
let yes: @convention(block) (AnyObject) -> Bool = { _ in true }
method_setImplementation(class_getInstanceMethod(NSWindow.self, #selector(getter: NSWindow.isKeyWindow))!, imp_implementationWithBlock(yes))
method_setImplementation(class_getInstanceMethod(NSApplication.self, #selector(getter: NSApplication.isActive))!, imp_implementationWithBlock(yes))
NSApp.activate(ignoringOtherApps: true)
wc.window!.makeKeyAndOrderFront(nil)
spin(0.3)
/// Posts events and waits until all of them have been handled.
func post(_ events: [NSEvent]) {
    events.forEach { NSApp.postEvent($0, atStart: false) }
    NSApp.postEvent(NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                       context: nil, subtype: 0, data1: 4242, data2: 0)!, atStart: false)
    sentinelSeen = false
    let deadline = Date().addingTimeInterval(10)
    while !sentinelSeen && Date() < deadline { pump() }
    spin(0.2)
}
// Posted events come back scaled on scaled displays; measure and invert that.
var probes: [NSPoint] = []
let probeMon = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { e in
    guard e.eventNumber == 777001 || e.eventNumber == 777002 else { return e }
    probes.append(e.locationInWindow)
    return nil
}
NSApp.postEvent(rawEvent(.mouseMoved, window: NSPoint(x: 100, y: 100), number: 777001), atStart: false)
NSApp.postEvent(rawEvent(.mouseMoved, window: NSPoint(x: 500, y: 400), number: 777002), atStart: false)
spin(0.3)
NSEvent.removeMonitor(probeMon!)
if probes.count == 2 {
    let ax = (probes[1].x - probes[0].x) / 400, ay = (probes[1].y - probes[0].y) / 300
    calib = (ax, probes[0].x - 100 * ax, ay, probes[0].y - 100 * ay)
}
print("  calibration:", calib)
let fox = view.document!.findString("Sphinx of black quartz", withOptions: [])[0].bounds(for: upage)
let before = upage.annotations.count
post([event(.leftMouseDown, at: CGPoint(x: fox.minX + 1, y: fox.midY)),
      event(.leftMouseDragged, at: CGPoint(x: fox.midX, y: fox.midY)),
      event(.leftMouseDragged, at: CGPoint(x: fox.maxX - 1, y: fox.midY)),
      event(.leftMouseUp, at: CGPoint(x: fox.maxX - 1, y: fox.midY))])
check(upage.annotations.count == before + 1, "mouse drag in highlight mode adds a highlight")
if let h = upage.annotations.last, Annot.isKind(h, .highlight) {
    print("  dragged highlight text:", Annot.quotedText(h, on: upage))
}

// Draw via real dispatch
view.tool = .draw
let nd = upage.annotations.count
post([event(.leftMouseDown, at: CGPoint(x: 100, y: 560))] + (1...10).map { event(.leftMouseDragged, at: CGPoint(x: 100 + CGFloat($0) * 8, y: 560)) } + [event(.leftMouseUp, at: CGPoint(x: 180, y: 560))])
check(upage.annotations.count == nd + 1, "draw via real dispatch adds ink")

// Select tool: single click on a highlight selects it, double-click opens its comment
view.tool = .select
let hlb = upage.annotations.first { Annot.isKind($0, .highlight) }!
post([event(.leftMouseDown, at: CGPoint(x: hlb.bounds.midX, y: hlb.bounds.midY)),
      event(.leftMouseUp, at: CGPoint(x: hlb.bounds.midX, y: hlb.bounds.midY))])
print("  hlb:", Annot.quotedText(hlb, on: upage), hlb.bounds, "selected:", view.selectedAnnotation.map { Annot.kind($0) + " " + Annot.quotedText($0, on: upage) } ?? "nil", "tool:", view.tool, "currentEvent:", NSApp.currentEvent?.type.rawValue ?? -1)
print("  highlights:", upage.annotations.filter { Annot.isKind($0, .highlight) }.map { Annot.quotedText($0, on: upage) })
check(view.selectedAnnotation === hlb, "click selects a highlight in Select mode")
spin(0.3)
post([event(.leftMouseDown, at: CGPoint(x: hlb.bounds.midX, y: hlb.bounds.midY)),
      event(.leftMouseUp, at: CGPoint(x: hlb.bounds.midX, y: hlb.bounds.midY)),
      event(.leftMouseDown, at: CGPoint(x: hlb.bounds.midX, y: hlb.bounds.midY), clicks: 2),
      event(.leftMouseUp, at: CGPoint(x: hlb.bounds.midX, y: hlb.bounds.midY), clicks: 2)])
spin(0.6)
snapshot("ui_highlight_comment.png")
let commentField = NSApp.windows.compactMap { $0.firstResponder as? NSTextView }.first { !($0 is InlineTextView) }
check(commentField != nil, "double-click on highlight opens comment popover")
commentField?.insertText("Comment via double-click", replacementRange: NSRange(location: NSNotFound, length: 0))
view.commitEditing()
check(hlb.contents == "Comment via double-click", "comment saved on highlight")
spin(0.3)

// Highlight mode: double-click a word highlights it
view.tool = .highlight
let word = view.document!.findString("vow", withOptions: [])[0].bounds(for: upage)
let n1 = upage.annotations.count
post([event(.leftMouseDown, at: CGPoint(x: word.midX, y: word.midY)),
      event(.leftMouseUp, at: CGPoint(x: word.midX, y: word.midY)),
      event(.leftMouseDown, at: CGPoint(x: word.midX, y: word.midY), clicks: 2),
      event(.leftMouseUp, at: CGPoint(x: word.midX, y: word.midY), clicks: 2)])
check(upage.annotations.count == n1 + 1, "double-click a word in Highlight mode highlights it")
if let h = upage.annotations.last { print("  word highlight:", Annot.quotedText(h, on: upage)) }
spin(0.3)

// Draw
view.tool = .draw
let n0 = upage.annotations.count
var strokeEvents = [event(.leftMouseDown, at: CGPoint(x: 330, y: 575))]
for i in 1...20 {
    let x: CGFloat = 330 + CGFloat(i) * 5
    let y: CGFloat = 575 + CGFloat(i % 4) * 4
    strokeEvents.append(event(.leftMouseDragged, at: CGPoint(x: x, y: y)))
}
strokeEvents.append(event(.leftMouseUp, at: CGPoint(x: 430, y: 575)))
post(strokeEvents)
check(upage.annotations.count == n0 + 1 && Annot.isKind(upage.annotations.last!, .ink), "draw adds ink")

// Text box: click, type, commit
view.tool = .text
post([event(.leftMouseDown, at: CGPoint(x: 360, y: 540)), event(.leftMouseUp, at: CGPoint(x: 360, y: 540))])
if let tv = wc.window!.firstResponder as? NSTextView {
    tv.insertText("Typed inline", replacementRange: NSRange(location: NSNotFound, length: 0))
    spin(0.2)
    snapshot("ui_textbox_editing.png")
    check(true, "inline text editor focused")
} else { check(false, "inline text editor focused") }
check(view.commitEditing(), "text box commit")
spin(0.1)
check(upage.annotations.contains { Annot.isKind($0, .freeText) && $0.contents == "Typed inline" }, "text box saved with typed text")
check(view.tool == .select, "text tool is one-shot")

// Select + move the text box
let tb = upage.annotations.first { $0.contents == "Typed inline" }!
let start = CGPoint(x: tb.bounds.midX, y: tb.bounds.midY)
let orig = tb.bounds
post([event(.leftMouseDown, at: start), event(.leftMouseDragged, at: CGPoint(x: start.x + 15, y: start.y - 10)),
      event(.leftMouseDragged, at: CGPoint(x: start.x + 30, y: start.y - 20)), event(.leftMouseUp, at: CGPoint(x: start.x + 30, y: start.y - 20))])
check(abs(tb.bounds.minX - orig.minX - 30) < 0.5 && view.selectedAnnotation === tb, "drag moves selected text box")
spin(0.05)
pdfDoc.undoManager?.undo()
check(abs(tb.bounds.minX - orig.minX) < 0.5, "undo restores position")

// Edit existing text via edit tool
view.setCurrentSelection(view.document!.findString("liquor jugs", withOptions: [])[0], animate: false)
view.tool = .editText
if let tv = wc.window!.firstResponder as? NSTextView {
    check(tv.string == "liquor jugs", "edit-text editor prefilled ('\(tv.string)')")
    tv.insertText("apple juice", replacementRange: tv.selectedRange())
    spin(0.2)
    snapshot("ui_edit_text.png")
} else { check(false, "edit-text editor opened") }
view.commitEditing()
check(upage.annotations.contains { Annot.isKind($0, .freeText) && $0.contents == "apple juice" }, "edit-text replacement saved")
view.tool = .select

// Note: click → popover → type → commit
view.tool = .note
post([event(.leftMouseDown, at: CGPoint(x: 540, y: 600)), event(.leftMouseUp, at: CGPoint(x: 540, y: 600))])
spin(0.3)
snapshot("ui_note_popover.png")
if let tv = NSApp.windows.compactMap({ $0.firstResponder as? NSTextView }).first(where: { !($0 is InlineTextView) }) {
    tv.insertText("A popover note", replacementRange: NSRange(location: NSNotFound, length: 0))
}
view.commitEditing()
check(upage.annotations.contains { Annot.isKind($0, .text) && $0.contents == "A popover note" }, "note added via popover")


// Annotations list shows every annotation
wc.window!.contentViewController.flatMap { $0 as? NSSplitViewController }?.splitViewItems.last?.isCollapsed = false
spin(0.4)
func allViews(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(allViews) }
spin(0.2)
let table = allViews(wc.window!.contentView!).compactMap { $0 as? NSTableView }.first
let expected = upage.annotations.filter { Annot.isUser($0) && !Annot.isWhiteout($0) }.count
    + (view.document!.page(at: 1)!.annotations.filter { Annot.isUser($0) }.count)
check(table?.numberOfRows == expected, "annotation list rows = \(table?.numberOfRows ?? -1) (expected \(expected))")
if let table, table.numberOfRows > 0, let cell = table.view(atColumn: 0, row: 0, makeIfNecessary: true) {
    let texts = allViews(cell).compactMap { ($0 as? NSTextField)?.stringValue }
    print("  first row:", texts)
    check(texts.contains { $0.contains("Page 1") }, "list row shows type and page")
}

// Context menu on an annotation (direct call, view coordinates)
let target = upage.annotations.first { Annot.isKind($0, .highlight) }!
let vpt = view.convert(CGPoint(x: Annot.lineRects(target)[0].midX, y: Annot.lineRects(target)[0].midY), from: upage)
let rclick = rawEvent(.rightMouseDown, window: view.convert(vpt, to: nil))
let menuTitles = view.menu(for: rclick)?.items.map(\.title) ?? []
print("  context menu:", menuTitles)
check(menuTitles.contains("Delete Highlight") && menuTitles.contains("Color"), "annotation context menu")

// Keyboard: Delete removes the selected annotation, undo restores it, letter keys switch tools
spin(0.1)
view.select(target)
let countBefore = upage.annotations.count
let del = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: wc.window!.windowNumber,
                           context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51)!
view.keyDown(with: del)
check(upage.annotations.count == countBefore - 1, "Delete key removes selected annotation")
spin(0.1)
pdfDoc.undoManager?.undo()
check(upage.annotations.count == countBefore, "undo restores deleted annotation")
let hKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: wc.window!.windowNumber,
                            context: nil, characters: "u", charactersIgnoringModifiers: "u", isARepeat: false, keyCode: 32)!
view.keyDown(with: hKey)
check(view.tool == .underline, "U key selects Underline tool")
view.tool = .select
spin(0.1)

// Page operations with undo
let pages0 = view.document!.pageCount
view.go(to: upage)
wc.pageInsertBlank(nil); spin(0.1)
check(view.document!.pageCount == pages0 + 1, "insert blank page")
pdfDoc.undoManager?.undo(); spin(0.1)
check(view.document!.pageCount == pages0, "undo insert page")
view.go(to: upage); spin(0.1)
wc.pageRotateRight(nil); spin(0.1)
check(upage.rotation == 90, "rotate page")
pdfDoc.undoManager?.undo(); spin(0.1)
check(upage.rotation == 0, "undo rotate")
view.go(to: view.document!.page(at: 1)!)
spin(0.1)
wc.pageMoveUp(nil); spin(0.1)
check(view.document!.index(for: upage) == 1, "move page up")
pdfDoc.undoManager?.undo(); spin(0.1)
check(view.document!.index(for: upage) == 0, "undo move page")

// Search
if let search = wc.window!.toolbar!.items.compactMap({ $0 as? NSSearchToolbarItem }).first {
    search.searchField.stringValue = "brown fox"
    wc.findNext(nil)
    check(view.highlightedSelections?.count == 2, "search finds a match on each page (\(view.highlightedSelections?.count ?? 0))")
    check(wc.window!.subtitle.contains("Match 1 of 2"), "subtitle shows match count ('\(wc.window!.subtitle)')")
    search.searchField.stringValue = ""
    wc.findNext(nil)
}
view.clearSelection()
view.tool = .select
spin(0.2)

// MARK: Format bar: text size and style

let bar = allViews(wc.window!.contentView!).compactMap { $0 as? FormatBar }.first
check(bar != nil, "format bar is in the window")
let sizeField = bar.flatMap { allViews($0).compactMap { $0 as? NSComboBox }.first }
view.tool = .text
check(view.styleState.kind == .text, "Text tool shows text controls")
post([event(.leftMouseDown, at: CGPoint(x: 90, y: 300)), event(.leftMouseUp, at: CGPoint(x: 90, y: 300))])
(wc.window!.firstResponder as? NSTextView)?.insertText("Sized text", replacementRange: NSRange(location: NSNotFound, length: 0))
if let sizeField {
    wc.window!.makeFirstResponder(sizeField)
    sizeField.stringValue = "24"
    sizeField.sendAction(sizeField.action, to: sizeField.target)
    spin(0.2)
    check(view.isEditingText, "typing continues after changing size in the format bar")
    check(view.styleState.text?.size == 24, "size field sets the size of the text being typed")
}
view.qpBold(nil)
if let bar { snapView(bar, "bar_text.png") }
view.commitEditing()
spin(0.2)
let sized = upage.annotations.first { $0.contents == "Sized text" }
check(sized?.font?.pointSize == 24, "text box saved at 24 pt (\(sized?.font?.pointSize ?? 0))")
check(sized.map { NSFontManager.shared.traits(of: $0.font!).contains(.boldFontMask) } == true, "bold applied while typing")
if let sized {
    view.select(sized)
    view.qpBigger(nil)
    check(sized.font?.pointSize == 28, "Bigger steps the selected box to 28 pt")
    view.applyTextStyle { $0.family = "Georgia"; $0.italic = true }
    check(sized.font?.familyName == "Georgia", "font family change on selected box")
    spin(0.1)
    pdfDoc.undoManager?.undo()
    check(sized.font?.familyName != "Georgia", "undo font change")
    view.applyColor(Palette.blue)
    check(sized.fontColor.map { FormatBarTest.same($0, Palette.blue) } == true, "color applies to text box")
    view.select(nil)
}
spin(0.1)

// MARK: Shapes, resize, stroke

view.tool = .shape
view.shapeKind = .rectangle
let nShapes = upage.annotations.count
post([event(.leftMouseDown, at: CGPoint(x: 330, y: 300)), event(.leftMouseDragged, at: CGPoint(x: 380, y: 270)),
      event(.leftMouseDragged, at: CGPoint(x: 430, y: 240)), event(.leftMouseUp, at: CGPoint(x: 430, y: 240))])
let rect = upage.annotations.last
check(upage.annotations.count == nShapes + 1 && rect.map { Annot.isKind($0, .square) } == true, "drag draws a rectangle")
if let bar { snapView(bar, "bar_shape.png") }
view.applyShapeKind(.arrow)
post([event(.leftMouseDown, at: CGPoint(x: 460, y: 300)), event(.leftMouseDragged, at: CGPoint(x: 500, y: 270)),
      event(.leftMouseDragged, at: CGPoint(x: 540, y: 240)), event(.leftMouseUp, at: CGPoint(x: 540, y: 240))])
let arrow = upage.annotations.last
check(arrow.map { Annot.isKind($0, .line) && $0.endLineStyle == .openArrow } == true, "arrow tool draws an arrow")
view.tool = .select
spin(0.1)
if let arrow {
    post([event(.leftMouseDown, at: CGPoint(x: 500, y: 270)), event(.leftMouseUp, at: CGPoint(x: 500, y: 270))])
    check(view.selectedAnnotation === arrow, "click on the arrow line selects it")
    post([event(.leftMouseDown, at: CGPoint(x: 470, y: 250)), event(.leftMouseUp, at: CGPoint(x: 470, y: 250))])
    check(view.selectedAnnotation !== arrow, "click in empty space beside a diagonal line doesn't select it")
}
if let rect {
    view.select(rect)
    spin(0.1)
    let before = rect.bounds
    post([event(.leftMouseDown, at: CGPoint(x: before.maxX + 2, y: before.maxY + 2)),
          event(.leftMouseDragged, at: CGPoint(x: before.maxX + 20, y: before.maxY + 10)),
          event(.leftMouseDragged, at: CGPoint(x: before.maxX + 40, y: before.maxY + 20)),
          event(.leftMouseUp, at: CGPoint(x: before.maxX + 40, y: before.maxY + 20))])
    check(rect.bounds.width > before.width + 30 && abs(rect.bounds.minX - before.minX) < 0.5, "corner handle resizes (\(Int(before.width)) → \(Int(rect.bounds.width)))")
    spin(0.1)
    pdfDoc.undoManager?.undo()
    check(abs(rect.bounds.width - before.width) < 0.5, "undo resize")
    view.select(rect)
    view.applyStrokeWidth(5)
    check(rect.border?.lineWidth == 5, "line width applies to selected shape")
    view.applyFill(.white)
    check(rect.interiorColor != nil, "fill applies to selected shape")
    view.select(nil)
}
spin(0.1)

// MARK: Comment export

let inspectorVC = wc.window!.contentViewController.flatMap { $0 as? NSSplitViewController }?.splitViewItems.last?.viewController as? InspectorController
let md = inspectorVC?.annotations.markdown() ?? ""
print(md.split(separator: "\n").prefix(8).joined(separator: "\n"))
check(md.contains("## Page 1") && md.contains("Comment via double-click") && md.contains("Sized text"), "Markdown export lists comments by page")

// MARK: Citations

pdfDoc.fileURL = src
CitationStore.clear(for: src)
wc.showCitations(nil)
spin(0.6)
let cites = inspectorVC?.citations
check(inspectorVC?.tab == .citations, "citations tab opens")
check(cites?.refs.count == 4, "finds the 4 references (\(cites?.refs.count ?? -1))")
check(cites?.refs.first?.title == "Attention is all you need", "parses first title ('\(cites?.refs.first?.title ?? "")')")
if let sv = (wc.window!.contentViewController as? NSSplitViewController)?.splitView {
    print("  split total", sv.bounds.width, "panes", sv.arrangedSubviews.map { Int($0.frame.width) }, "collapsed", (wc.window!.contentViewController as! NSSplitViewController).splitViewItems.map(\.isCollapsed))
    print("  main fitting", sv.subviews[1].fittingSize, "bar fitting", bar?.fittingSize ?? .zero)
}
check(inspectorVC.map { $0.view.frame.width >= 500 } == true, "panel widens for the browser (\(Int(inspectorVC?.view.frame.width ?? 0)) pt)")
spin(1.0)
let webURL = cites?.currentURL?.absoluteString ?? ""
check(webURL.contains("scholar.google.com"), "selecting a reference opens a lookup page (\(webURL.prefix(60)))")
snapView(inspectorVC!.view, "citations_panel.png")
let ctable = allViews(inspectorVC!.view).compactMap { $0 as? KeyTableView }.first
func key(_ c: String) -> NSEvent {
    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: wc.window!.windowNumber,
                     context: nil, characters: c, charactersIgnoringModifiers: c, isARepeat: false, keyCode: 0)!
}
ctable?.keyDown(with: key("y"))
check(cites.flatMap { $0.record(for: $0.refs[0]) }?.status == .verified, "Y marks the reference legit")
check(ctable?.selectedRow == 1, "Y advances to the next reference")
ctable?.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
ctable?.keyDown(with: key("x"))
check(cites.flatMap { $0.record(for: $0.refs[3]) }?.status == .suspicious, "X marks the reference suspicious")
check(CitationStore.load(for: src).values.filter { $0.status != .unchecked }.count == 2, "marks are saved for next time")
check(view.document!.page(at: 1)!.annotations.contains { ($0.contents ?? "").hasPrefix(CitationsController.suspiciousNote) }, "X marks the reference red in the PDF")
check(view.document!.page(at: 1)!.annotations.contains { ($0.contents ?? "").hasPrefix(CitationsController.verifiedNote) }, "Y marks the reference green in the PDF")
check(cites?.report().contains("1 suspicious") == true, "report summarizes marks")

view.tool = .highlight
spin(0.1)
if let bar { snapView(bar, "bar_markup.png") }
view.tool = .select
// Automatic lookup (needs network)
if let cites {
    cites.runChecks(cites.refs)
    let deadline = Date().addingTimeInterval(60)
    while cites.isChecking && Date() < deadline { spin(0.5) }
    let verdicts = cites.refs.map { cites.record(for: $0)?.check?.verdict.rawValue ?? "none" }
    print("  lookup verdicts:", verdicts, cites.refs.map { cites.record(for: $0)?.check?.detail ?? "" })
    check(verdicts == ["match", "match", "match", "noMatch"], "lookup finds the 3 real papers and flags the fake one")
    spin(0.3)
    snapView(inspectorVC!.view, "citations_checked.png")
}
CitationStore.clear(for: src)
wc.showAnnotationsList(nil)
spin(0.2)

wc.window!.contentViewController.flatMap { $0 as? NSSplitViewController }?.splitViewItems.last?.isCollapsed = false
spin(0.5)
snapshot("ui_window.png")

check(pdfDoc.isDocumentEdited, "document marked edited")

// Save through NSDocument and reload from disk
let uiSaved = out.appendingPathComponent("ui_saved.pdf")
try pdfDoc.write(to: uiSaved, ofType: "com.adobe.pdf")
let reloaded = PDFDocument(url: uiSaved)!.page(at: 0)!
print("ui saved kinds:", reloaded.annotations.map(Annot.kind).sorted())
_ = renderPNG(reloaded, out.appendingPathComponent("ui_saved_page.png"))

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILURES")
exit(failures == 0 ? 0 : 1)

enum FormatBarTest {
    static func same(_ a: NSColor, _ b: NSColor) -> Bool {
        guard let x = a.usingColorSpace(.sRGB), let y = b.usingColorSpace(.sRGB) else { return false }
        return abs(x.redComponent - y.redComponent) < 0.02 && abs(x.greenComponent - y.greenComponent) < 0.02 && abs(x.blueComponent - y.blueComponent) < 0.02
    }
}
