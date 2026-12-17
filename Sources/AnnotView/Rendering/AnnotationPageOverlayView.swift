import AppKit
import PDFKit
import QuartzCore

/// Shared 120Hz `CADisplayLink` driver with headless `Timer` fallback when off-window.
@MainActor
final class DisplayLinkDriver: NSObject {
    private var displayLink: CADisplayLink?
    private var fallbackTimer: Timer?
    private var handler: (@MainActor (CFTimeInterval) -> Void)?
    private(set) var lastFrameDuration: CFTimeInterval = 1.0 / 60.0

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
        if link.duration > 0 { lastFrameDuration = link.duration }
        handler?(link.targetTimestamp > 0 ? link.targetTimestamp : CACurrentMediaTime())
    }
}

/// Per-page annotation overlay with GPU-composited `CAShapeLayer` interaction highlights
/// so hover, selection, and transient fades never trigger CPU redraws or full-page bitmap uploads.
final class AnnotationPageOverlayView: NSView {
    private enum LayerRole: Hashable { case selection, hover, transient }
    private struct LayerKey: Hashable { let role: LayerRole; let id: UUID }

    weak var pdfView: AnnotationPDFView?
    weak var page: PDFPage?
    let pageIndex: Int
    private var annotationIDs: Set<UUID>
    private var annotationsByID: [UUID: Annotation]
    private(set) var displayInvalidationCount = 0
    private let interactionOverlayView = AnnotationInteractionOverlayView()
    private var interactionShapeLayers: [LayerKey: CAShapeLayer] = [:]
    private var lastLayerTransform: CGAffineTransform?
    private var lastLayerBounds: CGRect = .zero
    private var lastLayerScaleFactor: CGFloat = 0
    private var hoverFades: [UUID: AsymmetricFade] = [:]
    private var selectionFades: [UUID: AsymmetricFade] = [:]
    private let fadeDriver = DisplayLinkDriver()

    private var shouldAnimateFades: Bool { !(pdfView?.isReduceMotionEnabled ?? ReaderMotion.systemReduceMotion) }
    var isFadeAnimationActive: Bool { fadeDriver.isActive }
    private var hasMovingFades: Bool { hoverFades.values.contains(where: \.isMoving) || selectionFades.values.contains(where: \.isMoving) }

    var hoveredAnnotationID: UUID? {
        didSet {
            guard oldValue != hoveredAnnotationID, containsAnnotation(oldValue) || containsAnnotation(hoveredAnnotationID) else { return }
            let dirty = updateFadeTargets(in: &hoverFades, previousID: oldValue, nextID: hoveredAnnotationID)
            if !dirty.isEmpty { markInteractionNeedsDisplay(for: dirty) }
            syncFadeDriver()
        }
    }

