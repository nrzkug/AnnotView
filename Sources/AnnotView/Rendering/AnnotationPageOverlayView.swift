import AppKit
import PDFKit
import QuartzCore

/// Shared 120Hz `CADisplayLink` driver with headless `Timer` fallback when off-window.
@MainActor
final class DisplayLinkDriver: NSObject {
    private var displayLink: CADisplayLink?
    private var fallbackTimer: Timer?
    private var handler: (@MainActor (CFTimeInterval) -> Void)?

    var isActive: Bool { displayLink != nil || fallbackTimer != nil }

    func start(in view: NSView, onTick: @escaping @MainActor (CFTimeInterval) -> Void) {
        guard !isActive else { return }
        handler = onTick
        if view.window != nil {
            let link = view.displayLink(target: self, selector: #selector(tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else {
            let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.handler?(CACurrentMediaTime()) }
            }
            RunLoop.main.add(timer, forMode: .common)
            fallbackTimer = timer
        }
    }

    func stop() {
        displayLink?.invalidate(); displayLink = nil
        fallbackTimer?.invalidate(); fallbackTimer = nil
        handler = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        handler?(link.targetTimestamp > 0 ? link.targetTimestamp : CACurrentMediaTime())
    }
}

/// Per-page annotation overlay with a separate lightweight interaction layer for 120Hz hover/selection fades.
final class AnnotationPageOverlayView: NSView {
    weak var pdfView: AnnotationPDFView?
    weak var page: PDFPage?
    let pageIndex: Int
    private var annotationIDs: Set<UUID>
    private(set) var displayInvalidationCount = 0
    private let interactionOverlayView = AnnotationInteractionOverlayView()
    private var hoverFades: [UUID: AsymmetricFade] = [:]
    private var selectionFades: [UUID: AsymmetricFade] = [:]
    private let fadeDriver = DisplayLinkDriver()

    private var shouldAnimateFades: Bool { !(pdfView?.isReduceMotionEnabled ?? ReaderMotion.systemReduceMotion) }
    var isFadeAnimationActive: Bool { fadeDriver.isActive }
    private var hasMovingFades: Bool { hoverFades.values.contains(where: \.isMoving) || selectionFades.values.contains(where: \.isMoving) }

    var hoveredAnnotationID: UUID? {
        didSet {
            guard oldValue != hoveredAnnotationID, containsAnnotation(oldValue) || containsAnnotation(hoveredAnnotationID) else { return }
            updateFadeTargets(in: &hoverFades, previousID: oldValue, nextID: hoveredAnnotationID)
            syncFadeDriver()
        }
    }

    var selectedAnnotationID: UUID? {
        didSet {
            guard oldValue != selectedAnnotationID, containsAnnotation(oldValue) || containsAnnotation(selectedAnnotationID) else { return }
            updateFadeTargets(in: &selectionFades, previousID: oldValue, nextID: selectedAnnotationID)
            syncFadeDriver()
        }
    }

    var transientAnnotationID: UUID? {
        didSet {
            guard oldValue != transientAnnotationID, containsAnnotation(oldValue) || containsAnnotation(transientAnnotationID) else { return }
            markInteractionNeedsDisplay(for: [oldValue, transientAnnotationID].compactMap { $0 })
        }
    }

    var transientHighlightAlpha: CGFloat = 1.0 {
        didSet {
            guard abs(oldValue - transientHighlightAlpha) > 0.0005, let id = transientAnnotationID, containsAnnotation(id) else { return }
            markInteractionNeedsDisplay(for: [id])
        }
    }

    var annotations: [Annotation] {
        didSet {
            guard oldValue != annotations else { return }
            annotationIDs = Set(annotations.map(\.id))
            hoverFades = hoverFades.filter { annotationIDs.contains($0.key) }
            selectionFades = selectionFades.filter { annotationIDs.contains($0.key) }
            if !hasMovingFades { fadeDriver.stop() }
            displayInvalidationCount &+= 1
            needsDisplay = true
            interactionOverlayView.needsDisplay = true
        }
    }

