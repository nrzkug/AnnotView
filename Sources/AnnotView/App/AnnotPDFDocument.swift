import AppKit

@MainActor
final class AnnotPDFDocument: NSDocument {
    let documentManager = PDFDocumentManager()
    let chromeState = ReaderChromeState()

    override class var autosavesInPlace: Bool { false }
    override func makeWindowControllers() { addWindowController(AnnotDocumentWindowController(document: self)) }
    override func read(from url: URL, ofType typeName: String) throws { Task { @MainActor in await self.documentManager.open(url: url) } }
    override func close() { documentManager.close(); super.close() }
}
