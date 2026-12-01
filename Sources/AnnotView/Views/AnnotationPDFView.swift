import AppKit
import PDFKit
import QuartzCore

/// Weak trampoline for `CADisplayLink` so `AnnotationPDFView` is never retained
/// by an active display link.
@MainActor
private final class DisplayLinkProxy: NSObject {
    private let handler: @MainActor (CFTimeInterval) -> Void

    init(handler: @escaping @MainActor (CFTimeInterval) -> Void) {
        self.handler = handler
    }

    @objc func tick(_ link: CADisplayLink) {
        handler(CACurrentMediaTime())
    }
}

/// PDFKit draws only page content; this subclass paints engine-neutral annotations on top.
final class AnnotationPDFView: PDFView, @preconcurrency PDFPageOverlayViewProvider {
    /// Inset the scrollable document, never the PDF viewport: page content and
    /// the overlay scroller can extend behind the floating window controls.
    var topContentInset: CGFloat = 0 {
        didSet {
            if oldValue != topContentInset { applyReaderContentInsets() }
        }
    }

    override func layout() {
        super.layout()
        applyReaderContentInsets()
    }

    func applyReaderContentInsets() {
        guard let scrollView = documentView?.enclosingScrollView else { return }
        scrollView.automaticallyAdjustsContentInsets = false
        if scrollView.contentInsets.top != topContentInset {
            var insets = scrollView.contentInsets
            insets.top = topContentInset
            scrollView.contentInsets = insets
        }
        scrollView.scrollerStyle = .overlay
        // Keep the overlay track full-height while only the document content
        // is inset beneath the floating toolbar.
        scrollView.scrollerInsets = NSEdgeInsets(top: -topContentInset, left: 0, bottom: 0, right: 0)
    }

    func isWindowDragPoint(_ point: NSPoint) -> Bool {
        guard topContentInset > 0, bounds.contains(point) else { return false }
        let distanceFromTop = isFlipped ? point.y - bounds.minY : bounds.maxY - point.y
        guard distanceFromTop < topContentInset else { return false }
        // The full-height overlay scroller remains interactive in this band.
        if let scroller = documentView?.enclosingScrollView?.verticalScroller,
           !scroller.isHidden,
           convert(scroller.bounds, from: scroller).contains(point) { return false }
        return true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = convert(point, from: superview)
        if isWindowDragPoint(localPoint) { return self }
        return super.hitTest(point)
    }

    var annotationTool: AnnotationTool = .selection {
        didSet {
            guard oldValue != annotationTool else { return }
            window?.invalidateCursorRects(for: self)
            if let kind = annotationTool.markupKind {
                createMarkupFromActiveSelection(kind: kind)
            }
        }
    }
    var onCreateMarkupRequest: (@MainActor (Annotation.Kind, PDFMarkupSelection) -> Void)?
    var onCreateNoteRequest: (@MainActor (PDFPagePoint) -> Void)?
    var onCreateInsertTextRequest: (@MainActor (PDFPagePoint) -> Void)?
    var onUpdateAnnotation: (@MainActor (Annotation, String) async -> Bool)?
    var onUpdateStatus: (@MainActor (Annotation, Annotation.Status) async -> Bool)?
    var onMoveAnnotationRequest: (@MainActor (Annotation, CGRect) -> Void)?
    var onDeleteAnnotation: (@MainActor (Annotation) async -> Bool)?
    var onSelectAnnotationRequest: (@MainActor (UUID) -> Void)?
    var onDeselectAnnotationRequest: (@MainActor () -> Void)?
    var lastAnnotationNavigationID = 0
    var lastSearchNavigationID = 0
    var lastSearchResultsRevision = 0
    var lastHighlightedSearchIndex: Int?
    var lastColoredSearchResultCount = 0
    var lastAnnotationsRevision: Int?
    var lastZoomRequestID = 0
    var lastPageNavigationID = 0
    private var suppressesMarkupOnMouseUp = false
    private var contextMenuAnnotation: Annotation?
    private var contextMenuPagePoint: PDFPagePoint?
    private let contextMenuStatusTarget = AnnotationStatusMenuTarget()
    private var mouseTrackingArea: NSTrackingArea?
    private weak var observedClipView: NSClipView?
    private var scrollObserver: NSObjectProtocol?
    private var lastTextProbe: (pageID: ObjectIdentifier, pagePoint: CGPoint, isOverText: Bool, timestamp: CFTimeInterval)?
    private var dragState: (annotation: Annotation, page: PDFPage, startViewPoint: CGPoint, startBounds: CGRect, didMove: Bool)?
    private var pendingMarkupClick: (annotation: Annotation, page: PDFPage, startViewPoint: CGPoint)?
    private var didReceiveMouseUpForMarkupClick = false
    /// Click/drag discrimination in view-space points. Measuring in page
    /// coordinates would shrink the threshold as the document zooms out and
    /// swallow ordinary clicks as annotation moves.
    private static let annotationDragThreshold: CGFloat = 4
    private static let zoomStepMultiplier: CGFloat = 1.25
    private let pageOverlayViews = NSHashTable<AnnotationPageOverlayView>.weakObjects()

    // MARK: - Smooth Viewport Glide & Zoom State

    /// Optional test override for `ReaderMotion.systemReduceMotion`.
    var reduceMotionOverride: Bool?
    var isReduceMotionEnabled: Bool {
        reduceMotionOverride ?? ReaderMotion.systemReduceMotion
    }

    /// Called once a programmatic viewport glide settles at its target.
    var onViewportGlideSettled: (@MainActor () -> Void)?

    private var viewportGlide: CriticallyDampedGlide?
    private var viewportGlideStartTime: CFTimeInterval = 0
    private var viewportGlideCompletion: (@MainActor () -> Void)?
    private var viewportGlideDisplayLink: CADisplayLink?
    private var viewportGlideFallbackTimer: Timer?

    var isViewportGlideActive: Bool { viewportGlide != nil }
    var viewportGlideTarget: CGPoint? { viewportGlide?.target }

    private struct ZoomAnimationState {
        let startScale: CGFloat
        let targetScale: CGFloat
        let startTime: CFTimeInterval
        let duration: TimeInterval
        weak var anchorPage: PDFPage?
        let anchorPagePoint: CGPoint?
        let fallbackNormalizedCenter: CGPoint?
    }

    private var zoomAnimation: ZoomAnimationState?
    private var zoomDisplayLink: CADisplayLink?
    private var zoomFallbackTimer: Timer?