    var selectedAnnotationID: UUID? {
        didSet {
            guard oldValue != selectedAnnotationID, containsAnnotation(oldValue) || containsAnnotation(selectedAnnotationID) else { return }
            let dirty = updateFadeTargets(in: &selectionFades, previousID: oldValue, nextID: selectedAnnotationID)
            if !dirty.isEmpty { markInteractionNeedsDisplay(for: dirty) }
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
            let visuallyChanged = !Annotation.visuallyEqual(oldValue, annotations)
            annotationIDs = Set(annotations.map(\.id))
            annotationsByID = Dictionary(annotations.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            hoverFades = hoverFades.filter { annotationIDs.contains($0.key) }
            selectionFades = selectionFades.filter { annotationIDs.contains($0.key) }
            if !hasMovingFades { fadeDriver.stop() }
            if visuallyChanged {
                isHidden = annotations.isEmpty
                if annotations.isEmpty { layer?.contents = nil }
                displayInvalidationCount &+= 1
                needsDisplay = true
                syncInteractionLayers(forceRebuildPaths: true)
            } else if !interactionShapeLayers.isEmpty || !hoverFades.isEmpty || !selectionFades.isEmpty || transientAnnotationID != nil {
                syncInteractionLayers(forceRebuildPaths: false)
            }
        }
    }

    init(
        pdfView: AnnotationPDFView, page: PDFPage, pageIndex: Int, annotations: [Annotation],
        hoveredAnnotationID: UUID?, transientAnnotationID: UUID?, selectedAnnotationID: UUID?, transientHighlightAlpha: CGFloat = 1.0
    ) {
        self.pdfView = pdfView; self.page = page; self.pageIndex = pageIndex
        self.annotations = annotations; self.annotationIDs = Set(annotations.map(\.id))
        self.annotationsByID = Dictionary(annotations.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        self.hoveredAnnotationID = hoveredAnnotationID; self.transientAnnotationID = transientAnnotationID
        self.selectedAnnotationID = selectedAnnotationID; self.transientHighlightAlpha = transientHighlightAlpha
        super.init(frame: .zero)
        let now = CACurrentMediaTime()
        if let id = hoveredAnnotationID, annotationIDs.contains(id) { hoverFades[id] = AsymmetricFade(initial: 1, now: now) }
        if let id = selectedAnnotationID, annotationIDs.contains(id) { selectionFades[id] = AsymmetricFade(initial: 1, now: now) }
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.backgroundColor = NSColor.clear.cgColor
        isHidden = annotations.isEmpty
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

    override func layout() {
        super.layout()
        if !interactionShapeLayers.isEmpty || !hoverFades.isEmpty || !selectionFades.isEmpty || transientAnnotationID != nil {
            syncInteractionLayers(forceRebuildPaths: false)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func updateFadeTargets(in fades: inout [UUID: AsymmetricFade], previousID: UUID?, nextID: UUID?) -> [UUID] {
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
        return dirty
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
        _ = ids
        displayInvalidationCount &+= 1
        syncInteractionLayers(forceRebuildPaths: false)
    }

    private func syncInteractionLayers(forceRebuildPaths: Bool) {
        guard let hostLayer = interactionOverlayView.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        var desired: [(LayerKey, Annotation, Bool, Float)] = []
        let hoverStrong = hoveredAnnotationID.flatMap { hoverFades[$0]?.value ?? 0 } ?? 0 > 0.5
        for (id, fade) in selectionFades where fade.value > 0.001 {
            if let a = annotationsByID[id] { desired.append((.init(role: .selection, id: id), a, true, Float(min(max(fade.value, 0), 1)))) }
        }
        for (id, fade) in hoverFades where fade.value > 0.001 {
            if let a = annotationsByID[id] { desired.append((.init(role: .hover, id: id), a, false, Float(min(max(fade.value, 0), 1)))) }
        }
        if !hoverStrong, transientHighlightAlpha > 0.001, let tid = transientAnnotationID, hoverFades[tid] == nil,
           let a = annotationsByID[tid] {
            desired.append((.init(role: .transient, id: tid), a, false, Float(min(max(transientHighlightAlpha, 0), 1))))
        }

        if desired.isEmpty {
            if !interactionShapeLayers.isEmpty {
                interactionShapeLayers.values.forEach { $0.removeFromSuperlayer() }
                interactionShapeLayers.removeAll(keepingCapacity: true)
            }
            return
        }

        // Fast path for steady-state 120Hz opacity fades when layout/zoom & active keys are unchanged.
        let currentScale = pdfView?.scaleFactor ?? 0
        if !forceRebuildPaths, lastLayerTransform != nil,
           bounds == lastLayerBounds, currentScale == lastLayerScaleFactor,
           desired.count == interactionShapeLayers.count {
            var allMatched = true
            for (key, _, _, _) in desired where interactionShapeLayers[key] == nil {
                allMatched = false; break
            }
            if allMatched {
                for (key, _, _, opacity) in desired {
                    interactionShapeLayers[key]?.opacity = opacity
                }
                return
            }
        }

        guard let transform = pageToOverlayTransform() else { return }
        let transformChanged = forceRebuildPaths || lastLayerTransform != transform
        lastLayerTransform = transform
        lastLayerBounds = bounds
        lastLayerScaleFactor = currentScale

        var activeKeys = Set<LayerKey>(minimumCapacity: desired.count)
        let backingScale = window?.backingScaleFactor ?? 2.0
        for (key, annotation, isSelection, opacity) in desired {
            activeKeys.insert(key)
            let layer: CAShapeLayer
            let needsGeometry: Bool
            if let existing = interactionShapeLayers[key] {
                layer = existing
                needsGeometry = transformChanged
            } else {
                let created = CAShapeLayer()
                created.lineJoin = .round
                created.contentsScale = backingScale
                hostLayer.addSublayer(created)
                interactionShapeLayers[key] = created
                layer = created
                needsGeometry = true
            }
            if needsGeometry, let style = AnnotationOverlayRenderer.outlineStyle(for: annotation, isSelection: isSelection, transform: transform) {
                layer.path = style.path
                layer.strokeColor = style.strokeColor
                layer.fillColor = style.fillColor
                layer.lineWidth = style.lineWidth
            }
            layer.opacity = opacity
        }

        for key in Array(interactionShapeLayers.keys) where !activeKeys.contains(key) {
            interactionShapeLayers.removeValue(forKey: key)?.removeFromSuperlayer()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !annotations.isEmpty, let ctx = NSGraphicsContext.current?.cgContext, let t = pageToOverlayTransform() else { return }
        let det = t.a * t.d - t.b * t.c
        let pageDirty: CGRect? = abs(det) > 1e-9 ? dirtyRect.applying(t.inverted()).insetBy(dx: -4, dy: -4) : nil
        ctx.saveGState()
        ctx.concatenate(t)
        AnnotationOverlayRenderer.draw(annotations, context: ctx, dirtyRect: pageDirty, isTransparentOverlay: true)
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

/// Pure layer-backed host for GPU `CAShapeLayer` highlights (no `draw(_:)` = zero full-page backing store).
private final class AnnotationInteractionOverlayView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.backgroundColor = NSColor.clear.cgColor
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
