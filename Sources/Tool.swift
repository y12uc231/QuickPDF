import AppKit
import PDFKit

enum Tool: Int, CaseIterable {
    case select, highlight, underline, strike, note, text, draw, shape, editText

    var title: String {
        switch self {
        case .select: "Select"
        case .highlight: "Highlight"
        case .underline: "Underline"
        case .strike: "Strikethrough"
        case .note: "Note"
        case .text: "Text Box"
        case .draw: "Draw"
        case .shape: "Shapes"
        case .editText: "Edit Text"
        }
    }

    var symbol: String {
        switch self {
        case .select: "cursorarrow"
        case .highlight: "highlighter"
        case .underline: "underline"
        case .strike: "strikethrough"
        case .note: "note.text"
        case .text: "character.textbox"
        case .draw: "scribble.variable"
        case .shape: "square.on.circle"
        case .editText: "character.cursor.ibeam"
        }
    }

    var key: String {
        switch self {
        case .select: "v"
        case .highlight: "h"
        case .underline: "u"
        case .strike: "k"
        case .note: "n"
        case .text: "t"
        case .draw: "d"
        case .shape: "s"
        case .editText: "e"
        }
    }

    var hint: String {
        switch self {
        case .select: "Select (V): select text, click annotations to move or edit"
        case .highlight: "Highlight (H): drag over text"
        case .underline: "Underline (U): drag over text"
        case .strike: "Strikethrough (K): drag over text"
        case .note: "Note (N): click to drop a comment"
        case .text: "Text Box (T): click to type anywhere"
        case .draw: "Draw (D): freehand ink"
        case .shape: "Shapes (S): drag a box, oval, line or arrow; Shift constrains"
        case .editText: "Edit Text (E): select existing text to replace it"
        }
    }

    var markupType: PDFAnnotationSubtype? {
        switch self {
        case .highlight: .highlight
        case .underline: .underline
        case .strike: .strikeOut
        default: nil
        }
    }

    var defaultColor: NSColor {
        switch self {
        case .highlight, .note: Palette.yellow
        case .underline: Palette.blue
        case .strike, .draw, .shape: Palette.red
        default: Palette.black
        }
    }
}

enum Palette {
    static let yellow = NSColor(srgbRed: 1.0, green: 0.84, blue: 0.16, alpha: 1)
    static let green = NSColor(srgbRed: 0.42, green: 0.85, blue: 0.38, alpha: 1)
    static let blue = NSColor(srgbRed: 0.24, green: 0.52, blue: 1.0, alpha: 1)
    static let pink = NSColor(srgbRed: 1.0, green: 0.45, blue: 0.72, alpha: 1)
    static let orange = NSColor(srgbRed: 1.0, green: 0.58, blue: 0.16, alpha: 1)
    static let red = NSColor(srgbRed: 0.9, green: 0.18, blue: 0.18, alpha: 1)
    static let purple = NSColor(srgbRed: 0.6, green: 0.4, blue: 0.92, alpha: 1)
    static let black = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)

    static let all: [(String, NSColor)] = [
        ("Yellow", yellow), ("Green", green), ("Blue", blue), ("Pink", pink),
        ("Orange", orange), ("Red", red), ("Purple", purple), ("Black", black),
    ]

    static func swatch(_ color: NSColor, size: CGFloat = 12) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let circle = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
            color.setFill()
            circle.fill()
            NSColor.black.withAlphaComponent(0.25).setStroke()
            circle.stroke()
            return true
        }
    }
}

enum ShapeKind: Int, CaseIterable {
    case rectangle, oval, line, arrow

    var title: String { ["Rectangle", "Oval", "Line", "Arrow"][rawValue] }
    var symbol: String { ["rectangle", "circle", "line.diagonal", "arrow.up.right"][rawValue] }
}

/// Font settings for text boxes, editable from the format bar.
struct TextStyle: Equatable {
    var family = "Helvetica"
    var size: CGFloat = 14
    var bold = false
    var italic = false
    var alignment: NSTextAlignment = .left

    init() {}

    init(font: NSFont, alignment: NSTextAlignment) {
        family = font.familyName ?? "Helvetica"
        size = font.pointSize
        let traits = NSFontManager.shared.traits(of: font)
        bold = traits.contains(.boldFontMask)
        italic = traits.contains(.italicFontMask)
        self.alignment = alignment
    }

    var font: NSFont {
        var traits: NSFontTraitMask = []
        if bold { traits.insert(.boldFontMask) }
        if italic { traits.insert(.italicFontMask) }
        let fm = NSFontManager.shared
        return fm.font(withFamily: family, traits: traits, weight: 5, size: size)
            ?? fm.font(withFamily: family, traits: [], weight: 5, size: size).map { fm.convert($0, toHaveTrait: traits) }
            ?? NSFont(name: "Helvetica", size: size) ?? .systemFont(ofSize: size)
    }
}
