import PDFKit
import SwiftUI

struct PDFKitPageView: NSViewRepresentable {
    let document: PDFDocument
    let documentManager: PDFDocumentManager
    let chromeState: ReaderChromeState
    let searchController: PDFSearchController

    func makeCoordinator() -> Coordinator {
        Coordinator(documentManager: documentManager)
    }

    func makeNSView(context: Context) -> AnnotationPDFView {
        let view = AnnotationPDFView()
        view.topContentInset = chromeState.titleBarHeight
        view.autoScales = false
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displaysPageBreaks = true
        view.pageShadowsEnabled = true
        view.backgroundColor = .underPageBackgroundColor
        view.delegate = context.coordinator
        view.pageOverlayViewProvider = view
        chromeState.pdfView = view
        configureCallbacks(on: view)
        context.coordinator.observe(view)
        return view
    }

    func updateNSView(_ view: AnnotationPDFView, context: Context) {
        let dm = documentManager, sc = searchController
        let insetChanged = view.topContentInset != chromeState.titleBarHeight
        let docChanged = view.document !== document
        // Swapping in a freshly reloaded copy of the same file keeps zoom and scroll position (Skim-style).
        let preservedViewport = docChanged && dm.documentURL != nil && view.displayedDocumentURL == dm.documentURL
            ? view.captureViewport() : nil
        view.topContentInset = chromeState.titleBarHeight

        if docChanged {
            view.resetAnnotationInteraction()
            view.lastHighlightedSearchIndex = nil
            view.lastColoredSearchResultCount = 0
            view.lastAnnotationsRevision = nil
            view.document = document
            view.displayedDocumentURL = dm.documentURL
            view.disableDocumentAnalysis()
            view.autoScales = false
            if preservedViewport == nil {
                let fit = view.scaleFactorForSizeToFit
                if fit.isFinite, fit > 0 { view.scaleFactor = fit }
            }
        }
        view.updateOverlayAnnotations(dm.annotationsByPage, revision: dm.annotationsRevision)
        view.observeDocumentScrolling()
        if insetChanged || docChanged { view.applyReaderContentInsets() }
        if let preservedViewport { view.restoreViewport(preservedViewport) }

        let handledSearch = syncSearch(on: view, sc: sc)
        view.selectedAnnotationID = dm.selectedAnnotationID
        view.showsSelectionToolbar = chromeState.showsSelectionToolbar
        view.annotationTool = chromeState.annotationTool

        if view.lastZoomRequestID != dm.zoomRequestID {
            view.lastZoomRequestID = dm.zoomRequestID
            switch dm.zoomAction {
            case .inwards: view.animatedZoomIn()
            case .outwards: view.animatedZoomOut()
            case .actualSize: view.animatedZoomActualSize()
            case .fitPage: view.animatedZoomFitPage()
            }
        }

        var handledAnnotation = false
        if let focused = dm.focusedAnnotation, view.lastAnnotationNavigationID != dm.annotationNavigationID,
           let page = document.page(at: focused.pageIndex) {
            handledAnnotation = true
            view.lastAnnotationNavigationID = dm.annotationNavigationID
            let req = dm.annotationPresentationRequest
            context.coordinator.beginProgrammaticNavigation(to: focused.pageIndex)
            view.center(annotation: focused, on: page) {
                view.flashTextRange(for: focused)
                view.handleAnnotationPresentation(focused, on: page, request: req)
            }
        }

        let explicitPageNav = view.lastPageNavigationID != dm.pageNavigationID
        if explicitPageNav { view.lastPageNavigationID = dm.pageNavigationID }
        let needsJump = docChanged || explicitPageNav || context.coordinator.lastObservedPageIndex != dm.selectedPageIndex
        if preservedViewport != nil, !handledAnnotation, !handledSearch {
            // Viewport already restored; just mark the reloaded page as observed so no jump is triggered.
            context.coordinator.beginProgrammaticNavigation(to: dm.selectedPageIndex)
            context.coordinator.finishProgrammaticNavigation()
        } else if !handledAnnotation, !handledSearch, needsJump, let page = document.page(at: dm.selectedPageIndex) {
            context.coordinator.beginProgrammaticNavigation(to: dm.selectedPageIndex)
            if docChanged {
                view.go(to: PDFDestination(page: page, at: CGPoint(x: 0, y: page.bounds(for: view.displayBox).maxY)))
                context.coordinator.finishProgrammaticNavigation()
            } else {
                view.glideToPageTop(page)
            }
        }
    }

    static func dismantleNSView(_ view: AnnotationPDFView, coordinator: Coordinator) {
        view.resetAnnotationInteraction()
        view.stopObservingDocumentScrolling()
        coordinator.stopObserving()
    }

