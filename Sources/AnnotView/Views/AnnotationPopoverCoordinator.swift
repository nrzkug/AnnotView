import AppKit
import PDFKit
import SwiftUI

@MainActor
final class AnnotationPopoverCoordinator: NSObject, NSPopoverDelegate {
    private struct ActivePopover: Equatable {
        enum Kind: Equatable {
            case preview(pinned: Bool)
            case editor
        }

        let annotationID: UUID
        let presentationID: UUID
        var kind: Kind

        var policyContext: AnnotationPresentationContext {
            switch kind {
            case .preview(pinned: false): .transientPreview
            case .preview(pinned: true): .pinnedPreview
            case .editor: .editor
            }
        }
    }

    private weak var hostView: AnnotationPDFView?
    private var popover: NSPopover?
    private var activePopover: ActivePopover?
    private var pendingShow: PendingShow?
    /// A preview that is currently fading out. A new popover may not be shown
    /// until this one has fully closed, otherwise the new show cancels the fade.
    private var fadingPopover: NSPopover?
    private var pendingFlushTask: Task<Void, Never>?
    private var hoverDismissTask: Task<Void, Never>?
    private var popoverMouseDownMonitor: Any?
    private nonisolated(unsafe) var scaleObserver: NSObjectProtocol?
    private var positionedAnnotation: Annotation?
    private weak var positionedPage: PDFPage?
    private var lastPositionedAnchor: CGRect?

    private struct PendingShow {
        let popover: NSPopover
        let state: ActivePopover
        let annotation: Annotation
        let page: PDFPage
    }