    var isZoomAnimationActive: Bool { zoomAnimation != nil }
    var targetZoomScaleFactor: CGFloat? { zoomAnimation?.targetScale }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        disableDocumentAnalysis()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        disableDocumentAnalysis()
    }

    override var document: PDFDocument? {
        didSet {
            disableDocumentAnalysis()
        }
    }

    func disableDocumentAnalysis() {
        if responds(to: Selector(("setDocumentAnalysisEnabled:"))) {
            setValue(false, forKey: "documentAnalysisEnabled")
        }
        if responds(to: Selector(("setFormDetectionEnabled:"))) {
            setValue(false, forKey: "formDetectionEnabled")
        }
        if responds(to: Selector(("setEnableDataDetectors:"))) {
            setValue(false, forKey: "enableDataDetectors")
        }
    }

    var selectedAnnotationID: UUID? {
        didSet {
            guard oldValue != selectedAnnotationID else { return }
            for overlay in pageOverlayViews.allObjects where overlay.containsAnnotation(oldValue) || overlay.containsAnnotation(selectedAnnotationID) {
                overlay.selectedAnnotationID = selectedAnnotationID
            }
        }
    }
    private lazy var popoverCoordinator = AnnotationPopoverCoordinator(hostView: self)
    private lazy var interactionController: AnnotationInteractionController = AnnotationInteractionController(
        onHoveredAnnotationChanged: { [weak self] annotationID in
            guard let self else { return }
            for overlay in self.pageOverlayViews.allObjects where overlay.containsAnnotation(overlay.hoveredAnnotationID) || overlay.containsAnnotation(annotationID) {
                overlay.hoveredAnnotationID = annotationID
            }
        },
        onTransientAnnotationChanged: { [weak self] annotationID in
            guard let self else { return }
            let alpha = self.interactionController.transientOpacity
            for overlay in self.pageOverlayViews.allObjects where overlay.containsAnnotation(overlay.transientAnnotationID) || overlay.containsAnnotation(annotationID) {
                overlay.transientHighlightAlpha = alpha
                overlay.transientAnnotationID = annotationID
            }
        },
        onTransientOpacityChanged: { [weak self] opacity in
            guard let self, let transientID = self.interactionController.transientAnnotationID else { return }
            for overlay in self.pageOverlayViews.allObjects where overlay.containsAnnotation(transientID) {
                overlay.transientHighlightAlpha = opacity
            }
        }
    )

    func updateOverlayAnnotations(_ next: [Int: [Annotation]], revision: Int?) {
        if let revision, revision == lastAnnotationsRevision {
            return
        }
        if revision == nil, Self.hasIdenticalAnnotationStorage(overlayAnnotations, next) {
            return
        }
        lastAnnotationsRevision = revision
        overlayAnnotations = next
    }

    private static func hasIdenticalAnnotationStorage(
        _ lhs: [Int: [Annotation]],
        _ rhs: [Int: [Annotation]]
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (pageIndex, lhsItems) in lhs {
            guard let rhsItems = rhs[pageIndex], lhsItems.count == rhsItems.count else {
                return false
            }
            if lhsItems.isEmpty { continue }
            let sameBuffer = lhsItems.withUnsafeBufferPointer { lBuf in
                rhsItems.withUnsafeBufferPointer { rBuf in
                    lBuf.baseAddress == rBuf.baseAddress
                }
            }
            if !sameBuffer { return false }
        }
        return true
    }

    var overlayAnnotations: [Int: [Annotation]] = [:] {
        didSet {
            guard oldValue != overlayAnnotations else { return }
            for overlay in pageOverlayViews.allObjects {
                let next = overlayAnnotations[overlay.pageIndex] ?? []
                if overlay.annotations != next {
                    overlay.annotations = next
                }
            }
            reconcileAnnotationInteraction()
        }
    }

    func resetAnnotationInteraction() {
        dragState = nil
        pendingMarkupClick = nil
        lastTextProbe = nil
        cancelViewportGlide()
        cancelZoomAnimation()
        interactionController.reset()
        popoverCoordinator.reset()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            cancelViewportGlide()
            cancelZoomAnimation()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    func stopObservingDocumentScrolling() {
        cancelViewportGlide()
        cancelZoomAnimation()
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
        scrollObserver = nil
        observedClipView = nil
    }

    func observeDocumentScrolling() {
        guard let clipView = documentView?.enclosingScrollView?.contentView,
              observedClipView !== clipView else { return }
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
        observedClipView = clipView
        clipView.postsBoundsChangedNotifications = true
        scrollObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak self] _ in
            // PDFKit updates the clip view before this notification. Re-showing
            // an already-visible popover updates its anchor without recreating
            // the preview or losing its pinned/editor state. Avoid Task churn
            // on every scroll frame when no popover is visible.
            MainActor.assumeIsolated {
                guard let self, self.popoverCoordinator.presentedAnnotationID != nil else { return }
                self.popoverCoordinator.reposition()
            }
        }
    }

    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> NSView? {
        PDFKitDocumentBuilder.preparePage(page)
        guard let document, let pageIndex = document.validPageIndex(for: page) else { return nil }
        let overlay = AnnotationPageOverlayView(
            pdfView: self,
            page: page,
            pageIndex: pageIndex,
            annotations: overlayAnnotations[pageIndex] ?? [],
            hoveredAnnotationID: interactionController.hoveredAnnotationID,
            transientAnnotationID: interactionController.transientAnnotationID,
            selectedAnnotationID: selectedAnnotationID,
            transientHighlightAlpha: interactionController.transientOpacity
        )
        pageOverlayViews.add(overlay)
        return overlay
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let mouseTrackingArea { removeTrackingArea(mouseTrackingArea) }
        let trackingArea = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
            owner: self
        )
        addTrackingArea(trackingArea)
        mouseTrackingArea = trackingArea
    }

    override func cursorUpdate(with event: NSEvent) {
        let viewPoint = convert(event.locationInWindow, from: nil)
        guard visibleRect.contains(viewPoint) else { return }
        cursor(at: viewPoint).set()
    }

    func cursor(at viewPoint: CGPoint) -> NSCursor {
        let page = page(for: viewPoint, nearest: false)
        let pagePoint = page.map { convert(viewPoint, to: $0) }
        return cursor(
            at: viewPoint,
            page: page,
            pagePoint: pagePoint,
            precomputedTarget: nil,
            hasPrecomputedTarget: false
        )
    }

    private func cursor(
        at viewPoint: CGPoint,
        page: PDFPage?,
        pagePoint: CGPoint?,
        precomputedTarget: (annotation: Annotation, page: PDFPage)?,
        hasPrecomputedTarget: Bool
    ) -> NSCursor {
        if isWindowDragPoint(viewPoint) { return .arrow }
        let target = hasPrecomputedTarget
            ? precomputedTarget
            : page.flatMap { p in pagePoint.flatMap { annotationTarget(on: p, at: $0) } }
        // Sticky Note tool creates a note on click anywhere there is no existing
        // annotation, including over text. Match the click behavior with a crosshair.
        if annotationTool == .note, target == nil { return .crosshair }
        // Text remains a text target even when it carries a highlight, link,
        // or other annotation. Do not let annotation hit testing win here.
        if let page, let pagePoint, isOverText(on: page, at: pagePoint) { return .iBeam }
        if target != nil { return .pointingHand }
        return .arrow
    }

    override func keyDown(with event: NSEvent) {
        let disallowedModifiers: NSEvent.ModifierFlags = [.command, .control, .option]
        let isDeleteKey = event.keyCode == 51 || event.keyCode == 117
        if isDeleteKey,
           event.modifierFlags.intersection(disallowedModifiers).isEmpty,
           let selectedID = selectedAnnotationID,
           let annotation = liveAnnotationIfPresent(id: selectedID) {
            Task { @MainActor [weak self] in
                if await self?.onDeleteAnnotation?(annotation) == true {
                    self?.popoverCoordinator.dismiss(for: annotation.id)
                }
            }
            return
        }
        super.keyDown(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        let viewPoint = convert(event.locationInWindow, from: nil)
        guard visibleRect.contains(viewPoint) else { return }
        let page = page(for: viewPoint, nearest: false)
        let pagePoint = page.map { convert(viewPoint, to: $0) }
        let target = page.flatMap { p in pagePoint.flatMap { annotationTarget(on: p, at: $0) } }
        interactionController.updateHover(
            annotation: target?.annotation,
            page: target?.page,
            presentationContext: popoverCoordinator.policyContext,
            presentedAnnotationID: popoverCoordinator.presentedAnnotationID,
            present: { [weak self] annotation, page in
                self?.handleAnnotationPresentation(annotation, on: page, request: .hover)
            }
        )
        // PDFKit has tracking areas of its own. Reapply our policy on every
        // move, including moves between glyphs within the same tracking area.
        cursor(
            at: viewPoint,
            page: page,
            pagePoint: pagePoint,
            precomputedTarget: target,
            hasPrecomputedTarget: true
        ).set()
    }

    override func mouseExited(with event: NSEvent) {
        interactionController.clearHover()
        // The destination view owns the cursor now. Setting an arrow here can
        // overwrite the split divider's resize cursor after AppKit sets it.
    }

    override func scrollWheel(with event: NSEvent) {
        cancelViewportGlide()
        super.scrollWheel(with: event)
    }

    override func magnify(with event: NSEvent) {
        cancelViewportGlide()
        cancelZoomAnimation()
        super.magnify(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        let viewPoint = convert(event.locationInWindow, from: nil)
        suppressesMarkupOnMouseUp = false
        if isWindowDragPoint(viewPoint), let window {
            suppressesMarkupOnMouseUp = true
            interactionController.clearHover()
            window.performDrag(with: event)
            return
        }
        cancelViewportGlide()
        if let target = annotationTarget(at: viewPoint) {
            interactionController.cancelPendingHoverPresentation()
            if target.annotation.kind == .highlight
                || target.annotation.kind == .underline
                || target.annotation.kind == .strikeout {
                // Text markup sits directly over selectable text: let PDFKit
                // track drag-selection, and upgrade a plain click to pin/edit.
                pendingMarkupClick = (
                    annotation: target.annotation,
                    page: target.page,
                    startViewPoint: viewPoint
                )
                didReceiveMouseUpForMarkupClick = false
                clearSelection()
                super.mouseDown(with: event)
                if let pending = pendingMarkupClick,
                   !didReceiveMouseUpForMarkupClick,
                   NSApp.currentEvent?.type == .leftMouseUp {
                    pendingMarkupClick = nil
                    finalizeMarkupClickOrSelection(pending)
                }
                return
            }
            suppressesMarkupOnMouseUp = true
            onSelectAnnotationRequest?(target.annotation.id)
            if target.annotation.kind == .note {
                // Notes stay movable: pin the preview on press, and only if
                // the gesture crosses the drag threshold does mouseDragged
                // dismiss it and move the note instead.
                dragState = (
                    annotation: target.annotation,
                    page: target.page,
                    startViewPoint: viewPoint,
                    startBounds: target.annotation.bounds,
                    didMove: false
                )
            }
            // Carets and notes pin the preview on press. The hover preview is
            // semitransient, so it is still open here and gets upgraded in place
            // rather than racing a closing popover.
            handleAnnotationPresentation(target.annotation, on: target.page, request: .documentClick)
            return
        }
        if annotationTool == .note || annotationTool == .insertText,
           let page = page(for: viewPoint, nearest: false),
           let document,
           let pageIndex = document.validPageIndex(for: page) {
            suppressesMarkupOnMouseUp = true
            popoverCoordinator.dismiss()
            onDeselectAnnotationRequest?()
            let rawPoint = convert(viewPoint, to: page)
            if annotationTool == .note {
                onCreateNoteRequest?(PDFPagePoint(pageIndex: pageIndex, point: rawPoint))
            } else if let point = insertionPoint(for: rawPoint, on: page) {
                onCreateInsertTextRequest?(PDFPagePoint(pageIndex: pageIndex, point: point))
            }
            return
        }
        popoverCoordinator.dismiss()
        onDeselectAnnotationRequest?()
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        cancelViewportGlide()
        if let pending = pendingMarkupClick {
            let viewPoint = convert(event.locationInWindow, from: nil)
            if hypot(
                viewPoint.x - pending.startViewPoint.x,
                viewPoint.y - pending.startViewPoint.y
            ) >= Self.annotationDragThreshold {
                popoverCoordinator.dismiss()
            }
            super.mouseDragged(with: event)
            return
        }
        guard var drag = dragState else {
            super.mouseDragged(with: event)
            return
        }
        let viewPoint = convert(event.locationInWindow, from: nil)
        if !drag.didMove {
            guard hypot(
                viewPoint.x - drag.startViewPoint.x,
                viewPoint.y - drag.startViewPoint.y
            ) >= Self.annotationDragThreshold else { return }
            drag.didMove = true
            dragState = drag
            // Dragging has begun: drop the pinned preview and move the annotation.
            popoverCoordinator.dismiss()
        }
        updateDrag(to: viewPoint)
    }

    override func mouseUp(with event: NSEvent) {
        if let pending = pendingMarkupClick {
            didReceiveMouseUpForMarkupClick = true
            pendingMarkupClick = nil
            super.mouseUp(with: event)
            finalizeMarkupClickOrSelection(pending)
            return
        }
        if let drag = dragState {
            dragState = nil
            // The preview was already pinned on mouseDown; mouseUp only
            // commits a real drag as a move.
            if drag.didMove, let onMoveAnnotationRequest {
                onMoveAnnotationRequest(drag.annotation, drag.annotation.bounds)
            }
            return
        }
        super.mouseUp(with: event)
        guard !suppressesMarkupOnMouseUp,
              let kind = annotationTool.markupKind else { return }
        createMarkupFromActiveSelection(kind: kind)
    }

    private func finalizeMarkupClickOrSelection(
        _ pending: (annotation: Annotation, page: PDFPage, startViewPoint: CGPoint)
    ) {
        if let selected = currentSelection?.string, !selected.isEmpty {
            popoverCoordinator.dismiss()
            onDeselectAnnotationRequest?()
            if let kind = annotationTool.markupKind {
                createMarkupFromActiveSelection(kind: kind)
            }
        } else {
            onSelectAnnotationRequest?(pending.annotation.id)
            handleAnnotationPresentation(pending.annotation, on: pending.page, request: .documentClick)
        }
    }

    private func updateDrag(to viewPoint: CGPoint) {
        guard let drag = dragState else { return }
        let pagePoint = convert(viewPoint, to: drag.page)
        let startPagePoint = convert(drag.startViewPoint, to: drag.page)
        let offset = CGPoint(
            x: pagePoint.x - startPagePoint.x,
            y: pagePoint.y - startPagePoint.y
        )
        var updated = drag.annotation
        updated.bounds = Self.clampedBounds(
            drag.startBounds.offsetBy(dx: offset.x, dy: offset.y),
            within: drag.page.bounds(for: displayBox)
        )
        var pageAnnotations = overlayAnnotations[updated.pageIndex] ?? []
        if let index = pageAnnotations.firstIndex(where: { $0.id == updated.id }) {
            pageAnnotations[index] = updated
            overlayAnnotations[updated.pageIndex] = pageAnnotations
        }
        dragState = (annotation: updated, page: drag.page, startViewPoint: drag.startViewPoint, startBounds: drag.startBounds, didMove: drag.didMove)
    }

    static func clampedBounds(_ rect: CGRect, within pageBounds: CGRect) -> CGRect {
        let minX = pageBounds.minX
        let maxX = max(minX, pageBounds.maxX - rect.width)
        let minY = pageBounds.minY
        let maxY = max(minY, pageBounds.maxY - rect.height)
        return CGRect(
            x: min(max(rect.origin.x, minX), maxX),
            y: min(max(rect.origin.y, minY), maxY),
            width: rect.width,
            height: rect.height
        )
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        let viewPoint = convert(event.locationInWindow, from: nil)
        contextMenuAnnotation = annotationTarget(at: viewPoint)?.annotation
        if let annotation = contextMenuAnnotation {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            if annotation.hasCommentText {
                addMenuItem("Copy Comment", action: #selector(copyAnnotationCommentFromMenu(_:)), to: menu)
            }
            addMenuItem("Edit Annotation…", action: #selector(editAnnotationFromMenu(_:)), to: menu)

            contextMenuStatusTarget.onSelect = { [weak self] status in
                guard let self, let status, let target = self.contextMenuAnnotation else { return }
                Task { @MainActor [weak self] in
                    _ = await self?.onUpdateStatus?(target, status)
                }
            }
            let statusItem = NSMenuItem(title: "Set Status", action: nil, keyEquivalent: "")
            statusItem.submenu = AnnotationStatusMenu.make(
                selection: annotation.status,
                includeAll: false,
                target: contextMenuStatusTarget
            )
            menu.addItem(statusItem)

            menu.addItem(.separator())
            addMenuItem("Delete Annotation", action: #selector(deleteAnnotationFromMenu(_:)), to: menu)
            return menu
        }
        contextMenuPagePoint = pagePoint(at: viewPoint)
        if markupSelection() != nil {
            // Text is selected: offer markup over the selection.
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            addMenuItem("Add Highlight", action: #selector(addHighlightFromMenu(_:)), to: menu)
            addMenuItem("Add Underline", action: #selector(addUnderlineFromMenu(_:)), to: menu)
            addMenuItem("Add Strikethrough", action: #selector(addStrikeoutFromMenu(_:)), to: menu)
        } else if let contextMenuPagePoint {
            // No selection: offer point-based annotations at the click location.
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            addMenuItem("Add Sticky Note", action: #selector(addNoteFromMenu(_:)), to: menu)
            if let page = document?.page(at: contextMenuPagePoint.pageIndex),
               insertionPoint(for: contextMenuPagePoint.point, on: page) != nil {
                addMenuItem("Add Insert Text", action: #selector(addInsertTextFromMenu(_:)), to: menu)
            }
        }
        return menu
    }

    private func pagePoint(at viewPoint: CGPoint) -> PDFPagePoint? {
        guard let page = page(for: viewPoint, nearest: false),
              let document,
              let pageIndex = document.validPageIndex(for: page) else { return nil }
        return PDFPagePoint(
            pageIndex: pageIndex,
            point: convert(viewPoint, to: page)
        )
    }

    @objc private func addNoteFromMenu(_ sender: Any?) {
        guard let location = contextMenuPagePoint else { return }
        onCreateNoteRequest?(location)
    }

    @objc private func addInsertTextFromMenu(_ sender: Any?) {
        guard let location = contextMenuPagePoint,
              let page = document?.page(at: location.pageIndex),
              let point = insertionPoint(for: location.point, on: page) else { return }
        onCreateInsertTextRequest?(
            PDFPagePoint(
                pageIndex: location.pageIndex,
                point: point
            )
        )
    }

    func markupSelection() -> PDFMarkupSelection? {
        guard let document, let selection = currentSelection else { return nil }
        var quadsByPage: [Int: [PDFMarkupQuad]] = [:]

        let lines = selection.selectionsByLine()
        for line in lines {
            for page in line.pages {
                let bounds = line.bounds(for: page)
                guard bounds.width > 0.01, bounds.height > 0.01,
                      let pageIndex = document.validPageIndex(for: page) else { continue }
                quadsByPage[pageIndex, default: []].append(
                    PDFMarkupQuad(
                        topLeft: CGPoint(x: bounds.minX, y: bounds.maxY),
                        topRight: CGPoint(x: bounds.maxX, y: bounds.maxY),
                        bottomLeft: CGPoint(x: bounds.minX, y: bounds.minY),
                        bottomRight: CGPoint(x: bounds.maxX, y: bounds.minY)
                    )
                )
            }
        }

        if quadsByPage.isEmpty {
            for page in selection.pages {
                let bounds = selection.bounds(for: page)
                guard bounds.width > 0.01, bounds.height > 0.01,
                      let pageIndex = document.validPageIndex(for: page) else { continue }
                quadsByPage[pageIndex, default: []].append(
                    PDFMarkupQuad(
                        topLeft: CGPoint(x: bounds.minX, y: bounds.maxY),
                        topRight: CGPoint(x: bounds.maxX, y: bounds.maxY),
                        bottomLeft: CGPoint(x: bounds.minX, y: bounds.minY),
                        bottomRight: CGPoint(x: bounds.maxX, y: bounds.minY)
                    )
                )
            }
        }

        let pages = quadsByPage.keys.sorted().map {
            PDFMarkupPageSelection(pageIndex: $0, quads: quadsByPage[$0] ?? [])
        }
        guard !pages.isEmpty else { return nil }
        return PDFMarkupSelection(pages: pages, selectedText: selection.string ?? "")
    }

    @objc private func addHighlightFromMenu(_ sender: Any?) {
        highlightSelection(sender)
    }

    @objc private func addUnderlineFromMenu(_ sender: Any?) {
        underlineSelection(sender)
    }

    @objc private func addStrikeoutFromMenu(_ sender: Any?) {
        strikeoutSelection(sender)
    }

    @objc private func copyAnnotationCommentFromMenu(_ sender: Any?) {
        guard let text = contextMenuAnnotation?.contents?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func editAnnotationFromMenu(_ sender: Any?) {
        guard let annotation = contextMenuAnnotation,
              let page = document?.page(at: annotation.pageIndex) else { return }
        handleAnnotationPresentation(annotation, on: page, request: .explicitEdit)
    }

    @objc private func deleteAnnotationFromMenu(_ sender: Any?) {
        guard let annotation = contextMenuAnnotation else { return }
        Task { @MainActor [weak self] in
            if await self?.onDeleteAnnotation?(annotation) == true {
                self?.popoverCoordinator.dismiss(for: annotation.id)
            }
        }
    }

    func handleAnnotationPresentation(
        _ annotation: Annotation,
        on page: PDFPage,
        request: AnnotationPresentationRequest
    ) {
        popoverCoordinator.handle(annotation, on: page, request: request)
    }

    func flashTextRange(for annotation: Annotation) {
        interactionController.flash(annotation)
        pulseFocusHalo(for: annotation)
    }

    /// Computes the document-view target rect for a focus halo anchored to
    /// `AnnotationOverlayRenderer.anchorBounds(for:)`.
    func focusHaloRect(for annotation: Annotation, on page: PDFPage) -> CGRect? {
        guard let documentView else { return nil }
        let anchorRect = AnnotationOverlayRenderer.anchorBounds(for: annotation)
        let viewRect = convert(anchorRect, from: page)
        var targetRect = documentView.convert(viewRect, from: self).insetBy(dx: -6, dy: -6)
        if targetRect.width < 24 {
            targetRect = targetRect.insetBy(dx: -(24 - targetRect.width) / 2, dy: 0)
        }
        if targetRect.height < 24 {
            targetRect = targetRect.insetBy(dx: 0, dy: -(24 - targetRect.height) / 2)
        }
        return targetRect
    }

    /// Two-phase focus halo animation: crisp 65ms attack (`0 → 0.95`) followed
    /// by a smooth ~420ms release with a subtle `0.96 → 1.05` expansion.
    static func makeFocusHaloAnimationGroup() -> CAAnimationGroup {
        let attackDuration = ReaderMotion.fadeIn
        let releaseDuration = ReaderMotion.scene
        let totalDuration = attackDuration + releaseDuration
        let attackKeyTime = NSNumber(value: attackDuration / totalDuration)

        let scale = CAKeyframeAnimation(keyPath: "transform.scale")
        scale.values = [0.96, 1.01, 1.05]
        scale.keyTimes = [0.0, attackKeyTime, 1.0]
        scale.timingFunctions = [
            ReaderMotion.easeOutTimingFunction(),
            ReaderMotion.easeOutTimingFunction()
        ]

        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        opacity.values = [0.0, 0.95, 0.0]
        opacity.keyTimes = [0.0, attackKeyTime, 1.0]
        opacity.timingFunctions = [
            ReaderMotion.easeOutTimingFunction(),
            ReaderMotion.easeInOutTimingFunction()
        ]

        let lineWidth = CAKeyframeAnimation(keyPath: "lineWidth")
        lineWidth.values = [1.8, 2.5, 1.0]
        lineWidth.keyTimes = [0.0, attackKeyTime, 1.0]
        lineWidth.timingFunctions = [
            ReaderMotion.easeOutTimingFunction(),
            ReaderMotion.easeOutTimingFunction()
        ]

        let group = CAAnimationGroup()
        group.animations = [scale, opacity, lineWidth]
        group.duration = totalDuration
        group.fillMode = .forwards
        group.isRemovedOnCompletion = true
        return group
    }

    private func pulseFocusHalo(for annotation: Annotation) {
        guard !isReduceMotionEnabled,
              let page = document?.page(at: annotation.pageIndex),
              let documentView,
              let targetRect = focusHaloRect(for: annotation, on: page) else { return }

        documentView.wantsLayer = true

        let halo = CAShapeLayer()
        halo.bounds = CGRect(origin: .zero, size: targetRect.size)
        halo.position = CGPoint(x: targetRect.midX, y: targetRect.midY)
        halo.path = CGPath(roundedRect: halo.bounds, cornerWidth: 6, cornerHeight: 6, transform: nil)
        halo.fillColor = NSColor.clear.cgColor
        halo.strokeColor = NSColor.controlAccentColor.withAlphaComponent(0.85).cgColor
        halo.lineWidth = 2.5
        halo.opacity = 0

        documentView.layer?.addSublayer(halo)

        let group = Self.makeFocusHaloAnimationGroup()

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak halo] in
            halo?.removeFromSuperlayer()
        }
        halo.add(group, forKey: "focusPulse")
        CATransaction.commit()
    }

    // MARK: - Interruptible Lens-Pull Viewport Glide

    /// Long-distance sanity: for jumps exceeding 4× viewport height, pre-position
    /// to within 2.5× viewport height so far jumps feel brisk rather than dizzying.
    static func adjustedGlideStart(
        from currentOrigin: CGPoint,
        to targetOrigin: CGPoint,
        viewportHeight: CGFloat
    ) -> CGPoint {
        guard viewportHeight > 0 else { return currentOrigin }
        let dx = targetOrigin.x - currentOrigin.x
        let dy = targetOrigin.y - currentOrigin.y
        let distance = hypot(dx, dy)
        let maxDirectDistance = viewportHeight * 4.0
        guard distance > maxDirectDistance, distance > 0 else {
            return currentOrigin
        }
        let approachDistance = viewportHeight * 2.5
        let ux = (currentOrigin.x - targetOrigin.x) / distance
        let uy = (currentOrigin.y - targetOrigin.y) / distance
        return CGPoint(
            x: targetOrigin.x + ux * approachDistance,
            y: targetOrigin.y + uy * approachDistance
        )
    }

    static func glideDuration(forDistance distance: CGFloat, viewportHeight: CGFloat) -> TimeInterval {
        guard viewportHeight > 0 else { return ReaderMotion.scene }
        let ratio = min(1.0, max(0.0, Double(distance / (viewportHeight * 1.5))))
        return ReaderMotion.panel + (ReaderMotion.scene - ReaderMotion.panel) * ratio
    }

    private func ensureDocumentLayoutIfNeeded() {
        if documentView == nil || documentView?.bounds.isEmpty == true {
            layoutDocumentView()
            layoutSubtreeIfNeeded()
        }
    }

    private func constrainedScrollOrigin(_ desired: CGPoint) -> CGPoint {
        guard let documentView else { return desired }
        if let clipView = documentView.enclosingScrollView?.contentView {
            return clipView.constrainBoundsRect(
                NSRect(origin: desired, size: clipView.bounds.size)
            ).origin
        }
        let visibleSize = documentView.visibleRect.size
        let maximumX = max(0, documentView.bounds.width - visibleSize.width)
        let maximumY = max(0, documentView.bounds.height - visibleSize.height)
        return CGPoint(
            x: min(max(0, desired.x), maximumX),
            y: min(max(0, desired.y), maximumY)
        )
    }

    private func applyScrollOrigin(_ origin: CGPoint) {
        guard let documentView else { return }
        if let scrollView = documentView.enclosingScrollView {
            let clipView = scrollView.contentView
            clipView.setBoundsOrigin(origin)
            scrollView.reflectScrolledClipView(clipView)
        } else {
            documentView.scroll(origin)
        }
    }

    private func currentScrollOrigin() -> CGPoint {
        if let clipView = documentView?.enclosingScrollView?.contentView {
            return clipView.bounds.origin
        }
        return documentView?.visibleRect.origin ?? .zero
    }

    private func centeredOrigin(forPagePoint pagePoint: CGPoint, on page: PDFPage) -> CGPoint? {
        ensureDocumentLayoutIfNeeded()
        guard let documentView else { return nil }
        let pointInPDFView = convert(pagePoint, from: page)
        let pointInDocument = documentView.convert(pointInPDFView, from: self)
        guard pointInDocument.x.isFinite, pointInDocument.y.isFinite else { return nil }

        let visibleSize = documentView.enclosingScrollView?.contentView.bounds.size
            ?? documentView.visibleRect.size
        let targetX = pointInDocument.x - visibleSize.width / 2
        let targetY: CGFloat
        if documentView.isFlipped {
            targetY = pointInDocument.y - (visibleSize.height + topContentInset) / 2
        } else {
            targetY = pointInDocument.y - (visibleSize.height - topContentInset) / 2
        }
        return constrainedScrollOrigin(CGPoint(x: targetX, y: targetY))
    }

    private func pageTopOrigin(for page: PDFPage) -> CGPoint? {
        ensureDocumentLayoutIfNeeded()
        guard let documentView else { return nil }
        let pageBounds = page.bounds(for: displayBox)
        let topLeftInSelf = convert(CGPoint(x: pageBounds.minX, y: pageBounds.maxY), from: page)
        let bottomRightInSelf = convert(CGPoint(x: pageBounds.maxX, y: pageBounds.minY), from: page)
        let topLeftInDoc = documentView.convert(topLeftInSelf, from: self)
        let bottomRightInDoc = documentView.convert(bottomRightInSelf, from: self)
        guard topLeftInDoc.x.isFinite, topLeftInDoc.y.isFinite,
              bottomRightInDoc.x.isFinite, bottomRightInDoc.y.isFinite else { return nil }

        let visibleSize = documentView.enclosingScrollView?.contentView.bounds.size
            ?? documentView.visibleRect.size
        let pageMidX = (topLeftInDoc.x + bottomRightInDoc.x) / 2
        let targetX = pageMidX - visibleSize.width / 2
        let targetY: CGFloat
        if documentView.isFlipped {
            let pageTopY = min(topLeftInDoc.y, bottomRightInDoc.y)
            targetY = pageTopY - topContentInset
        } else {
            let pageTopY = max(topLeftInDoc.y, bottomRightInDoc.y)
            targetY = pageTopY - (visibleSize.height - topContentInset)
        }
        return constrainedScrollOrigin(CGPoint(x: targetX, y: targetY))
    }

    func glideViewport(
        to rawTarget: CGPoint,
        duration: TimeInterval? = nil,
        completion: @escaping @MainActor () -> Void = {}
    ) {
        let targetOrigin = constrainedScrollOrigin(rawTarget)
        let currentOrigin = currentScrollOrigin()
        let viewportHeight = documentView?.enclosingScrollView?.contentView.bounds.height
            ?? documentView?.visibleRect.height
            ?? bounds.height

        let dx = targetOrigin.x - currentOrigin.x
        let dy = targetOrigin.y - currentOrigin.y
        let distance = hypot(dx, dy)

        // Snap immediately when Reduce Motion is enabled or already at the target.
        if isReduceMotionEnabled || distance <= CGFloat(ViewportGlideMath.positionTolerance) {
            stopViewportGlideTimers()
            viewportGlide = nil
            viewportGlideCompletion = nil
            applyScrollOrigin(targetOrigin)
            completion()
            onViewportGlideSettled?()
            return
        }

        let now = CACurrentMediaTime()
        let resolvedDuration = duration ?? Self.glideDuration(forDistance: distance, viewportHeight: viewportHeight)
        let maxDirectDistance = max(viewportHeight, 1) * 4.0

        if var activeGlide = viewportGlide, viewportHeight <= 0 || distance <= maxDirectDistance {
            // Mid-glide retarget: preserve instantaneous velocity for zero-lurch transitions.
            let elapsed = max(0, now - viewportGlideStartTime)
            activeGlide.retarget(to: targetOrigin, at: elapsed, duration: resolvedDuration)
            viewportGlide = activeGlide
            viewportGlideStartTime = now
            viewportGlideCompletion = completion
            startViewportGlideDriverIfNeeded()
            return
        }

        // Far jump (> 4× viewport height): pre-position to ~2.5× viewport height
        // and smoothly glide the final approach.
        let startOrigin: CGPoint
        if viewportHeight > 0, distance > maxDirectDistance {
            let prepositioned = constrainedScrollOrigin(
                Self.adjustedGlideStart(
                    from: currentOrigin,
                    to: targetOrigin,
                    viewportHeight: viewportHeight
                )
            )
            applyScrollOrigin(prepositioned)
            startOrigin = prepositioned
        } else {
            startOrigin = currentOrigin
        }

        viewportGlide = CriticallyDampedGlide(
            from: startOrigin,
            to: targetOrigin,
            velocity: .zero,
            duration: resolvedDuration
        )
        viewportGlideStartTime = now
        viewportGlideCompletion = completion
        startViewportGlideDriverIfNeeded()
    }

    func stepViewportGlide(at now: CFTimeInterval = CACurrentMediaTime()) {
        guard let glide = viewportGlide else {
            stopViewportGlideTimers()
            return
        }
        let elapsed = max(0, now - viewportGlideStartTime)
        let sample = glide.sample(at: elapsed)
        applyScrollOrigin(constrainedScrollOrigin(sample.point))

        if sample.isFinished {
            let completion = viewportGlideCompletion
            stopViewportGlideTimers()
            viewportGlide = nil
            viewportGlideCompletion = nil
            completion?()
            onViewportGlideSettled?()
        }
    }

    func cancelViewportGlide() {
        guard viewportGlide != nil || viewportGlideDisplayLink != nil || viewportGlideFallbackTimer != nil else {
            return
        }
        stopViewportGlideTimers()
        viewportGlide = nil
        viewportGlideCompletion = nil
    }

    private func startViewportGlideDriverIfNeeded() {
        guard viewportGlideDisplayLink == nil && viewportGlideFallbackTimer == nil else { return }
        if window != nil {
            let proxy = DisplayLinkProxy { [weak self] now in
                self?.stepViewportGlide(at: now)
            }
            let link = displayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
            link.add(to: .main, forMode: .common)
            viewportGlideDisplayLink = link
        } else {
            let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.stepViewportGlide()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            viewportGlideFallbackTimer = timer
        }
    }

    private func stopViewportGlideTimers() {
        viewportGlideDisplayLink?.invalidate()
        viewportGlideDisplayLink = nil
        viewportGlideFallbackTimer?.invalidate()
        viewportGlideFallbackTimer = nil
    }

    func center(
        annotation: Annotation,
        on page: PDFPage,
        completion: @escaping @MainActor () -> Void = {}
    ) {
        let anchorRect = AnnotationOverlayRenderer.anchorBounds(for: annotation)
        let effectiveRect = anchorRect.isEmpty ? annotation.bounds : anchorRect
        let pageCenter = CGPoint(x: effectiveRect.midX, y: effectiveRect.midY)

        if let targetOrigin = centeredOrigin(forPagePoint: pageCenter, on: page) {
            let currentOrigin = currentScrollOrigin()
            let distance = hypot(targetOrigin.x - currentOrigin.x, targetOrigin.y - currentOrigin.y)
            if !isReduceMotionEnabled, distance > CGFloat(ViewportGlideMath.positionTolerance) {
                popoverCoordinator.dismissPreviewIfDifferent(from: annotation.id)
            }
            glideViewport(to: targetOrigin, completion: completion)
            return
        }

        // Defensive fallback if document layout is unavailable.
        go(to: page)
        layoutDocumentView()
        layoutSubtreeIfNeeded()
        if let targetOrigin = centeredOrigin(forPagePoint: pageCenter, on: page) {
            applyScrollOrigin(targetOrigin)
        }
        completion()
    }

    /// Smoothly glides the viewport to the top of `page` (used for thumbnail/outline jumps).
    func glideToPageTop(
        _ page: PDFPage,
        completion: @escaping @MainActor () -> Void = {}
    ) {
        if let targetOrigin = pageTopOrigin(for: page) {
            glideViewport(to: targetOrigin, completion: completion)
            return
        }
        let topDestination = PDFDestination(
            page: page,
            at: CGPoint(x: 0, y: page.bounds(for: displayBox).maxY)
        )
        go(to: topDestination)
        completion()
    }

    /// Scrolls the PDF so the active search match is centered in the viewport
    /// and triggers PDFKit's native animated find-selection highlight.
    func focus(searchSelection: PDFSelection) {
        if let page = searchSelection.pages.first {
            let bounds = searchSelection.bounds(for: page)
            if bounds.width > 0 || bounds.height > 0,
               let targetOrigin = centeredOrigin(forPagePoint: CGPoint(x: bounds.midX, y: bounds.midY), on: page) {
                setCurrentSelection(searchSelection, animate: false)
                glideViewport(to: targetOrigin) { [weak self] in
                    guard let self else { return }
                    self.setCurrentSelection(searchSelection, animate: !self.isReduceMotionEnabled)
                }
                return
            }
        }
        go(to: searchSelection)
        setCurrentSelection(searchSelection, animate: !isReduceMotionEnabled)
    }

    // MARK: - Smooth Animated Zoom

    private var effectiveMinScaleFactor: CGFloat {
        minScaleFactor > 0 ? max(minScaleFactor, 0.1) : 0.25
    }

    private var effectiveMaxScaleFactor: CGFloat {
        maxScaleFactor > effectiveMinScaleFactor ? min(maxScaleFactor, 10.0) : 8.0
    }

    private func clampedScaleFactor(_ scale: CGFloat) -> CGFloat {
        min(max(scale, effectiveMinScaleFactor), effectiveMaxScaleFactor)
    }

    private func viewportVisualCenterInSelf() -> CGPoint {
        let centerY: CGFloat
        if isFlipped {
            centerY = (bounds.minY + topContentInset + bounds.maxY) / 2
        } else {
            centerY = (bounds.minY + bounds.maxY - topContentInset) / 2
        }
        return CGPoint(x: bounds.midX, y: centerY)
    }

    func fitWidthScaleFactor() -> CGFloat? {
        guard let page = currentPage ?? document?.page(at: 0) else { return nil }
        let pageWidth = page.bounds(for: displayBox).width
        guard pageWidth > 0 else { return nil }
        let scrollWidth = documentView?.enclosingScrollView?.contentSize.width ?? bounds.width
        let availableWidth = max(1, scrollWidth - 24)
        return clampedScaleFactor(availableWidth / pageWidth)
    }

    func animatedZoomIn() {
        let baseScale = zoomAnimation?.targetScale ?? scaleFactor
        animateScaleFactor(to: baseScale * Self.zoomStepMultiplier)
    }

    func animatedZoomOut() {
        let baseScale = zoomAnimation?.targetScale ?? scaleFactor
        animateScaleFactor(to: baseScale / Self.zoomStepMultiplier)
    }

    func animatedZoomActualSize() {
        animateScaleFactor(to: 1.0)
    }

    func animatedZoomFitPage() {
        let fitted = scaleFactorForSizeToFit
        guard fitted.isFinite, fitted > 0 else { return }
        animateScaleFactor(to: fitted)
    }

    func animatedZoomFitWidth() {
        guard let fitted = fitWidthScaleFactor(), fitted.isFinite, fitted > 0 else { return }
        animateScaleFactor(to: fitted)
    }

    func animateScaleFactor(
        to rawTargetScale: CGFloat,
        duration: TimeInterval = ReaderMotion.normal
    ) {
        guard rawTargetScale.isFinite, rawTargetScale > 0 else { return }
        autoScales = false
        cancelViewportGlide()

        let targetScale = clampedScaleFactor(rawTargetScale)
        let currentScale = scaleFactor

        // Preserve existing anchor if retargeting mid-zoom; otherwise capture viewport center.
        let anchorPage: PDFPage?
        let anchorPagePoint: CGPoint?
        let fallbackNormalizedCenter: CGPoint?
        if let existing = zoomAnimation {
            anchorPage = existing.anchorPage
            anchorPagePoint = existing.anchorPagePoint
            fallbackNormalizedCenter = existing.fallbackNormalizedCenter
        } else {
            let centerInSelf = viewportVisualCenterInSelf()
            if let page = page(for: centerInSelf, nearest: true) {
                anchorPage = page
                anchorPagePoint = convert(centerInSelf, to: page)
            } else {
                anchorPage = nil
                anchorPagePoint = nil
            }
            if let documentView, documentView.bounds.width > 0, documentView.bounds.height > 0 {
                let centerInDoc = documentView.convert(centerInSelf, from: self)
                fallbackNormalizedCenter = CGPoint(
                    x: centerInDoc.x / documentView.bounds.width,
                    y: centerInDoc.y / documentView.bounds.height
                )
            } else {
                fallbackNormalizedCenter = nil
            }
        }

        if isReduceMotionEnabled || duration <= 0 || abs(targetScale - currentScale) <= 0.001 {
            stopZoomTimers()
            zoomAnimation = nil
            scaleFactor = targetScale
            recenterZoomAnchor(
                page: anchorPage,
                pagePoint: anchorPagePoint,
                fallbackNormalizedCenter: fallbackNormalizedCenter
            )
            return
        }

        zoomAnimation = ZoomAnimationState(
            startScale: currentScale,
            targetScale: targetScale,
            startTime: CACurrentMediaTime(),
            duration: duration,
            anchorPage: anchorPage,
            anchorPagePoint: anchorPagePoint,
            fallbackNormalizedCenter: fallbackNormalizedCenter
        )
        startZoomDriverIfNeeded()
    }

    func stepZoomAnimation(at now: CFTimeInterval = CACurrentMediaTime()) {
        guard let state = zoomAnimation else {
            stopZoomTimers()
            return
        }
        let elapsed = max(0, now - state.startTime)
        let progress = min(1.0, elapsed / max(state.duration, 1e-4))
        // Smooth cubic ease-out matching ReaderMotion's snappy deceleration.
        let eased = 1.0 - pow(1.0 - progress, 3.0)
        let nextScale = state.startScale + (state.targetScale - state.startScale) * CGFloat(eased)

        scaleFactor = nextScale
        recenterZoomAnchor(
            page: state.anchorPage,
            pagePoint: state.anchorPagePoint,
            fallbackNormalizedCenter: state.fallbackNormalizedCenter
        )

        if progress >= 1.0 {
            stopZoomTimers()
            zoomAnimation = nil
            scaleFactor = state.targetScale
            recenterZoomAnchor(
                page: state.anchorPage,
                pagePoint: state.anchorPagePoint,
                fallbackNormalizedCenter: state.fallbackNormalizedCenter
            )
        }
    }

    func cancelZoomAnimation() {
        guard zoomAnimation != nil || zoomDisplayLink != nil || zoomFallbackTimer != nil else { return }
        stopZoomTimers()
        zoomAnimation = nil
    }

    private func recenterZoomAnchor(
        page: PDFPage?,
        pagePoint: CGPoint?,
        fallbackNormalizedCenter: CGPoint?
    ) {
        if let page, let pagePoint,
           let origin = centeredOrigin(forPagePoint: pagePoint, on: page) {
            applyScrollOrigin(origin)
            return
        }
        guard let documentView, let normalized = fallbackNormalizedCenter else { return }
        let visibleSize = documentView.enclosingScrollView?.contentView.bounds.size
            ?? documentView.visibleRect.size
        let targetInDoc = CGPoint(
            x: normalized.x * documentView.bounds.width,
            y: normalized.y * documentView.bounds.height
        )
        let targetY: CGFloat
        if documentView.isFlipped {
            targetY = targetInDoc.y - (visibleSize.height + topContentInset) / 2
        } else {
            targetY = targetInDoc.y - (visibleSize.height - topContentInset) / 2
        }
        applyScrollOrigin(
            constrainedScrollOrigin(CGPoint(x: targetInDoc.x - visibleSize.width / 2, y: targetY))
        )
    }

    private func startZoomDriverIfNeeded() {
        guard zoomDisplayLink == nil && zoomFallbackTimer == nil else { return }
        if window != nil {
            let proxy = DisplayLinkProxy { [weak self] now in
                self?.stepZoomAnimation(at: now)
            }
            let link = displayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
            link.add(to: .main, forMode: .common)
            zoomDisplayLink = link
        } else {
            let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.stepZoomAnimation()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            zoomFallbackTimer = timer
        }
    }

    private func stopZoomTimers() {
        zoomDisplayLink?.invalidate()
        zoomDisplayLink = nil
        zoomFallbackTimer?.invalidate()
        zoomFallbackTimer = nil
    }

    func cancelPendingHoverPresentation() {
        interactionController.cancelPendingHoverPresentation()
    }

    func mouseIsInsideAnnotation(_ annotationID: UUID, at screenPoint: CGPoint) -> Bool {
        guard let window else { return false }
        let windowPoint = window.convertPoint(fromScreen: screenPoint)
        let viewPoint = convert(windowPoint, from: nil)
        return annotationTarget(at: viewPoint)?.annotation.id == annotationID
    }

    /// ID of the comment-bearing annotation under a screen point, if any.
    /// Hovering such an annotation will present (or crossfade to) its preview.
    func commentableAnnotationID(at screenPoint: CGPoint) -> UUID? {
        guard let window else { return nil }
        let windowPoint = window.convertPoint(fromScreen: screenPoint)
        let viewPoint = convert(windowPoint, from: nil)
        guard let target = annotationTarget(at: viewPoint),
              target.annotation.hasCommentText else { return nil }
        return target.annotation.id
    }

    /// Acrobat's Insert Text caret snaps to the baseline of the line under the
    /// cursor: the exact click height within the line is ignored, and descenders
    /// must not pull the marker down. Character boxes share one baseline, so the
    /// line baseline is the highest character bottom found along the line.
    func insertionPoint(for pagePoint: CGPoint, on page: PDFPage) -> CGPoint? {
        if let anchorIndex = resolvedCharacterIndex(for: pagePoint, on: page) {
            let anchor = page.characterBounds(at: anchorIndex)
            let baseline = visualBaseline(anchoredAt: anchorIndex, anchor: anchor, on: page)
            return CGPoint(x: pagePoint.x, y: baseline)
        }
        guard let lineSelection = page.selectionForLine(at: pagePoint) else { return nil }
        let lineBounds = lineSelection.bounds(for: page)
        guard lineBounds.width > 0, lineBounds.height > 0,
              lineBounds.insetBy(dx: -4, dy: -4).contains(pagePoint) else {
            return nil
        }

        let probeY = lineBounds.midY
        let clampedX = min(max(pagePoint.x, lineBounds.minX), lineBounds.maxX)
        let maxRadius = max(24, lineBounds.width)
        var distance: CGFloat = 0
        while distance <= maxRadius {
            let candidates = distance == 0 ? [clampedX] : [clampedX - distance, clampedX + distance]
            for x in candidates {
                let probePoint = CGPoint(x: min(max(x, lineBounds.minX), lineBounds.maxX), y: probeY)
                let index = page.characterIndex(at: probePoint)
                guard index != NSNotFound else { continue }
                let anchor = page.characterBounds(at: index)
                guard anchor.width > 0, anchor.height > 0 else { continue }
                let baseline = visualBaseline(anchoredAt: index, anchor: anchor, on: page)
                return CGPoint(x: pagePoint.x, y: baseline)
            }
            distance += 6
        }
        return CGPoint(x: pagePoint.x, y: lineBounds.minY)
    }

    private func resolvedCharacterIndex(for pagePoint: CGPoint, on page: PDFPage) -> Int? {
        let index = page.characterIndex(at: pagePoint)
        guard index != NSNotFound else { return nil }
        let bounds = page.characterBounds(at: index)
        guard bounds.width > 0, bounds.height > 0,
              bounds.insetBy(dx: -4, dy: -4).contains(pagePoint) else {
            return nil
        }
        return index
    }

    private func visualBaseline(anchoredAt characterIndex: Int, anchor: CGRect, on page: PDFPage) -> CGFloat {
        let text = page.string ?? ""
        let span = 80
        let firstIndex = max(0, characterIndex - span)
        let lastIndex = min(max(0, text.count - 1), characterIndex + span)
        var samples: [(minY: CGFloat, height: CGFloat)] = []
        var maxHeight: CGFloat = 0

        for index in firstIndex...lastIndex {
            let bounds = page.characterBounds(at: index)
            guard bounds.width > 0, bounds.height > 0 else { continue }
            // Keep only characters on the same visual line as the anchor.
            let verticalOverlap = min(anchor.maxY, bounds.maxY) - max(anchor.minY, bounds.minY)
            guard verticalOverlap > 0 else { continue }
            samples.append((bounds.minY, bounds.height))
            maxHeight = max(maxHeight, bounds.height)
        }

        let fullBodyMinYs = samples
            .filter { $0.height >= maxHeight * 0.55 }
            .map(\.minY)
            .sorted()
        guard !fullBodyMinYs.isEmpty else { return anchor.minY }
        let index = min(fullBodyMinYs.count - 1, (fullBodyMinYs.count * 3) / 4)
        return fullBodyMinYs[index]
    }

    private func isOverText(on page: PDFPage, at pagePoint: CGPoint) -> Bool {
        let pageID = ObjectIdentifier(page)
        let now = CACurrentMediaTime()
        if let cached = lastTextProbe,
           cached.pageID == pageID {
            let dx = pagePoint.x - cached.pagePoint.x
            let dy = pagePoint.y - cached.pagePoint.y
            let distSq = dx * dx + dy * dy
            if distSq <= 1.0 || (distSq <= 4.0 && now - cached.timestamp < 0.016) {
                return cached.isOverText
            }
        }

        let result: Bool
        let characterIndex = page.characterIndex(at: pagePoint)
        if characterIndex != NSNotFound && page.characterBounds(at: characterIndex).insetBy(dx: -0.5, dy: -0.5).contains(pagePoint) {
            result = true
        } else if let lineSelection = page.selectionForLine(at: pagePoint) {
            if lineSelection.bounds(for: page).insetBy(dx: -1, dy: -1).contains(pagePoint) {
                result = true
            } else if let wordSelection = page.selectionForWord(at: pagePoint),
                      wordSelection.bounds(for: page).insetBy(dx: -1, dy: -1).contains(pagePoint) {
                result = true
            } else {
                result = false
            }
        } else {
            result = false
        }

        lastTextProbe = (pageID: pageID, pagePoint: pagePoint, isOverText: result, timestamp: now)
        return result
    }

    func liveAnnotation(id: UUID, fallback: Annotation) -> Annotation {
        liveAnnotationIfPresent(id: id) ?? fallback
    }

    private func liveAnnotationIfPresent(id: UUID) -> Annotation? {
        overlayAnnotations.values.joined().first(where: { $0.id == id })
    }

    private func annotationTarget(at viewPoint: CGPoint) -> (annotation: Annotation, page: PDFPage)? {
        guard let page = page(for: viewPoint, nearest: false) else { return nil }
        let pagePoint = convert(viewPoint, to: page)
        return annotationTarget(on: page, at: pagePoint)
    }

    private func annotationTarget(
        on page: PDFPage,
        at pagePoint: CGPoint
    ) -> (annotation: Annotation, page: PDFPage)? {
        guard let document,
              let pageIndex = document.validPageIndex(for: page) else { return nil }
        guard let annotation = overlayAnnotations[pageIndex]?.last(where: {
            AnnotationOverlayRenderer.contains(pagePoint, in: $0)
        }) else { return nil }
        return (annotation, page)
    }

    private func reconcileAnnotationInteraction() {
        let availableIDs = Set(overlayAnnotations.values.joined().map(\.id))
        interactionController.reconcile(availableAnnotationIDs: availableIDs)
        popoverCoordinator.reconcile(availableAnnotationIDs: availableIDs)
    }

    private func addMenuItem(_ title: String, action: Selector, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
    }

    @discardableResult
    func createMarkupFromActiveSelection(kind: Annotation.Kind) -> Bool {
        guard let selection = markupSelection() else { return false }
        onCreateMarkupRequest?(kind, selection)
        clearSelection()
        return true
    }

    // Selection commands never arm a persistent tool. Choosing a tool remains
    // a separate menu/toolbar action, even when there is no selected text.
    @objc func applyHighlightToSelection(_ sender: Any?) {
        createMarkupFromActiveSelection(kind: .highlight)
    }

    @objc func applyUnderlineToSelection(_ sender: Any?) {
        createMarkupFromActiveSelection(kind: .underline)
    }

    @objc func applyStrikethroughToSelection(_ sender: Any?) {
        createMarkupFromActiveSelection(kind: .strikeout)
    }

    @objc func highlightSelection(_ sender: Any?) {
        if !createMarkupFromActiveSelection(kind: .highlight) {
            annotationTool = .highlight
            NotificationCenter.default.post(
                name: .annotViewToolDidChange,
                object: self,
                userInfo: ["tool": AnnotationTool.highlight]
            )
        }
    }

    @objc func underlineSelection(_ sender: Any?) {
        if !createMarkupFromActiveSelection(kind: .underline) {
            annotationTool = .underline
            NotificationCenter.default.post(
                name: .annotViewToolDidChange,
                object: self,
                userInfo: ["tool": AnnotationTool.underline]
            )
        }
    }

    @objc func strikeoutSelection(_ sender: Any?) {
        if !createMarkupFromActiveSelection(kind: .strikeout) {
            annotationTool = .strikeout
            NotificationCenter.default.post(
                name: .annotViewToolDidChange,
                object: self,
                userInfo: ["tool": AnnotationTool.strikeout]
            )
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(applyHighlightToSelection(_:)),
             #selector(applyUnderlineToSelection(_:)),
             #selector(applyStrikethroughToSelection(_:)):
            return markupSelection() != nil
        case #selector(highlightSelection(_:)),
             #selector(underlineSelection(_:)),
             #selector(strikeoutSelection(_:)):
            return document != nil
        default:
            return true
        }
    }

}
