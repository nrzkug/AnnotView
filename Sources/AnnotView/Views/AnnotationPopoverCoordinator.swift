import AppKit
import PDFKit
import SwiftUI

@MainActor
final class AnnotationPopoverCoordinator: NSObject, NSPopoverDelegate {
    private struct ActivePopover: Equatable {
        enum Kind: Equatable { case preview(pinned: Bool), editor }
        let annotationID, presentationID: UUID
        var kind: Kind
        var policyContext: AnnotationPresentationContext {
            switch kind {
            case .preview(pinned: false): .transientPreview
            case .preview(pinned: true): .pinnedPreview
            case .editor: .editor
            }
        }
    }

    private struct PendingShow {
        let popover: NSPopover
        let state: ActivePopover
        let annotation: Annotation
        let page: PDFPage
    }

    private weak var hostView: AnnotationPDFView?
    private var popover: NSPopover?
    private var activePopover: ActivePopover?
    private var pendingShow: PendingShow?
    private var fadingPopover: NSPopover?
    private var suspendedPreviewPopover: NSPopover?
    private var reusablePopover: (popover: NSPopover, model: AnnotationPreviewModel)?
    private var styledPopoverAppearance: (popoverID: ObjectIdentifier, appearanceName: NSAppearance.Name)?
    private var pendingFlushTask: Task<Void, Never>?
    private var hoverDismissTask: Task<Void, Never>?
    private var popoverMouseDownMonitor: Any?
    private nonisolated(unsafe) var scaleObserver: NSObjectProtocol?
    private var positionedAnnotation: Annotation?
    private weak var positionedPage: PDFPage?
    private var lastPositionedAnchor: CGRect?
    private var lastPreferredEdge: NSRectEdge = .maxX