    init(hostView: AnnotationPDFView) {
        self.hostView = hostView
        super.init()
        scaleObserver = NotificationCenter.default.addObserver(
            forName: .PDFViewScaleChanged,
            object: hostView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.presentedAnnotationID != nil else { return }
                self.reposition()
            }
        }
    }

    deinit {
        if let scaleObserver {
            NotificationCenter.default.removeObserver(scaleObserver)
        }
    }

    var policyContext: AnnotationPresentationContext {
        activePopover?.policyContext ?? .none
    }

    /// The annotation the current presentation (if any) belongs to.
    var presentedAnnotationID: UUID? {
        activePopover?.annotationID
    }

    func handle(
        _ annotation: Annotation,
        on page: PDFPage,
        request: AnnotationPresentationRequest
    ) {
        switch AnnotationPresentationPolicy.action(
            for: annotation,
            request: request,
            context: policyContext
        ) {
        case .ignore:
            return
        case .dismiss:
            dismiss()
        case let .preview(pinned):
            showPreview(annotation, on: page, pinned: pinned)
        case .editor:
            showEditor(annotation, on: page)
        }
    }

    func dismiss(for annotationID: UUID) {
        guard activePopover?.annotationID == annotationID else { return }
        pendingShow = nil
        closeCurrentPopover(commitPendingEdit: false)
    }

    func reconcile(availableAnnotationIDs: Set<UUID>) {
        guard let annotationID = activePopover?.annotationID else { return }
        guard availableAnnotationIDs.contains(annotationID) else {
            pendingShow = nil
            closeCurrentPopover(commitPendingEdit: false)
            return
        }
        guard let hostView, let current = positionedAnnotation else { return }
        let live = hostView.liveAnnotation(id: annotationID, fallback: current)
        guard live != current else { return }

        let boundsChanged = live.bounds != current.bounds
        positionedAnnotation = live
        if let controller = popover?.contentViewController as? NSHostingController<AnnotationPreviewSwapView> {
            var updatedConfig = controller.rootView.model.configuration
            updatedConfig.annotation = live
            controller.rootView.model.configuration = updatedConfig
        }
        if boundsChanged {
            reposition()
        }
    }

    func reset() {
        pendingShow = nil
        pendingFlushTask?.cancel()
        pendingFlushTask = nil
        closeCurrentPopover(animated: false, commitPendingEdit: false)
    }

    /// Dismisses an open preview for a different annotation before the viewport
    /// glides away so the outgoing card never drags or flickers during the scroll.
    func dismissPreviewIfDifferent(from targetAnnotationID: UUID) {
        guard let active = activePopover,
              active.annotationID != targetAnnotationID,
              case .preview = active.kind else { return }
        pendingShow = nil
        closeCurrentPopover(animated: false, commitPendingEdit: true)
    }

    func popoverWillClose(_ notification: Notification) {
        flushPendingEdit(from: notification.object as? NSPopover)
    }

    func popoverDidClose(_ notification: Notification) {
        guard let closedPopover = notification.object as? NSPopover else { return }
        // A fading-out popover may report its close after a replacement is
        // already on screen; only clear state that still belongs to it.
        if closedPopover === popover {
            popover = nil
            activePopover = nil
            positionedAnnotation = nil
            positionedPage = nil
            lastPositionedAnchor = nil
            hoverDismissTask?.cancel()
            if let monitor = popoverMouseDownMonitor {
                NSEvent.removeMonitor(monitor)
                popoverMouseDownMonitor = nil
            }
        }
        // A popover can only be shown once its predecessor has fully closed:
        // showing a second popover on the same positioning view synchronously
        // inside popoverDidClose can be silently dropped by AppKit. Defer the
        // flush by one beat so the replacement reliably appears.
        if closedPopover === fadingPopover {
            fadingPopover = nil
        }
        schedulePendingShowFlush()
    }

    private func schedulePendingShowFlush() {
        guard pendingShow != nil else { return }
        pendingFlushTask?.cancel()
        pendingFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(30))
            guard !Task.isCancelled else { return }
            self?.pendingFlushTask = nil
            self?.flushPendingShow()
        }
    }

    private func flushPendingShow() {
        guard let pending = pendingShow else { return }
        pendingShow = nil
        if case .preview(pinned: false) = pending.state.kind,
           hostView?.mouseIsInsideAnnotation(
               pending.state.annotationID,
               at: NSEvent.mouseLocation
           ) != true {
            // The mouse left the target while the old popover was closing;
            // don't show a ghost preview. The hover pipeline re-triggers if
            // the user comes back.
            return
        }
        showPopover(pending.popover, state: pending.state, annotation: pending.annotation, page: pending.page)
    }

    private func showPreview(_ annotation: Annotation, on page: PDFPage, pinned: Bool) {
        if var activePopover,
           case let .preview(wasPinned) = activePopover.kind,
           activePopover.annotationID == annotation.id,
           popover?.isShown == true {
            let remainsPinned = wasPinned || pinned
            activePopover.kind = .preview(pinned: remainsPinned)
            self.activePopover = activePopover
            if remainsPinned { hoverDismissTask?.cancel() }
            return
        }

        let presentationID = UUID()
        let state = ActivePopover(
            annotationID: annotation.id,
            presentationID: presentationID,
            kind: .preview(pinned: pinned)
        )
        let height = AnnotationPopoverView.preferredHeight(for: annotation.contents ?? "")
        let size = NSSize(width: AnnotationPopoverView.width, height: height)
        let configuration = makePreviewConfiguration(
            for: annotation,
            presentationID: presentationID
        )

        // Moving the mouse between two annotations should read as one bubble
        // melting into the next: keep the shown popover (NSPopover cannot show
        // two at once) and crossfade its content in place.
        if popover?.isShown == true,
           case .preview = activePopover?.kind,
           let popover,
           let controller = popover.contentViewController
               as? NSHostingController<AnnotationPreviewSwapView> {
            crossfadePreview(
                in: popover,
                controller: controller,
                configuration: configuration,
                state: state,
                annotation: annotation,
                page: page
            )
            return
        }

        install(
            makePopover(
                size: size,
                rootView: AnnotationPreviewSwapView(
                    model: AnnotationPreviewModel(configuration: configuration)
                )
            ),
            state: state,
            annotation: annotation,
            page: page
        )
    }

    private func makePreviewConfiguration(
        for annotation: Annotation,
        presentationID: UUID,
        startEditing: Bool = false
    ) -> AnnotationPreviewConfiguration {
        AnnotationPreviewConfiguration(
            annotation: annotation,
            startEditing: startEditing,
            onSave: { [weak self] contents in
                guard let self, let hostView = self.hostView, let update = hostView.onUpdateAnnotation else {
                    return false
                }
                let current = hostView.liveAnnotation(id: annotation.id, fallback: annotation)
                return await update(current, contents)
            },
            onUpdateStatus: { [weak self] status in
                guard let self, let hostView = self.hostView, let update = hostView.onUpdateStatus else {
                    return false
                }
                let current = hostView.liveAnnotation(id: annotation.id, fallback: annotation)
                return await update(current, status)
            },
            onHeightChange: { [weak self] height in
                guard let self,
                      self.activePopover?.presentationID == presentationID,
                      let popover = self.popover,
                      popover.isShown else { return }
                let target = NSSize(width: AnnotationPopoverView.width, height: ceil(height))
                guard abs(popover.contentSize.height - target.height) > 0.5 else { return }
                self.updatePopoverContentSize(popover, to: target)
            },
            onPin: { [weak self] in
                self?.pinCurrentPreview()
            },
            onStatusMenuTracking: { [weak self] isTracking in
                self?.setStatusMenuTracking(isTracking)
            },
            onEditingChanged: { [weak self] isEditing in
                self?.updateEditingState(isEditing, for: presentationID)
            },
            onDismiss: { [weak self] in
                guard let self, self.activePopover?.presentationID == presentationID else { return }
                self.dismiss()
            }
        )
    }

    private func updateEditingState(_ isEditing: Bool, for presentationID: UUID) {
        guard var active = activePopover, active.presentationID == presentationID else { return }
        if isEditing {
            active.kind = .editor
            hoverDismissTask?.cancel()
        } else if active.kind == .editor {
            active.kind = .preview(pinned: true)
        }
        activePopover = active
    }

    private func setStatusMenuTracking(_ isTracking: Bool) {
        popover?.behavior = isTracking ? .applicationDefined : .semitransient
    }

    /// Clicking inside a hover preview makes it a pinned (click) preview, so
    /// the pointer may leave the annotation while a menu or the card is used.
    private func pinCurrentPreview() {
        guard var active = activePopover,
              case .preview(pinned: false) = active.kind else { return }
        active.kind = .preview(pinned: true)
        activePopover = active
        hoverDismissTask?.cancel()
    }

    private func crossfadePreview(
        in popover: NSPopover,
        controller: NSHostingController<AnnotationPreviewSwapView>,
        configuration: AnnotationPreviewConfiguration,
        state: ActivePopover,
        annotation: Annotation,
        page: PDFPage
    ) {
        guard let hostView else { return }
        flushPendingEdit(from: popover)
        // Adopt the new presentation before swapping content so height reports
        // from the incoming card are accepted and the outgoing card's are not.
        activePopover = state
        positionedAnnotation = annotation
        positionedPage = page

        let height = AnnotationPopoverView.preferredHeight(for: annotation.contents ?? "")
        let target = NSSize(width: AnnotationPopoverView.width, height: height)
        controller.rootView.model.configuration = configuration

        let anchor = hostView.convert(
            AnnotationOverlayRenderer.anchorBounds(for: annotation),
            from: page
        )
        lastPositionedAnchor = anchor

        // Disable NSPopover's own show animation and size animation during an
        // in-place reposition: calling popover.show(...) on an already-shown
        // popover with animates == true while contentSize is animating causes
        // AppKit to flicker the outgoing card before jumping to the new anchor.
        let restoreAnimates = !ReaderMotion.systemReduceMotion
        popover.animates = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            popover.contentSize = target
        }
        popover.show(
            relativeTo: anchor,
            of: hostView,
            preferredEdge: Self.preferredEdge(for: anchor, in: hostView)
        )
        applyOpaqueCardStyle(to: popover)
        popover.animates = restoreAnimates
        monitorClicksInsidePopover()

        if case .preview(pinned: false) = state.kind {
            monitorHoverPreview(for: annotation.id)
        }
    }

    private func showEditor(_ annotation: Annotation, on page: PDFPage) {
        if activePopover?.annotationID == annotation.id,
           popover?.isShown == true {
            if activePopover?.kind == .editor {
                return
            }
            if let popover,
               let controller = popover.contentViewController as? NSHostingController<AnnotationPreviewSwapView> {
                var active = activePopover!
                active.kind = .editor
                activePopover = active
                positionedAnnotation = annotation
                positionedPage = page
                hoverDismissTask?.cancel()
                var updatedConfig = controller.rootView.model.configuration
                updatedConfig.annotation = annotation
                updatedConfig.startEditing = true
                updatedConfig.editRequestID &+= 1
                controller.rootView.model.configuration = updatedConfig
                return
            }
        }

        let presentationID = UUID()
        let state = ActivePopover(
            annotationID: annotation.id,
            presentationID: presentationID,
            kind: .editor
        )
        // The editor is the same preview card with its comment editor already
        // active, so empty annotations and explicit edits look and behave like
        // every other comment presentation.
        let height = AnnotationPopoverView.preferredHeight(for: annotation.contents ?? "")
        let size = NSSize(width: AnnotationPopoverView.width, height: height)
        let configuration = makePreviewConfiguration(
            for: annotation,
            presentationID: presentationID,
            startEditing: true
        )
        install(
            makePopover(
                size: size,
                rootView: AnnotationPreviewSwapView(
                    model: AnnotationPreviewModel(configuration: configuration)
                )
            ),
            state: state,
            annotation: annotation,
            page: page
        )
    }

    private func makePopover<Content: View>(size: NSSize, rootView: Content) -> NSPopover {
        let popover = NSPopover()
        // semitransient: clicking inside the PDF window does not auto-close the
        // popover, so a hover preview can be upgraded to the pinned preview in
        // place instead of racing a closing popover (which broke click-to-select
        // and note dragging while a preview was showing).
        popover.behavior = .semitransient
        popover.animates = !ReaderMotion.systemReduceMotion
        popover.delegate = self
        popover.contentSize = size
        popover.contentViewController = NSHostingController(rootView: rootView)
        return popover
    }

    private func updatePopoverContentSize(_ popover: NSPopover, to target: NSSize) {
        guard abs(popover.contentSize.height - target.height) > 0.5
            || abs(popover.contentSize.width - target.width) > 0.5 else {
            return
        }
        // Always update NSPopover.contentSize in a single frame without implicit
        // NSWindow resize animation: animating NSPopover.contentSize reallocates
        // the popover backing store & shadow on every frame and drops below 30fps.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            popover.contentSize = target
        }
    }

    private func install(
        _ newPopover: NSPopover,
        state: ActivePopover,
        annotation: Annotation,
        page: PDFPage
    ) {
        guard hostView != nil else { return }
        if popover?.isShown == true {
            // A popover is shown; queue the replacement and let popoverDidClose
            // show it once the close completes.
            pendingShow = PendingShow(
                popover: newPopover,
                state: state,
                annotation: annotation,
                page: page
            )
            // Replacing a presentation should not wait on the outgoing fade.
            closeCurrentPopover(animated: false)
        } else if pendingShow != nil || fadingPopover != nil {
            // The previous preview is still fading: showing now would cancel
            // that fade and make the old card blink out. Queue instead; the
            // fade's close notification flushes the replacement.
            pendingShow = PendingShow(
                popover: newPopover,
                state: state,
                annotation: annotation,
                page: page
            )
        } else {
            showPopover(newPopover, state: state, annotation: annotation, page: page)
        }
    }

    private func showPopover(
        _ newPopover: NSPopover,
        state: ActivePopover,
        annotation: Annotation,
        page: PDFPage
    ) {
        guard let hostView else { return }
        let anchor = hostView.convert(AnnotationOverlayRenderer.anchorBounds(for: annotation), from: page)
        let reduceMotion = ReaderMotion.systemReduceMotion
        // Let AppKit drive the entrance natively (instead of showing at alpha 1
        // and snapping to 0 afterwards, which flashes a frame before fading in).
        newPopover.animates = !reduceMotion
        newPopover.show(
            relativeTo: anchor,
            of: hostView,
            preferredEdge: Self.preferredEdge(for: anchor, in: hostView)
        )
        applyOpaqueCardStyle(to: newPopover)

        popover = newPopover
        activePopover = state
        positionedAnnotation = annotation
        positionedPage = page
        lastPositionedAnchor = anchor
        monitorClicksInsidePopover()
        if case .preview(pinned: false) = state.kind {
            monitorHoverPreview(for: state.annotationID)
        }
    }

    /// Pressing anywhere inside the card pins a hover preview. Without this a
    /// drag that leaves the card edge — selecting text, reaching a scroll
    /// position — counts as "mouse left the hover region" and the preview is
    /// dismissed mid-gesture.
    private func monitorClicksInsidePopover() {
        guard popoverMouseDownMonitor == nil else { return }
        popoverMouseDownMonitor = NSEvent.addLocalMonitorForEvents(
            matching: .leftMouseDown
        ) { [weak self] event in
            guard let self,
                  event.window === self.popover?.contentViewController?.view.window else {
                return event
            }
            self.pinCurrentPreview()
            return event
        }
    }

    /// Visible content rect of a PDF host view excluding the floating top toolbar inset.
    static func visibleContentRect(
        bounds: CGRect,
        topContentInset: CGFloat,
        isFlipped: Bool
    ) -> CGRect {
        let inset = max(0, min(topContentInset, bounds.height))
        if isFlipped {
            return CGRect(
                x: bounds.minX,
                y: bounds.minY + inset,
                width: bounds.width,
                height: max(0, bounds.height - inset)
            )
        } else {
            return CGRect(
                x: bounds.minX,
                y: bounds.minY,
                width: bounds.width,
                height: max(0, bounds.height - inset)
            )
        }
    }

    /// Returns true when `anchor` intersects the visible viewport below `topContentInset`.
    static func isAnchorVisible(
        _ anchor: CGRect,
        inBounds bounds: CGRect,
        topContentInset: CGFloat,
        isFlipped: Bool
    ) -> Bool {
        guard !anchor.isNull, !anchor.isEmpty else { return false }
        let visibleRect = visibleContentRect(
            bounds: bounds,
            topContentInset: topContentInset,
            isFlipped: isFlipped
        )
        guard !visibleRect.isEmpty else { return false }
        return visibleRect.intersects(anchor)
    }

    private static func anchorsApproximatelyEqual(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) < 0.25
            && abs(lhs.origin.y - rhs.origin.y) < 0.25
            && abs(lhs.size.width - rhs.size.width) < 0.25
            && abs(lhs.size.height - rhs.size.height) < 0.25
    }

    /// Chooses `.minX` when opening to the right would push the popover over
    /// the right annotations sidebar and there is enough room on the left.
    static func preferredEdge(for anchor: CGRect, in hostBounds: CGRect) -> NSRectEdge {
        if anchor.maxX + AnnotationPopoverView.width + 24 > hostBounds.maxX,
           anchor.minX >= AnnotationPopoverView.width + 16 {
            return .minX
        }
        return .maxX
    }

    static func preferredEdge(for anchor: CGRect, in hostView: AnnotationPDFView) -> NSRectEdge {
        preferredEdge(for: anchor, in: hostView.bounds)
    }

    /// Keep an open preview or editor attached to its annotation as PDFKit scrolls or zooms.
    func reposition() {
        guard let popover, popover.isShown,
              let hostView,
              let annotation = positionedAnnotation,
              let page = positionedPage else { return }
        let anchor = hostView.convert(AnnotationOverlayRenderer.anchorBounds(for: annotation), from: page)
        guard Self.isAnchorVisible(
            anchor,
            inBounds: hostView.bounds,
            topContentInset: hostView.topContentInset,
            isFlipped: hostView.isFlipped
        ) else {
            if case .preview = activePopover?.kind {
                pendingShow = nil
                closeCurrentPopover(animated: false, commitPendingEdit: true)
            }
            return
        }
        if let lastAnchor = lastPositionedAnchor,
           Self.anchorsApproximatelyEqual(lastAnchor, anchor) {
            return
        }
        lastPositionedAnchor = anchor
        let restoreAnimates = !ReaderMotion.systemReduceMotion
        popover.animates = false
        popover.show(
            relativeTo: anchor,
            of: hostView,
            preferredEdge: Self.preferredEdge(for: anchor, in: hostView)
        )
        popover.animates = restoreAnimates
    }

    /// The system popover draws a glass background on macOS 26. The card should
    /// read as an opaque sheet like the rest of the reader, so drop the glass
    /// and paint the popover frame (rounded rect + arrow) in the text
    /// background colour instead.
    private func applyOpaqueCardStyle(to popover: NSPopover) {
        if let appearance = hostView?.window?.effectiveAppearance {
            popover.appearance = appearance
        }
        guard let frameView = popover.contentViewController?.view.superview else { return }
        for view in frameView.subviews
        where String(describing: type(of: view)).contains("Glass") {
            view.isHidden = true
        }
        frameView.wantsLayer = true
        var resolvedColor: CGColor?
        frameView.effectiveAppearance.performAsCurrentDrawingAppearance {
            resolvedColor = NSColor.textBackgroundColor.cgColor
        }
        frameView.layer?.backgroundColor = resolvedColor
    }

    func dismiss() {
        // Dismissing from the outside cancels any deferred replacement.
        pendingShow = nil
        closeCurrentPopover(commitPendingEdit: true)
    }

    private func flushPendingEdit(from targetPopover: NSPopover?) {
        guard let controller = targetPopover?.contentViewController
            as? NSHostingController<AnnotationPreviewSwapView>,
              let pending = controller.rootView.model.consumePendingEdit() else {
            return
        }
        Task { @MainActor in
            _ = await pending.onSave(pending.contents)
        }
    }

    private func discardPendingEdit(from targetPopover: NSPopover?) {
        guard let controller = targetPopover?.contentViewController
            as? NSHostingController<AnnotationPreviewSwapView> else {
            return
        }
        _ = controller.rootView.model.consumePendingEdit()
    }

    private func closeCurrentPopover(animated: Bool = true, commitPendingEdit: Bool = true) {
        hoverDismissTask?.cancel()
        hostView?.cancelPendingHoverPresentation()
        if let monitor = popoverMouseDownMonitor {
            NSEvent.removeMonitor(monitor)
            popoverMouseDownMonitor = nil
        }

        let closingPopover = popover
        if commitPendingEdit {
            flushPendingEdit(from: closingPopover)
        } else {
            discardPendingEdit(from: closingPopover)
        }
        popover = nil
        activePopover = nil
        positionedAnnotation = nil
        positionedPage = nil
        lastPositionedAnchor = nil

        guard let closingPopover else { return }
        guard animated,
              !ReaderMotion.systemReduceMotion,
              closingPopover.isShown,
              let window = closingPopover.contentViewController?.view.window else {
            closingPopover.animates = false
            closingPopover.close()
            return
        }

        // Fade the whole popover window (background, arrow and content) before
        // closing so previews and editors never blink out abruptly.
        closingPopover.animates = false
        fadingPopover = closingPopover
        NSAnimationContext.runAnimationGroup { context in
            context.duration = ReaderMotion.quick
            context.timingFunction = ReaderMotion.easeOutTimingFunction()
            context.allowsImplicitAnimation = true
            window.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            // Dispatch on the next main runloop turn outside CoreAnimation's
            // commit phase to avoid NSCGSTransactionCreatedDuringCommitError.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    closingPopover.close()
                    guard let self else { return }
                    if self.fadingPopover === closingPopover {
                        self.fadingPopover = nil
                    }
                    self.schedulePendingShowFlush()
                }
            }
        }
    }

    /// Polling cadence for the hover preview's leave detection. Two misses at
    /// 60 ms close the preview in ~120 ms: fast enough to feel immediate, long
    /// enough to survive the short hop from the annotation to the popover.
    private static let hoverDismissCheckInterval: Duration = .milliseconds(60)
    private static let hoverDismissCheckLimit = 2

    private func monitorHoverPreview(for annotationID: UUID) {
        hoverDismissTask?.cancel()
        hoverDismissTask = Task { @MainActor [weak self] in
            var consecutiveOutsideChecks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.hoverDismissCheckInterval)
                guard !Task.isCancelled,
                      let self,
                      self.activePopover?.annotationID == annotationID,
                      self.activePopover?.kind == .preview(pinned: false) else { return }

                let screenPoint = NSEvent.mouseLocation
                if self.mouseIsInsideHoverRegion(for: annotationID, at: screenPoint) {
                    consecutiveOutsideChecks = 0
                } else if self.hostView?.commentableAnnotationID(at: screenPoint) != nil {
                    // The pointer moved onto another comment: keep this preview
                    // alive until the hover pipeline crossfades to the new one.
                    // Dismissing here would race the 80 ms presentation delay and
                    // replace the crossfade with a close-then-show blink.
                    consecutiveOutsideChecks = 0
                } else {
                    consecutiveOutsideChecks += 1
                    if consecutiveOutsideChecks >= Self.hoverDismissCheckLimit {
                        self.dismiss()
                        return
                    }
                }
            }
        }
    }

    private func mouseIsInsideHoverRegion(for annotationID: UUID, at screenPoint: CGPoint) -> Bool {
        if let popoverWindow = popover?.contentViewController?.view.window,
           popoverWindow.frame.contains(screenPoint) {
            return true
        }
        return hostView?.mouseIsInsideAnnotation(annotationID, at: screenPoint) == true
    }
}
