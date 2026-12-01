import PDFKit

@MainActor
final class AnnotationInteractionController {
    private let onHoveredAnnotationChanged: @MainActor (UUID?) -> Void
    private let onTransientAnnotationChanged: @MainActor (UUID?) -> Void
    private let onTransientOpacityChanged: (@MainActor (CGFloat) -> Void)?
    private var hoverPresentationTask: Task<Void, Never>?
    private var transientHighlightTask: Task<Void, Never>?

    /// Hold duration before the transient highlight begins fading out.
    var transientHoldDuration: Duration = .milliseconds(1_800)
    /// Fade-out duration for the transient highlight (`ReaderMotion.fadeOut` = 140ms).
    var transientFadeOutDuration: TimeInterval = ReaderMotion.fadeOut
    /// Frame interval between transient fade-out ticks.
    var transientFadeFrameInterval: Duration = .milliseconds(16)
    /// Monotonic time source in seconds (injectable for deterministic testing).
    var currentTime: @MainActor () -> TimeInterval = { CACurrentMediaTime() }
    /// Optional test override for `ReaderMotion.systemReduceMotion`.
    var reduceMotionOverride: Bool?

    private(set) var hoveredAnnotationID: UUID? {
        didSet {
            guard oldValue != hoveredAnnotationID else { return }
            onHoveredAnnotationChanged(hoveredAnnotationID)
        }
    }
    private(set) var transientAnnotationID: UUID? {
        didSet {
            guard oldValue != transientAnnotationID else { return }
            onTransientAnnotationChanged(transientAnnotationID)
        }
    }
    private(set) var transientOpacity: CGFloat = 0 {
        didSet {
            guard abs(oldValue - transientOpacity) > 0.0005 else { return }
            onTransientOpacityChanged?(transientOpacity)
        }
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

    /// Short enough to feel immediate, long enough that sweeping the pointer
    /// across adjacent annotations does not flash a preview.
    private static let hoverPresentationDelay: Duration = .milliseconds(60)

    func updateHover(
        annotation: Annotation?,
        page: PDFPage?,
        presentationContext: AnnotationPresentationContext,
        presentedAnnotationID: UUID?,
        present: @escaping @MainActor (Annotation, PDFPage) -> Void
    ) {
        guard let annotation, let page else {
            clearHover()
            return
        }
        // A preview/pinned/editor is already on screen for this annotation:
        // keep it without scheduling a duplicate hover task.
        if presentationContext != .none, presentedAnnotationID == annotation.id {
            if hoveredAnnotationID != annotation.id {
                hoverPresentationTask?.cancel()
                hoveredAnnotationID = annotation.id
            }
            return
        }
        // Nothing is presented for this annotation. hoveredAnnotationID can be
        // stale (a previous preview was dismissed by dragging or by the hover
        // monitor without a mouse-exit), so also reschedule when the id is
        // unchanged but the presentation is gone.
        if hoveredAnnotationID != annotation.id {
            hoverPresentationTask?.cancel()
            hoveredAnnotationID = annotation.id
        }
        guard AnnotationPresentationPolicy.action(
            for: annotation,
            request: .hover,
            context: presentationContext
        ) != .ignore else { return }

        hoverPresentationTask?.cancel()
        hoverPresentationTask = Task { @MainActor [weak self, weak page] in
            try? await Task.sleep(for: Self.hoverPresentationDelay)
            guard !Task.isCancelled,
                  self?.hoveredAnnotationID == annotation.id,
                  let page else { return }
            present(annotation, page)
        }
    }

    func clearHover() {
        hoveredAnnotationID = nil
        hoverPresentationTask?.cancel()
    }

    func cancelPendingHoverPresentation() {
        hoverPresentationTask?.cancel()
    }

    func flash(_ annotation: Annotation) {
        guard annotation.kind == .highlight
                || annotation.kind == .underline
                || annotation.kind == .strikeout,
              !AnnotationOverlayRenderer.quadrilaterals(from: annotation).isEmpty else { return }

        transientHighlightTask?.cancel()
        transientOpacity = 1.0
        transientAnnotationID = annotation.id
        let holdDuration = transientHoldDuration
        let fadeDuration = transientFadeOutDuration
        let reduceMotion = reduceMotionOverride ?? ReaderMotion.systemReduceMotion

        transientHighlightTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: holdDuration)
            guard let self, !Task.isCancelled, self.transientAnnotationID == annotation.id else { return }

            if reduceMotion || fadeDuration <= 0 {
                self.transientOpacity = 0
                self.transientAnnotationID = nil
                return
            }

            let fadeStart = self.currentTime()
            let frameInterval = self.transientFadeFrameInterval
            while !Task.isCancelled, self.transientAnnotationID == annotation.id {
                let seconds = max(0.0, self.currentTime() - fadeStart)
                let progress = min(1.0, seconds / fadeDuration)
                // Smooth ease-out fade from 1.0 -> 0.0 over ReaderMotion.fadeOut (140ms).
                let eased = 1.0 - pow(1.0 - progress, 2.0)
                self.transientOpacity = CGFloat(max(0.0, 1.0 - eased))
                if progress >= 1.0 {
                    break
                }
                try? await Task.sleep(for: frameInterval)
            }
            guard !Task.isCancelled, self.transientAnnotationID == annotation.id else { return }
            self.transientOpacity = 0
            self.transientAnnotationID = nil
        }
    }

    func reconcile(availableAnnotationIDs: Set<UUID>) {
        if let hoveredAnnotationID, !availableAnnotationIDs.contains(hoveredAnnotationID) {
            clearHover()
        }
        if let transientAnnotationID, !availableAnnotationIDs.contains(transientAnnotationID) {
            transientHighlightTask?.cancel()
            transientOpacity = 0
            self.transientAnnotationID = nil
        }
    }

    func reset() {
        hoverPresentationTask?.cancel()
        transientHighlightTask?.cancel()
        hoveredAnnotationID = nil
        transientOpacity = 0
        transientAnnotationID = nil
    }
}
