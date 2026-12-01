import AppKit
import PDFKit
import SwiftUI
import Testing
@testable import AnnotView

@Suite(.serialized)
@MainActor
struct AppUndoAndCommandsTests {
    @Test
    func firstResponderUndoStateTracksEditableTextViewUndoAndRedo() async throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
        textView.isEditable = true
        textView.allowsUndo = true
        window.contentView?.addSubview(textView)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        let state = FirstResponderUndoState()
        window.makeFirstResponder(nil)
        #expect(state.activeEditableTextView(in: window) == nil)

        window.makeFirstResponder(textView)
        #expect(state.activeEditableTextView(in: window) === textView)

        textView.insertText("Hello", replacementRange: NSRange(location: 0, length: 0))
        textView.breakUndoCoalescing()
        try await Task.sleep(for: .milliseconds(30))
        state.refresh()

        if NSApp.keyWindow === window {
            #expect(state.isEditingText)
            #expect(state.canUndoText)
            textView.undoManager?.undo()
            state.refresh()
            #expect(state.canRedoText)
        }
    }

    @Test
    func activePDFViewFindsNestedAnnotationPDFViewEvenWhenAnotherControlHasFocus() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 500))
        let pdfView = AnnotationPDFView(frame: NSRect(x: 0, y: 0, width: 400, height: 500))
        let textField = NSTextField(frame: NSRect(x: 420, y: 20, width: 160, height: 24))
        container.addSubview(pdfView)
        container.addSubview(textField)
        window.contentView = container
        window.makeFirstResponder(textField)
        defer { window.close() }

        #expect(ReaderCommands.activePDFView(in: window) === pdfView)
    }

    @Test
    func thumbnailSelectionTapTrackerSuppressesFreshSelectionMouseUp() {
        let tracker = ThumbnailSelectionTapTracker()
        #expect(tracker.consumeSuppressedTap(for: 2) == false)

        tracker.recordSelectionChange(pageIndex: 2)
        // First tap after mouseDown selection change is suppressed.
        #expect(tracker.consumeSuppressedTap(for: 2) == true)
        // Subsequent tap on the already-selected page is not suppressed.
        #expect(tracker.consumeSuppressedTap(for: 2) == false)
    }

    @Test
    func selectingAndNavigatingToAnnotationSyncsSelectedPageIndex() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sync-page-test-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }

        var mediaBox = CGRect(x: 0, y: 0, width: 200, height: 200)
        let data = NSMutableData()
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)!
        for _ in 0..<5 {
            context.beginPDFPage(nil)
            context.endPDFPage()
        }
        context.closePDF()
        try (data as Data).write(to: url)

        let annotOnPage4 = Annotation(
            kind: .note,
            pageIndex: 4,
            bounds: CGRect(x: 20, y: 20, width: 20, height: 20),
            contents: "Page 5 note"
        )
        let annotOnPage1 = Annotation(
            kind: .note,
            pageIndex: 1,
            bounds: CGRect(x: 20, y: 20, width: 20, height: 20),
            contents: "Page 2 note"
        )

        struct StubParser: AnnotationParsing {
            let items: [Annotation]
            func annotations(in url: URL) async throws -> [Annotation] { items }
        }

        let manager = PDFDocumentManager(annotationParser: StubParser(items: [annotOnPage4, annotOnPage1]))
        await manager.open(url: url)
        #expect(manager.selectedPageIndex == 0)

        manager.goTo(annotation: annotOnPage4)
        #expect(manager.selectedPageIndex == 4)

        manager.selectAnnotations([annotOnPage1.id])
        #expect(manager.selectedPageIndex == 1)

        manager.edit(annotation: annotOnPage4)
        #expect(manager.selectedPageIndex == 4)
    }

    @Test
    func presentSearchIncrementsFocusRequestIDOnRepeatedCalls() {
        let suiteName = "AppUndoAndCommandsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let chrome = ReaderChromeState(defaults: defaults)
        #expect(!chrome.searchIsPresented)
        let initialID = chrome.searchFocusRequestID

        chrome.presentSearch()
        #expect(chrome.searchIsPresented)
        #expect(chrome.searchFocusRequestID == initialID + 1)

        chrome.presentSearch()
        #expect(chrome.searchIsPresented)
        #expect(chrome.searchFocusRequestID == initialID + 2)
    }

    @Test
    func annotationToolControlViewReactivelyEnablesWhenDocumentOpens() async throws {
        let suiteName = "AppUndoAndCommandsTests.tools.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let chrome = ReaderChromeState(defaults: defaults)
        let manager = PDFDocumentManager()
        let controlView = AnnotationToolControlView(chromeState: chrome, documentManager: manager)

        let host = NSHostingView(rootView: controlView)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 60),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        try await Task.sleep(for: .milliseconds(50))
        #expect(!controlView.isEnabled)
        if let control = firstControl(in: host) {
            #expect(!control.isEnabled)
        }

        // Write a tiny valid PDF to /tmp and open it via documentManager
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tool-control-test-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        var mediaBox = CGRect(x: 0, y: 0, width: 200, height: 200)
        let data = NSMutableData()
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)!
        context.beginPDFPage(nil)
        context.endPDFPage()
        context.closePDF()
        try (data as Data).write(to: url)

        await manager.open(url: url)
        try await Task.sleep(for: .milliseconds(80))

        #expect(controlView.isEnabled)
        if let control = firstControl(in: host) {
            #expect(control.isEnabled)
        }

        manager.close()
        try await Task.sleep(for: .milliseconds(80))
        #expect(!controlView.isEnabled)
        if let control = firstControl(in: host) {
            #expect(!control.isEnabled)
        }
    }

    private func firstControl(in view: NSView) -> NSControl? {
        if let control = view as? NSControl {
            return control
        }
        for subview in view.subviews {
            if let match = firstControl(in: subview) {
                return match
            }
        }
        return nil
    }
}
