import AppKit

private struct UncheckedRawPointerBox: @unchecked Sendable {
    let rawValue: UnsafeMutableRawPointer?
}

private struct UncheckedAnyObjectBox: @unchecked Sendable {
    let rawValue: AnyObject
}

@MainActor
final class AnnotPDFDocument: NSDocument {
    let documentManager = PDFDocumentManager()
    let chromeState = ReaderChromeState()

    override init() {
        super.init()
        hasUndoManager = false
    }

    // Annotations are persisted directly and atomically to disk by PDFDocumentManager;
    // keep NSDocument clean so text edits inside popovers or search never mark the
    // document dirty or trigger AppKit's unsaved-changes / external-modification alerts.
    override class var autosavesInPlace: Bool { false }
    override var isDocumentEdited: Bool { false }
    override var hasUnautosavedChanges: Bool { false }
    override func updateChangeCount(_ change: NSDocument.ChangeType) {}
    override func makeWindowControllers() { addWindowController(AnnotDocumentWindowController(document: self)) }
    override func read(from url: URL, ofType typeName: String) throws { Task { @MainActor in await self.documentManager.open(url: url) } }

    override func canClose(withDelegate delegate: Any, shouldClose shouldCloseSelector: Selector?, contextInfo: UnsafeMutableRawPointer?) {
        let pdfViews = windowControllers.compactMap { $0.window.flatMap(ReaderCommands.activePDFView(in:)) }
        let needsFlush = pdfViews.contains(where: \.hasPendingAnnotationEdit) || documentManager.hasPendingMutations
        guard needsFlush else {
            super.canClose(withDelegate: delegate, shouldClose: shouldCloseSelector, contextInfo: contextInfo)
            return
        }
        let contextBox = UncheckedRawPointerBox(rawValue: contextInfo)
        let delegateBox = UncheckedAnyObjectBox(rawValue: delegate as AnyObject)
        var finished = false
        let finish: @MainActor () -> Void = { [weak self] in
            guard !finished, let self else { return }
            finished = true
            self.finishCanClose(withDelegate: delegateBox.rawValue, shouldClose: shouldCloseSelector, contextInfo: contextBox.rawValue)
        }
        let flushTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for view in pdfViews { await view.flushPendingAnnotationEdit() }
            await self.documentManager.waitForPendingMutations()
            finish()
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            flushTask.cancel()
            finish()
        }
    }

    private func finishCanClose(withDelegate delegate: Any, shouldClose shouldCloseSelector: Selector?, contextInfo: UnsafeMutableRawPointer?) {
        super.canClose(withDelegate: delegate, shouldClose: shouldCloseSelector, contextInfo: contextInfo)
    }

    override func close() { documentManager.close(); super.close() }
}
