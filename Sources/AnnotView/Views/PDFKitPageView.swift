import PDFKit
import SwiftUI

struct PDFKitPageView: NSViewRepresentable {
    let document: PDFDocument
    let topContentInset: CGFloat
    let annotationsByPage: [Int: [Annotation]]
    let focusedAnnotation: Annotation?
    let annotationNavigationID: Int
    let annotationPresentationRequest: AnnotationPresentationRequest
    let selectedAnnotationID: UUID?
    let onSelectAnnotationRequest: @MainActor (UUID) -> Void
    let onDeselectAnnotationRequest: @MainActor () -> Void
    let searchResults: [PDFSelection]
    let searchResultsRevision: Int
    let currentSearchResultIndex: Int?
    let searchNavigationID: Int
    let zoomAction: PDFDocumentManager.ZoomAction
    let zoomRequestID: Int
    let annotationTool: AnnotationTool
    let onCreateMarkupRequest: @MainActor (Annotation.Kind, PDFMarkupSelection) -> Void
    let onCreateNoteRequest: @MainActor (PDFPagePoint) -> Void
    let onCreateInsertTextRequest: @MainActor (PDFPagePoint) -> Void
    let onUpdateAnnotation: @MainActor (Annotation, String) async -> Bool
    let onUpdateStatus: @MainActor (Annotation, Annotation.Status) async -> Bool
    let onMoveAnnotationRequest: @MainActor (Annotation, CGRect) -> Void
    let onDeleteAnnotation: @MainActor (Annotation) async -> Bool
    @Binding var selectedPageIndex: Int

    func makeCoordinator() -> Coordinator {
        Coordinator(selectedPageIndex: $selectedPageIndex)
    }

    func makeNSView(context: Context) -> AnnotationPDFView {
        let view = AnnotationPDFView()
        view.topContentInset = topContentInset
        view.autoScales = false
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displaysPageBreaks = true
        view.pageShadowsEnabled = true
        view.backgroundColor = .underPageBackgroundColor
        view.delegate = context.coordinator
        view.pageOverlayViewProvider = view
        view.selectedAnnotationID = selectedAnnotationID
        view.onSelectAnnotationRequest = onSelectAnnotationRequest
        view.onDeselectAnnotationRequest = onDeselectAnnotationRequest
        configureAnnotationInteraction(on: view)
        context.coordinator.observe(view)
        return view
    }

    func updateNSView(_ view: AnnotationPDFView, context: Context) {
        let insetChanged = view.topContentInset != topContentInset
        let documentChanged = view.document !== document
        view.topContentInset = topContentInset
        if documentChanged {
            view.resetAnnotationInteraction()
            view.document = document
            view.autoScales = false
            let fittedScale = view.scaleFactorForSizeToFit
            if fittedScale.isFinite, fittedScale > 0 {
                view.scaleFactor = fittedScale
            }
        }
        view.overlayAnnotations = annotationsByPage
        view.observeDocumentScrolling()
        if insetChanged || documentChanged {
            view.applyReaderContentInsets()
        }
        let searchResultsChanged = view.lastSearchResultsRevision != searchResultsRevision
        let searchNavigationChanged = view.lastSearchNavigationID != searchNavigationID
        if searchResultsChanged || searchNavigationChanged {
            view.lastSearchResultsRevision = searchResultsRevision
            for (index, selection) in searchResults.enumerated() {
                selection.color = index == currentSearchResultIndex
                    ? NSColor.systemOrange.withAlphaComponent(0.65)
                    : NSColor.systemYellow.withAlphaComponent(0.35)
            }
            view.highlightedSelections = searchResults.isEmpty ? nil : searchResults
        }
        view.selectedAnnotationID = selectedAnnotationID
        view.onSelectAnnotationRequest = onSelectAnnotationRequest
        view.onDeselectAnnotationRequest = onDeselectAnnotationRequest
        configureAnnotationInteraction(on: view)

        var handledSearchNavigation = false
        if searchNavigationChanged {
            view.lastSearchNavigationID = searchNavigationID
            if let currentSearchResultIndex,
               searchResults.indices.contains(currentSearchResultIndex) {
                handledSearchNavigation = true
                view.focus(searchSelection: searchResults[currentSearchResultIndex])
            } else if searchResults.isEmpty {
                view.clearSelection()
            }
        }

        if view.lastZoomRequestID != zoomRequestID {
            view.lastZoomRequestID = zoomRequestID
            switch zoomAction {
            case .inwards: view.zoomIn(nil)
            case .outwards: view.zoomOut(nil)
            case .actualSize:
                view.autoScales = false
                view.scaleFactor = 1
            case .fitPage:
                view.autoScales = false
                let fittedScale = view.scaleFactorForSizeToFit
                if fittedScale.isFinite, fittedScale > 0 {
                    view.scaleFactor = fittedScale
                }
            }
        }

        var handledAnnotationNavigation = false
        if let focusedAnnotation,
           view.lastAnnotationNavigationID != annotationNavigationID,
           let targetPage = document.page(at: focusedAnnotation.pageIndex) {
            handledAnnotationNavigation = true
            view.lastAnnotationNavigationID = annotationNavigationID
            view.center(annotation: focusedAnnotation, on: targetPage) {
                view.flashTextRange(for: focusedAnnotation)
                view.handleAnnotationPresentation(
                    focusedAnnotation,
                    on: targetPage,
                    request: annotationPresentationRequest
                )
            }
        }

        if !handledAnnotationNavigation,
           !handledSearchNavigation,
           let currentPage = view.currentPage,
           document.validPageIndex(for: currentPage) != selectedPageIndex,
           let targetPage = document.page(at: selectedPageIndex) {
            view.go(to: targetPage)
        }
    }

    static func dismantleNSView(_ view: AnnotationPDFView, coordinator: Coordinator) {
        view.resetAnnotationInteraction()
        view.stopObservingDocumentScrolling()
        coordinator.stopObserving()
    }

    private func configureAnnotationInteraction(on view: AnnotationPDFView) {
        view.annotationTool = annotationTool
        view.onCreateMarkupRequest = onCreateMarkupRequest
        view.onCreateNoteRequest = onCreateNoteRequest
        view.onCreateInsertTextRequest = onCreateInsertTextRequest
        view.onUpdateAnnotation = onUpdateAnnotation
        view.onUpdateStatus = onUpdateStatus
        view.onMoveAnnotationRequest = onMoveAnnotationRequest
        view.onDeleteAnnotation = onDeleteAnnotation
    }

    @MainActor
    final class Coordinator: NSObject, PDFViewDelegate {
        private var selectedPageIndex: Binding<Int>
        private var observer: NSObjectProtocol?

        init(selectedPageIndex: Binding<Int>) {
            self.selectedPageIndex = selectedPageIndex
        }

        func observe(_ view: PDFView) {
            observer = NotificationCenter.default.addObserver(
                forName: .PDFViewPageChanged,
                object: view,
                queue: .main
            ) { [weak self, weak view] _ in
                Task { @MainActor [weak self, weak view] in
                    guard let self, let view, let page = view.currentPage,
                          let pageIndex = view.document?.validPageIndex(for: page) else { return }
                    self.selectedPageIndex.wrappedValue = pageIndex
                }
            }
        }

        func stopObserving() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
    }
}