    init(
        pdfView: AnnotationPDFView, page: PDFPage, pageIndex: Int, annotations: [Annotation],
        hoveredAnnotationID: UUID?, transientAnnotationID: UUID?, selectedAnnotationID: UUID?, transientHighlightAlpha: CGFloat = 1.0
    ) {
        self.pdfView = pdfView; self.page = page; self.pageIndex = pageIndex
        self.annotations = annotations; self.annotationIDs = Set(annotations.map(\.id))
        self.hoveredAnnotationID = hoveredAnnotationID; self.transientAnnotationID = transientAnnotationID
        self.selectedAnnotationID = selectedAnnotationID; self.transientHighlightAlpha = transientHighlightAlpha
        super.init(frame: .zero)
        let now = CACurrentMediaTime()
        if let id = hoveredAnnotationID, annotationIDs.contains(id) { hoverFades[id] = AsymmetricFade(initial: 1, now: now) }
        if let id = selectedAnnotationID, annotationIDs.contains(id) { selectionFades[id] = AsymmetricFade(initial: 1, now: now) }
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        interactionOverlayView.owner = self
        interactionOverlayView.autoresizingMask = [.width, .height]
        interactionOverlayView.frame = bounds
        addSubview(interactionOverlayView)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func containsAnnotation(_ id: UUID?) -> Bool { id.map(annotationIDs.contains) == true }
    func hoverFadeOpacity(for id: UUID) -> CGFloat { CGFloat(hoverFades[id]?.value ?? 0) }
    func selectionFadeOpacity(for id: UUID) -> CGFloat { CGFloat(selectionFades[id]?.value ?? 0) }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { fadeDriver.stop() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func updateFadeTargets(in fades: inout [UUID: AsymmetricFade], previousID: UUID?, nextID: UUID?) {
        let now = CACurrentMediaTime(), animate = shouldAnimateFades
        var dirty: [UUID] = []
        if let prev = previousID, containsAnnotation(prev) {
            var fade = fades[prev] ?? AsymmetricFade(initial: 1, now: now)
            fade.step(visible: false, now: now, animate: animate)
            fades[prev] = fade.isGone ? nil : fade
            dirty.append(prev)
        }
        if let next = nextID, containsAnnotation(next) {
            var fade = fades[next] ?? AsymmetricFade(initial: animate ? 0 : 1, now: now)
            fade.step(visible: true, now: now, animate: animate)
            fades[next] = fade
            dirty.append(next)
        }
        if !dirty.isEmpty { markInteractionNeedsDisplay(for: dirty) }
    }

    private func syncFadeDriver() {
        if shouldAnimateFades && hasMovingFades {
            fadeDriver.start(in: self) { [weak self] now in self?.stepInteractionFades(at: now) }
        } else {
            fadeDriver.stop()
        }
    }

    func stepInteractionFades(at now: CFTimeInterval = CACurrentMediaTime()) {
        let animate = shouldAnimateFades
        var dirty = stepFades(&hoverFades, activeID: hoveredAnnotationID, now: now, animate: animate)
        dirty += stepFades(&selectionFades, activeID: selectedAnnotationID, now: now, animate: animate)
        if !dirty.isEmpty { markInteractionNeedsDisplay(for: dirty) }
        if !animate || !hasMovingFades { fadeDriver.stop() }
    }

    private func stepFades(_ fades: inout [UUID: AsymmetricFade], activeID: UUID?, now: CFTimeInterval, animate: Bool) -> [UUID] {
        var dirty: [UUID] = []
        for id in Array(fades.keys) {
            guard var fade = fades[id] else { continue }
            let before = fade.value
            let after = fade.step(visible: id == activeID && containsAnnotation(id), now: now, animate: animate)
            if abs(after - before) > 1e-4 || fade.isGone { dirty.append(id) }
            fades[id] = fade.isGone ? nil : fade
        }
        return dirty
    }

    private func markInteractionNeedsDisplay(for ids: [UUID]) {
        displayInvalidationCount &+= 1
        guard let transform = pageToOverlayTransform() else { interactionOverlayView.needsDisplay = true; return }
        let idSet = Set(ids)
        let dirty = annotations.reduce(CGRect.null) { acc, a in
            guard idSet.contains(a.id) else { return acc }
            return acc.union(AnnotationOverlayRenderer.visualBounds(for: a).insetBy(dx: -4, dy: -4).applying(transform))
        }
        if dirty.isNull || dirty.isEmpty { interactionOverlayView.needsDisplay = true }
        else { interactionOverlayView.setNeedsDisplay(dirty.insetBy(dx: -4, dy: -4)) }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !annotations.isEmpty, let ctx = NSGraphicsContext.current?.cgContext, let t = pageToOverlayTransform() else { return }
        let det = t.a * t.d - t.b * t.c
        let pageDirty: CGRect? = abs(det) > 1e-9 ? dirtyRect.applying(t.inverted()).insetBy(dx: -4, dy: -4) : nil
        ctx.saveGState()
        ctx.concatenate(t)
        AnnotationOverlayRenderer.draw(annotations, context: ctx, dirtyRect: pageDirty)
        ctx.restoreGState()
    }

    fileprivate func drawInteractionLayer() {
        guard !annotations.isEmpty else { return }
        let sels = selectionFades.filter { $0.value.value > 0.001 && annotationIDs.contains($0.key) }
        let hovs = hoverFades.filter { $0.value.value > 0.001 && annotationIDs.contains($0.key) }
        let hoverStrong = hoveredAnnotationID.flatMap { hovs[$0]?.value ?? 0 } ?? 0 > 0.5
        let showTransient = !hoverStrong && transientHighlightAlpha > 0.001 && containsAnnotation(transientAnnotationID)
        guard !sels.isEmpty || !hovs.isEmpty || showTransient,
              let ctx = NSGraphicsContext.current?.cgContext, let t = pageToOverlayTransform() else { return }

        ctx.saveGState()
        ctx.concatenate(t)
        func drawFaded(_ id: UUID, alpha: CGFloat, _ draw: (Annotation, CGContext) -> Void) {
            guard let a = annotations.last(where: { $0.id == id }) else { return }
            ctx.saveGState()
            ctx.setAlpha(min(max(alpha, 0), 1))
            draw(a, ctx)
            ctx.restoreGState()
        }
        for (id, f) in sels { drawFaded(id, alpha: CGFloat(f.value), AnnotationOverlayRenderer.drawSelection) }
        for (id, f) in hovs { drawFaded(id, alpha: CGFloat(f.value), AnnotationOverlayRenderer.drawHover) }
        if showTransient, let tid = transientAnnotationID, hovs[tid] == nil {
            drawFaded(tid, alpha: transientHighlightAlpha, AnnotationOverlayRenderer.drawHover)
        }
        ctx.restoreGState()
    }

    private func pageToOverlayTransform() -> CGAffineTransform? {
        guard let pdfView, let page else { return nil }
        let b = page.bounds(for: pdfView.displayBox)
        let map: (CGPoint) -> CGPoint = { self.convert(pdfView.convert($0, from: page), from: pdfView) }
        return PageOverlayGeometry.affineTransform(
            pageBounds: b, localOrigin: map(b.origin),
            localXBasis: map(CGPoint(x: b.minX + 1, y: b.minY)), localYBasis: map(CGPoint(x: b.minX, y: b.minY + 1))
        )
    }
}

private final class AnnotationInteractionOverlayView: NSView {
    weak var owner: AnnotationPageOverlayView?
    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true; layer?.backgroundColor = NSColor.clear.cgColor }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) { super.draw(dirtyRect); owner?.drawInteractionLayer() }
}
