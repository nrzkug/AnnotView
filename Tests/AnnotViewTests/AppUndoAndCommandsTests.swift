import AppKit
import PDFKit
import SwiftUI
import Testing
@testable import AnnotView

@Suite(.serialized)
@MainActor
struct AppUndoAndCommandsTests {
    private var reviewSample: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("docs/samples/annotview-review-demo.pdf")
    }

    @Test
    func highlightAndCommentOpensEditorForNewHighlight() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).pdf")
        try FileManager.default.copyItem(at: reviewSample, to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let key = UUID().uuidString
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let manager = PDFDocumentManager(recentDocumentStore: UserDefaultsRecentDocumentStore(key: key))
        await manager.open(url: url)
        let document = try #require(manager.document)
        let ids = Set(manager.annotations.compactMap(\.sourceID))
        let chrome = ReaderChromeState()
        let host = NSHostingView(rootView: PDFKitPageView(document: document, documentManager: manager,
            chromeState: chrome, searchController: manager.searchController))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 850),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let view = try #require(chrome.pdfView)
        let selection = try #require(document.findString("Keep feedback", withOptions: []).first)
        view.setCurrentSelection(selection, animate: false)
        view.commentOnSelection(nil)
        for _ in 0..<100 {
            if view.isEditingAnnotation && view.annotationPopoverWindow?.firstResponder is NSTextView { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let selected = try #require(manager.selectedAnnotations().first)
        let id = try #require(selected.sourceID)
        #expect(!ids.contains(id))
        #expect(selected.kind == .highlight)
        #expect(view.isEditingAnnotation)
        let input = try #require(view.annotationPopoverWindow?.firstResponder as? NSTextView)
        input.string = "Check this passage"
        input.didChangeText()
        await view.flushPendingAnnotationEdit()
        let saved = try await SwiftPDFAnnotationParser().annotations(in: url)
        #expect(saved.first(where: { $0.sourceID == id })?.contents == "Check this passage")
    }

    @Test
    func selectionToolbarMotionCanBeInterruptedAndReduced() async throws {
        let document = try #require(PDFDocument(url: reviewSample))
        let view = AnnotationPDFView(frame: NSRect(x: 0, y: 0, width: 800, height: 850))
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        view.document = document
        view.layoutDocumentView()
        view.reduceMotionOverride = false
        view.setCurrentSelection(try #require(document.findString("Keep feedback", withOptions: []).first), animate: false)
        view.showSelectionToolbar()
        let bar = try #require(view.selectionToolbar)
        let spring = try #require(bar.layer?.animation(forKey: "toolbar.motion") as? CASpringAnimation)
        #expect(spring.preferredFrameRateRange.preferred == 120)
        #expect(bar.layer?.animation(forKey: "toolbar.fade")?.duration == ReaderMotion.fadeIn)
        try await Task.sleep(for: .milliseconds(50))
        view.hideSelectionToolbar()
        #expect(bar.hitTest(NSPoint(x: bar.frame.midX, y: bar.frame.midY)) == nil)
        view.showSelectionToolbar()
        let replacement = try #require(view.selectionToolbar)
        #expect(bar.superview == nil)
        try await Task.sleep(for: .milliseconds(200))
        #expect(replacement.superview === view)
        view.hideSelectionToolbar()
        #expect(replacement.layer?.animation(forKey: "toolbar.fade")?.duration == ReaderMotion.quick)
        for _ in 0..<50 where replacement.superview != nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(replacement.superview == nil)

        view.reduceMotionOverride = true
        view.showSelectionToolbar()
        let stationary = try #require(view.selectionToolbar)
        #expect(stationary.layer?.animation(forKey: "toolbar.motion") == nil)
        #expect(stationary.layer?.animation(forKey: "toolbar.fade") == nil)
        view.hideSelectionToolbar()
        #expect(stationary.superview == nil)
    }

    @Test
    func selectionToolbarUsesVisibleSpaceAndPreservesSelectionOnEscape() throws {
        let document = try #require(PDFDocument(url: reviewSample))
        let view = AnnotationPDFView(frame: NSRect(x: 0, y: 0, width: 800, height: 850))
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        view.document = document
        view.layoutDocumentView()
        let selection = try #require(document.findString("Keep feedback", withOptions: []).first)
        view.setCurrentSelection(selection, animate: false)
        #expect(view.selectionToolbar == nil)
        view.showSelectionToolbar()
        let bar = try #require(view.selectionToolbar)
        #expect(view.bounds.contains(bar.frame))
        #expect(view.handleAnnotationEscape(in: window))
        #expect(view.selectionToolbar == nil)
        #expect(view.currentSelection?.string == selection.string)

        view.observeDocumentScrolling()
        defer { view.stopObservingDocumentScrolling() }
        view.showSelectionToolbar()
        NotificationCenter.default.post(name: .PDFViewScaleChanged, object: view)
        #expect(view.selectionToolbar == nil)
        view.showSelectionToolbar()
        view.resetAnnotationInteraction()
        #expect(view.selectionToolbar == nil)
        view.showsSelectionToolbar = false
        view.showSelectionToolbar()
        #expect(view.selectionToolbar == nil)
        view.showsSelectionToolbar = true
        var received: [Annotation.Kind] = []
        view.onCreateMarkupRequest = { kind, _ in received.append(kind) }
        view.showSelectionToolbar()
        let content = try #require(view.selectionToolbar)
        let buttons = content.subviews.compactMap { $0 as? NSButton }
        #expect(buttons.count == 5)
        #expect(buttons.allSatisfy { $0.image != nil })
        let button = try #require(buttons.first { $0.toolTip == AnnotationTool.underline.shortcutLabel })
        button.performClick(nil)
        #expect(received == [.underline])
        #expect(view.currentSelection == nil)
        #expect(view.selectionToolbar == nil)

        let viewport = CGRect(x: 0, y: 40, width: 400, height: 400)
        for flipped in [true, false] {
            for rect in [CGRect(x: 0, y: 45, width: 40, height: 12), CGRect(x: 370, y: 420, width: 30, height: 14)] {
                #expect(bar.position(near: rect, in: viewport, flipped: flipped))
                #expect(viewport.contains(bar.frame))
                #expect(!rect.intersects(bar.frame))
            }
            #expect(!bar.position(near: viewport, in: viewport, flipped: flipped))
        }
    }

    @Test
    func readerShortcutsRespectTextFocusAndSelection() async throws {
        let key = UUID().uuidString
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let manager = PDFDocumentManager(recentDocumentStore: UserDefaultsRecentDocumentStore(key: key))
        await manager.open(url: reviewSample)
        let document = try #require(manager.document)
        let chrome = ReaderChromeState()
        let view = AnnotationPDFView(frame: NSRect(x: 0, y: 0, width: 800, height: 850))
        view.document = document
        chrome.pdfView = view
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        defer { view.resetAnnotationInteraction(); window.close() }
        func press(_ key: String, code: UInt16 = 4, flags: NSEvent.ModifierFlags = [], repeating: Bool = false) throws -> Bool {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: key,
                charactersIgnoringModifiers: key, isARepeat: repeating, keyCode: code))
            return chrome.handleReaderKey(event, in: window, manager: manager)
        }
        window.makeFirstResponder(view)
        #expect(AnnotationTool.allCases == [.selection, .note, .highlight, .underline, .strikeout, .insertText])
        #expect(Set(AnnotationTool.allCases.map(\.shortcut)).count == AnnotationTool.allCases.count)
        for tool in AnnotationTool.allCases {
            #expect(try press(tool.shortcut))
            #expect(chrome.annotationTool == tool)
        }
        for expected in [AnnotationTool.highlight, .underline, .strikeout, .highlight] {
            #expect(try press("U", flags: .shift))
            #expect(chrome.annotationTool == expected)
        }
        #expect(try press("s"))
        #expect(try !press("h", flags: .command))
        #expect(try !press("h", repeating: true))
        #expect(try !press("q"))
        #expect(try !press("\r", code: 36))
        #expect(chrome.annotationTool == .note)

        let selection = try #require(document.findString("Keep feedback", withOptions: []).first)
        var kinds: [Annotation.Kind] = []
        view.onCreateMarkupRequest = { kind, _ in kinds.append(kind) }
        for key in ["h", "u", "x"] {
            view.setCurrentSelection(selection, animate: false)
            #expect(try press(key))
            #expect(view.currentSelection == nil)
            #expect(chrome.annotationTool == .note)
        }
        #expect(kinds == [.highlight, .underline, .strikeout])
        var commented: PDFMarkupSelection?
        view.onCommentSelection = { commented = $0 }
        view.setCurrentSelection(selection, animate: false)
        view.commentOnSelection(nil)
        #expect(commented?.selectedText.contains("Keep feedback") == true)
        #expect(view.currentSelection == nil)

        let target = try #require(manager.annotations.first)
        manager.selectAnnotation(target.id)
        let input = NSTextView(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        view.addSubview(input)
        window.makeFirstResponder(input)
        #expect(try !press("s"))
        #expect(try !press("U", flags: .shift))
        #expect(try !press("h"))
        #expect(try !press("\r", code: 36))
        input.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                            replacementRange: NSRange(location: NSNotFound, length: 0))
        chrome.searchIsPresented = true
        #expect(try !press("\u{1b}", code: 53))
        #expect(chrome.searchIsPresented)
        input.unmarkText()
        #expect(try press("\u{1b}", code: 53))
        #expect(!chrome.searchIsPresented)
        #expect(chrome.annotationTool == .note)
        window.makeFirstResponder(view)
        let previous = manager.annotationNavigationID
        #expect(try press("\r", code: 36))
        #expect(view.isEditingAnnotation || manager.annotationNavigationID != previous)
    }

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

    @Test
    func annotPDFDocumentStaysCleanAfterTextEditsAndDiskWritesAndClosesImmediately() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("clean-close-test-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }

        var mediaBox = CGRect(x: 0, y: 0, width: 200, height: 200)
        let data = NSMutableData()
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)!
        context.beginPDFPage(nil)
        context.endPDFPage()
        context.closePDF()
        try (data as Data).write(to: url)

        let doc = AnnotPDFDocument()
        doc.fileURL = url
        doc.fileModificationDate = Date(timeIntervalSinceNow: -60)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let wc = NSWindowController(window: window)
        doc.addWindowController(wc)
        window.orderFront(nil)
        defer {
            doc.close()
            window.close()
        }

        // Edit inside a popover attached to the document window (same topology as annotation comments).
        let popover = NSPopover()
        popover.animates = false
        let model = AnnotationPreviewModel(configuration: AnnotationPreviewConfiguration(
            annotation: Annotation(kind: .note, pageIndex: 0, bounds: CGRect(x: 10, y: 10, width: 20, height: 20), contents: "Initial"),
            startEditing: true,
            onSave: { _ in true },
            onUpdateStatus: { _ in true },
            onHeightChange: { _ in },
            onPin: {},
            onStatusMenuTracking: { _ in },
            onDismiss: {}
        ))
        popover.contentViewController = NSHostingController(rootView: AnnotationPreviewSwapView(model: model))
        popover.show(relativeTo: NSRect(x: 40, y: 40, width: 20, height: 20), of: window.contentView!, preferredEdge: .maxX)
        defer { popover.close() }

        try await Task.sleep(for: .milliseconds(80))
        let textView = (popover.contentViewController?.view).flatMap(firstTextView(in:))
        #expect(textView != nil)
        if let textView {
            textView.window?.makeFirstResponder(textView)
            textView.insertText(" edited", replacementRange: NSRange(location: (textView.string as NSString).length, length: 0))
            textView.breakUndoCoalescing()
            #expect(textView.undoManager != nil)
            #expect(textView.undoManager?.canUndo == true)
            textView.undoManager?.undo()
            #expect(textView.undoManager?.canRedo == true)
        }

        // Simulate direct disk write updating the file's mtime after open.
        try (data as Data).write(to: url, options: .atomic)
        doc.updateChangeCount(.changeDone)

        #expect(!doc.hasUndoManager)
        #expect(!doc.isDocumentEdited)
        #expect(!doc.hasUnautosavedChanges)
        #expect(!window.isDocumentEdited)

        final class CloseReceiver: NSObject {
            var shouldClose: Bool?
            @objc func document(_ doc: NSDocument, shouldClose: Bool, contextInfo: UnsafeMutableRawPointer?) {
                self.shouldClose = shouldClose
            }
        }
        let receiver = CloseReceiver()
        doc.canClose(
            withDelegate: receiver,
            shouldClose: #selector(CloseReceiver.document(_:shouldClose:contextInfo:)),
            contextInfo: nil
        )
        #expect(receiver.shouldClose == true)
    }

    @Test
    func appDelegateSuppressesUntitledOpenPanelAfterOpeningDocument() {
        let delegate = AnnotViewAppDelegate()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-suppress-test-\(UUID().uuidString).pdf")
        delegate.application(NSApp, open: [url])

        #expect(delegate.openedInitialDocument)
        #expect(!delegate.applicationShouldOpenUntitledFile(NSApp))
        #expect(!delegate.applicationOpenUntitledFile(NSApp))
    }

    @Test
    func cancelingNewlyCreatedNoteOrCaretDeletesItWhileHighlightCommentKeepsHighlight() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).pdf")
        try FileManager.default.copyItem(at: reviewSample, to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let key = UUID().uuidString
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let manager = PDFDocumentManager(recentDocumentStore: UserDefaultsRecentDocumentStore(key: key))
        await manager.open(url: url)
        let document = try #require(manager.document)
        let initialCount = manager.annotations.count

        let chrome = ReaderChromeState()
        let host = NSHostingView(rootView: PDFKitPageView(document: document, documentManager: manager,
            chromeState: chrome, searchController: manager.searchController))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 850),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let view = try #require(chrome.pdfView)

        // 1. New sticky note cancelled with x/Esc is automatically deleted.
        view.onCreateNoteRequest?(PDFPagePoint(pageIndex: 0, point: CGPoint(x: 180, y: 600)))
        for _ in 0..<100 {
            if view.isEditingAnnotation && view.annotationPopoverWindow?.firstResponder is NSTextView { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(manager.annotations.count == initialCount + 1)
        let noteEditor = try #require(view.annotationPopoverWindow)
        #expect(chrome.handleEscape(in: window, eventWindow: noteEditor))
        for _ in 0..<100 {
            if manager.annotations.count == initialCount && view.annotationPopoverWindow == nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(manager.annotations.count == initialCount)
        #expect(!manager.canUndoAnnotationChange)

        // 2. New caret cancelled with x/Esc is automatically deleted.
        view.onCreateInsertTextRequest?(PDFPagePoint(pageIndex: 0, point: CGPoint(x: 200, y: 580)))
        for _ in 0..<100 {
            if view.isEditingAnnotation && view.annotationPopoverWindow?.firstResponder is NSTextView { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(manager.annotations.count == initialCount + 1)
        let caretEditor = try #require(view.annotationPopoverWindow)
        #expect(chrome.handleEscape(in: window, eventWindow: caretEditor))
        for _ in 0..<100 {
            if manager.annotations.count == initialCount && view.annotationPopoverWindow == nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(manager.annotations.count == initialCount)
        #expect(!manager.canUndoAnnotationChange)

        // 3. New highlight-and-comment cancelled with x/Esc dismisses editor while keeping the highlight.
        let selection = try #require(document.findString("Keep feedback", withOptions: []).first)
        view.setCurrentSelection(selection, animate: false)
        view.commentOnSelection(nil)
        for _ in 0..<100 {
            if view.isEditingAnnotation && view.annotationPopoverWindow?.firstResponder is NSTextView { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(manager.annotations.count == initialCount + 1)
        let highlightEditor = try #require(view.annotationPopoverWindow)
        #expect(chrome.handleEscape(in: window, eventWindow: highlightEditor))
        try await Task.sleep(for: .milliseconds(120))
        #expect(view.annotationPopoverWindow == nil)
        #expect(manager.annotations.count == initialCount + 1)
        #expect(manager.canUndoAnnotationChange)

        // Single Command+Z removes that highlight.
        await manager.undoAnnotationChange()
        #expect(manager.annotations.count == initialCount)
    }

    private func firstTextView(in view: NSView) -> NSTextView? {
        if let tv = view as? NSTextView { return tv }
        for subview in view.subviews {
            if let match = firstTextView(in: subview) { return match }
        }
        return nil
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
