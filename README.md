# QuickPDF

A native macOS app for reviewing papers and writing them: a PDF annotator, a reference checker that looks every citation up in Crossref, arXiv and OpenAlex, and an Overleaf-style LaTeX workspace with comments, tracked changes and full history, all kept on your own disk.

About 8,800 lines of Swift on AppKit, PDFKit and WebKit. No third-party dependencies, no Xcode project, no account. One `swiftc` command builds it.

## What it does that the usual tools don't

### 1. Checks that a paper's references exist

View → Check Citations (⌃⌘R) on any PDF.

- Finds the "References" or "Bibliography" heading and splits the list into entries. It handles numbered lists and author-year lists, undoes line-end hyphenation, keeps wrapped URLs whole, and repairs LaTeX accents that extract as separate marks.
- **Check All** looks every entry up in [Crossref](https://www.crossref.org), [OpenAlex](https://openalex.org) and [arXiv](https://arxiv.org), with requests spaced to each service's rate limit.
- A reference counts as found only when the database title appears in order inside the cited text (at least 85% of its words) and an author surname or the year (within one year) also agrees. A real title with the wrong authors and year is reported as partial, not as a match.
- A DOI or arXiv ID in the reference is checked on its own. You are told when a DOI does not exist, when an arXiv ID does not exist, and when either one resolves to a different paper than the one cited.
- For what the lookup can't settle, a browser pane beside the list opens the reference's own link, the matched paper, Google Scholar, Semantic Scholar or Google for the selected entry. Y marks it verified, X suspicious, U clears, O opens it in your browser. Marks show as green or pink highlights on the reference in the PDF and are remembered per document.

"No matching paper found" means the three databases don't have it. Books, reports and older work are often missing from them, so treat that verdict as a prompt to look, not as proof the reference is invented.

### 2. Edit the LaTeX by editing the PDF

In a LaTeX project, select text in the compiled PDF and right-click.

- **Edit Text…** rewrites those words in the right `.tex` file and recompiles. The PDF words are aligned against the source tokens, so citations, macros and math in between are left alone, and an edit that would remove one of them is refused.
- **Comment…** anchors a comment to the LaTeX behind the selection. It shows as a yellow highlight in both the source and the PDF.
- ⇧⌘J shows the cursor's source line in the PDF; double-clicking the PDF jumps to the source (SyncTeX).

### 3. Comments, tracked changes and history, stored locally

- Comment threads on any source range (⌥⌘M): reply, resolve, delete. They stay attached to their text as the file is edited.
- Changes: every edit since a chosen version as a word-level diff, each with Accept / Reject.
- History: every save is a version, and so is every edit made outside the app (git, scripts, another editor). View diffs, label versions, restore one file or the whole project. Autosaves within five minutes of each other fold into one version.
- History, comments and the compiled PDF live in `~/Library/Application Support/QuickPDF/TeX` and `~/Library/Caches/QuickPDF/TeX`. Nothing is added to the project folder or to its own git repository.

### 4. Annotations other apps can read, and a review you can paste

- Highlights, notes, text boxes, shapes and drawings are saved into the PDF as standard annotations, readable by Preview and Acrobat.
- On selected text, right-click to suggest a replacement or a deletion, as a reviewer would.
- The annotations list (⌃⌘I) exports every comment as a review summary: copy to the clipboard, or save as Markdown.

## How it compares

Facts about other tools are taken from their own pages, read in December 2026.

| | QuickPDF | Elsewhere |
| --- | --- | --- |
| Tracked changes on LaTeX | Included | Overleaf: "Track Changes is a premium feature" ([docs](https://docs.overleaf.com/collaborating/track-changes)) |
| Project history | Every version, kept locally | Overleaf free plan: previous 24 hours only ([plans](https://www.overleaf.com/user/subscription/plans)) |
| Compile time limit | None; runs on your machine | Overleaf: 10 seconds free, 240 seconds paid ([plan limits](https://docs.overleaf.com/getting-started/free-and-premium-plans/plan-limits)) |
| Where notes on a PDF are stored | In the PDF, as standard annotations | Skim keeps notes in extended attributes; other viewers see them only after exporting a PDF with embedded notes ([FAQ](https://sourceforge.net/p/skim-app/wiki/FAQ/)) |
| PDF to source sync | Built in, with the editor in the same window | Skim syncs with a separate text editor ([wiki](https://sourceforge.net/p/skim-app/wiki/TeX_and_PDF_Synchronization/)) |
| Replacing existing text in a PDF | Included (see limits) | Acrobat lists editing under Pro; Reader is "View, print, share, and comment" ([Adobe](https://www.adobe.com/acrobat/acrobat-pro.html)) |

## What it doesn't do

- No real-time collaboration. Comments and tracked changes are for one person on one Mac.
- Apple silicon and macOS 14 or later only.
- LaTeX compiles with [Tectonic](https://tectonic-typesetting.github.io/en-US/) only, run directly. A project's own build script is not used.
- Edit Text on a plain PDF covers the original words with a white box and places new text in a matching font on top. The original text is hidden, not removed (it stays in the file and is still selectable underneath), so don't use it to redact.
- Check All sends each reference's text to Crossref, OpenAlex, arXiv and doi.org, and the browser pane loads whichever page you open in it (Google Scholar, Semantic Scholar, Google, or the reference's link). Those are the only network requests the app makes; Tectonic separately downloads the LaTeX packages a document needs.

## Build and install

```sh
./build.sh          # builds and installs ~/Applications/QuickPDF.app
./test.sh           # optional self-test (window appears briefly; the citation checks need a network connection)
```

Requires the Xcode command line tools. For the LaTeX workspace, also `brew install tectonic`. Tectonic downloads the LaTeX packages a document needs and reruns TeX and BibTeX as often as needed, so no TeX Live install is required.

## Reviewing a PDF

Open a PDF: drop it on the window or the Dock icon, use ⌘O, or right-click a file → Open With → QuickPDF.

| Key | Tool |
| --- | --- |
| V | Select: click annotations to move/edit, drag to select text |
| H / U / K | Highlight / Underline / Strikethrough: drag over text, or double-click a word |
| N | Note: click to drop a comment |
| T | Text box: click and type anywhere |
| D | Draw freehand |
| S | Shapes: rectangle, oval, line, arrow (Shift for squares, circles and 45° lines) |
| E | Edit text: select existing text, type the replacement |
| Esc | Back to Select |

- The format bar sets font, size, bold/italic, alignment and color, live while typing. ⌘B / ⌘I, ⇧⌘+ / ⇧⌘− also work.
- Double-click an annotation to edit its text or comment; right-click for color, font size, delete.
- Delete removes the selected annotation; arrow keys nudge it (Shift = 10pt).
- ⌘S saves into the PDF. ⌘Z undoes anything.
- ⌃⌘S thumbnails, ⌃⌘I annotation list, ⌃⌘R citations, ⌘F search, ⌥⌘G go to page, ⌘L/⌘R rotate page. The Page menu inserts blank pages or pages from another PDF, and moves or deletes pages.

## Writing in the LaTeX workspace

File → Open LaTeX Project… (⇧⌘O): pick the project folder or its main `.tex`. The main file is the one with `\documentclass`, preferring `main.tex`.

- Files and section outline on the left, editor in the middle, PDF on the right. Syntax coloring, line numbers with marks for comments and changes. Edits autosave after 1.5 s.
- ⌘S / ⌘↩ recompile (about 2–3 s). Errors list under the editor; click to jump to the line.
- ⌃⌘1 Comments, ⌃⌘2 Changes, ⌃⌘3 History, ⌃⌘4 Citations.
- Citations: right-click a reference in the PDF → Mark as Verified / Suspicious. Marks survive recompiles. If the project has `review/verified_keys.json`, verified bib keys are written there (same layout as Python's `json.dump(indent=1)`).

## Layout

| Path | What is in it |
| --- | --- |
| `Sources/EditorPDFView.swift`, `Annot.swift`, `Tool.swift`, `FormatBar.swift` | Annotation tools, mouse handling, undo, Edit Text |
| `Sources/Citations.swift` | Finds and splits the reference list |
| `Sources/CitationChecker.swift` | Crossref, arXiv and OpenAlex lookups and the match scoring |
| `Sources/CitationsPanel.swift` | The citations list, browser pane and marks |
| `Sources/TeXWindowController.swift`, `TeXEditor.swift`, `TeXPanels.swift` | The LaTeX workspace |
| `Sources/TeXSourceMap.swift`, `SyncTeX.swift` | Mapping PDF text and positions back to LaTeX source |
| `Sources/TeXReview.swift`, `TeXComments.swift`, `TeXDiff.swift`, `TeXHistory.swift` | Comments, tracked changes (Myers word diff), history |
| `Sources/TeXCompiler.swift` | Runs Tectonic and parses its errors |
| `Tests/main.swift` | Self-test that drives the real app window |

## License

[MIT](LICENSE)