    private func syncSearch(on view: AnnotationPDFView, sc: PDFSearchController) -> Bool {
        let resultsChanged = view.lastSearchResultsRevision != sc.resultsRevision
        let navChanged = view.lastSearchNavigationID != sc.navigationID
        if resultsChanged || navChanged {
            let prev = view.lastHighlightedSearchIndex
            if resultsChanged {
                view.lastSearchResultsRevision = sc.resultsRevision
                let start = sc.results.count < view.lastColoredSearchResultCount ? 0 : view.lastColoredSearchResultCount
                for i in start..<sc.results.count { sc.results[i].color = PDFSearchController.inactiveMatchColor }
                view.lastColoredSearchResultCount = sc.results.count
            }
            if let prev, prev != sc.currentResultIndex, sc.results.indices.contains(prev) {
                sc.results[prev].color = PDFSearchController.inactiveMatchColor
            }
            if let cur = sc.currentResultIndex, sc.results.indices.contains(cur) {
                sc.results[cur].color = PDFSearchController.activeMatchColor
            }
            view.lastHighlightedSearchIndex = sc.currentResultIndex
            if resultsChanged || prev != sc.currentResultIndex {
                view.highlightedSelections = sc.results.isEmpty ? nil : sc.results
            }
        }
        guard navChanged else { return false }
        view.lastSearchNavigationID = sc.navigationID
        if let cur = sc.currentResultIndex, sc.results.indices.contains(cur) {
            view.focus(searchSelection: sc.results[cur])
            return true
        }
        if sc.results.isEmpty { view.clearSelection() }
        return false
    }

    private func configureCallbacks(on view: AnnotationPDFView) {
        let dm = documentManager
        view.onSelectAnnotationRequest = { dm.selectAnnotation($0) }
        view.onDeselectAnnotationRequest = { dm.deselectAnnotation() }
        view.onCreateMarkupRequest = { kind, sel in Task { await dm.createMarkup(kind: kind, selection: sel) } }
        view.onCommentSelection = { [weak view] selection in
            // A multi-page selection produces one highlight per page. Edit the first one.
            view?.createAndEdit(navigateIfOffscreen: { dm.edit(annotation: $0, newlyCreated: true) }) {
                await dm.createMarkup(kind: .highlight, selection: selection)
            }
        }
        view.onCreateNoteRequest = { [weak view] loc in
            view?.createAndEdit { await dm.createNote(at: loc) }
        }
        view.onCreateInsertTextRequest = { [weak view] loc in
            view?.createAndEdit { await dm.createCaret(at: loc) }
        }
        view.onUpdateAnnotation = { await dm.updateAnnotation($0, contents: $1) }
        view.onUpdateNewAnnotation = { await dm.updateAnnotation($0, contents: $1, coalesceWithCreation: true) }
        view.onUpdateStatus = { await dm.updateStatus(of: $0, to: $1) }
        view.onMoveAnnotationRequest = { a, rect in Task { await dm.move(a, to: rect) } }
        view.onDeleteAnnotation = { a in
            guard await AnnotationDeleteConfirmation.confirm(count: 1, from: NSApp.keyWindow ?? NSApp.mainWindow) else { return false }
            return await dm.deleteAnnotation(a)
        }
        view.onDiscardCreatedAnnotation = { await dm.discardCreatedAnnotation($0) }
        dm.isAnnotationEditorActive = { [weak view] in view?.blocksDocumentReload ?? false }
    }

    @MainActor
    final class Coordinator: NSObject, PDFViewDelegate {
        private let documentManager: PDFDocumentManager
        private var observer: NSObjectProtocol?
        var lastObservedPageIndex: Int?
        private var pendingPageIndex: Int?
        private var clearPendingTask: Task<Void, Never>?

        init(documentManager: PDFDocumentManager) { self.documentManager = documentManager }

        private func clearPendingNavigation() {
            clearPendingTask?.cancel(); clearPendingTask = nil; pendingPageIndex = nil
        }

        func beginProgrammaticNavigation(to pageIndex: Int) {
            clearPendingTask?.cancel(); clearPendingTask = nil
            pendingPageIndex = pageIndex
            lastObservedPageIndex = pageIndex
        }

        func finishProgrammaticNavigation() {
            clearPendingTask?.cancel()
            clearPendingTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(120))
                if !Task.isCancelled { self?.clearPendingNavigation() }
            }
        }

        func observe(_ view: AnnotationPDFView) {
            view.onViewportGlideSettled = { [weak self, weak view] in
                guard let self, let view else { return }
                if self.pendingPageIndex != nil { self.finishProgrammaticNavigation() } else { self.syncObservedPage(from: view) }
            }
            view.onViewportGlideCancelled = { [weak self, weak view] in
                guard let self, let view else { return }
                self.clearPendingNavigation()
                self.syncObservedPage(from: view)
            }
            view.onWheelScrollSettled = { [weak self, weak view] in
                guard let self, let view, !view.isViewportGlideActive, self.pendingPageIndex == nil else { return }
                self.syncObservedPage(from: view)
            }
            observer = NotificationCenter.default.addObserver(forName: .PDFViewPageChanged, object: view, queue: nil) { [weak self, weak view] _ in
                if Thread.isMainThread, MainActor.assumeIsolated({ (view?.isViewportGlideActive ?? false) || (view?.isWheelScrollActive ?? false) }) { return }
                Task { @MainActor [weak self, weak view] in
                    guard let self, let view, !view.isViewportGlideActive, !view.isWheelScrollActive else { return }
                    if let pending = self.pendingPageIndex {
                        if view.currentPage.flatMap({ view.document?.validPageIndex(for: $0) }) == pending { self.clearPendingNavigation() }
                        return
                    }
                    self.syncObservedPage(from: view)
                }
            }
        }

        private func syncObservedPage(from view: PDFView) {
            guard let page = view.currentPage, let idx = view.document?.validPageIndex(for: page) else { return }
            lastObservedPageIndex = idx
            if documentManager.selectedPageIndex != idx { documentManager.selectedPageIndex = idx }
        }

        func stopObserving() {
            clearPendingNavigation()
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
    }
}
