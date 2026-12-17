import PDFKit

@MainActor
final class AnnotationInteractionController {
    private let onHoveredAnnotationChanged: @MainActor (UUID?) -> Void
    private let onTransientAnnotationChanged: @MainActor (UUID?) -> Void
    private let onTransientOpacityChanged: (@MainActor (CGFloat) -> Void)?
    private var suppressedHoverID: UUID?
    private var hoverPresentationTask: Task<Void, Never>?
    private var transientHighlightTask: Task<Void, Never>?

    var transientHoldDuration: Duration = .milliseconds(1_800)
    var transientFadeOutDuration: TimeInterval = ReaderMotion.fadeOut
    var transientFadeFrameInterval: Duration = .milliseconds(16)
    var currentTime: @MainActor () -> TimeInterval = { CACurrentMediaTime() }
    var reduceMotionOverride: Bool?

    private(set) var hoveredAnnotationID: UUID? {
        didSet { if oldValue != hoveredAnnotationID { onHoveredAnnotationChanged(hoveredAnnotationID) } }
    }
    private(set) var transientAnnotationID: UUID? {
        didSet { if oldValue != transientAnnotationID { onTransientAnnotationChanged(transientAnnotationID) } }
    }
    private(set) var transientOpacity: CGFloat = 0 {
        didSet { if abs(oldValue - transientOpacity) > 0.0005 { onTransientOpacityChanged?(transientOpacity) } }
    }

    init(
        onHoveredAnnotationChanged: @escaping @MainActor (UUID?) -> Void,
        onTransientAnnotationChanged: @escaping @MainActor (UUID?) -> Void,
        onTransientOpacityChanged: (@MainActor (CGFloat) -> Void)? = nil
    ) {
        self.onHoveredAnnotationChanged = onHoveredAnnotationChanged
        self.onTransientAnnotationChanged = onTransientAnnotationChanged
        self.onTransientOpacityChanged = onTransientOpacityChanged
    }

    private static let hoverPresentationDelay: Duration = .milliseconds(60)

    func updateHover(
        annotation: Annotation?, page: PDFPage?,
        presentationContext: AnnotationPresentationContext, presentedAnnotationID: UUID?,
        present: @escaping @MainActor (Annotation, PDFPage) -> Void
    ) {
        guard let annotation, let page else { clearHover(); return }
        if hoveredAnnotationID != annotation.id {
            hoverPresentationTask?.cancel()
            suppressedHoverID = nil
            hoveredAnnotationID = annotation.id
        }
        guard suppressedHoverID != annotation.id,
              !(presentationContext != .none && presentedAnnotationID == annotation.id),
              AnnotationPresentationPolicy.action(for: annotation, request: .hover, context: presentationContext) != .ignore else { return }

        hoverPresentationTask?.cancel()
        hoverPresentationTask = Task { @MainActor [weak self, weak page] in
            try? await Task.sleep(for: Self.hoverPresentationDelay)
            guard !Task.isCancelled, self?.hoveredAnnotationID == annotation.id, let page else { return }
            present(annotation, page)
        }
    }

    func suppressHoverUntilExit() {
        suppressedHoverID = hoveredAnnotationID
        cancelPendingHoverPresentation()
    }

    func clearHover() { suppressedHoverID = nil; hoveredAnnotationID = nil; hoverPresentationTask?.cancel() }
    func cancelPendingHoverPresentation() { hoverPresentationTask?.cancel() }

    private func clearTransient() {
        transientHighlightTask?.cancel()
        transientOpacity = 0
        transientAnnotationID = nil
    }

    func flash(_ annotation: Annotation) {
        guard annotation.kind.isMarkup, !AnnotationOverlayRenderer.quadrilaterals(from: annotation).isEmpty else { return }
        transientHighlightTask?.cancel()
        transientOpacity = 1.0
        transientAnnotationID = annotation.id
        let hold = transientHoldDuration, fade = transientFadeOutDuration
        let reduceMotion = reduceMotionOverride ?? ReaderMotion.systemReduceMotion

        transientHighlightTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: hold)
            guard let self, !Task.isCancelled, self.transientAnnotationID == annotation.id else { return }
            if reduceMotion || fade <= 0 { self.clearTransient(); return }
            let start = self.currentTime(), interval = self.transientFadeFrameInterval
            while !Task.isCancelled, self.transientAnnotationID == annotation.id {
                let progress = min(1.0, max(0.0, self.currentTime() - start) / fade)
                self.transientOpacity = CGFloat(max(0.0, 1.0 - ReaderMotion.glideEase(progress)))
                if progress >= 1.0 { break }
                try? await Task.sleep(for: interval)
            }
            if !Task.isCancelled, self.transientAnnotationID == annotation.id { self.clearTransient() }
        }
    }

    func reconcile(availableAnnotationIDs ids: Set<UUID>) {
        if let h = hoveredAnnotationID, !ids.contains(h) { clearHover() }
        if let t = transientAnnotationID, !ids.contains(t) { clearTransient() }
    }

    func reset() { clearHover(); clearTransient() }
}
