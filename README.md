# AnnotView

AnnotView is a lightweight native macOS PDF reader for reviewing Adobe Acrobat annotations.

![AnnotView showing its native toolbar, five PDF annotation types, and review comments](docs/images/annot_preview.png)

## Why I built it

I built AnnotView for my own workflow: my advisor reviews papers in Adobe Acrobat, while I only need a fast way to read the annotations and work through the comments. Acrobat feels too heavy for that, and Preview does not always render Acrobat text markup correctly. AnnotView is a small, focused reader—not a full PDF editor.

## Features

- Renders highlights, underlines, strikeouts, text notes, and Insert-Text carets.
- Creates and edits Acrobat-compatible highlights, underlines, strikethroughs, sticky notes, and insert-text markers.
- Supports Acrobat review states: Accepted, Rejected, Cancelled, and Completed.

## Annotation shortcuts

Drag to select text with the Select tool. The floating toolbar offers copy, highlight, underline, strikethrough, and highlight with a comment. Press Esc to hide it while keeping the selection. To turn it off, uncheck **Annotate → Show Toolbar on Text Selection**. Double-click an existing annotation to edit its comment.

| Key | Action |
| --- | --- |
| V / I / N | Select, insert text, or place a sticky note |
| S | Place a sticky note (also N) |
| ⇧U | Cycle through highlight, underline, and strikethrough when no text is selected |
| H / U / X | Highlight, underline, or strike through |
| ⇧⌘M | Highlight selected text and start a comment |
| Return | Edit the selected annotation |
| ⌘Return | Save the comment |
| Esc | Cancel editing, close the preview, or leave the tool, one step at a time |
| ⌘[ / ⌘] | Go to the previous or next pending annotation |

With text selected, H, U, and X apply once and keep the current tool. Without a selection they switch tools. Letter shortcuts pause while you type in a search field or comment. For a selection spanning multiple pages, ⇧⌘M highlights each page and opens the comment on the first highlight.

## Requirements

- macOS 26 or later

## Install a release

Download the macOS ZIP from Releases, unzip it, and move `AnnotView.app` to Applications. The app is ad-hoc signed, so macOS may block its first launch. Control-click the app and choose **Open**, or allow it in **System Settings → Privacy & Security**.

## Run and build

Requires only Xcode Command Line Tools.

```sh
Scripts/package.sh    # build + stage dist/AnnotView.app; add --stage to skip install/launch

# Or build and test directly with SwiftPM:
swift build -c release --product AnnotView
swift test
```

## License

AnnotView is licensed under the [MIT License](LICENSE).