    init(hostView: AnnotationPDFView) {
        self.hostView = hostView
        super.init()
        scaleObserver = NotificationCenter.default.addObserver(forName: .PDFViewScaleChanged, object: hostView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if self?.presentedAnnotationID != nil { self?.reposition() } }
        }
    }

    isolated deinit {
        hoverDismissTask?.cancel(); pendingFlushTask?.cancel()
        removeMouseMonitor()
        if let obs = scaleObserver { NotificationCenter.default.removeObserver(obs); scaleObserver = nil }
    }

    var policyContext: AnnotationPresentationContext { activePopover?.policyContext ?? .none }
    var presentedAnnotationID: UUID? { activePopover?.annotationID }
    var hasPendingEdit: Bool { previewModel(of: popover)?.pendingEdit != nil }

    func flushPendingEditIfNeeded() async {
        guard let pending = previewModel(of: popover)?.consumePendingEdit() else { return }
        _ = await pending.onSave(pending.contents)
    }

    private func previewModel(of target: NSPopover?) -> AnnotationPreviewModel? {
        (target?.contentViewController as? NSHostingController<AnnotationPreviewSwapView>)?.rootView.model
    }

    private func removeMouseMonitor() {
        if let m = popoverMouseDownMonitor { NSEvent.removeMonitor(m); popoverMouseDownMonitor = nil }
    }

    private func clearActivePopoverState() {
        popover = nil; activePopover = nil; positionedAnnotation = nil; positionedPage = nil; lastPositionedAnchor = nil
        hoverDismissTask?.cancel(); removeMouseMonitor()
    }

    func handle(_ annotation: Annotation, on page: PDFPage, request: AnnotationPresentationRequest) {
        // A delayed hover must never replace a click or an editor waiting for the previous window to close.
        if case .hover = request, pendingShow != nil { return }
        let isNewlyCreated: Bool
        let deleteOnCancel: Bool
        if case let .newlyCreatedEdit(delete) = request {
            (isNewlyCreated, deleteOnCancel) = (true, delete)
        } else {
            (isNewlyCreated, deleteOnCancel) = (false, false)
        }
        switch AnnotationPresentationPolicy.action(for: annotation, request: request, context: policyContext) {
        case .ignore: closeSuspendedPreviewIfNeeded(); return
        case .dismiss: dismiss()
        case let .preview(pinned): present(annotation, on: page, kind: .preview(pinned: pinned))
        case .editor: present(annotation, on: page, kind: .editor, isNewlyCreated: isNewlyCreated, deleteOnCancel: deleteOnCancel)
        }
    }

    var activeWindow: NSWindow? { popover?.contentViewController?.view.window }

    func handleEscape() -> Bool {
        guard activePopover != nil || pendingShow != nil else { return false }
        if policyContext == .editor, let model = previewModel(of: popover) {
            if let input = activeWindow?.firstResponder as? NSTextView,
               input.hasMarkedText() { return false }
            model.cancelRequestID &+= 1
        } else {
            dismiss()
        }
        return true
    }

    func dismiss() { pendingShow = nil; closeSuspendedPreviewIfNeeded(); closeCurrentPopover(commitPendingEdit: true) }

    func dismiss(for annotationID: UUID) {
        guard activePopover?.annotationID == annotationID else { return }
        pendingShow = nil; closeSuspendedPreviewIfNeeded(); closeCurrentPopover(commitPendingEdit: false)
    }

    func dismissPreviewIfDifferent(from targetAnnotationID: UUID) {
        guard let active = activePopover, active.annotationID != targetAnnotationID, case .preview = active.kind else { return }
        pendingShow = nil
        // Keep the already-warm NSPopover window alive (hidden at alpha 0) during a navigation glide
        // so presenting the destination annotation reuses it in <5ms instead of tearing down and
        // rebuilding _NSPopoverWindow + NSHostingController (~70ms stall).
        if let existing = popover, existing.isShown, let popWindow = existing.contentViewController?.view.window {
            hostView?.cancelPendingHoverPresentation()
            flushPendingEdit(from: existing, commit: true)
            clearActivePopoverState()
            closeSuspendedPreviewIfNeeded()
            popWindow.alphaValue = 0
            popWindow.ignoresMouseEvents = true
            suspendedPreviewPopover = existing
            return
        }
        closeCurrentPopover(animated: false, commitPendingEdit: true)
    }

    func closeSuspendedPreviewIfNeeded() {
        guard let suspended = suspendedPreviewPopover else { return }
        suspendedPreviewPopover = nil
        if let popWindow = suspended.contentViewController?.view.window {
            popWindow.ignoresMouseEvents = false
            popWindow.alphaValue = 1
        }
        if suspended.isShown {
            suspended.animates = false
            suspended.close()
        }
    }

    func reset() {
        pendingShow = nil; pendingFlushTask?.cancel(); pendingFlushTask = nil
        closeSuspendedPreviewIfNeeded()
        closeCurrentPopover(animated: false, commitPendingEdit: false)
        reusablePopover = nil
        styledPopoverAppearance = nil
    }

    func reconcile(availableAnnotationIDs ids: Set<UUID>) {
        guard let annotationID = activePopover?.annotationID else { return }
        guard ids.contains(annotationID) else { pendingShow = nil; closeCurrentPopover(commitPendingEdit: false); return }
        guard let hostView, let current = positionedAnnotation else { return }
        let live = hostView.liveAnnotation(id: annotationID, fallback: current)
        guard live != current else { return }
        let boundsChanged = live.bounds != current.bounds
        positionedAnnotation = live
        if let model = previewModel(of: popover) { model.configuration.annotation = live }
        if boundsChanged { reposition() }
    }

    func popoverShouldClose(_ popover: NSPopover) -> Bool {
        // When the user clicks another annotation in the PDF while a semitransient popover is open,
        // veto AppKit's automatic outside-click close so AnnotationPDFView can directly switch
        // the popover to the clicked annotation instead of only dismissing the previous one.
        if let event = NSApp.currentEvent,
           event.type == .leftMouseDown,
           let hostView,
           let hostWindow = hostView.window,
           event.window === hostWindow {
            let viewPoint = hostView.convert(event.locationInWindow, from: nil)
            if hostView.visibleRect.contains(viewPoint), hostView.hasAnnotation(at: viewPoint) {
                return false
            }
        }
        return true
    }

    func popoverWillClose(_ notification: Notification) { flushPendingEdit(from: notification.object as? NSPopover) }

    func popoverDidClose(_ notification: Notification) {
        guard let closed = notification.object as? NSPopover else { return }
        if closed === popover { clearActivePopoverState() }
        if closed === fadingPopover { fadingPopover = nil }
        if closed === suspendedPreviewPopover { suspendedPreviewPopover = nil }
        if styledPopoverAppearance?.popoverID == ObjectIdentifier(closed) { styledPopoverAppearance = nil }
        if let popWindow = closed.contentViewController?.view.window {
            popWindow.ignoresMouseEvents = false
            popWindow.alphaValue = 1
        }
        schedulePendingShowFlush()
    }

    private func schedulePendingShowFlush() {
        guard pendingShow != nil else { return }
        pendingFlushTask?.cancel()
        pendingFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(30))
            guard !Task.isCancelled, let self else { return }
            self.pendingFlushTask = nil
            guard let pending = self.pendingShow else { return }
            self.pendingShow = nil
            if case .preview(pinned: false) = pending.state.kind,
               self.hostView?.mouseIsInsideAnnotation(pending.state.annotationID, at: NSEvent.mouseLocation) != true { return }
            self.showPopover(pending.popover, state: pending.state, annotation: pending.annotation, page: pending.page)
        }
    }

    // MARK: - Presentation

    private func present(_ annotation: Annotation, on page: PDFPage, kind: ActivePopover.Kind, isNewlyCreated: Bool = false, deleteOnCancel: Bool = false) {
        let isEditor = (kind == .editor)
        if var active = activePopover, active.annotationID == annotation.id, popover?.isShown == true {
            if active.kind == .editor {
                activeWindow?.makeKey()
                return
            }
            if isEditor {
                guard let model = previewModel(of: popover) else { return }
                active.kind = .editor; activePopover = active; positionedAnnotation = annotation; positionedPage = page
                hoverDismissTask?.cancel()
                var cfg = model.configuration; cfg.annotation = annotation; cfg.startEditing = true; cfg.editRequestID &+= 1
                model.configuration = cfg
                return
            }
            if case let .preview(wasPinned) = active.kind, case let .preview(pinned) = kind {
                let remainsPinned = wasPinned || pinned
                active.kind = .preview(pinned: remainsPinned); activePopover = active
                if remainsPinned { hoverDismissTask?.cancel() }
                return
            }
        }

        let presentationID = UUID()
        let state = ActivePopover(annotationID: annotation.id, presentationID: presentationID, kind: kind)
        let config = makePreviewConfiguration(for: annotation, presentationID: presentationID, startEditing: isEditor, isNewlyCreated: isNewlyCreated, deleteOnCancel: deleteOnCancel)

        if !isEditor, popover?.isShown == true, case .preview = activePopover?.kind,
           let popover, let model = previewModel(of: popover) {
            crossfadePreview(in: popover, model: model, configuration: config, state: state, annotation: annotation, page: page)
            return
        }

        // Fast path: reuse a warm preview popover suspended during a viewport glide.
        if !isEditor, let warm = suspendedPreviewPopover, warm.isShown, let model = previewModel(of: warm),
           popover == nil, pendingShow == nil, fadingPopover == nil {
            suspendedPreviewPopover = nil
            resumeSuspendedPreview(warm, model: model, configuration: config, state: state, annotation: annotation, page: page)
            return
        }
        closeSuspendedPreviewIfNeeded()

        let size = NSSize(width: AnnotationPopoverView.width, height: AnnotationPopoverView.preferredHeight(for: annotation.contents ?? ""))
        let newPopover: NSPopover
        if let cached = reusablePopover,
           cached.popover !== popover,
           cached.popover !== fadingPopover,
           cached.popover !== pendingShow?.popover,
           !cached.popover.isShown {
            cached.model.updatePendingEdit(nil)
            cached.model.configuration = config
            cached.popover.behavior = .semitransient
            cached.popover.animates = !ReaderMotion.systemReduceMotion
            cached.popover.contentSize = size
            newPopover = cached.popover
        } else {
            let created = NSPopover()
            created.behavior = .semitransient
            created.animates = !ReaderMotion.systemReduceMotion
            created.delegate = self
            created.contentSize = size
            let model = AnnotationPreviewModel(configuration: config)
            created.contentViewController = NSHostingController(rootView: AnnotationPreviewSwapView(model: model))
            reusablePopover = (created, model)
            newPopover = created
        }

        guard hostView != nil else { return }
        if popover?.isShown == true || pendingShow != nil || fadingPopover != nil {
            let hadShown = popover?.isShown == true
            pendingShow = PendingShow(popover: newPopover, state: state, annotation: annotation, page: page)
            if hadShown { closeCurrentPopover(animated: false) }
        } else {
            showPopover(newPopover, state: state, annotation: annotation, page: page)
        }
    }

    private func makePreviewConfiguration(for annotation: Annotation, presentationID: UUID, startEditing: Bool, isNewlyCreated: Bool = false, deleteOnCancel: Bool = false) -> AnnotationPreviewConfiguration {
        let onDiscardCreated: (@MainActor () -> Void)? = deleteOnCancel ? { @MainActor [weak self] in
            guard let host = self?.hostView, let discard = host.onDiscardCreatedAnnotation else { return }
            let live = host.liveAnnotation(id: annotation.id, fallback: annotation)
            Task { @MainActor in _ = await discard(live) }
        } : nil
        return AnnotationPreviewConfiguration(
            annotation: annotation, presentationID: presentationID, startEditing: startEditing, deleteOnCancel: deleteOnCancel,
            onSave: { [weak self] contents in
                guard let host = self?.hostView else { return false }
                let live = host.liveAnnotation(id: annotation.id, fallback: annotation)
                if isNewlyCreated, let updateNew = host.onUpdateNewAnnotation {
                    return await updateNew(live, contents)
                }
                guard let update = host.onUpdateAnnotation else { return false }
                return await update(live, contents)
            },
            onUpdateStatus: { [weak self] status in
                guard let host = self?.hostView, let update = host.onUpdateStatus else { return false }
                return await update(host.liveAnnotation(id: annotation.id, fallback: annotation), status)
            },
            onHeightChange: { [weak self] height in
                guard let self, height.isFinite, height > 0, self.activePopover?.presentationID == presentationID,
                      let popover = self.popover, popover.isShown else { return }
                let target = NSSize(width: AnnotationPopoverView.width, height: ceil(height))
                guard abs(popover.contentSize.height - target.height) > 0.5 || abs(popover.contentSize.width - target.width) > 0.5 else { return }
                NSAnimationContext.runAnimationGroup { ctx in ctx.duration = 0; ctx.allowsImplicitAnimation = false; popover.contentSize = target }
            },
            onPin: { [weak self] in self?.pinCurrentPreview() },
            onStatusMenuTracking: { [weak self] tracking in self?.popover?.behavior = tracking ? .applicationDefined : .semitransient },
            onEditingChanged: { [weak self] isEditing in
                guard let self, var active = self.activePopover, active.presentationID == presentationID else { return }
                if isEditing { active.kind = .editor; self.hoverDismissTask?.cancel() }
                else if active.kind == .editor { active.kind = .preview(pinned: true) }
                self.activePopover = active
            },
            onDiscardCreated: onDiscardCreated,
            onDismiss: { [weak self] in if self?.activePopover?.presentationID == presentationID { self?.dismiss() } }
        )
    }

    private func pinCurrentPreview() {
        guard var active = activePopover, case .preview(pinned: false) = active.kind else { return }
        active.kind = .preview(pinned: true); activePopover = active; hoverDismissTask?.cancel()
    }

    private func resumeSuspendedPreview(
        _ targetPopover: NSPopover, model: AnnotationPreviewModel, configuration: AnnotationPreviewConfiguration,
        state: ActivePopover, annotation: Annotation, page: PDFPage
    ) {
        guard let hostView, hostView.window != nil else {
            targetPopover.animates = false; targetPopover.close()
            return
        }
        let anchor = hostView.convert(AnnotationOverlayRenderer.anchorBounds(for: annotation), from: page)
        guard Self.isValidAnchorRect(anchor) else {
            targetPopover.animates = false; targetPopover.close()
            return
        }
        let reduceMotion = ReaderMotion.systemReduceMotion
        activePopover = state; positionedAnnotation = annotation; positionedPage = page; popover = targetPopover; lastPositionedAnchor = anchor
        model.updatePendingEdit(nil)
        model.configuration = configuration

        let targetSize = NSSize(width: AnnotationPopoverView.width, height: AnnotationPopoverView.preferredHeight(for: annotation.contents ?? ""))
        targetPopover.animates = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0; ctx.allowsImplicitAnimation = false
            targetPopover.contentSize = targetSize
        }
        let edge = showRelative(targetPopover, anchor: anchor, in: hostView)
        applyOpaqueCardStyle(to: targetPopover)
        targetPopover.animates = !reduceMotion

        if let popWindow = targetPopover.contentViewController?.view.window {
            popWindow.ignoresMouseEvents = false
            if reduceMotion {
                popWindow.alphaValue = 1
            } else {
                popWindow.alphaValue = 0
                animatePopoverMotion(on: targetPopover, edge: edge, entering: true)
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = ReaderMotion.fadeIn
                    ctx.timingFunction = ReaderMotion.easeOutTimingFunction()
                    ctx.allowsImplicitAnimation = true
                    popWindow.animator().alphaValue = 1
                }
            }
        }
        monitorClicksInsidePopover()
        if case .preview(pinned: false) = state.kind { monitorHoverPreview(for: annotation.id) }
    }

    private func crossfadePreview(
        in popover: NSPopover, model: AnnotationPreviewModel, configuration: AnnotationPreviewConfiguration,
        state: ActivePopover, annotation: Annotation, page: PDFPage
    ) {
        guard let hostView, hostView.window != nil else { closeCurrentPopover(animated: false, commitPendingEdit: true); return }
        flushPendingEdit(from: popover)
        activePopover = state; positionedAnnotation = annotation; positionedPage = page
        model.configuration = configuration
        let anchor = hostView.convert(AnnotationOverlayRenderer.anchorBounds(for: annotation), from: page)
        guard Self.isValidAnchorRect(anchor) else { closeCurrentPopover(animated: false, commitPendingEdit: false); return }
        lastPositionedAnchor = anchor

        let restore = !ReaderMotion.systemReduceMotion
        popover.animates = false
        let target = NSSize(width: AnnotationPopoverView.width, height: AnnotationPopoverView.preferredHeight(for: annotation.contents ?? ""))
        if abs(popover.contentSize.height - target.height) > 0.5 || abs(popover.contentSize.width - target.width) > 0.5 {
            NSAnimationContext.runAnimationGroup { ctx in ctx.duration = 0; ctx.allowsImplicitAnimation = false; popover.contentSize = target }
        }
        showRelative(popover, anchor: anchor, in: hostView)
        applyOpaqueCardStyle(to: popover)
        resetPopoverVisualState(popover)
        popover.animates = restore
        monitorClicksInsidePopover()
        if case .preview(pinned: false) = state.kind { monitorHoverPreview(for: annotation.id) }
    }

    private func showPopover(_ newPopover: NSPopover, state: ActivePopover, annotation: Annotation, page: PDFPage) {
        guard let hostView, hostView.window != nil else { return }
        let anchor = hostView.convert(AnnotationOverlayRenderer.anchorBounds(for: annotation), from: page)
        guard Self.isValidAnchorRect(anchor) else { return }
        let reduceMotion = ReaderMotion.systemReduceMotion
        newPopover.animates = !reduceMotion
        let edge = showRelative(newPopover, anchor: anchor, in: hostView)
        applyOpaqueCardStyle(to: newPopover)
        resetPopoverVisualState(newPopover)
        if !reduceMotion { animatePopoverMotion(on: newPopover, edge: edge, entering: true) }
        popover = newPopover; activePopover = state; positionedAnnotation = annotation; positionedPage = page; lastPositionedAnchor = anchor
        monitorClicksInsidePopover()
        if case .preview(pinned: false) = state.kind { monitorHoverPreview(for: state.annotationID) }
    }

    private func resetPopoverVisualState(_ target: NSPopover) {
        target.contentViewController?.view.layer?.removeAnimation(forKey: "annotview.popoverMotion")
        if let popWindow = target.contentViewController?.view.window {
            popWindow.ignoresMouseEvents = false
            popWindow.alphaValue = 1
        }
    }

    @discardableResult
    private func showRelative(_ target: NSPopover, anchor: CGRect, in hostView: AnnotationPDFView) -> NSRectEdge {
        let edge = Self.preferredEdge(for: anchor, in: hostView)
        lastPreferredEdge = edge
        target.show(relativeTo: anchor, of: hostView, preferredEdge: edge)
        return edge
    }

    private func monitorClicksInsidePopover() {
        guard popoverMouseDownMonitor == nil else { return }
        popoverMouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            if let self, event.window === self.popover?.contentViewController?.view.window { self.pinCurrentPreview() }
            return event
        }
    }

    // MARK: - Geometry & Repositioning

    static func visibleContentRect(bounds: CGRect, topContentInset: CGFloat, isFlipped: Bool) -> CGRect {
        let inset = max(0, min(topContentInset, bounds.height))
        return CGRect(x: bounds.minX, y: isFlipped ? bounds.minY + inset : bounds.minY, width: bounds.width, height: max(0, bounds.height - inset))
    }

    static func isAnchorVisible(_ anchor: CGRect, inBounds bounds: CGRect, topContentInset: CGFloat, isFlipped: Bool) -> Bool {
        guard !anchor.isNull, !anchor.isEmpty else { return false }
        let vis = visibleContentRect(bounds: bounds, topContentInset: topContentInset, isFlipped: isFlipped)
        return !vis.isEmpty && vis.intersects(anchor)
    }

    static func preferredEdge(for anchor: CGRect, in hostBounds: CGRect) -> NSRectEdge {
        (anchor.maxX + AnnotationPopoverView.width + 24 > hostBounds.maxX && anchor.minX >= AnnotationPopoverView.width + 16) ? .minX : .maxX
    }

    static func preferredEdge(for anchor: CGRect, in hostView: AnnotationPDFView) -> NSRectEdge {
        preferredEdge(for: anchor, in: hostView.bounds)
    }

    private static func isValidAnchorRect(_ r: CGRect) -> Bool {
        !r.isNull && !r.isInfinite && r.origin.x.isFinite && r.origin.y.isFinite && r.size.width.isFinite && r.size.height.isFinite
    }

    func reposition() {
        guard let popover, popover.isShown, let hostView, hostView.window != nil,
              let annotation = positionedAnnotation, let page = positionedPage else { return }
        let anchor = hostView.convert(AnnotationOverlayRenderer.anchorBounds(for: annotation), from: page)
        guard Self.isValidAnchorRect(anchor),
              Self.isAnchorVisible(anchor, inBounds: hostView.bounds, topContentInset: hostView.topContentInset, isFlipped: hostView.isFlipped) else {
            if case .preview = activePopover?.kind { pendingShow = nil; closeCurrentPopover(animated: false, commitPendingEdit: true) }
            return
        }
        if let last = lastPositionedAnchor,
           abs(last.origin.x - anchor.origin.x) < 0.25 && abs(last.origin.y - anchor.origin.y) < 0.25
               && abs(last.size.width - anchor.size.width) < 0.25 && abs(last.size.height - anchor.size.height) < 0.25 { return }
        let edge = Self.preferredEdge(for: anchor, in: hostView)
        if edge == lastPreferredEdge,
           let last = lastPositionedAnchor,
           let hostWindow = hostView.window,
           let popWindow = popover.contentViewController?.view.window {
            let oldScreen = hostWindow.convertToScreen(hostView.convert(last, to: nil))
            let newScreen = hostWindow.convertToScreen(hostView.convert(anchor, to: nil))
            let dx = (edge == .maxX ? newScreen.maxX - oldScreen.maxX : newScreen.minX - oldScreen.minX)
            let dy = newScreen.midY - oldScreen.midY
            lastPositionedAnchor = anchor
            if dx.isFinite && dy.isFinite && (abs(dx) > 0.01 || abs(dy) > 0.01) {
                var origin = popWindow.frame.origin
                origin.x += dx
                origin.y += dy
                popWindow.setFrameOrigin(origin)
            }
            return
        }
        lastPositionedAnchor = anchor
        let restore = !ReaderMotion.systemReduceMotion
        popover.animates = false
        showRelative(popover, anchor: anchor, in: hostView)
        popover.animates = restore
    }

    // MARK: - Styling, Motion & Teardown

    private func applyOpaqueCardStyle(to popover: NSPopover) {
        let appearance = hostView?.window?.effectiveAppearance
        if let appearance { popover.appearance = appearance }
        guard let frameView = popover.contentViewController?.view.superview else { return }
        let popID = ObjectIdentifier(popover)
        let appName = (appearance ?? frameView.effectiveAppearance).name
        if let styled = styledPopoverAppearance, styled.popoverID == popID, styled.appearanceName == appName,
           frameView.layer?.backgroundColor != nil {
            return
        }
        for v in frameView.subviews where String(describing: type(of: v)).contains("Glass") { v.isHidden = true }
        frameView.wantsLayer = true
        var color: CGColor?
        frameView.effectiveAppearance.performAsCurrentDrawingAppearance { color = NSColor.textBackgroundColor.cgColor }
        frameView.layer?.backgroundColor = color
        styledPopoverAppearance = (popID, appName)
    }

    private func animatePopoverMotion(on popover: NSPopover, edge: NSRectEdge, entering: Bool) {
        guard let cv = popover.contentViewController?.view else { return }
        cv.wantsLayer = true
        guard let layer = cv.layer else { return }
        let dx: CGFloat = (edge == .minX ? 1 : -1) * (entering ? 6 : 4)
        let target = CATransform3D.centeredScale(in: cv.bounds, tx: dx, scale: entering ? 0.975 : 0.985)
        if entering {
            let anim = ReaderMotion.settleSpringAnimation(keyPath: "sublayerTransform", duration: ReaderMotion.normal)
            anim.fromValue = NSValue(caTransform3D: target); anim.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            layer.add(anim, forKey: "annotview.popoverMotion")
        } else {
            let anim = CABasicAnimation(keyPath: "sublayerTransform")
            anim.fromValue = NSValue(caTransform3D: layer.presentation()?.sublayerTransform ?? CATransform3DIdentity)
            anim.toValue = NSValue(caTransform3D: target)
            anim.duration = ReaderMotion.quick; anim.timingFunction = ReaderMotion.easeOutTimingFunction()
            anim.fillMode = .forwards; anim.isRemovedOnCompletion = false
            layer.add(anim, forKey: "annotview.popoverMotion")
        }
    }

    private func flushPendingEdit(from target: NSPopover?, commit: Bool = true) {
        guard let pending = previewModel(of: target)?.consumePendingEdit(), commit else { return }
        Task { @MainActor in _ = await pending.onSave(pending.contents) }
    }

    private func closeCurrentPopover(animated: Bool = true, commitPendingEdit: Bool = true) {
        hostView?.cancelPendingHoverPresentation()
        let closing = popover
        let restoreKeyWindow = activeWindow?.isKeyWindow == true
        flushPendingEdit(from: closing, commit: commitPendingEdit)
        clearActivePopoverState()
        if restoreKeyWindow { hostView?.window?.makeKey() }
        guard let closing else { return }
        guard animated, !ReaderMotion.systemReduceMotion, closing.isShown,
              let window = closing.contentViewController?.view.window else {
            closing.animates = false; closing.close(); return
        }
        closing.animates = false
        fadingPopover = closing
        animatePopoverMotion(on: closing, edge: lastPreferredEdge, entering: false)
        let finishClose: @Sendable () -> Void = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.fadingPopover === closing else { return }
                    self.fadingPopover = nil
                    if closing.isShown { closing.close() }
                    self.resetPopoverVisualState(closing)
                    self.schedulePendingShowFlush()
                }
            }
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = ReaderMotion.quick; ctx.timingFunction = ReaderMotion.easeOutTimingFunction()
            ctx.allowsImplicitAnimation = true; window.animator().alphaValue = 0
        } completionHandler: { finishClose() }
        DispatchQueue.main.asyncAfter(deadline: .now() + ReaderMotion.quick + 0.05) { finishClose() }
    }

    private func monitorHoverPreview(for annotationID: UUID) {
        hoverDismissTask?.cancel()
        hoverDismissTask = Task { @MainActor [weak self] in
            var misses = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(60))
                guard !Task.isCancelled, let self,
                      self.activePopover?.annotationID == annotationID,
                      self.activePopover?.kind == .preview(pinned: false) else { return }
                let pt = NSEvent.mouseLocation
                let inPopover = self.popover?.contentViewController?.view.window?.frame.contains(pt) == true
                if inPopover || self.hostView?.isMouseInsideAnnotationOrCommentable(annotationID, at: pt) == true {
                    misses = 0
                } else {
                    misses += 1
                    if misses >= 2 { self.dismiss(); return }
                }
            }
        }
    }
}
