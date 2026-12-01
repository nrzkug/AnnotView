import AppKit
import PDFKit

/// One overlay per visible PDF page. Mapping three basis points through
/// PDFView produces the affine page-to-overlay transform, including CropBox,
/// rotation, zoom, continuous-page layout and a non-zero PDF page origin.
final class AnnotationPageOverlayView: NSView {
    weak var pdfView: AnnotationPDFView?
    weak var page: PDFPage?
    let pageIndex: Int
    private var annotationIDs: Set<UUID>
    private(set) var displayInvalidationCount = 0
    var hoveredAnnotationID: UUID? {
        didSet {
            guard oldValue != hoveredAnnotationID else { return }
            if affectsPage(oldValue) || affectsPage(hoveredAnnotationID) {
                markNeedsDisplay()
            }
        }
    }
    var transientAnnotationID: UUID? {
        didSet {
            guard oldValue != transientAnnotationID else { return }
            if affectsPage(oldValue) || affectsPage(transientAnnotationID) {
                markNeedsDisplay()
            }
        }
    }
    var transientHighlightAlpha: CGFloat = 1.0 {
        didSet {
            guard abs(oldValue - transientHighlightAlpha) > 0.0005 else { return }
            if affectsPage(transientAnnotationID) {
                markNeedsDisplay()
            }
        }
    }
    var selectedAnnotationID: UUID? {
        didSet {
            guard oldValue != selectedAnnotationID else { return }
            if affectsPage(oldValue) || affectsPage(selectedAnnotationID) {
                markNeedsDisplay()
            }
        }
    }
    var annotations: [Annotation] {
        didSet {
            if oldValue != annotations {
                annotationIDs = Set(annotations.map(\.id))
                markNeedsDisplay()
            }
        }
    }

    private func markNeedsDisplay() {
        displayInvalidationCount &+= 1
        needsDisplay = true
    }

    init(
        pdfView: AnnotationPDFView,
        page: PDFPage,
        pageIndex: Int,
        annotations: [Annotation],
        hoveredAnnotationID: UUID?,
        transientAnnotationID: UUID?,
        selectedAnnotationID: UUID?,
        transientHighlightAlpha: CGFloat = 1.0
    ) {
        self.pdfView = pdfView
        self.page = page
        self.pageIndex = pageIndex
        self.annotations = annotations
        self.annotationIDs = Set(annotations.map(\.id))
        self.hoveredAnnotationID = hoveredAnnotationID
        self.transientAnnotationID = transientAnnotationID
        self.selectedAnnotationID = selectedAnnotationID
        self.transientHighlightAlpha = transientHighlightAlpha
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func containsAnnotation(_ id: UUID?) -> Bool {
        affectsPage(id)
    }

    private func affectsPage(_ id: UUID?) -> Bool {
        guard let id else { return false }
        return annotationIDs.contains(id)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !annotations.isEmpty,
              let context = NSGraphicsContext.current?.cgContext,
              let transform = pageToOverlayTransform() else { return }
        let determinant = transform.a * transform.d - transform.b * transform.c
        let pageDirtyRect: CGRect? = abs(determinant) > 1e-9
            ? dirtyRect.applying(transform.inverted()).insetBy(dx: -4, dy: -4)
            : nil
        context.saveGState()
        context.concatenate(transform)
        AnnotationOverlayRenderer.draw(annotations, context: context, dirtyRect: pageDirtyRect)
        if let selectedID = selectedAnnotationID,
           annotationIDs.contains(selectedID),
           let selected = annotations.last(where: { $0.id == selectedID }) {
            AnnotationOverlayRenderer.drawSelection(for: selected, context: context)
        }
        if let hoveredID = hoveredAnnotationID,
           annotationIDs.contains(hoveredID),
           let hovered = annotations.last(where: { $0.id == hoveredID }) {
            AnnotationOverlayRenderer.drawHover(for: hovered, context: context)
        } else if let transientID = transientAnnotationID,
                  transientHighlightAlpha > 0.001,
                  annotationIDs.contains(transientID),
                  let transient = annotations.last(where: { $0.id == transientID }) {
            context.saveGState()
            context.setAlpha(min(max(transientHighlightAlpha, 0), 1))
            AnnotationOverlayRenderer.drawHover(for: transient, context: context)
            context.restoreGState()
        }
        context.restoreGState()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Drawing only. PDFView handles annotation interaction so PDFKit never opens
        // its native annotation editor underneath this custom overlay.
        nil
    }

    private func pageToOverlayTransform() -> CGAffineTransform? {
        guard let pdfView, let page else { return nil }
        let pageBounds = page.bounds(for: pdfView.displayBox)
        let origin = localPoint(for: pageBounds.origin, pdfView: pdfView, page: page)
        let xBasis = localPoint(
            for: CGPoint(x: pageBounds.minX + 1, y: pageBounds.minY),
            pdfView: pdfView,
            page: page
        )
        let yBasis = localPoint(
            for: CGPoint(x: pageBounds.minX, y: pageBounds.minY + 1),
            pdfView: pdfView,
            page: page
        )
        return PageOverlayGeometry.affineTransform(
            pageBounds: pageBounds,
            localOrigin: origin,
            localXBasis: xBasis,
            localYBasis: yBasis
        )
    }

    private func localPoint(
        for pagePoint: CGPoint,
        pdfView: PDFView,
        page: PDFPage
    ) -> CGPoint {
        convert(pdfView.convert(pagePoint, from: page), from: pdfView)
    }
}
