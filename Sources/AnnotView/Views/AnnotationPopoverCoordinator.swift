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
        switch AnnotationPresentationPolicy.action(for: annotation, request: request, context: policyContext) {
        case .ignore: return
        case .dismiss: dismiss()
        case let .preview(pinned): present(annotation, on: page, kind: .preview(pinned: pinned))
        case .editor: present(annotation, on: page, kind: .editor)
        }
    }

    func dismiss() { pendingShow = nil; closeCurrentPopover(commitPendingEdit: true) }

    func dismiss(for annotationID: UUID) {
        guard activePopover?.annotationID == annotationID else { return }
        pendingShow = nil; closeCurrentPopover(commitPendingEdit: false)
    }

    func dismissPreviewIfDifferent(from targetAnnotationID: UUID) {
        guard let active = activePopover, active.annotationID != targetAnnotationID, case .preview = active.kind else { return }
        pendingShow = nil; closeCurrentPopover(animated: false, commitPendingEdit: true)
    }

    func reset() {
        pendingShow = nil; pendingFlushTask?.cancel(); pendingFlushTask = nil
        closeCurrentPopover(animated: false, commitPendingEdit: false)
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

    func popoverWillClose(_ notification: Notification) { flushPendingEdit(from: notification.object as? NSPopover) }

    func popoverDidClose(_ notification: Notification) {
        guard let closed = notification.object as? NSPopover else { return }
        if closed === popover { clearActivePopoverState() }
        if closed === fadingPopover { fadingPopover = nil }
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

    private func present(_ annotation: Annotation, on page: PDFPage, kind: ActivePopover.Kind) {
        let isEditor = (kind == .editor)
        if var active = activePopover, active.annotationID == annotation.id, popover?.isShown == true {
            if isEditor {
                guard active.kind != .editor, let model = previewModel(of: popover) else { return }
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
        let config = makePreviewConfiguration(for: annotation, presentationID: presentationID, startEditing: isEditor)

        if !isEditor, popover?.isShown == true, case .preview = activePopover?.kind,
           let popover, let model = previewModel(of: popover) {
            crossfadePreview(in: popover, model: model, configuration: config, state: state, annotation: annotation, page: page)
            return
        }

        let size = NSSize(width: AnnotationPopoverView.width, height: AnnotationPopoverView.preferredHeight(for: annotation.contents ?? ""))
        let newPopover = NSPopover()
        newPopover.behavior = .semitransient
        newPopover.animates = !ReaderMotion.systemReduceMotion
        newPopover.delegate = self
        newPopover.contentSize = size
        newPopover.contentViewController = NSHostingController(rootView: AnnotationPreviewSwapView(model: AnnotationPreviewModel(configuration: config)))

        guard hostView != nil else { return }
        if popover?.isShown == true || pendingShow != nil || fadingPopover != nil {
            let hadShown = popover?.isShown == true
            pendingShow = PendingShow(popover: newPopover, state: state, annotation: annotation, page: page)
            if hadShown { closeCurrentPopover(animated: false) }
        } else {
            showPopover(newPopover, state: state, annotation: annotation, page: page)
        }
    }

    private func makePreviewConfiguration(for annotation: Annotation, presentationID: UUID, startEditing: Bool) -> AnnotationPreviewConfiguration {
        AnnotationPreviewConfiguration(
            annotation: annotation, startEditing: startEditing,
            onSave: { [weak self] contents in
                guard let host = self?.hostView, let update = host.onUpdateAnnotation else { return false }
                return await update(host.liveAnnotation(id: annotation.id, fallback: annotation), contents)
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
            onDismiss: { [weak self] in if self?.activePopover?.presentationID == presentationID { self?.dismiss() } }
        )
    }

    private func pinCurrentPreview() {
        guard var active = activePopover, case .preview(pinned: false) = active.kind else { return }
        active.kind = .preview(pinned: true); activePopover = active; hoverDismissTask?.cancel()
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
        NSAnimationContext.runAnimationGroup { ctx in ctx.duration = 0; ctx.allowsImplicitAnimation = false; popover.contentSize = target }
        showRelative(popover, anchor: anchor, in: hostView)
        applyOpaqueCardStyle(to: popover)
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
        if !reduceMotion { animatePopoverMotion(on: newPopover, edge: edge, entering: true) }
        popover = newPopover; activePopover = state; positionedAnnotation = annotation; positionedPage = page; lastPositionedAnchor = anchor
        monitorClicksInsidePopover()
        if case .preview(pinned: false) = state.kind { monitorHoverPreview(for: state.annotationID) }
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
        lastPositionedAnchor = anchor
        let restore = !ReaderMotion.systemReduceMotion
        popover.animates = false
        showRelative(popover, anchor: anchor, in: hostView)
        popover.animates = restore
    }

    // MARK: - Styling, Motion & Teardown

    private func applyOpaqueCardStyle(to popover: NSPopover) {
        if let appearance = hostView?.window?.effectiveAppearance { popover.appearance = appearance }
        guard let frameView = popover.contentViewController?.view.superview else { return }
        for v in frameView.subviews where String(describing: type(of: v)).contains("Glass") { v.isHidden = true }
        frameView.wantsLayer = true
        var color: CGColor?
        frameView.effectiveAppearance.performAsCurrentDrawingAppearance { color = NSColor.textBackgroundColor.cgColor }
        frameView.layer?.backgroundColor = color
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
        flushPendingEdit(from: closing, commit: commitPendingEdit)
        clearActivePopoverState()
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
                    if closing.isShown { closing.close() }
                    guard let self, self.fadingPopover === closing else { return }
                    self.fadingPopover = nil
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
                if inPopover || self.hostView?.mouseIsInsideAnnotation(annotationID, at: pt) == true
                    || self.hostView?.commentableAnnotationID(at: pt) != nil {
                    misses = 0
                } else {
                    misses += 1
                    if misses >= 2 { self.dismiss(); return }
                }
            }
        }
    }
}
