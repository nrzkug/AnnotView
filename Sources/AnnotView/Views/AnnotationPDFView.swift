import AppKit
import PDFKit
import QuartzCore

private extension NSEdgeInsets {
    var isZero: Bool { top == 0 && left == 0 && bottom == 0 && right == 0 }
}

/// PDFKit draws only page content; this subclass paints engine-neutral annotations on top.
final class AnnotationPDFView: PDFView, @preconcurrency PDFPageOverlayViewProvider {
    private struct DragState {
        var annotation: Annotation
        let page: PDFPage
        let startViewPoint: CGPoint
        let startBounds: CGRect
        var didMove = false
    }

    /// Inset the scrollable document, never the PDF viewport: page content and
    /// the overlay scroller can extend behind the floating window controls.
    var topContentInset: CGFloat = 0 {
        didSet { if oldValue != topContentInset { applyReaderContentInsets() } }
    }

    var annotationTool: AnnotationTool = .selection {
        didSet {
            guard oldValue != annotationTool else { return }
            window?.invalidateCursorRects(for: self)
            if let kind = annotationTool.markupKind { createMarkupFromActiveSelection(kind: kind) }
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
    private var scrollObservers: [NSObjectProtocol] = []
    private var lastTextProbe: (pageID: ObjectIdentifier, pagePoint: CGPoint, isOverText: Bool, timestamp: CFTimeInterval)?
    private var dragState: DragState?
    private var pendingMarkupClick: (annotation: Annotation, page: PDFPage, startViewPoint: CGPoint)?
    private var didReceiveMouseUpForMarkupClick = false
    private static let annotationDragThreshold: CGFloat = 4
    private static let zoomStepMultiplier: CGFloat = 1.25
    private static let disallowedKeyModifiers: NSEvent.ModifierFlags = [.command, .control, .option]
    private let pageOverlayViews = NSHashTable<AnnotationPageOverlayView>.weakObjects()
    private var hitIndexByPage: [Int: AnnotationSpatialIndex] = [:]

    // MARK: - Smooth Viewport Glide & Zoom State

    var reduceMotionOverride: Bool?
    var isReduceMotionEnabled: Bool { reduceMotionOverride ?? ReaderMotion.systemReduceMotion }
    var onViewportGlideSettled: (@MainActor () -> Void)?
    var onViewportGlideCancelled: (@MainActor () -> Void)?

    private var viewportGlide: CriticallyDampedGlide?
    private var viewportGlideStartTime: CFTimeInterval = 0
    private var viewportGlideCompletion: (@MainActor () -> Void)?
    private let viewportGlideDriver = DisplayLinkDriver()
    var isViewportGlideActive: Bool { viewportGlide != nil }
    var viewportGlideTarget: CGPoint? { viewportGlide?.target }

    private var wheelScrollSpring = WheelScrollSpring()
    private let wheelScrollDriver = DisplayLinkDriver()
    var isWheelScrollActive: Bool { wheelScrollSpring.isMoving }
    var isZoomAnimationActive: Bool { false }

    override init(frame frameRect: NSRect) { super.init(frame: frameRect); disableDocumentAnalysis() }
    required init?(coder: NSCoder) { super.init(coder: coder); disableDocumentAnalysis() }
    override var document: PDFDocument? { didSet { disableDocumentAnalysis() } }

    func disableDocumentAnalysis() {
        for (setter, key) in [
            ("setDocumentAnalysisEnabled:", "documentAnalysisEnabled"),
            ("setFormDetectionEnabled:", "formDetectionEnabled"),
            ("setEnableDataDetectors:", "enableDataDetectors"),
        ] where responds(to: Selector((setter))) {
            setValue(false, forKey: key)
        }
    }

    override func layout() {
        super.layout()
        applyReaderContentInsets()
    }

    func applyReaderContentInsets() {
        guard let scrollView = documentView?.enclosingScrollView else { return }
        let clipView = scrollView.contentView
        if scrollView.automaticallyAdjustsContentInsets { scrollView.automaticallyAdjustsContentInsets = false }
        if clipView.automaticallyAdjustsContentInsets { clipView.automaticallyAdjustsContentInsets = false }
        // Keep NSScrollView insets zero and apply top toolbar clearance on NSClipView so macOS 26/27
        // does not clamp the overlay vertical scroller below the titlebar when the inspector is collapsed.
        if !scrollView.contentInsets.isZero { scrollView.contentInsets = NSEdgeInsets() }
        if !scrollView.scrollerInsets.isZero { scrollView.scrollerInsets = NSEdgeInsets() }
        if clipView.contentInsets.top != topContentInset {
            var insets = clipView.contentInsets
            insets.top = topContentInset
            clipView.contentInsets = insets
        }
        if scrollView.scrollerStyle != .overlay { scrollView.scrollerStyle = .overlay }
    }

    func isWindowDragPoint(_ point: NSPoint) -> Bool {
        guard topContentInset > 0, bounds.contains(point) else { return false }
        let distanceFromTop = isFlipped ? point.y - bounds.minY : bounds.maxY - point.y
        guard distanceFromTop < topContentInset else { return false }
        if let scroller = documentView?.enclosingScrollView?.verticalScroller,
           !scroller.isHidden, convert(scroller.bounds, from: scroller).contains(point) { return false }
        return true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        isWindowDragPoint(convert(point, from: superview)) ? self : super.hitTest(point)
    }

    private var documentScrollView: NSScrollView? { documentView?.enclosingScrollView }
    private func reflectScrollers() { if let sv = documentScrollView { sv.reflectScrolledClipView(sv.contentView) } }
    private func repositionPopoverIfPresented() { if popoverCoordinator.presentedAnnotationID != nil { popoverCoordinator.reposition() } }

    private func forEachAffectedOverlay(_ currentID: (AnnotationPageOverlayView) -> UUID?, nextID: UUID?, apply: (AnnotationPageOverlayView) -> Void) {
        for overlay in pageOverlayViews.allObjects where overlay.containsAnnotation(currentID(overlay)) || overlay.containsAnnotation(nextID) {
            apply(overlay)
        }
    }

    var selectedAnnotationID: UUID? {
        didSet {
            guard oldValue != selectedAnnotationID else { return }
            forEachAffectedOverlay({ _ in oldValue }, nextID: selectedAnnotationID) { $0.selectedAnnotationID = selectedAnnotationID }
        }
    }

    private lazy var popoverCoordinator = AnnotationPopoverCoordinator(hostView: self)
    private lazy var interactionController: AnnotationInteractionController = AnnotationInteractionController(
        onHoveredAnnotationChanged: { [weak self] id in
            self?.forEachAffectedOverlay(\.hoveredAnnotationID, nextID: id) { $0.hoveredAnnotationID = id }
        },
        onTransientAnnotationChanged: { [weak self] id in
            guard let self else { return }
            let alpha = interactionController.transientOpacity
            forEachAffectedOverlay(\.transientAnnotationID, nextID: id) {
                $0.transientHighlightAlpha = alpha; $0.transientAnnotationID = id
            }
        },
        onTransientOpacityChanged: { [weak self] opacity in
            guard let self, let id = interactionController.transientAnnotationID else { return }
            forEachAffectedOverlay({ _ in nil }, nextID: id) { $0.transientHighlightAlpha = opacity }
        }
    )

    func updateOverlayAnnotations(_ next: [Int: [Annotation]], revision: Int?) {
        if let revision, revision == lastAnnotationsRevision { return }
        if revision == nil, Self.hasIdenticalAnnotationStorage(overlayAnnotations, next) { return }
        lastAnnotationsRevision = revision
        overlayAnnotations = next
    }

    private static func hasIdenticalAnnotationStorage(_ lhs: [Int: [Annotation]], _ rhs: [Int: [Annotation]]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (pageIndex, l) in lhs {
            guard let r = rhs[pageIndex], l.count == r.count else { return false }
            if !l.isEmpty && l.withUnsafeBufferPointer({ lb in r.withUnsafeBufferPointer { lb.baseAddress != $0.baseAddress } }) {
                return false
            }
        }
        return true
    }

    var overlayAnnotations: [Int: [Annotation]] = [:] {
        didSet {
            guard oldValue != overlayAnnotations else { return }
            hitIndexByPage.removeAll(keepingCapacity: true)
            for overlay in pageOverlayViews.allObjects {
                let next = overlayAnnotations[overlay.pageIndex] ?? []
                if overlay.annotations != next { overlay.annotations = next }
            }
            let availableIDs = Set(overlayAnnotations.values.joined().map(\.id))
            interactionController.reconcile(availableAnnotationIDs: availableIDs)
            popoverCoordinator.reconcile(availableAnnotationIDs: availableIDs)
        }
    }

    private func cancelActiveMotion() { cancelViewportGlide(); cancelWheelScroll(); cancelZoomAnimation() }

    func resetAnnotationInteraction() {
        dragState = nil; pendingMarkupClick = nil; lastTextProbe = nil
        cancelActiveMotion(); interactionController.reset(); popoverCoordinator.reset()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { cancelActiveMotion() }
        super.viewWillMove(toWindow: newWindow)
    }

    private func clearScrollObservers() {
        scrollObservers.forEach { NotificationCenter.default.removeObserver($0) }
        scrollObservers.removeAll()
    }

    func stopObservingDocumentScrolling() { cancelActiveMotion(); clearScrollObservers(); observedClipView = nil }

    func observeDocumentScrolling() {
        guard let scrollView = documentScrollView else { return }
        let clipView = scrollView.contentView
        guard observedClipView !== clipView else { return }
        clearScrollObservers(); observedClipView = clipView; clipView.postsBoundsChangedNotifications = true
        let handleScroll: @Sendable (Notification) -> Void = { [weak self] _ in
            runOnMainActor { [weak self] in
                guard let self, !self.isViewportGlideActive else { return }
                self.repositionPopoverIfPresented()
            }
        }
        scrollObservers = [
            (NSView.boundsDidChangeNotification, clipView as AnyObject),
            (NSScrollView.didLiveScrollNotification, scrollView as AnyObject),
            (NSScrollView.didEndLiveScrollNotification, scrollView as AnyObject),
        ].map { NotificationCenter.default.addObserver(forName: $0.0, object: $0.1, queue: nil, using: handleScroll) }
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
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        mouseTrackingArea = area
    }

    override func cursorUpdate(with event: NSEvent) {
        let viewPoint = convert(event.locationInWindow, from: nil)
        guard visibleRect.contains(viewPoint) else { return }
        cursor(at: viewPoint).set()
    }

    func cursor(at viewPoint: CGPoint) -> NSCursor {
        let page = page(for: viewPoint, nearest: false)
        return cursor(at: viewPoint, page: page, pagePoint: page.map { convert(viewPoint, to: $0) })
    }

    private func cursor(
        at viewPoint: CGPoint,
        page: PDFPage?,
        pagePoint: CGPoint?,
        precomputedTarget: ((annotation: Annotation, page: PDFPage)?)? = nil
    ) -> NSCursor {
        if isWindowDragPoint(viewPoint) { return .arrow }
        let target = precomputedTarget ?? page.flatMap { p in pagePoint.flatMap { annotationTarget(on: p, at: $0) } }
        if annotationTool == .note, target == nil { return .crosshair }
        if let page, let pagePoint, isOverText(on: page, at: pagePoint) { return .iBeam }
        return target != nil ? .pointingHand : .arrow
    }

    override func keyDown(with event: NSEvent) {
        if (event.keyCode == 51 || event.keyCode == 117),
           event.modifierFlags.intersection(Self.disallowedKeyModifiers).isEmpty,
           let id = selectedAnnotationID,
           let annotation = liveAnnotationIfPresent(id: id) {
            deleteAnnotation(annotation)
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
            present: { [weak self] a, p in self?.handleAnnotationPresentation(a, on: p, request: .hover) }
        )
        cursor(at: viewPoint, page: page, pagePoint: pagePoint, precomputedTarget: .some(target)).set()
    }

    override func mouseExited(with event: NSEvent) {
        interactionController.clearHover()
    }

    override func scrollWheel(with event: NSEvent) {
        cancelViewportGlide()
        if handleDiscreteWheelScroll(event) { return }
        cancelWheelScroll()
        super.scrollWheel(with: event)
        repositionPopoverIfPresented()
    }

    override func magnify(with event: NSEvent) { cancelActiveMotion(); super.magnify(with: event) }

    override func mouseDown(with event: NSEvent) {
        let viewPoint = convert(event.locationInWindow, from: nil)
        suppressesMarkupOnMouseUp = false
        if isWindowDragPoint(viewPoint), let window {
            suppressesMarkupOnMouseUp = true; interactionController.clearHover(); window.performDrag(with: event)
            return
        }
        cancelViewportGlide(); cancelWheelScroll()
        if let target = annotationTarget(at: viewPoint) {
            interactionController.cancelPendingHoverPresentation()
            if target.annotation.kind.isMarkup {
                pendingMarkupClick = (target.annotation, target.page, viewPoint); didReceiveMouseUpForMarkupClick = false
                clearSelection(); super.mouseDown(with: event)
                if let pending = pendingMarkupClick, !didReceiveMouseUpForMarkupClick, NSApp.currentEvent?.type == .leftMouseUp {
                    pendingMarkupClick = nil; finalizeMarkupClickOrSelection(pending)
                }
                return
            }
            suppressesMarkupOnMouseUp = true
            onSelectAnnotationRequest?(target.annotation.id)
            if target.annotation.kind == .note {
                dragState = DragState(annotation: target.annotation, page: target.page, startViewPoint: viewPoint, startBounds: target.annotation.bounds)
            }
            handleAnnotationPresentation(target.annotation, on: target.page, request: .documentClick)
            return
        }
        if (annotationTool == .note || annotationTool == .insertText),
           let location = pagePoint(at: viewPoint), let page = document?.page(at: location.pageIndex) {
            suppressesMarkupOnMouseUp = true; popoverCoordinator.dismiss(); onDeselectAnnotationRequest?()
            if annotationTool == .note { onCreateNoteRequest?(location) }
            else if let point = insertionPoint(for: location.point, on: page) {
                onCreateInsertTextRequest?(PDFPagePoint(pageIndex: location.pageIndex, point: point))
            }
            return
        }
        popoverCoordinator.dismiss(); onDeselectAnnotationRequest?(); super.mouseDown(with: event)
    }

    private func exceededDragThreshold(from start: CGPoint, to current: CGPoint) -> Bool {
        hypot(current.x - start.x, current.y - start.y) >= Self.annotationDragThreshold
    }

    override func mouseDragged(with event: NSEvent) {
        cancelViewportGlide()
        let viewPoint = convert(event.locationInWindow, from: nil)
        if let pending = pendingMarkupClick {
            if exceededDragThreshold(from: pending.startViewPoint, to: viewPoint) { popoverCoordinator.dismiss() }
            super.mouseDragged(with: event)
            return
        }
        guard var drag = dragState else { super.mouseDragged(with: event); return }
        if !drag.didMove {
            guard exceededDragThreshold(from: drag.startViewPoint, to: viewPoint) else { return }
            drag.didMove = true; dragState = drag; popoverCoordinator.dismiss()
        }
        updateDrag(to: viewPoint)
    }

    override func mouseUp(with event: NSEvent) {
        if let pending = pendingMarkupClick {
            didReceiveMouseUpForMarkupClick = true; pendingMarkupClick = nil
            super.mouseUp(with: event); finalizeMarkupClickOrSelection(pending)
            return
        }
        if let drag = dragState {
            dragState = nil
            if drag.didMove { onMoveAnnotationRequest?(drag.annotation, drag.annotation.bounds) }
            return
        }
        super.mouseUp(with: event)
        if !suppressesMarkupOnMouseUp, let kind = annotationTool.markupKind { createMarkupFromActiveSelection(kind: kind) }
    }

    private func finalizeMarkupClickOrSelection(_ pending: (annotation: Annotation, page: PDFPage, startViewPoint: CGPoint)) {
        if let selected = currentSelection?.string, !selected.isEmpty {
            popoverCoordinator.dismiss()
            onDeselectAnnotationRequest?()
            if let kind = annotationTool.markupKind { createMarkupFromActiveSelection(kind: kind) }
        } else {
            onSelectAnnotationRequest?(pending.annotation.id)
            handleAnnotationPresentation(pending.annotation, on: pending.page, request: .documentClick)
        }
    }

    private func updateDrag(to viewPoint: CGPoint) {
        guard var drag = dragState else { return }
        let pagePoint = convert(viewPoint, to: drag.page)
        let startPagePoint = convert(drag.startViewPoint, to: drag.page)
        drag.annotation.bounds = Self.clampedBounds(
            drag.startBounds.offsetBy(dx: pagePoint.x - startPagePoint.x, dy: pagePoint.y - startPagePoint.y),
            within: drag.page.bounds(for: displayBox)
        )
        var pageAnnotations = overlayAnnotations[drag.annotation.pageIndex] ?? []
        if let index = pageAnnotations.firstIndex(where: { $0.id == drag.annotation.id }) {
            pageAnnotations[index] = drag.annotation
            overlayAnnotations[drag.annotation.pageIndex] = pageAnnotations
        }
        dragState = drag
    }

    static func clampedBounds(_ rect: CGRect, within pageBounds: CGRect) -> CGRect {
        CGRect(
            x: min(max(rect.origin.x, pageBounds.minX), max(pageBounds.minX, pageBounds.maxX - rect.width)),
            y: min(max(rect.origin.y, pageBounds.minY), max(pageBounds.minY, pageBounds.maxY - rect.height)),
            width: rect.width,
            height: rect.height
        )
    }

    // MARK: - Context Menu & Selection Markup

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
                Task { @MainActor [weak self] in _ = await self?.onUpdateStatus?(target, status) }
            }
            let statusItem = NSMenuItem(title: "Set Status", action: nil, keyEquivalent: "")
            statusItem.submenu = AnnotationStatusMenu.make(selection: annotation.status, includeAll: false, target: contextMenuStatusTarget)
            menu.addItem(statusItem)
            menu.addItem(.separator())
            addMenuItem("Delete Annotation", action: #selector(deleteAnnotationFromMenu(_:)), to: menu)
            return menu
        }
        contextMenuPagePoint = pagePoint(at: viewPoint)
        if markupSelection() != nil {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            addMenuItem("Add Highlight", action: #selector(highlightSelection(_:)), to: menu)
            addMenuItem("Add Underline", action: #selector(underlineSelection(_:)), to: menu)
            addMenuItem("Add Strikethrough", action: #selector(strikeoutSelection(_:)), to: menu)
        } else if let contextMenuPagePoint {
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
              let pageIndex = document?.validPageIndex(for: page) else { return nil }
        return PDFPagePoint(pageIndex: pageIndex, point: convert(viewPoint, to: page))
    }

    func markupSelection() -> PDFMarkupSelection? {
        guard let document, let selection = currentSelection else { return nil }
        var quadsByPage: [Int: [PDFMarkupQuad]] = [:]
        func appendQuads(from selections: [PDFSelection]) {
            for sel in selections {
                for page in sel.pages {
                    let b = sel.bounds(for: page)
                    guard b.width > 0.01, b.height > 0.01, let pageIndex = document.validPageIndex(for: page) else { continue }
                    quadsByPage[pageIndex, default: []].append(PDFMarkupQuad(
                        topLeft: CGPoint(x: b.minX, y: b.maxY), topRight: CGPoint(x: b.maxX, y: b.maxY),
                        bottomLeft: CGPoint(x: b.minX, y: b.minY), bottomRight: CGPoint(x: b.maxX, y: b.minY)
                    ))
                }
            }
        }
        appendQuads(from: selection.selectionsByLine())
        if quadsByPage.isEmpty { appendQuads(from: [selection]) }
        let pages = quadsByPage.keys.sorted().map { PDFMarkupPageSelection(pageIndex: $0, quads: quadsByPage[$0] ?? []) }
        return pages.isEmpty ? nil : PDFMarkupSelection(pages: pages, selectedText: selection.string ?? "")
    }

    @objc private func addNoteFromMenu(_ sender: Any?) {
        if let location = contextMenuPagePoint { onCreateNoteRequest?(location) }
    }

    @objc private func addInsertTextFromMenu(_ sender: Any?) {
        guard let location = contextMenuPagePoint,
              let page = document?.page(at: location.pageIndex),
              let point = insertionPoint(for: location.point, on: page) else { return }
        onCreateInsertTextRequest?(PDFPagePoint(pageIndex: location.pageIndex, point: point))
    }

    @objc private func copyAnnotationCommentFromMenu(_ sender: Any?) {
        if let text = contextMenuAnnotation?.contents?.trimmedNilIfEmpty { NSPasteboard.copyString(text) }
    }

    @objc private func editAnnotationFromMenu(_ sender: Any?) {
        guard let annotation = contextMenuAnnotation, let page = document?.page(at: annotation.pageIndex) else { return }
        handleAnnotationPresentation(annotation, on: page, request: .explicitEdit)
    }

    @objc private func deleteAnnotationFromMenu(_ sender: Any?) {
        if let annotation = contextMenuAnnotation { deleteAnnotation(annotation) }
    }

    private func deleteAnnotation(_ annotation: Annotation) {
        Task { @MainActor [weak self] in
            if await self?.onDeleteAnnotation?(annotation) == true {
                self?.popoverCoordinator.dismiss(for: annotation.id)
            }
        }
    }

    func handleAnnotationPresentation(_ annotation: Annotation, on page: PDFPage, request: AnnotationPresentationRequest) {
        popoverCoordinator.handle(annotation, on: page, request: request)
    }

    func flashTextRange(for annotation: Annotation) { interactionController.flash(annotation) }

    // MARK: - Interruptible Lens-Pull Viewport Glide

    static let maxDirectGlideMultiplier: CGFloat = 1.6
    static let farJumpApproachMultiplier: CGFloat = 0.85

    static func adjustedGlideStart(from currentOrigin: CGPoint, to targetOrigin: CGPoint, viewportHeight: CGFloat) -> CGPoint {
        guard viewportHeight > 0 else { return currentOrigin }
        let distance = hypot(targetOrigin.x - currentOrigin.x, targetOrigin.y - currentOrigin.y)
        guard distance > viewportHeight * maxDirectGlideMultiplier, distance > 0 else { return currentOrigin }
        let approach = viewportHeight * farJumpApproachMultiplier
        return CGPoint(
            x: targetOrigin.x + (currentOrigin.x - targetOrigin.x) / distance * approach,
            y: targetOrigin.y + (currentOrigin.y - targetOrigin.y) / distance * approach
        )
    }

    static func glideDuration(forDistance distance: CGFloat, viewportHeight: CGFloat) -> TimeInterval {
        guard viewportHeight > 0 else { return ReaderMotion.panel }
        let ratio = min(1, max(0, Double(distance / (viewportHeight * 1.5))))
        return ReaderMotion.normal + (ReaderMotion.panel - ReaderMotion.normal) * ratio
    }

    private func ensureDocumentLayoutIfNeeded() {
        if documentView == nil || documentView?.bounds.isEmpty == true {
            layoutDocumentView()
            layoutSubtreeIfNeeded()
        }
    }

    private var visibleContentSize: CGSize {
        documentView?.enclosingScrollView?.contentView.bounds.size ?? documentView?.visibleRect.size ?? .zero
    }

    private func constrainedScrollOrigin(_ desired: CGPoint) -> CGPoint {
        guard let documentView else { return desired }
        if let clipView = documentView.enclosingScrollView?.contentView {
            return clipView.constrainBoundsRect(NSRect(origin: desired, size: clipView.bounds.size)).origin
        }
        let visible = documentView.visibleRect.size
        return CGPoint(
            x: min(max(0, desired.x), max(0, documentView.bounds.width - visible.width)),
            y: min(max(0, desired.y), max(0, documentView.bounds.height - visible.height))
        )
    }

    private func applyScrollOrigin(_ origin: CGPoint, reflectScrollers: Bool = true) {
        guard let documentView else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if let scrollView = documentView.enclosingScrollView {
            scrollView.contentView.setBoundsOrigin(origin)
            if reflectScrollers { scrollView.reflectScrolledClipView(scrollView.contentView) }
        } else {
            documentView.scroll(origin)
        }
    }

    private func currentScrollOrigin() -> CGPoint {
        documentView?.enclosingScrollView?.contentView.bounds.origin ?? documentView?.visibleRect.origin ?? .zero
    }

    private func centeredScrollOrigin(forDocumentPoint point: CGPoint, in documentView: NSView) -> CGPoint {
        let visible = visibleContentSize
        let yOffset = documentView.isFlipped ? (visible.height + topContentInset) / 2 : (visible.height - topContentInset) / 2
        return constrainedScrollOrigin(CGPoint(x: point.x - visible.width / 2, y: point.y - yOffset))
    }

    private func centeredOrigin(forPagePoint pagePoint: CGPoint, on page: PDFPage) -> CGPoint? {
        ensureDocumentLayoutIfNeeded()
        guard let documentView else { return nil }
        let pt = documentView.convert(convert(pagePoint, from: page), from: self)
        guard pt.x.isFinite, pt.y.isFinite else { return nil }
        return centeredScrollOrigin(forDocumentPoint: pt, in: documentView)
    }

    private func pageTopOrigin(for page: PDFPage) -> CGPoint? {
        ensureDocumentLayoutIfNeeded()
        guard let documentView else { return nil }
        let b = page.bounds(for: displayBox)
        let tl = documentView.convert(convert(CGPoint(x: b.minX, y: b.maxY), from: page), from: self)
        let br = documentView.convert(convert(CGPoint(x: b.maxX, y: b.minY), from: page), from: self)
        guard tl.x.isFinite, tl.y.isFinite, br.x.isFinite, br.y.isFinite else { return nil }
        let visible = visibleContentSize
        let targetY = documentView.isFlipped
            ? min(tl.y, br.y) - topContentInset
            : max(tl.y, br.y) - (visible.height - topContentInset)
        return constrainedScrollOrigin(CGPoint(x: (tl.x + br.x) / 2 - visible.width / 2, y: targetY))
    }

    private func clearViewportGlideState() {
        viewportGlideDriver.stop(); viewportGlide = nil; viewportGlideCompletion = nil
    }

    func glideViewport(to rawTarget: CGPoint, duration: TimeInterval? = nil, completion: @escaping @MainActor () -> Void = {}) {
        cancelWheelScroll()
        let targetOrigin = constrainedScrollOrigin(rawTarget), currentOrigin = currentScrollOrigin()
        let viewportHeight = documentScrollView?.contentView.bounds.height ?? documentView?.visibleRect.height ?? bounds.height
        let distance = hypot(targetOrigin.x - currentOrigin.x, targetOrigin.y - currentOrigin.y)

        if isReduceMotionEnabled || distance <= CGFloat(ViewportGlideMath.positionTolerance) {
            clearViewportGlideState(); applyScrollOrigin(targetOrigin); completion(); onViewportGlideSettled?()
            return
        }
        let now = CACurrentMediaTime()
        let maxDirect = max(viewportHeight, 1) * Self.maxDirectGlideMultiplier

        if var active = viewportGlide, viewportHeight <= 0 || distance <= maxDirect {
            let resolved = duration ?? Self.glideDuration(forDistance: distance, viewportHeight: viewportHeight)
            active.retarget(to: targetOrigin, at: max(0, now - viewportGlideStartTime), duration: resolved)
            viewportGlide = active
        } else {
            var startOrigin = currentOrigin
            if viewportHeight > 0, distance > maxDirect {
                startOrigin = constrainedScrollOrigin(Self.adjustedGlideStart(from: currentOrigin, to: targetOrigin, viewportHeight: viewportHeight))
                applyScrollOrigin(startOrigin, reflectScrollers: false)
            }
            let effective = hypot(targetOrigin.x - startOrigin.x, targetOrigin.y - startOrigin.y)
            let resolved = duration ?? Self.glideDuration(forDistance: effective, viewportHeight: viewportHeight)
            viewportGlide = CriticallyDampedGlide(from: startOrigin, to: targetOrigin, velocity: .zero, duration: resolved)
        }
        viewportGlideStartTime = now; viewportGlideCompletion = completion
        viewportGlideDriver.start(in: self) { [weak self] now in self?.stepViewportGlide(at: now) }
    }

    func stepViewportGlide(at now: CFTimeInterval = CACurrentMediaTime()) {
        guard let glide = viewportGlide else { viewportGlideDriver.stop(); return }
        let sample = glide.sample(at: max(0, now - viewportGlideStartTime))
        let targetOrigin = constrainedScrollOrigin(sample.point)
        if sample.isFinished {
            let completion = viewportGlideCompletion
            clearViewportGlideState()
            applyScrollOrigin(targetOrigin, reflectScrollers: true)
            popoverCoordinator.reposition()
            completion?(); onViewportGlideSettled?()
        } else {
            applyScrollOrigin(targetOrigin, reflectScrollers: false)
        }
    }

    func cancelViewportGlide() {
        guard viewportGlide != nil || viewportGlideDriver.isActive else { return }
        clearViewportGlideState(); reflectScrollers(); popoverCoordinator.reposition(); onViewportGlideCancelled?()
    }

    // MARK: - 120Hz Smooth Mouse-Wheel Gliding

    private func handleDiscreteWheelScroll(_ event: NSEvent) -> Bool {
        guard !isReduceMotionEnabled, !event.hasPreciseScrollingDeltas,
              event.phase.isEmpty, event.momentumPhase.isEmpty,
              event.modifierFlags.intersection(Self.disallowedKeyModifiers).isEmpty,
              let scrollView = documentScrollView else { return false }
        var rawDX = event.scrollingDeltaX, rawDY = event.scrollingDeltaY
        if event.modifierFlags.contains(.shift), rawDX == 0 { rawDX = rawDY; rawDY = 0 }
        guard rawDX != 0 || rawDY != 0 else { return false }
        let dx = -rawDX * max(scrollView.horizontalLineScroll, 12)
        let dy = (scrollView.contentView.isFlipped ? -rawDY : rawDY) * max(scrollView.verticalLineScroll, 12)
        enqueueDiscreteWheelDelta(dx: dx, dy: dy, at: CACurrentMediaTime())
        return true
    }

    func enqueueDiscreteWheelDelta(dx: CGFloat, dy: CGFloat, at now: CFTimeInterval = CACurrentMediaTime()) {
        guard dx != 0 || dy != 0 else { return }
        if isReduceMotionEnabled {
            let current = currentScrollOrigin()
            applyScrollOrigin(constrainedScrollOrigin(CGPoint(x: current.x + dx, y: current.y + dy)), reflectScrollers: true)
            repositionPopoverIfPresented()
            return
        }
        wheelScrollSpring.turn(dx: Double(dx), dy: Double(dy), at: now)
        reflectScrollers()
        wheelScrollDriver.start(in: self) { [weak self] now in self?.stepWheelScroll(at: now) }
    }

    func stepWheelScroll(at now: CFTimeInterval = CACurrentMediaTime()) {
        guard wheelScrollSpring.isMoving else { wheelScrollDriver.stop(); return }
        let result = wheelScrollSpring.step(at: now, animate: !isReduceMotionEnabled)
        let current = currentScrollOrigin()
        let clamped = constrainedScrollOrigin(CGPoint(x: current.x + result.delta.x, y: current.y + result.delta.y))
        let didMove = hypot(clamped.x - current.x, clamped.y - current.y) > 0.01

        if !result.isMoving || !didMove {
            wheelScrollSpring.cancel(); wheelScrollDriver.stop()
            if didMove { applyScrollOrigin(clamped, reflectScrollers: true) } else { reflectScrollers() }
        } else {
            applyScrollOrigin(clamped, reflectScrollers: false)
        }
        repositionPopoverIfPresented()
    }

    func cancelWheelScroll() {
        let wasActive = wheelScrollSpring.isMoving || wheelScrollDriver.isActive
        wheelScrollSpring.cancel(); wheelScrollDriver.stop()
        if wasActive { reflectScrollers() }
    }

    private func preparePagesAround(_ page: PDFPage) {
        PDFKitDocumentBuilder.preparePage(page)
        guard let document, let index = document.validPageIndex(for: page) else { return }
        for neighbor in [index - 1, index + 1] where neighbor >= 0 && neighbor < document.pageCount {
            if let adjacent = document.page(at: neighbor) { PDFKitDocumentBuilder.preparePage(adjacent) }
        }
    }

    func center(annotation: Annotation, on page: PDFPage, completion: @escaping @MainActor () -> Void = {}) {
        preparePagesAround(page)
        let anchor = AnnotationOverlayRenderer.anchorBounds(for: annotation)
        let rect = anchor.isEmpty ? annotation.bounds : anchor
        let pageCenter = CGPoint(x: rect.midX, y: rect.midY)
        if let targetOrigin = centeredOrigin(forPagePoint: pageCenter, on: page) {
            let current = currentScrollOrigin()
            if !isReduceMotionEnabled,
               hypot(targetOrigin.x - current.x, targetOrigin.y - current.y) > CGFloat(ViewportGlideMath.positionTolerance) {
                popoverCoordinator.dismissPreviewIfDifferent(from: annotation.id)
            }
            glideViewport(to: targetOrigin, completion: completion)
            return
        }
        go(to: page)
        layoutDocumentView()
        layoutSubtreeIfNeeded()
        if let targetOrigin = centeredOrigin(forPagePoint: pageCenter, on: page) { applyScrollOrigin(targetOrigin) }
        completion()
        onViewportGlideSettled?()
    }

    func glideToPageTop(_ page: PDFPage, completion: @escaping @MainActor () -> Void = {}) {
        preparePagesAround(page)
        if let targetOrigin = pageTopOrigin(for: page) {
            glideViewport(to: targetOrigin, completion: completion)
            return
        }
        go(to: PDFDestination(page: page, at: CGPoint(x: 0, y: page.bounds(for: displayBox).maxY)))
        completion()
        onViewportGlideSettled?()
    }

    func focus(searchSelection: PDFSelection) {
        if let page = searchSelection.pages.first {
            preparePagesAround(page)
            let b = searchSelection.bounds(for: page)
            if (b.width > 0 || b.height > 0),
               let targetOrigin = centeredOrigin(forPagePoint: CGPoint(x: b.midX, y: b.midY), on: page) {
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

    private var effectiveMinScaleFactor: CGFloat { minScaleFactor > 0 ? max(minScaleFactor, 0.1) : 0.25 }
    private var effectiveMaxScaleFactor: CGFloat { maxScaleFactor > effectiveMinScaleFactor ? min(maxScaleFactor, 10) : 8 }
    private func clampedScaleFactor(_ scale: CGFloat) -> CGFloat { min(max(scale, effectiveMinScaleFactor), effectiveMaxScaleFactor) }

    func fitWidthScaleFactor() -> CGFloat? {
        guard let page = currentPage ?? document?.page(at: 0) else { return nil }
        let pageWidth = page.bounds(for: displayBox).width
        guard pageWidth > 0 else { return nil }
        let scrollWidth = documentView?.enclosingScrollView?.contentSize.width ?? bounds.width
        return clampedScaleFactor(max(1, scrollWidth - 24) / pageWidth)
    }

    func animatedZoomIn() { animateScaleFactor(to: scaleFactor * Self.zoomStepMultiplier) }
    func animatedZoomOut() { animateScaleFactor(to: scaleFactor / Self.zoomStepMultiplier) }
    func animatedZoomActualSize() { animateScaleFactor(to: 1) }
    func animatedZoomFitPage() {
        let fitted = scaleFactorForSizeToFit
        if fitted.isFinite, fitted > 0 { animateScaleFactor(to: fitted) }
    }
    func animatedZoomFitWidth() {
        if let fitted = fitWidthScaleFactor(), fitted.isFinite, fitted > 0 { animateScaleFactor(to: fitted) }
    }

    func animateScaleFactor(to rawTargetScale: CGFloat, duration: TimeInterval = ReaderMotion.normal) {
        guard rawTargetScale.isFinite, rawTargetScale > 0 else { return }
        autoScales = false
        cancelViewportGlide()
        cancelWheelScroll()

        let targetScale = clampedScaleFactor(rawTargetScale)
        let currentScale = scaleFactor
        let centerY = isFlipped ? (bounds.minY + topContentInset + bounds.maxY) / 2 : (bounds.minY + bounds.maxY - topContentInset) / 2
        let centerInSelf = CGPoint(x: bounds.midX, y: centerY)
        let anchorPage = page(for: centerInSelf, nearest: true)
        let anchorPagePoint = anchorPage.map { convert(centerInSelf, to: $0) }
        let fallbackNormalizedCenter: CGPoint? = documentView.flatMap { dv in
            guard dv.bounds.width > 0, dv.bounds.height > 0 else { return nil }
            let p = dv.convert(centerInSelf, from: self)
            return CGPoint(x: p.x / dv.bounds.width, y: p.y / dv.bounds.height)
        }

        let clipView = documentView?.enclosingScrollView?.contentView
        let presentedScale: CGFloat = {
            guard let layer = clipView?.layer, layer.animation(forKey: "annotview.gpuZoom") != nil,
                  let m11 = layer.presentation()?.sublayerTransform.m11,
                  m11.isFinite, m11 > 0.05, m11 < 20 else { return 1 }
            return m11
        }()

        scaleFactor = targetScale
        recenterZoomAnchor(page: anchorPage, pagePoint: anchorPagePoint, fallbackNormalizedCenter: fallbackNormalizedCenter)
        popoverCoordinator.reposition()

        if isReduceMotionEnabled || duration <= 0 || abs(targetScale - currentScale) <= 0.001 {
            clipView?.layer?.removeAnimation(forKey: "annotview.gpuZoom")
            return
        }
        guard let clipView else { return }
        clipView.wantsLayer = true
        guard let layer = clipView.layer else { return }
        let fromRatio = (currentScale * presentedScale) / targetScale
        let anim = ReaderMotion.criticallyDampedSpringAnimation(keyPath: "sublayerTransform", duration: duration)
        anim.fromValue = NSValue(caTransform3D: .centeredScale(in: CGRect(origin: .zero, size: clipView.bounds.size), scale: fromRatio))
        anim.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        layer.add(anim, forKey: "annotview.gpuZoom")
    }

    func cancelZoomAnimation() {
        documentView?.enclosingScrollView?.contentView.layer?.removeAnimation(forKey: "annotview.gpuZoom")
    }

    private func recenterZoomAnchor(page: PDFPage?, pagePoint: CGPoint?, fallbackNormalizedCenter: CGPoint?) {
        if let page, let pagePoint, let origin = centeredOrigin(forPagePoint: pagePoint, on: page) {
            applyScrollOrigin(origin)
            return
        }
        guard let documentView, let normalized = fallbackNormalizedCenter else { return }
        let pt = CGPoint(x: normalized.x * documentView.bounds.width, y: normalized.y * documentView.bounds.height)
        applyScrollOrigin(centeredScrollOrigin(forDocumentPoint: pt, in: documentView))
    }

    // MARK: - Hit Testing & Text Probes

    func cancelPendingHoverPresentation() { interactionController.cancelPendingHoverPresentation() }

    private func annotationTarget(atScreenPoint screenPoint: CGPoint) -> (annotation: Annotation, page: PDFPage)? {
        guard let window else { return nil }
        return annotationTarget(at: convert(window.convertPoint(fromScreen: screenPoint), from: nil))
    }

    func mouseIsInsideAnnotation(_ annotationID: UUID, at screenPoint: CGPoint) -> Bool {
        annotationTarget(atScreenPoint: screenPoint)?.annotation.id == annotationID
    }

    func commentableAnnotationID(at screenPoint: CGPoint) -> UUID? {
        guard let target = annotationTarget(atScreenPoint: screenPoint), target.annotation.hasCommentText else { return nil }
        return target.annotation.id
    }

    /// Snaps Insert Text carets to the visual baseline of the line under the cursor so descenders don't pull the caret down.
    func insertionPoint(for pagePoint: CGPoint, on page: PDFPage) -> CGPoint? {
        func baseline(at probe: CGPoint, requireHit: Bool) -> CGFloat? {
            let idx = page.characterIndex(at: probe)
            guard idx != NSNotFound else { return nil }
            let anchor = page.characterBounds(at: idx)
            guard anchor.width > 0, anchor.height > 0,
                  !requireHit || anchor.insetBy(dx: -4, dy: -4).contains(probe) else { return nil }
            return visualBaseline(anchoredAt: idx, anchor: anchor, on: page)
        }
        if let y = baseline(at: pagePoint, requireHit: true) { return CGPoint(x: pagePoint.x, y: y) }
        guard let line = page.selectionForLine(at: pagePoint)?.bounds(for: page),
              line.width > 0, line.height > 0, line.insetBy(dx: -4, dy: -4).contains(pagePoint) else { return nil }
        let clampedX = min(max(pagePoint.x, line.minX), line.maxX)
        for distance in stride(from: CGFloat(0), through: max(24, line.width), by: 6) {
            for x in (distance == 0 ? [clampedX] : [clampedX - distance, clampedX + distance]) {
                if let y = baseline(at: CGPoint(x: min(max(x, line.minX), line.maxX), y: line.midY), requireHit: false) {
                    return CGPoint(x: pagePoint.x, y: y)
                }
            }
        }
        return CGPoint(x: pagePoint.x, y: line.minY)
    }

    private func visualBaseline(anchoredAt characterIndex: Int, anchor: CGRect, on page: PDFPage) -> CGFloat {
        let count = (page.string ?? "").count
        let first = max(0, characterIndex - 80), last = min(max(0, count - 1), characterIndex + 80)
        var samples: [(minY: CGFloat, height: CGFloat)] = []
        var maxHeight: CGFloat = 0
        for index in first...last {
            let b = page.characterBounds(at: index)
            guard b.width > 0, b.height > 0, min(anchor.maxY, b.maxY) > max(anchor.minY, b.minY) else { continue }
            samples.append((b.minY, b.height))
            maxHeight = max(maxHeight, b.height)
        }
        let bodyMinYs = samples.filter { $0.height >= maxHeight * 0.55 }.map(\.minY).sorted()
        guard !bodyMinYs.isEmpty else { return anchor.minY }
        return bodyMinYs[min(bodyMinYs.count - 1, (bodyMinYs.count * 3) / 4)]
    }

    private func isOverText(on page: PDFPage, at pagePoint: CGPoint) -> Bool {
        let pageID = ObjectIdentifier(page)
        let now = CACurrentMediaTime()
        if let cached = lastTextProbe, cached.pageID == pageID {
            let dx = pagePoint.x - cached.pagePoint.x, dy = pagePoint.y - cached.pagePoint.y
            let distSq = dx * dx + dy * dy
            if distSq <= 1 || (distSq <= 4 && now - cached.timestamp < 0.016) { return cached.isOverText }
        }
        let charIndex = page.characterIndex(at: pagePoint)
        let result = (charIndex != NSNotFound && page.characterBounds(at: charIndex).insetBy(dx: -0.5, dy: -0.5).contains(pagePoint))
            || (page.selectionForLine(at: pagePoint).map {
                $0.bounds(for: page).insetBy(dx: -1, dy: -1).contains(pagePoint)
                    || (page.selectionForWord(at: pagePoint)?.bounds(for: page).insetBy(dx: -1, dy: -1).contains(pagePoint) ?? false)
            } ?? false)
        lastTextProbe = (pageID, pagePoint, result, now)
        return result
    }

    func liveAnnotation(id: UUID, fallback: Annotation) -> Annotation { liveAnnotationIfPresent(id: id) ?? fallback }
    private func liveAnnotationIfPresent(id: UUID) -> Annotation? { overlayAnnotations.values.joined().first { $0.id == id } }

    private func annotationTarget(at viewPoint: CGPoint) -> (annotation: Annotation, page: PDFPage)? {
        guard let page = page(for: viewPoint, nearest: false) else { return nil }
        return annotationTarget(on: page, at: convert(viewPoint, to: page))
    }

    private func annotationTarget(on page: PDFPage, at pagePoint: CGPoint) -> (annotation: Annotation, page: PDFPage)? {
        guard let pageIndex = document?.validPageIndex(for: page),
              let pageAnnotations = overlayAnnotations[pageIndex], !pageAnnotations.isEmpty else { return nil }
        let matched: Annotation?
        if pageAnnotations.count >= 8 {
            let index = hitIndexByPage[pageIndex] ?? {
                let built = AnnotationSpatialIndex(annotations: pageAnnotations)
                hitIndexByPage[pageIndex] = built
                return built
            }()
            matched = index.hitTest(pagePoint, in: pageAnnotations)
        } else {
            matched = pageAnnotations.last { AnnotationOverlayRenderer.contains(pagePoint, in: $0) }
        }
        return matched.map { ($0, page) }
    }

    private func addMenuItem(_ title: String, action: Selector, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
    }

    // MARK: - Markup Commands

    @discardableResult
    func createMarkupFromActiveSelection(kind: Annotation.Kind) -> Bool {
        guard let selection = markupSelection() else { return false }
        onCreateMarkupRequest?(kind, selection)
        clearSelection()
        return true
    }

    private func markupOrArmTool(kind: Annotation.Kind, tool: AnnotationTool) {
        if !createMarkupFromActiveSelection(kind: kind) {
            annotationTool = tool
            NotificationCenter.default.post(name: .annotViewToolDidChange, object: self, userInfo: ["tool": tool])
        }
    }

    @objc func applyHighlightToSelection(_ sender: Any?) { createMarkupFromActiveSelection(kind: .highlight) }
    @objc func applyUnderlineToSelection(_ sender: Any?) { createMarkupFromActiveSelection(kind: .underline) }
    @objc func applyStrikethroughToSelection(_ sender: Any?) { createMarkupFromActiveSelection(kind: .strikeout) }

    @objc func highlightSelection(_ sender: Any?) { markupOrArmTool(kind: .highlight, tool: .highlight) }
    @objc func underlineSelection(_ sender: Any?) { markupOrArmTool(kind: .underline, tool: .underline) }
    @objc func strikeoutSelection(_ sender: Any?) { markupOrArmTool(kind: .strikeout, tool: .strikeout) }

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
