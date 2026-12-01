import PDFKit
import SwiftUI

struct PDFKitPageView: NSViewRepresentable {
    let document: PDFDocument
    let topContentInset: CGFloat
    let annotationsByPage: [Int: [Annotation]]
    var annotationsRevision: Int? = nil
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
    var pageNavigationID: Int = 0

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
            view.lastHighlightedSearchIndex = nil
            view.lastColoredSearchResultCount = 0
            view.lastAnnotationsRevision = nil
            view.document = document
            view.autoScales = false
            let fittedScale = view.scaleFactorForSizeToFit
            if fittedScale.isFinite, fittedScale > 0 {
                view.scaleFactor = fittedScale
            }
        }
        view.updateOverlayAnnotations(annotationsByPage, revision: annotationsRevision)
        view.observeDocumentScrolling()
        if insetChanged || documentChanged {
            view.applyReaderContentInsets()
        }
        let searchResultsChanged = view.lastSearchResultsRevision != searchResultsRevision
        let searchNavigationChanged = view.lastSearchNavigationID != searchNavigationID
        if searchResultsChanged || searchNavigationChanged {
            let previousIndex = view.lastHighlightedSearchIndex
            if searchResultsChanged {
                view.lastSearchResultsRevision = searchResultsRevision
                let startIndex = searchResults.count < view.lastColoredSearchResultCount
                    ? 0
                    : view.lastColoredSearchResultCount
                if startIndex < searchResults.count {
                    for index in startIndex..<searchResults.count {
                        searchResults[index].color = PDFSearchController.inactiveMatchColor
                    }
                }
                view.lastColoredSearchResultCount = searchResults.count
            }
            if let previousIndex,
               previousIndex != currentSearchResultIndex,
               searchResults.indices.contains(previousIndex) {
                searchResults[previousIndex].color = PDFSearchController.inactiveMatchColor
            }
            if let currentSearchResultIndex,
               searchResults.indices.contains(currentSearchResultIndex) {
                searchResults[currentSearchResultIndex].color = PDFSearchController.activeMatchColor
            }
            view.lastHighlightedSearchIndex = currentSearchResultIndex
            if searchResultsChanged || previousIndex != currentSearchResultIndex {
                view.highlightedSelections = searchResults.isEmpty ? nil : searchResults
            }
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
            case .inwards: view.animatedZoomIn()
            case .outwards: view.animatedZoomOut()
            case .actualSize: view.animatedZoomActualSize()
            case .fitPage: view.animatedZoomFitPage()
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

        let explicitPageNavigation = view.lastPageNavigationID != pageNavigationID
        if explicitPageNavigation {
            view.lastPageNavigationID = pageNavigationID
        }

        if !handledAnnotationNavigation,
           !handledSearchNavigation,
           (explicitPageNavigation || !view.isViewportGlideActive),
           let targetPage = document.page(at: selectedPageIndex) {
            let currentPageIndex = view.currentPage.flatMap(document.validPageIndex(for:))
            let needsJump = explicitPageNavigation
                || currentPageIndex != selectedPageIndex
                || context.coordinator.lastObservedPageIndex != selectedPageIndex
            if needsJump {
                context.coordinator.lastObservedPageIndex = selectedPageIndex
                if documentChanged {
                    let topDestination = PDFDestination(
                        page: targetPage,
                        at: CGPoint(x: 0, y: targetPage.bounds(for: view.displayBox).maxY)
                    )
                    view.go(to: topDestination)
                } else {
                    view.glideToPageTop(targetPage)
                }
            }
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
        var lastObservedPageIndex: Int?

        init(selectedPageIndex: Binding<Int>) {
            self.selectedPageIndex = selectedPageIndex
        }

        func observe(_ view: AnnotationPDFView) {
            view.onViewportGlideSettled = { [weak self, weak view] in
                guard let self, let view else { return }
                self.syncObservedPage(from: view)
            }
            observer = NotificationCenter.default.addObserver(
                forName: .PDFViewPageChanged,
                object: view,
                queue: .main
            ) { [weak self, weak view] _ in
                Task { @MainActor [weak self, weak view] in
                    guard let self, let view else { return }
                    // Avoid intermediate page flicker while gliding across multiple pages.
                    guard !view.isViewportGlideActive else { return }
                    self.syncObservedPage(from: view)
                }
            }
        }

        private func syncObservedPage(from view: PDFView) {
            guard let page = view.currentPage,
                  let pageIndex = view.document?.validPageIndex(for: page) else { return }
            self.lastObservedPageIndex = pageIndex
            if self.selectedPageIndex.wrappedValue != pageIndex {
                self.selectedPageIndex.wrappedValue = pageIndex
            }
        }

        func stopObserving() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
    }
}
