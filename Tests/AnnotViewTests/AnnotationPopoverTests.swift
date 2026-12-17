import AppKit
import PDFKit
import SwiftUI
import Testing
@testable import AnnotView

@MainActor
struct AnnotationPopoverTests {
    @Test
    func longCommentsOpenDirectlyAtFullHeightWithoutCollapse() async throws {
        let shortText = "Single-line review note."
        let longText = (1...12)
            .map { "Line \($0): This is a detailed review comment shown in full without folding." }
            .joined(separator: "\n")

        let shortHeight = try await mountedPopoverHeight(for: shortText)
        let longHeight = try await mountedPopoverHeight(for: longText)

        #expect(longHeight > shortHeight + 250)
    }

    @Test
    func cancelingEditWithEmptyCommentDismissesPopover() async throws {
        let dismissed = try await runEditorAction(initialContents: "") { textView in
            textView.cancelOperation(nil)
        }
        #expect(dismissed)
    }

    @Test
    func cancelingEditWithExistingCommentKeepsPopoverOpen() async throws {
        let dismissed = try await runEditorAction(initialContents: "Existing comment") { textView in
            textView.cancelOperation(nil)
        }
        #expect(!dismissed)
    }

    @Test
    func savingNonEmptyCommentDismissesPopover() async throws {
        var savedText: String?
        let dismissed = try await runEditorAction(initialContents: "Existing comment", onSave: { text in
            savedText = text
            return true
        }) { textView in
            textView.string = "Updated comment"
            textView.didChangeText()
            if let event = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: textView.window?.windowNumber ?? 0,
                context: nil,
                characters: "\r",
                charactersIgnoringModifiers: "\r",
                isARepeat: false,
                keyCode: 36
            ) {
                textView.keyDown(with: event)
            }
        }
        #expect(savedText == "Updated comment")
        #expect(dismissed)
    }

    @Test
    func savingEmptyCommentDismissesPopover() async throws {
        let dismissed = try await runEditorAction(initialContents: "Existing comment") { textView in
            textView.string = ""
            textView.didChangeText()
            if let event = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: textView.window?.windowNumber ?? 0,
                context: nil,
                characters: "\r",
                charactersIgnoringModifiers: "\r",
                isARepeat: false,
                keyCode: 36
            ) {
                textView.keyDown(with: event)
            }
        }
        #expect(dismissed)
    }

    @Test
    func dismissingPopoverWithModifiedDraftAutoSaves() async throws {
        var savedValues: [String] = []
        let coordinator = AnnotationPopoverCoordinator(hostView: AnnotationPDFView(frame: .zero))
        let result = try await runCoordinatorPopover(
            initialContents: "",
            coordinator: coordinator,
            onSave: { value in
                savedValues.append(value)
                return true
            },
            action: { textView, popover, _ in
                textView.string = "  Auto saved note  "
                textView.didChangeText()
                popover.close()
            }
        )
        #expect(result == nil)
        #expect(savedValues == ["Auto saved note"])
    }

    @Test
    func cancelingModifiedDraftDoesNotAutoSave() async throws {
        var savedValues: [String] = []
        let coordinator = AnnotationPopoverCoordinator(hostView: AnnotationPDFView(frame: .zero))
        let pendingAfterCancel = try await runCoordinatorPopover(
            initialContents: "Initial",
            coordinator: coordinator,
            onSave: { value in
                savedValues.append(value)
                return true
            },
            action: { textView, popover, model in
                textView.string = "Unsaved edit"
                textView.didChangeText()
                textView.cancelOperation(nil)
                #expect(model.pendingEdit == nil)
                popover.close()
            }
        )
        #expect(pendingAfterCancel == nil)
        #expect(savedValues.isEmpty)
    }

    @Test
    func dismissingUnmodifiedEditorDoesNotAutoSave() async throws {
        var savedValues: [String] = []
        let coordinator = AnnotationPopoverCoordinator(hostView: AnnotationPDFView(frame: .zero))
        let pending = try await runCoordinatorPopover(
            initialContents: "",
            coordinator: coordinator,
            onSave: { value in
                savedValues.append(value)
                return true
            },
            action: { _, popover, model in
                #expect(model.pendingEdit == nil)
                popover.close()
            }
        )
        #expect(pending == nil)
        #expect(savedValues.isEmpty)
    }

    @Test
    func emojiCommentPlacesCursorAtUTF16EndAndEnablesVerticalScroller() async throws {
        let emojiComment = "Check figure 👍🎉"
        var selectedLocation: Int?
        var hasVerticalScroller: Bool?

        _ = try await runEditorAction(initialContents: emojiComment) { textView in
            selectedLocation = textView.selectedRange().location
            hasVerticalScroller = textView.enclosingScrollView?.hasVerticalScroller
        }

        #expect(selectedLocation == (emojiComment as NSString).length)
        #expect(selectedLocation != emojiComment.count)
        #expect(hasVerticalScroller == true)
    }

    @Test
    func reconcileUpdatesOpenPopoverAndExplicitEditReentersAfterSave() async throws {
        let pdfView = AnnotationPDFView(frame: NSRect(x: 0, y: 0, width: 600, height: 800))
        let document = makeSinglePagePDF()
        let page = try #require(document.page(at: 0))
        pdfView.document = document

        let annotationID = UUID()
        let initial = Annotation(
            id: annotationID,
            sourceID: "10 0 R",
            kind: .highlight,
            pageIndex: 0,
            bounds: CGRect(x: 100, y: 500, width: 140, height: 20),
            contents: "Initial comment",
            author: "Reviewer",
            status: .none
        )
        pdfView.overlayAnnotations = [0: [initial]]
        pdfView.onUpdateAnnotation = { _, _ in true }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 800),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = pdfView
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        let coordinator = AnnotationPopoverCoordinator(hostView: pdfView)
        defer { coordinator.reset() }

        // Open in explicit edit mode
        coordinator.handle(initial, on: page, request: .explicitEdit)
        #expect(coordinator.policyContext == .editor)
        try await Task.sleep(for: .milliseconds(120))

        let editor = try #require(coordinator.activeWindow)
        let content = try #require(editor.contentView)
        let input = try #require(firstTextView(in: content))
        input.string = "In progress"
        input.didChangeText()
        coordinator.handle(initial, on: page, request: .documentClick)
        #expect(coordinator.activeWindow === editor)
        #expect(coordinator.policyContext == .editor)
        #expect(coordinator.hasPendingEdit)
        #expect(input.string == "In progress")

        // Simulate external status & comment update (e.g. sidebar status change / undo)
        var updated = initial
        updated.status = .accepted
        updated.contents = "Updated via undo"
        pdfView.overlayAnnotations = [0: [updated]]
        coordinator.reconcile(availableAnnotationIDs: [annotationID])
        #expect(coordinator.presentedAnnotationID == annotationID)

        // Cancel editing -> should transition coordinator out of .editor to .pinnedPreview
        #expect(coordinator.handleEscape())
        for _ in 0..<50 {
            if coordinator.policyContext == .pinnedPreview { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(coordinator.policyContext == .pinnedPreview)
        #expect(!coordinator.hasPendingEdit)

        coordinator.handle(updated, on: page, request: .explicitEdit)
        #expect(coordinator.policyContext == .editor)
    }

    @Test
    func visibleContentRectAndAnchorVisibilityRespectTopContentInset() {
        let bounds = CGRect(x: 0, y: 0, width: 600, height: 800)
        let inset: CGFloat = 52

        // Non-flipped AppKit coordinates (y=0 at bottom, y=800 at top)
        let nonFlippedVisible = AnnotationPopoverCoordinator.visibleContentRect(
            bounds: bounds,
            topContentInset: inset,
            isFlipped: false
        )
        #expect(nonFlippedVisible == CGRect(x: 0, y: 0, width: 600, height: 748))
        #expect(!AnnotationPopoverCoordinator.isAnchorVisible(
            CGRect(x: 100, y: 760, width: 120, height: 20),
            inBounds: bounds,
            topContentInset: inset,
            isFlipped: false
        ))
        #expect(AnnotationPopoverCoordinator.isAnchorVisible(
            CGRect(x: 100, y: 600, width: 120, height: 20),
            inBounds: bounds,
            topContentInset: inset,
            isFlipped: false
        ))
        #expect(!AnnotationPopoverCoordinator.isAnchorVisible(
            CGRect(x: 100, y: -30, width: 120, height: 20),
            inBounds: bounds,
            topContentInset: inset,
            isFlipped: false
        ))
        #expect(!AnnotationPopoverCoordinator.isAnchorVisible(
            .null,
            inBounds: bounds,
            topContentInset: inset,
            isFlipped: false
        ))

        // Flipped coordinates (y=0 at top, y=800 at bottom)
        let flippedVisible = AnnotationPopoverCoordinator.visibleContentRect(
            bounds: bounds,
            topContentInset: inset,
            isFlipped: true
        )
        #expect(flippedVisible == CGRect(x: 0, y: 52, width: 600, height: 748))
        #expect(!AnnotationPopoverCoordinator.isAnchorVisible(
            CGRect(x: 100, y: 10, width: 120, height: 20),
            inBounds: bounds,
            topContentInset: inset,
            isFlipped: true
        ))
        #expect(AnnotationPopoverCoordinator.isAnchorVisible(
            CGRect(x: 100, y: 60, width: 120, height: 20),
            inBounds: bounds,
            topContentInset: inset,
            isFlipped: true
        ))
    }

    @Test
    func pdfViewScaleChangeKeepsOpenPopoverAttached() async throws {
        let pdfView = AnnotationPDFView(frame: NSRect(x: 0, y: 0, width: 600, height: 800))
        let document = makeSinglePagePDF()
        let page = try #require(document.page(at: 0))
        pdfView.document = document
        pdfView.scaleFactor = 1.0

        let annotation = Annotation(
            kind: .highlight,
            pageIndex: 0,
            bounds: CGRect(x: 100, y: 400, width: 140, height: 20),
            contents: "Zoom tracking comment",
            author: "Reviewer"
        )
        pdfView.overlayAnnotations = [0: [annotation]]

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 800),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = pdfView
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        let coordinator = AnnotationPopoverCoordinator(hostView: pdfView)
        defer { coordinator.reset() }

        coordinator.handle(annotation, on: page, request: .documentClick)
        try await Task.sleep(for: .milliseconds(120))
        #expect(coordinator.presentedAnnotationID == annotation.id)

        pdfView.scaleFactor = 1.5
        NotificationCenter.default.post(name: .PDFViewScaleChanged, object: pdfView)
        try await Task.sleep(for: .milliseconds(80))

        #expect(coordinator.presentedAnnotationID == annotation.id)
        #expect(coordinator.policyContext == .pinnedPreview)
    }

    @Test
    func dismissingEditorPopoverFadesAndAllowsSubsequentPresentation() async throws {
        let pdfView = AnnotationPDFView(frame: NSRect(x: 0, y: 0, width: 600, height: 800))
        let document = makeSinglePagePDF()
        let page = try #require(document.page(at: 0))
        pdfView.document = document

        let first = Annotation(
            kind: .highlight,
            pageIndex: 0,
            bounds: CGRect(x: 100, y: 500, width: 140, height: 20),
            contents: "First editor note",
            author: "Reviewer"
        )
        let second = Annotation(
            kind: .highlight,
            pageIndex: 0,
            bounds: CGRect(x: 100, y: 360, width: 140, height: 20),
            contents: "Second preview note",
            author: "Reviewer"
        )
        pdfView.overlayAnnotations = [0: [first, second]]

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 800),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = pdfView
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        let coordinator = AnnotationPopoverCoordinator(hostView: pdfView)
        defer { coordinator.reset() }

        coordinator.handle(first, on: page, request: .explicitEdit)
        try await Task.sleep(for: .milliseconds(120))
        #expect(coordinator.policyContext == .editor)
        #expect(coordinator.presentedAnnotationID == first.id)

        // Dismiss editor (fades out over ReaderMotion.quick) then immediately queue next popover.
        coordinator.dismiss()
        #expect(coordinator.policyContext == .none)
        #expect(coordinator.presentedAnnotationID == nil)

        coordinator.handle(second, on: page, request: .documentClick)
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if coordinator.presentedAnnotationID == second.id,
               coordinator.policyContext == .pinnedPreview {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(coordinator.presentedAnnotationID == second.id)
        #expect(coordinator.policyContext == .pinnedPreview)
    }

    @Test
    func preferredEdgeFlipsToMinXNearRightMarginAndDefaultsToMaxX() {
        let hostBounds = CGRect(x: 0, y: 0, width: 900, height: 800)

        // Left-side anchor has plenty of space to the right -> .maxX
        let leftAnchor = CGRect(x: 80, y: 400, width: 24, height: 24)
        #expect(AnnotationPopoverCoordinator.preferredEdge(for: leftAnchor, in: hostBounds) == .maxX)

        // Right-margin sticky note would overflow hostBounds.maxX into the right sidebar -> .minX
        let rightMarginAnchor = CGRect(x: 780, y: 400, width: 24, height: 24)
        #expect(AnnotationPopoverCoordinator.preferredEdge(for: rightMarginAnchor, in: hostBounds) == .minX)

        // Very narrow viewport where neither side has enough room -> stays .maxX
        let narrowBounds = CGRect(x: 0, y: 0, width: 240, height: 800)
        let narrowRightAnchor = CGRect(x: 200, y: 400, width: 24, height: 24)
        #expect(AnnotationPopoverCoordinator.preferredEdge(for: narrowRightAnchor, in: narrowBounds) == .maxX)
    }

    @Test
    func dismissPreviewIfDifferentClosesImmediatelyForRapidSwitching() async throws {
        let pdfView = AnnotationPDFView(frame: NSRect(x: 0, y: 0, width: 600, height: 800))
        let document = makeSinglePagePDF()
        let page = try #require(document.page(at: 0))
        pdfView.document = document

        let first = Annotation(
            kind: .note,
            pageIndex: 0,
            bounds: CGRect(x: 100, y: 500, width: 24, height: 24),
            contents: "First rapid note",
            author: "Reviewer"
        )
        let second = Annotation(
            kind: .note,
            pageIndex: 0,
            bounds: CGRect(x: 100, y: 300, width: 24, height: 24),
            contents: "Second rapid note",
            author: "Reviewer"
        )
        pdfView.overlayAnnotations = [0: [first, second]]

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 800),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = pdfView
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        let coordinator = AnnotationPopoverCoordinator(hostView: pdfView)
        defer { coordinator.reset() }

        coordinator.handle(first, on: page, request: .sidebarNavigation)
        #expect(coordinator.presentedAnnotationID == first.id)

        // Rapid switch: dismissPreviewIfDifferent closes synchronously so presenting
        // the next annotation immediately succeeds without waiting on a fade timer.
        coordinator.dismissPreviewIfDifferent(from: second.id)
        #expect(coordinator.presentedAnnotationID == nil)

        coordinator.handle(second, on: page, request: .sidebarNavigation)
        #expect(coordinator.presentedAnnotationID == second.id)
        #expect(coordinator.policyContext == .pinnedPreview)
    }

    @Test
    func repositionDismissesPreviewWhenAnchorScrollsOffScreen() async throws {
        let data = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)!
        for _ in 0..<4 {
            context.beginPDFPage(nil)
            context.endPDFPage()
        }
        context.closePDF()
        let document = try #require(PDFDocument(data: data as Data))

        let pdfView = AnnotationPDFView(frame: NSRect(x: 0, y: 0, width: 600, height: 500))
        pdfView.autoScales = false
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.document = document
        pdfView.scaleFactor = 1.0
        pdfView.layoutDocumentView()
        pdfView.layoutSubtreeIfNeeded()

        let page0 = try #require(document.page(at: 0))
        let page3 = try #require(document.page(at: 3))
        let annotation = Annotation(
            kind: .note,
            pageIndex: 0,
            bounds: CGRect(x: 100, y: 500, width: 24, height: 24),
            contents: "Off-screen test",
            author: "Reviewer"
        )
        pdfView.overlayAnnotations = [0: [annotation]]

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = pdfView
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        let coordinator = AnnotationPopoverCoordinator(hostView: pdfView)
        defer { coordinator.reset() }

        pdfView.go(to: page0)
        coordinator.handle(annotation, on: page0, request: .documentClick)
        #expect(coordinator.presentedAnnotationID == annotation.id)

        // Jump to page 3 so page 0's annotation is off-screen, then reposition.
        pdfView.go(to: page3)
        coordinator.reposition()
        #expect(coordinator.presentedAnnotationID == nil)
        #expect(coordinator.policyContext == .none)
    }

    @Test func noteDragDefersPreviewAndEscapeRestoresOriginalBounds() throws {
        let view = AnnotationPDFView(frame: NSRect(x: 0, y: 0, width: 600, height: 800))
        let document = makeSinglePagePDF()
        view.document = document
        let page = try #require(document.page(at: 0))
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        defer { view.resetAnnotationInteraction(); window.close() }
        view.layoutDocumentView()
        let note = Annotation(kind: .note, pageIndex: 0, bounds: CGRect(x: 200, y: 400, width: 20, height: 20), contents: "Review")
        view.overlayAnnotations = [0: [note]]
        var moves: [CGRect] = []
        view.onMoveAnnotationRequest = { _, bounds in moves.append(bounds) }
        let point = view.convert(view.convert(CGPoint(x: 210, y: 410), from: page), to: nil)
        func event(_ type: NSEvent.EventType, dx: CGFloat = 0, clicks: Int = 1) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: point.x + dx, y: point.y),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: clicks, pressure: 1))
        }
        view.mouseDown(with: try event(.leftMouseDown))
        #expect(view.annotationPopoverWindow == nil)
        view.mouseDragged(with: try event(.leftMouseDragged, dx: 40))
        #expect(view.overlayAnnotations[0]?.first?.bounds != note.bounds)
        #expect(view.handleAnnotationEscape(in: window))
        view.mouseDragged(with: try event(.leftMouseDragged, dx: 80))
        view.mouseUp(with: try event(.leftMouseUp, dx: 80))
        #expect(view.overlayAnnotations[0]?.first?.bounds == note.bounds)
        #expect(moves.isEmpty)
        #expect(view.annotationPopoverWindow == nil)

        view.mouseDown(with: try event(.leftMouseDown))
        view.mouseUp(with: try event(.leftMouseUp))
        #expect(view.annotationPopoverWindow != nil)
        #expect(!view.isEditingAnnotation)
        view.mouseDown(with: try event(.leftMouseDown, clicks: 2))
        view.mouseUp(with: try event(.leftMouseUp, clicks: 2))
        #expect(view.isEditingAnnotation)
        #expect(moves.isEmpty)
    }

    @Test(arguments: [Annotation.Kind.note, .caret])
    func creationAndEscapeRespectPopoverBeforeTool(kind: Annotation.Kind) async throws {
        let view = AnnotationPDFView(frame: NSRect(x: 0, y: 0, width: 600, height: 800))
        let document = makeSinglePagePDF()
        view.document = document
        let page = try #require(document.page(at: 0))
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        defer { view.resetAnnotationInteraction(); window.close() }
        let chrome = ReaderChromeState()
        chrome.pdfView = view
        let tool: AnnotationTool = kind == .note ? .note : .insertText
        chrome.annotationTool = tool
        view.annotationTool = tool
        var selected: UUID?
        var discarded: [UUID] = []
        view.onSelectAnnotationRequest = { selected = $0 }
        view.onDiscardCreatedAnnotation = { annotation in
            discarded.append(annotation.id)
            return true
        }
        let created = Annotation(kind: kind, pageIndex: 0, bounds: CGRect(x: 100, y: 400, width: 20, height: 20), contents: "")
        view.createAndEdit { created }
        for _ in 0..<50 {
            if view.annotationPopoverWindow?.firstResponder is NSTextView { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(selected == created.id)
        let editor = try #require(view.annotationPopoverWindow)
        let input = try #require(editor.firstResponder as? NSTextView)
        input.string = "discard"
        input.didChangeText()
        #expect(chrome.handleEscape(in: window, eventWindow: editor))
        for _ in 0..<50 {
            if view.annotationPopoverWindow == nil && discarded == [created.id] { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(view.annotationPopoverWindow == nil)
        #expect(!view.hasPendingAnnotationEdit)
        #expect(discarded == [created.id])
        #expect(chrome.annotationTool == tool)

        var existing = created
        existing.contents = "Existing"
        view.handleAnnotationPresentation(existing, on: page, request: .documentClick)
        for _ in 0..<50 {
            if view.annotationPopoverWindow != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(view.annotationPopoverWindow != nil)
        #expect(chrome.handleEscape(in: window, eventWindow: window))
        #expect(view.annotationPopoverWindow == nil)
        #expect(chrome.annotationTool == tool)
        #expect(chrome.handleEscape(in: window, eventWindow: window))
        #expect(chrome.annotationTool == .selection)
        #expect(!chrome.handleEscape(in: window, eventWindow: window))
    }

    private func makeSinglePagePDF() -> PDFDocument {
        let data = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)!
        context.beginPDFPage(nil)
        context.endPDFPage()
        context.closePDF()
        return PDFDocument(data: data as Data)!
    }

    private func runCoordinatorPopover(
        initialContents: String,
        coordinator: AnnotationPopoverCoordinator,
        onSave: @escaping @MainActor (String) async -> Bool,
        action: @MainActor (NSTextView, NSPopover, AnnotationPreviewModel) -> Void
    ) async throws -> String? {
        let annotation = Annotation(
            kind: .highlight,
            pageIndex: 0,
            bounds: CGRect(x: 100, y: 100, width: 120, height: 16),
            contents: initialContents,
            author: "Reviewer"
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 700),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let anchorView = NSView(frame: NSRect(x: 50, y: 350, width: 20, height: 20))
        window.contentView?.addSubview(anchorView)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        let popover = NSPopover()
        popover.behavior = .semitransient
        popover.animates = false
        popover.delegate = coordinator
        popover.contentSize = NSSize(
            width: AnnotationPopoverView.width,
            height: AnnotationPopoverView.preferredHeight(for: initialContents)
        )

        let config = AnnotationPreviewConfiguration(
            annotation: annotation,
            startEditing: true,
            onSave: onSave,
            onUpdateStatus: { _ in true },
            onHeightChange: { _ in },
            onPin: {},
            onStatusMenuTracking: { _ in },
            onDismiss: { popover.close() }
        )
        let model = AnnotationPreviewModel(configuration: config)
        let controller = NSHostingController(
            rootView: AnnotationPreviewSwapView(model: model)
        )
        popover.contentViewController = controller
        popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .maxX)
        defer { popover.close() }

        try await Task.sleep(for: .milliseconds(100))
        let textView = try #require(firstTextView(in: controller.view))
        action(textView, popover, model)
        try await Task.sleep(for: .milliseconds(120))
        return model.pendingEdit?.contents
    }

    private func runEditorAction(
        initialContents: String,
        onSave: @escaping @MainActor (String) async -> Bool = { _ in true },
        action: @MainActor (NSTextView) -> Void
    ) async throws -> Bool {
        let annotation = Annotation(
            kind: .highlight,
            pageIndex: 0,
            bounds: CGRect(x: 100, y: 100, width: 120, height: 16),
            contents: initialContents,
            author: "Reviewer"
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 700),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let anchorView = NSView(frame: NSRect(x: 50, y: 350, width: 20, height: 20))
        window.contentView?.addSubview(anchorView)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        let popover = NSPopover()
        popover.behavior = .semitransient
        popover.animates = false
        popover.contentSize = NSSize(
            width: AnnotationPopoverView.width,
            height: AnnotationPopoverView.preferredHeight(for: initialContents)
        )

        var didDismiss = false
        let config = AnnotationPreviewConfiguration(
            annotation: annotation,
            startEditing: true,
            onSave: onSave,
            onUpdateStatus: { _ in true },
            onHeightChange: { _ in },
            onPin: {},
            onStatusMenuTracking: { _ in },
            onDismiss: {
                didDismiss = true
                popover.close()
            }
        )

        let controller = NSHostingController(
            rootView: AnnotationPreviewSwapView(
                model: AnnotationPreviewModel(configuration: config)
            )
        )
        popover.contentViewController = controller
        popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .maxX)
        defer { popover.close() }

        try await Task.sleep(for: .milliseconds(100))
        let textView = try #require(firstTextView(in: controller.view))
        action(textView)
        try await Task.sleep(for: .milliseconds(100))
        return didDismiss
    }

    private func firstTextView(in view: NSView) -> NSTextView? {
        if let textView = view as? NSTextView {
            return textView
        }
        for subview in view.subviews {
            if let match = firstTextView(in: subview) {
                return match
            }
        }
        return nil
    }

    private func mountedPopoverHeight(for contents: String) async throws -> CGFloat {
        let annotation = Annotation(
            kind: .highlight,
            pageIndex: 0,
            bounds: CGRect(x: 100, y: 100, width: 120, height: 16),
            contents: contents,
            author: "Reviewer"
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 700),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let anchorView = NSView(frame: NSRect(x: 50, y: 350, width: 20, height: 20))
        window.contentView?.addSubview(anchorView)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        let popover = NSPopover()
        popover.behavior = .semitransient
        popover.animates = false
        popover.contentSize = NSSize(
            width: AnnotationPopoverView.width,
            height: AnnotationPopoverView.preferredHeight(for: contents)
        )

        let config = AnnotationPreviewConfiguration(
            annotation: annotation,
            startEditing: false,
            onSave: { _ in true },
            onUpdateStatus: { _ in true },
            onHeightChange: { height in
                let target = NSSize(width: AnnotationPopoverView.width, height: ceil(height))
                if abs(popover.contentSize.height - target.height) > 0.5 {
                    popover.contentSize = target
                }
            },
            onPin: {},
            onStatusMenuTracking: { _ in },
            onDismiss: {}
        )

        let controller = NSHostingController(
            rootView: AnnotationPreviewSwapView(
                model: AnnotationPreviewModel(configuration: config)
            )
        )
        popover.contentViewController = controller
        popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .maxX)
        defer { popover.close() }

        try await Task.sleep(for: .milliseconds(100))
        return popover.contentSize.height
    }

    @Test
    func detachedHostViewNeverCrashesOnShowRepositionOrCrossfade() async throws {
        let pdfView = AnnotationPDFView(frame: NSRect(x: 0, y: 0, width: 600, height: 800))
        let document = makeSinglePagePDF()
        let page = try #require(document.page(at: 0))
        pdfView.document = document

        let first = Annotation(
            kind: .highlight,
            pageIndex: 0,
            bounds: CGRect(x: 100, y: 500, width: 140, height: 20),
            contents: "Detached host note 1",
            author: "Reviewer"
        )
        let second = Annotation(
            kind: .highlight,
            pageIndex: 0,
            bounds: CGRect(x: 100, y: 360, width: 140, height: 20),
            contents: "Detached host note 2",
            author: "Reviewer"
        )
        pdfView.overlayAnnotations = [0: [first, second]]

        let coordinator = AnnotationPopoverCoordinator(hostView: pdfView)
        defer { coordinator.reset() }

        // Showing when hostView has no window must be a safe no-op (never NSInvalidArgumentException).
        coordinator.handle(first, on: page, request: .documentClick)
        #expect(coordinator.presentedAnnotationID == nil)

        // Attach to a window, show popover, then detach mid-flight and trigger reposition & crossfade.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 800),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = pdfView
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        coordinator.handle(first, on: page, request: .documentClick)
        try await Task.sleep(for: .milliseconds(80))
        #expect(coordinator.presentedAnnotationID == first.id)

        // Detach hostView from window while popover is still active.
        window.contentView = nil
        coordinator.reposition()
        coordinator.handle(second, on: page, request: .documentClick)
        #expect(coordinator.presentedAnnotationID == nil)
    }

    @Test
    func clickingAnotherAnnotationSwitchesPreviewDirectlyAndReusedPopoverStaysVisible() async throws {
        let pdfView = AnnotationPDFView(frame: NSRect(x: 0, y: 0, width: 600, height: 800))
        let document = makeSinglePagePDF()
        let page = try #require(document.page(at: 0))
        pdfView.document = document

        let first = Annotation(
            kind: .note,
            pageIndex: 0,
            bounds: CGRect(x: 100, y: 500, width: 24, height: 24),
            contents: "First note",
            author: "Reviewer"
        )
        let second = Annotation(
            kind: .note,
            pageIndex: 0,
            bounds: CGRect(x: 100, y: 300, width: 24, height: 24),
            contents: "Second note",
            author: "Reviewer"
        )
        pdfView.overlayAnnotations = [0: [first, second]]

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 800),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = pdfView
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        let coordinator = AnnotationPopoverCoordinator(hostView: pdfView)
        defer { coordinator.reset() }

        // Open preview on first annotation, then directly switch to second via documentClick.
        coordinator.handle(first, on: page, request: .documentClick)
        try await Task.sleep(for: .milliseconds(60))
        #expect(coordinator.presentedAnnotationID == first.id)

        coordinator.handle(second, on: page, request: .documentClick)
        try await Task.sleep(for: .milliseconds(60))
        #expect(coordinator.presentedAnnotationID == second.id)

        // Dismiss with animated fade-out (sets window.alphaValue = 0) and reopen to verify
        // the reused NSPopover window restores alphaValue = 1 and mouse events.
        coordinator.dismiss()
        try await Task.sleep(for: .milliseconds(250))
        #expect(coordinator.presentedAnnotationID == nil)

        coordinator.handle(first, on: page, request: .documentClick)
        for _ in 0..<50 {
            if coordinator.presentedAnnotationID == first.id { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(coordinator.presentedAnnotationID == first.id)
        let popWin = try #require(coordinator.activeWindow)
        #expect(popWin.isVisible)
        #expect(popWin.alphaValue > 0.99)
        #expect(!popWin.ignoresMouseEvents)
    }
}
