# QuickPDF

A small native macOS PDF annotator and LaTeX workspace (Swift + PDFKit, no dependencies). Opens instantly.

## LaTeX workspace (Overleaf-style)

File → Open LaTeX Project… (⇧⌘O): pick the project folder or its main `.tex`. Needs [Tectonic](https://tectonic-typesetting.github.io) (`brew install tectonic`).

- Files and section outline on the left, editor in the middle, PDF on the right. Edits autosave after 1.5 s.
- ⌘S / ⌘↩ recompile (about 2–3 s). Errors list under the editor; click to jump to the line.
- ⇧⌘J shows the cursor's line in the PDF; double-click the PDF to jump to the source.
- Comments (⌥⌘M on selected text): reply, resolve, delete. Changes: every edit since a version, with Accept / Reject. History: every save and outside edit (git, scripts, other editors) is a version; view diffs, label versions, restore a file or the whole project.
- Private by design: history, comments and the compiled PDF live in `~/Library/Application Support/QuickPDF/TeX` and `~/Library/Caches/QuickPDF/TeX`; nothing is added to the project folder or its git repo.
- Edit on the PDF too: select text in the compiled PDF → right-click → **Edit Text…** rewrites those words in the right .tex file (citations, macros and math are left alone; edits that would remove them are refused) and recompiles. **Comment…** anchors the comment to the LaTeX; it shows as a yellow highlight in both.
- Citations (⌃⌘4): right-click a reference in the PDF → Mark as Verified / Suspicious. Marks survive recompiles. If the project has `review/verified_keys.json`, verified bib keys are written there (same layout as Python's `json.dump(indent=1)`).
- It runs Tectonic directly, not a project's own build script.

## Build & install

```sh
./build.sh          # builds and installs ~/Applications/QuickPDF.app
./test.sh           # optional self-test (window appears briefly)
```

Requires macOS 14+ and the Xcode command line tools.

## Use

Open a PDF: drop it on the window or the Dock icon, use ⌘O, or right-click a file → Open With → QuickPDF.

| Key | Tool |
| --- | --- |
| V | Select: click annotations to move/edit, drag to select text |
| H / U / K | Highlight / Underline / Strikethrough: drag over text, or double-click a word |
| N | Note: click to drop a comment |
| T | Text box: click and type anywhere |
| D | Draw freehand |
| E | Edit text: select existing text, type the replacement |
| Esc | Back to Select |

- Double-click an annotation to edit its text or comment; right-click for color, font size, delete.
- Delete removes the selected annotation; arrow keys nudge it (Shift = 10pt).
- ⌘S saves into the PDF (standard annotations, readable by Preview/Acrobat). ⌘Z undoes anything.
- ⌃⌘S thumbnails, ⌃⌘I annotation list, ⌘F search, ⌘L/⌘R rotate page; Page menu inserts, moves, deletes pages.

Edit Text covers the original words with a white box and places new text in a matching font
on top. The original text is hidden, not removed (it stays in the file and is still selectable
underneath), so don't use it to redact.
