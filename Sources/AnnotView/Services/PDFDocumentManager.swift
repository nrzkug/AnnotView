import AppKit
import Observation
import PDFKit

@MainActor
@Observable
final class PDFDocumentManager {
    enum ZoomAction { case inwards, outwards, actualSize, fitPage }

    enum DocumentError: LocalizedError {
        case cannotOpen(URL), cannotPrepare(URL, String), pageMissing(Int)
        var errorDescription: String? {
            switch self {
            case .cannotOpen(let url): "Could not open \(url.lastPathComponent)."
            case .cannotPrepare(let url, let reason): "Could not prepare \(url.lastPathComponent) for display: \(reason)"
            case .pageMissing(let index): "Page \(index + 1) is unavailable."
            }
        }
    }

    private(set) var document: PDFDocument?
    private(set) var documentURL: URL?
    private(set) var annotations: [Annotation] = [] {
        didSet {
            var byPage: [Int: [Annotation]] = [:]
            var byID = [UUID: Annotation](minimumCapacity: annotations.count)
            for a in annotations { byPage[a.pageIndex, default: []].append(a); byID[a.id] = a }
            annotationsByPage = byPage
            annotationsByID = byID
            let nextPending = Self.computePendingCountsByPage(annotations)
            if pendingCountByPage != nextPending { pendingCountByPage = nextPending }
            annotationsRevision &+= 1
        }
    }
    private(set) var annotationsRevision = 0
    private(set) var pendingCountByPage: [Int: Int] = [:]
    private(set) var isLoadingAnnotations = false
    private(set) var externalFileChangeDetected = false
    private(set) var focusedAnnotation: Annotation?
    private(set) var annotationNavigationID = 0
    private(set) var annotationPresentationRequest: AnnotationPresentationRequest = .sidebarNavigation
    private(set) var selectedAnnotationID: UUID?
    private(set) var selectedAnnotationIDs: Set<UUID> = []
    private(set) var zoomRequestID = 0
    private(set) var zoomAction: ZoomAction = .fitPage
    private(set) var recentDocuments: [URL] = []
    private(set) var outlineItems: [DocumentOutlineItem] = []
    private(set) var updatingAnnotationIDs: Set<UUID> = []
    private(set) var isSavingAnnotation = false
    var selectedPageIndex = 0
    var pageNavigationID = 0
    var errorMessage: String?
    private(set) var thumbnailRevision = 0
    private(set) var pageThumbnailRevisions: [Int: Int] = [:]
    private(set) var annotationsByPage: [Int: [Annotation]] = [:]
    private var historyStore = AnnotationHistoryStore()

    var canUndoAnnotationChange: Bool { historyStore.canUndo }
    var canRedoAnnotationChange: Bool { historyStore.canRedo }
    var undoAnnotationTitle: String { historyStore.undoTitle }
    var redoAnnotationTitle: String { historyStore.redoTitle }
    var pageCount: Int { document?.pageCount ?? 0 }
    var hasPendingAnnotations: Bool { !pendingCountByPage.isEmpty }

    let searchController: PDFSearchController
    private let annotationParser: any AnnotationParsing
    private let annotationStatusUpdater: any AnnotationStatusUpdating
    private let annotationWriter: any AnnotationWriting
    private let colorMemory: AnnotationColorMemory
    private let displayDocumentPreparer: any PDFDisplayDocumentPreparing
    private let recentDocumentStore: any RecentDocumentStoring
    private let documentPicker: any PDFDocumentPicking
    private let documentBuilder: any PDFDocumentBuilding
    private let thumbnailCache = PageThumbnailCache()
    private let fileWatcher = DocumentFileWatcher()
    @ObservationIgnored private var annotationLoadID = UUID()
    @ObservationIgnored private var markedTextTask: Task<Void, Never>?
    @ObservationIgnored private var annotationsByID: [UUID: Annotation] = [:]
    @ObservationIgnored private var activeMutationTail: Task<Void, Never>?

    init(
        annotationParser: any AnnotationParsing = SwiftPDFAnnotationParser(),
        annotationStatusUpdater: any AnnotationStatusUpdating = SwiftPDFAnnotationStatusWriter(),
        annotationWriter: any AnnotationWriting = SwiftPDFAnnotationWriter(),
        colorMemory: AnnotationColorMemory = .shared,
        displayDocumentPreparer: any PDFDisplayDocumentPreparing = SwiftPDFDisplayDocumentPreparer(),
        recentDocumentStore: any RecentDocumentStoring = UserDefaultsRecentDocumentStore(),
        documentPicker: any PDFDocumentPicking = AppKitPDFDocumentPicker(),
        documentBuilder: any PDFDocumentBuilding = PDFKitDocumentBuilder(),
        searchController: PDFSearchController = PDFSearchController()
    ) {
        self.annotationParser = annotationParser
        self.annotationStatusUpdater = annotationStatusUpdater
        self.annotationWriter = annotationWriter
        self.colorMemory = colorMemory
        self.displayDocumentPreparer = displayDocumentPreparer
        self.recentDocumentStore = recentDocumentStore
        self.documentPicker = documentPicker
        self.documentBuilder = documentBuilder
        self.searchController = searchController
        recentDocuments = recentDocumentStore.load()
    }

    // MARK: - Serialized Mutation Queue

    private func enqueueMutation<T: Sendable>(
        for loadID: UUID, fallback: T, operation: @escaping @MainActor () async -> T
    ) async -> T {
        let previous = activeMutationTail
        let task = Task<T, Never> { @MainActor [weak self] in
            await previous?.value
            guard let self, self.annotationLoadID == loadID else { return fallback }
            self.fileWatcher.setSuppressed(true)
            defer { if self.annotationLoadID == loadID { self.fileWatcher.setSuppressed(false) } }
            return await operation()
        }
        let tail = Task<Void, Never> { @MainActor in _ = await task.value }
        activeMutationTail = tail
        let result = await task.value
        if activeMutationTail == tail { activeMutationTail = nil }
        return result
    }

    private func runSaveMutation<T: Sendable>(
        targetURL: URL, fallback: T, errorPrefix: String,
        body: @escaping @MainActor (UUID) async throws -> T
    ) async -> T {
        let loadID = annotationLoadID
        return await enqueueMutation(for: loadID, fallback: fallback) { [self] in
            guard self.documentURL == targetURL else { return fallback }
            self.isSavingAnnotation = true
            defer { if self.annotationLoadID == loadID { self.isSavingAnnotation = false } }
            do {
                return try await body(loadID)
            } catch {
                guard self.annotationLoadID == loadID else { return fallback }
                self.errorMessage = "\(errorPrefix): \(error.localizedDescription)"
                return fallback
            }
        }
    }

    // MARK: - Document Lifecycle

    func requestOpenPanel() { Task { await presentOpenPanel() } }

    func presentOpenPanel() async {
        guard let url = documentPicker.pickDocument() else { return }
        await open(url: url)
    }

    func open(url: URL) async {
        documentPicker.cancel()
        let loadID = UUID()
        annotationLoadID = loadID
        activeMutationTail = nil
        let annotationsTask = Task { [annotationParser] in try await annotationParser.annotations(in: url) }

        let loadedDocument: LoadedPDFDocument?
        if displayDocumentPreparer is SwiftPDFDisplayDocumentPreparer,
           let direct = await documentBuilder.load(from: url) {
            loadedDocument = direct
        } else {
            do {
                let displayData = try await displayDocumentPreparer.displayData(for: url)
                guard annotationLoadID == loadID else { annotationsTask.cancel(); return }
                loadedDocument = await documentBuilder.load(from: displayData)
            } catch {
                annotationsTask.cancel()
                if annotationLoadID == loadID {
                    errorMessage = DocumentError.cannotPrepare(url, error.localizedDescription).localizedDescription
                }
                return
            }
        }

        guard annotationLoadID == loadID else { annotationsTask.cancel(); return }
        guard let loaded = loadedDocument else {
            annotationsTask.cancel()
            errorMessage = DocumentError.cannotOpen(url).localizedDescription
            return
        }

        resetSessionState()
        document = loaded.document
        outlineItems = loaded.outlineItems
        documentURL = url
        thumbnailRevision += 1
        selectedPageIndex = 0
        recentDocuments = recentDocumentStore.record(url)
        fileWatcher.watch(url: url) { [weak self] in
            guard let self, self.annotationLoadID == loadID else { return }
            self.externalFileChangeDetected = true
        }

        isLoadingAnnotations = true
        defer { if annotationLoadID == loadID { isLoadingAnnotations = false } }
        do {
            let parsed = try await annotationsTask.value
            if annotationLoadID == loadID { replaceAnnotationsPreservingSelection(with: parsed) }
        } catch {
            if annotationLoadID == loadID { errorMessage = "Annotations could not be loaded: \(error.localizedDescription)" }
        }
    }

    func reloadFromDisk() async {
        guard let url = documentURL else { return }
        let preservedPage = selectedPageIndex
        await PDFDocumentStoreCache.shared.invalidate(for: url)
        await open(url: url)
        if pageCount > 0 { selectedPageIndex = min(max(0, preservedPage), pageCount - 1) }
    }

    func dismissExternalFileChange() {
        externalFileChangeDetected = false
        fileWatcher.acknowledgeCurrentVersion()
    }

    func close() {
        let closedURL = documentURL
        annotationLoadID = UUID()
        activeMutationTail = nil
        fileWatcher.stop()
        resetSessionState()
        document = nil; documentURL = nil; outlineItems = []; isLoadingAnnotations = false
        if let closedURL {
            AnnotationMarkedTextExtractor.invalidateCache(for: closedURL)
            Task { await PDFDocumentStoreCache.shared.invalidate(for: closedURL) }
        }
    }

    private func resetSessionState() {
        externalFileChangeDetected = false
        markedTextTask?.cancel(); markedTextTask = nil
        annotations = []; isSavingAnnotation = false; updatingAnnotationIDs = []
        thumbnailCache.reset(); pageThumbnailRevisions.removeAll()
        focusedAnnotation = nil; annotationPresentationRequest = .sidebarNavigation
        selectedAnnotationID = nil; selectedAnnotationIDs = []
        historyStore.clear(); searchController.reset(); errorMessage = nil
    }

    // MARK: - Thumbnails & Annotations Access

    func thumbnailRevision(for pageIndex: Int) -> Int { thumbnailRevision + (pageThumbnailRevisions[pageIndex] ?? 0) }
    func cachedThumbnail(for pageIndex: Int, scale: CGFloat) -> NSImage? { thumbnailCache.cachedThumbnail(for: pageIndex, scale: scale) }
    func getAnnotations(pageIndex: Int) -> [Annotation] { annotationsByPage[pageIndex] ?? [] }

    func renderPageAsync(pageIndex: Int, scale: CGFloat) async -> NSImage? {
        await thumbnailCache.renderPageAsync(pageIndex: pageIndex, scale: scale, document: document,
                                             documentURL: documentURL, annotations: getAnnotations(pageIndex: pageIndex))
    }

    func renderPage(pageIndex: Int, scale: CGFloat) throws -> NSImage {
        if let cached = thumbnailCache.cachedThumbnail(for: pageIndex, scale: scale) { return cached }
        guard let page = document?.page(at: pageIndex) else { throw DocumentError.pageMissing(pageIndex) }
        return thumbnailCache.renderPageSync(pageIndex: pageIndex, scale: scale, page: page, annotations: getAnnotations(pageIndex: pageIndex))
    }

    func invalidateThumbnailCache() {
        thumbnailCache.invalidateAll(); pageThumbnailRevisions.removeAll(); thumbnailRevision += 1
    }

    private func invalidateThumbnails(for pages: Set<Int>) {
        guard !pages.isEmpty else { return }
        thumbnailCache.invalidate(pages: pages)
        for p in pages { pageThumbnailRevisions[p, default: 0] += 1 }
    }

    // MARK: - Navigation & Selection

    private func syncSelectedPageIndex(to pageIndex: Int) {
        if let document, (0..<document.pageCount).contains(pageIndex) { selectedPageIndex = pageIndex }
    }

    private func focus(_ annotation: Annotation, request: AnnotationPresentationRequest, selection: Set<UUID>?) {
        focusedAnnotation = annotation
        annotationPresentationRequest = request
        selectedAnnotationID = annotation.id
        if let selection { selectedAnnotationIDs = selection }
        syncSelectedPageIndex(to: annotation.pageIndex)
        annotationNavigationID += 1
    }

    func goTo(annotation: Annotation, preservingMultipleSelection: Bool = false) {
        let nextSel = preservingMultipleSelection ? selectedAnnotationIDs.union([annotation.id]) : [annotation.id]
        focus(annotation, request: .sidebarNavigation, selection: nextSel)
    }

    func navigateToPage(_ pageIndex: Int) {
        guard let document, (0..<document.pageCount).contains(pageIndex) else { return }
        selectedPageIndex = pageIndex
        pageNavigationID &+= 1
    }

    func selectAnnotation(_ id: UUID?) {
        selectedAnnotationID = id
        selectedAnnotationIDs = id.map { [$0] } ?? []
    }

    func selectAnnotations(_ ids: Set<UUID>) {
        let selection = ids.filter { annotationsByID[$0] != nil }
        let prev = selectedAnnotationIDs
        selectedAnnotationIDs = selection
        guard !selection.isEmpty else { selectedAnnotationID = nil; return }
        let newly = selection.subtracting(prev)
        let nextID: UUID? = if newly.count == 1 { newly.first }
            else if !newly.isEmpty { annotations.first { newly.contains($0.id) }?.id }
            else if let cur = selectedAnnotationID, selection.contains(cur) { cur }
            else { annotations.first { selection.contains($0.id) }?.id }
        if let nextID, let annot = annotationsByID[nextID] {
            focus(annot, request: .sidebarNavigation, selection: nil)
        }
    }

    func edit(annotation: Annotation) { focus(annotation, request: .explicitEdit, selection: [annotation.id]) }

    func retainSelectedAnnotations(_ ids: Set<UUID>) {
        let retained = selectedAnnotationIDs.intersection(ids)
        guard retained != selectedAnnotationIDs else { return }
        selectedAnnotationIDs = retained
        if let cur = selectedAnnotationID, !retained.contains(cur) {
            selectedAnnotationID = annotations.first { retained.contains($0.id) }?.id
        }
    }

    func deselectAnnotation() { selectedAnnotationID = nil; selectedAnnotationIDs = [] }

    static func pendingRootAnnotations(in annotations: [Annotation]) -> [Annotation] {
        let knownIDs = Set(annotations.compactMap(\.sourceID))
        return annotations.filter { $0.status == .none && ($0.inReplyToSourceID.map { !knownIDs.contains($0) } ?? true) }
    }

    private static func computePendingCountsByPage(_ annotations: [Annotation]) -> [Int: Int] {
        Dictionary(grouping: pendingRootAnnotations(in: annotations), by: \.pageIndex).mapValues(\.count)
    }

    func goToNextPendingAnnotation() { navigatePendingAnnotation(forward: true) }
    func goToPreviousPendingAnnotation() { navigatePendingAnnotation(forward: false) }

    private func navigatePendingAnnotation(forward: Bool) {
        let pending = Self.pendingRootAnnotations(in: annotations)
        guard !pending.isEmpty else { return }
        let pendingIDs = Set(pending.map(\.id))
        let target: Annotation
        if let id = selectedAnnotationID, let idx = pending.firstIndex(where: { $0.id == id }) {
            target = pending[(idx + (forward ? 1 : -1) + pending.count) % pending.count]
        } else if let id = selectedAnnotationID, let allIdx = annotations.firstIndex(where: { $0.id == id }) {
            target = forward
                ? (annotations[(allIdx + 1)...].first { pendingIDs.contains($0.id) } ?? pending[0])
                : (annotations[..<allIdx].last { pendingIDs.contains($0.id) } ?? pending[pending.count - 1])
        } else {
            target = forward ? pending[0] : pending[pending.count - 1]
        }
        goTo(annotation: target)
    }

    // MARK: - Annotation Mutations

    func move(_ annotation: Annotation, to bounds: CGRect) async -> Bool {
        guard let targetURL = documentURL, let sourceID = annotation.sourceID else { return false }
        let loadID = annotationLoadID
        return await enqueueMutation(for: loadID, fallback: false) { [self] in
            guard self.documentURL == targetURL else { return false }
            self.isSavingAnnotation = true
            defer { if self.annotationLoadID == loadID { self.isSavingAnnotation = false } }
            let original = self.annotations.first { $0.id == annotation.id } ?? self.annotations.first { $0.sourceID == sourceID }
            if let idx = self.annotations.firstIndex(where: { $0.id == annotation.id }) {
                var moved = self.annotations[idx]; moved.bounds = bounds
                self.annotations[idx] = moved
                if self.focusedAnnotation?.id == annotation.id { self.focusedAnnotation = moved }
            }
            do {
                try await self.annotationWriter.move(in: targetURL, sourceID: sourceID, rect: bounds, modifiedAt: Date())
                guard self.annotationLoadID == loadID, self.documentURL == targetURL else { return false }
                try await self.refreshAnnotations(for: loadID, targetURL: targetURL)
                if let updated = self.annotations.first(where: { $0.sourceID == sourceID }), self.focusedAnnotation?.id == annotation.id {
                    self.focusedAnnotation = updated
                }
                if let prev = original?.bounds, prev != bounds {
                    self.historyStore.record(.init(actionName: "Move Annotation", mutation: .move(sourceID: sourceID, rect: prev, inverseRect: bounds)))
                }
                return true
            } catch {
                guard self.annotationLoadID == loadID else { return false }
                if let original, let idx = self.annotations.firstIndex(where: { $0.id == annotation.id }) {
                    self.annotations[idx] = original
                    if self.focusedAnnotation?.id == annotation.id { self.focusedAnnotation = original }
                }
                self.errorMessage = "Annotation could not be moved: \(error.localizedDescription)"
                return false
            }
        }
    }

    @discardableResult
    func updateStatus(of annotation: Annotation, to status: Annotation.Status) async -> Bool {
        await updateStatus(of: [annotation], to: status)
    }

    @discardableResult
    func updateStatus(of selectedAnnotations: [Annotation], to status: Annotation.Status) async -> Bool {
        guard let targetURL = documentURL else { return false }
        let loadID = annotationLoadID
        return await enqueueMutation(for: loadID, fallback: false) { [self] in
            guard self.documentURL == targetURL else { return false }
            let live = selectedAnnotations.map { c in
                self.annotations.first { $0.id == c.id } ?? c.sourceID.flatMap { id in self.annotations.first { $0.sourceID == id } } ?? c
            }
            let candidates = live.filter { $0.status != status && $0.statusTargetSourceID != nil && !self.updatingAnnotationIDs.contains($0.id) }
            guard !candidates.isEmpty else {
                return !live.isEmpty && live.allSatisfy { $0.status == status && $0.statusTargetSourceID != nil }
            }
            let ids = Set(candidates.map(\.id))
            self.updatingAnnotationIDs.formUnion(ids)
            defer { if self.annotationLoadID == loadID { self.updatingAnnotationIDs.subtract(ids) } }

            var seen = Set<String>(), updates: [AnnotationStatusUpdate] = [], prev: [AnnotationStatusUpdate] = []
            for a in candidates {
                guard let sid = a.statusTargetSourceID, seen.insert(sid).inserted else { continue }
                updates.append(.init(sourceID: sid, status: status))
                prev.append(.init(sourceID: sid, status: a.status))
            }
            do {
                try await self.annotationStatusUpdater.updateStatuses(in: targetURL, updates: updates)
                guard self.annotationLoadID == loadID, self.documentURL == targetURL else { return false }
                self.applyInMemoryStatuses(updates)
                if !prev.isEmpty {
                    self.historyStore.record(.init(actionName: updates.count == 1 ? "Change Status" : "Change Statuses",
                                                   mutation: .statusUpdate(previous: prev, inverse: updates)))
                }
                return true
            } catch {
                guard self.annotationLoadID == loadID else { return false }
                let noun = candidates.count == 1 ? "Annotation status" : "Annotation statuses"
                self.errorMessage = "\(noun) could not be updated: \(error.localizedDescription)"
                return false
            }
        }
    }

    private func createAnnotation(_ mutation: AnnotationMutation, pluralAction: String? = nil, errorPrefix: String) async -> Annotation? {
        guard let targetURL = documentURL else { return nil }
        return await runSaveMutation(targetURL: targetURL, fallback: nil, errorPrefix: errorPrefix) { [self] loadID in
            let existingIDs = Set(self.annotations.compactMap(\.sourceID))
            try await self.annotationWriter.perform([mutation], in: targetURL)
            guard self.annotationLoadID == loadID, self.documentURL == targetURL else { return nil }
            let created = try await self.refreshAnnotations(excluding: existingIDs, for: loadID, targetURL: targetURL)
            guard !created.isEmpty else { return nil }
            let action = (created.count > 1 ? pluralAction : nil) ?? "Add Annotation"
            self.historyStore.record(.init(actionName: action, mutation: .delete(snapshots: created, sourceIDs: self.deletionSourceIDs(for: created))))
            return created.first
        }
    }

    func createMarkup(kind: Annotation.Kind, selection: PDFMarkupSelection) async -> Annotation? {
        guard !selection.isEmpty else { return nil }
        return await createAnnotation(
            .createMarkup(kind: kind, selection: selection, contents: "", author: defaultAuthor, color: colorMemory.color(for: kind), createdAt: Date()),
            pluralAction: "Add Annotations", errorPrefix: "Text markup could not be created"
        )
    }

    func createNote(at location: PDFPagePoint) async -> Annotation? {
        await createAnnotation(
            .createNote(location: location, contents: "", author: defaultAuthor, color: colorMemory.color(for: .note), createdAt: Date()),
            errorPrefix: "Sticky note could not be created"
        )
    }

    func createCaret(at location: PDFPagePoint) async -> Annotation? {
        await createAnnotation(
            .createCaret(location: location, contents: "", author: defaultAuthor, color: colorMemory.color(for: .caret), createdAt: Date()),
            errorPrefix: "Text insertion could not be created"
        )
    }

    func updateAnnotation(_ annotation: Annotation, contents: String) async -> Bool {
        guard let targetURL = documentURL, let sourceID = annotation.sourceID else { return false }
        return await runSaveMutation(targetURL: targetURL, fallback: false, errorPrefix: "Annotation could not be saved") { [self] loadID in
            let current = self.annotations.first { $0.sourceID == sourceID } ?? annotation
            let mutations = self.updateMutations(for: current, sourceID: sourceID, contents: contents, author: current.author ?? self.defaultAuthor)
            try await self.annotationWriter.perform(mutations, in: targetURL)
            guard self.annotationLoadID == loadID, self.documentURL == targetURL else { return false }
            try await self.refreshAnnotations(for: loadID, targetURL: targetURL)
            if let updated = self.annotations.first(where: { $0.sourceID == sourceID }) {
                self.historyStore.record(.init(actionName: "Edit Annotation", mutation: .update(sourceID: sourceID, value: current, inverse: updated)))
                self.focusedAnnotation = updated
            }
            return true
        }
    }

    @discardableResult
    func deleteAnnotation(_ annotation: Annotation) async -> Bool { await deleteAnnotations([annotation]) }

    @discardableResult
    func deleteAnnotations(_ selectedAnnotations: [Annotation]) async -> Bool {
        guard let targetURL = documentURL else { return false }
        return await runSaveMutation(targetURL: targetURL, fallback: false, errorPrefix: "Annotation could not be deleted") { [self] loadID in
            var seen = Set<String>()
            let deletable = selectedAnnotations.compactMap { c -> Annotation? in
                let live = self.annotations.first { $0.id == c.id } ?? c
                guard let sid = live.sourceID, seen.insert(sid).inserted else { return nil }
                return live
            }
            let sourceIDs = self.deletionSourceIDs(for: deletable)
            guard !sourceIDs.isEmpty else { return false }
            try await self.annotationWriter.perform(sourceIDs.map { .delete(sourceID: $0) }, in: targetURL)
            guard self.annotationLoadID == loadID, self.documentURL == targetURL else { return false }
            try await self.refreshAnnotations(for: loadID, targetURL: targetURL)
            if deletable.allSatisfy({ self.creationMutation(from: $0) != nil }) {
                self.historyStore.record(.init(actionName: deletable.count == 1 ? "Delete Annotation" : "Delete Annotations",
                                               mutation: .restore(snapshots: deletable)))
            }
            self.clearDeletedFocus(deletable)
            return true
        }
    }

    // MARK: - Undo / Redo

    func undoAnnotationChange() async { await performAnnotationHistory(isUndo: true) }
    func redoAnnotationChange() async { await performAnnotationHistory(isUndo: false) }

    private func performAnnotationHistory(isUndo: Bool) async {
        let loadID = annotationLoadID
        await enqueueMutation(for: loadID, fallback: ()) { [self] in
            guard let op = isUndo ? self.historyStore.popUndo() : self.historyStore.popRedo() else { return }
            self.isSavingAnnotation = true
            defer { if self.annotationLoadID == loadID { self.isSavingAnnotation = false } }
            do {
                let inverse = try await self.executeAnnotationHistory(op, for: loadID)
                guard self.annotationLoadID == loadID else { return }
                if isUndo { self.historyStore.pushRedo(inverse) } else { self.historyStore.pushUndo(inverse) }
            } catch {
                guard self.annotationLoadID == loadID else { return }
                if isUndo { self.historyStore.pushUndo(op) } else { self.historyStore.pushRedo(op) }
                self.errorMessage = "Annotation history action failed: \(error.localizedDescription)"
            }
        }
    }

    private func executeAnnotationHistory(_ op: AnnotationHistoryOperation, for loadID: UUID) async throws -> AnnotationHistoryOperation {
        guard let targetURL = documentURL, annotationLoadID == loadID else { throw AnnotationHistoryError.documentUnavailable }

        switch op.mutation {
        case let .delete(snapshots, sourceIDs):
            try await annotationWriter.perform(sourceIDs.map { .delete(sourceID: $0) }, in: targetURL)
            guard annotationLoadID == loadID, documentURL == targetURL else { throw AnnotationHistoryError.documentUnavailable }
            try await refreshAnnotations(for: loadID, targetURL: targetURL)
            clearDeletedFocus(snapshots)
            return .init(actionName: op.actionName, mutation: .restore(snapshots: snapshots))

        case let .restore(unordered):
            let snapshots = unordered.enumerated()
                .sorted { $0.element.pageIndex != $1.element.pageIndex ? $0.element.pageIndex < $1.element.pageIndex : $0.offset < $1.offset }
                .map(\.element)
            let mutations = snapshots.compactMap(creationMutation)
            guard mutations.count == snapshots.count else { throw AnnotationHistoryError.unsupportedSnapshot }
            let existingIDs = Set(annotations.compactMap(\.sourceID))
            try await annotationWriter.perform(mutations, in: targetURL)
            guard annotationLoadID == loadID, documentURL == targetURL else { throw AnnotationHistoryError.documentUnavailable }
            var recreated = try await refreshAnnotations(excluding: existingIDs, for: loadID, targetURL: targetURL)
            let recreatedIDs = recreated.compactMap(\.sourceID)
            guard recreated.count == snapshots.count, recreatedIDs.count == recreated.count else {
                throw AnnotationHistoryError.recreatedAnnotationsMissing
            }
            let statusUpdates = zip(snapshots, recreated).compactMap { snap, created -> AnnotationStatusUpdate? in
                guard snap.status != .none, let targetID = created.statusTargetSourceID else { return nil }
                return AnnotationStatusUpdate(sourceID: targetID, status: snap.status)
            }
            if !statusUpdates.isEmpty {
                try await annotationStatusUpdater.updateStatuses(in: targetURL, updates: statusUpdates)
                guard annotationLoadID == loadID, documentURL == targetURL else { throw AnnotationHistoryError.documentUnavailable }
                try await refreshAnnotations(for: loadID, targetURL: targetURL)
                recreated = recreatedIDs.compactMap { id in annotations.first { $0.sourceID == id } }
            }
            var map: [String: String] = [:]
            for (old, new) in zip(snapshots, recreated) {
                if let o = old.sourceID, let n = new.sourceID { map[o] = n }
                if let oc = old.statusTargetSourceID, oc != old.sourceID, let nc = new.statusTargetSourceID ?? new.sourceID { map[oc] = nc }
            }
            if !map.isEmpty { historyStore.remapSourceIDs(map) }
            if let first = recreated.first { goTo(annotation: first) }
            return .init(actionName: op.actionName, mutation: .delete(snapshots: recreated, sourceIDs: deletionSourceIDs(for: recreated)))

        case let .update(sourceID, value, inverse):
            let mutations = updateMutations(for: value, sourceID: sourceID, contents: value.contents ?? "", author: value.author ?? defaultAuthor)
            try await annotationWriter.perform(mutations, in: targetURL)
            guard annotationLoadID == loadID, documentURL == targetURL else { throw AnnotationHistoryError.documentUnavailable }
            try await refreshAnnotations(for: loadID, targetURL: targetURL)
            guard let updated = annotations.first(where: { $0.sourceID == sourceID }) else { throw AnnotationHistoryError.updatedAnnotationMissing }
            if focusedAnnotation?.sourceID == sourceID { focusedAnnotation = updated }
            return .init(actionName: op.actionName, mutation: .update(sourceID: sourceID, value: inverse, inverse: updated))

        case let .move(sourceID, rect, inverseRect):
            try await annotationWriter.move(in: targetURL, sourceID: sourceID, rect: rect, modifiedAt: Date())
            guard annotationLoadID == loadID, documentURL == targetURL else { throw AnnotationHistoryError.documentUnavailable }
            try await refreshAnnotations(for: loadID, targetURL: targetURL)
            guard let updated = annotations.first(where: { $0.sourceID == sourceID }) else { throw AnnotationHistoryError.updatedAnnotationMissing }
            if focusedAnnotation?.sourceID == sourceID { focusedAnnotation = updated }
            return .init(actionName: op.actionName, mutation: .move(sourceID: sourceID, rect: inverseRect, inverseRect: updated.bounds))

        case let .statusUpdate(previous, inverse):
            try await annotationStatusUpdater.updateStatuses(in: targetURL, updates: previous)
            guard annotationLoadID == loadID, documentURL == targetURL else { throw AnnotationHistoryError.documentUnavailable }
            applyInMemoryStatuses(previous)
            return .init(actionName: op.actionName, mutation: .statusUpdate(previous: inverse, inverse: previous))
        }
    }

    // MARK: - Search, Zoom & Recents

    func performSearch() { if let p = searchController.perform(in: document) { selectedPageIndex = p } }
    func performSearchAsync() { searchController.performAsync(in: document) { [weak self] in self?.selectedPageIndex = $0 } }
    func selectNextSearchResult() { if let p = searchController.selectNext(in: document) { selectedPageIndex = p } }
    func selectPreviousSearchResult() { if let p = searchController.selectPrevious(in: document) { selectedPageIndex = p } }
    func requestZoom(_ action: ZoomAction) { zoomAction = action; zoomRequestID += 1 }
    func clearRecentDocuments() { recentDocuments = []; recentDocumentStore.clear() }

    // MARK: - Internal Helpers

    private var defaultAuthor: String {
        if let custom = UserDefaults.standard.string(forKey: "defaultAuthorName")?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        let full = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        return full.isEmpty ? NSUserName() : full
    }

    private func updateMutations(for item: Annotation, sourceID: String, contents: String, author: String) -> [AnnotationMutation] {
        let now = Date()
        var list: [AnnotationMutation] = [.update(sourceID: sourceID, contents: contents, author: author, color: item.color, modifiedAt: now)]
        if let companion = item.statusTargetSourceID, companion != sourceID {
            list.append(.update(sourceID: companion, contents: contents, author: author, color: nil, modifiedAt: now))
        }
        return list
    }

    private func applyInMemoryStatuses(_ updates: [AnnotationStatusUpdate]) {
        let map = Dictionary(updates.map { ($0.sourceID, $0.status) }, uniquingKeysWith: { _, latest in latest })
        var affected = Set<Int>()
        for i in annotations.indices {
            guard let tid = annotations[i].statusTargetSourceID, let next = map[tid] else { continue }
            annotations[i].status = next
            affected.insert(annotations[i].pageIndex)
            if focusedAnnotation?.id == annotations[i].id { focusedAnnotation = annotations[i] }
        }
        invalidateThumbnails(for: affected)
    }

    private func clearDeletedFocus(_ snapshots: [Annotation]) {
        let ids = Set(snapshots.map(\.id))
        if let fid = focusedAnnotation?.id, ids.contains(fid) { focusedAnnotation = nil }
        if let sid = selectedAnnotationID, ids.contains(sid) { selectedAnnotationID = nil }
    }

    private func deletionSourceIDs(for items: [Annotation]) -> [String] {
        var seen = Set<String>(), ids: [String] = []
        for item in items {
            if let sid = item.sourceID, seen.insert(sid).inserted { ids.append(sid) }
            if let cid = item.statusTargetSourceID, cid != item.sourceID, seen.insert(cid).inserted { ids.append(cid) }
        }
        return ids
    }

    @discardableResult
    private func refreshAnnotations(excluding existingIDs: Set<String> = [], for loadID: UUID, targetURL: URL) async throws -> [Annotation] {
        let parsed = try await annotationParser.annotations(in: targetURL)
        guard annotationLoadID == loadID, documentURL == targetURL else { return [] }
        replaceAnnotationsPreservingSelection(with: parsed)
        return parsed.filter { $0.sourceID.map { !existingIDs.contains($0) } == true }
    }

    private struct MarkedTextCacheKey: Hashable {
        let sourceID: String
        let pageIndex: Int
        let quadPoints: [CGPoint]
        func hash(into h: inout Hasher) {
            h.combine(sourceID); h.combine(pageIndex); h.combine(quadPoints.count)
            for p in quadPoints { h.combine(p.x); h.combine(p.y) }
        }
    }

    private func replaceAnnotationsPreservingSelection(with replacements: [Annotation]) {
        let oldByPage = annotationsByPage
        var selectedSourceIDs = Set<String>(), primarySourceID: String?
        let focusedSourceID = focusedAnnotation?.sourceID
        var preservedIDs = [String: UUID](minimumCapacity: annotations.count)
        var cachedMarkedText = [MarkedTextCacheKey: String?](minimumCapacity: annotations.count)

        for a in annotations {
            guard let sid = a.sourceID else { continue }
            preservedIDs[sid] = a.id
            if selectedAnnotationIDs.contains(a.id) { selectedSourceIDs.insert(sid) }
            if a.id == selectedAnnotationID { primarySourceID = sid }
            if a.quadPoints.count >= 4 {
                cachedMarkedText[.init(sourceID: sid, pageIndex: a.pageIndex, quadPoints: a.quadPoints)] = a.markedText
            }
        }

        var remapped = replacements
        var requests: [AnnotationMarkedTextExtractor.Request] = []
        for i in remapped.indices {
            if let sid = remapped[i].sourceID {
                if let pid = preservedIDs[sid] { remapped[i].id = pid }
                if remapped[i].quadPoints.count >= 4,
                   let cached = cachedMarkedText[.init(sourceID: sid, pageIndex: remapped[i].pageIndex, quadPoints: remapped[i].quadPoints)] {
                    remapped[i].markedText = cached
                    continue
                }
            }
            if remapped[i].quadPoints.count >= 4 {
                requests.append(.init(id: remapped[i].id, sourceID: remapped[i].sourceID, pageIndex: remapped[i].pageIndex, quadPoints: remapped[i].quadPoints))
            }
        }

        if remapped != annotations { annotations = remapped }
        let nextSelIDs = Set(remapped.lazy.filter { $0.sourceID.map(selectedSourceIDs.contains) == true }.map(\.id))
        if selectedAnnotationIDs != nextSelIDs { selectedAnnotationIDs = nextSelIDs }
        let nextSelID = primarySourceID.flatMap { sid in remapped.first { $0.sourceID == sid }?.id }
            ?? remapped.first { nextSelIDs.contains($0.id) }?.id
        if selectedAnnotationID != nextSelID { selectedAnnotationID = nextSelID }
        if let focusedSourceID {
            let nextFocused = remapped.first { $0.sourceID == focusedSourceID }
            if focusedAnnotation != nextFocused { focusedAnnotation = nextFocused }
        }
        let changedPages = Set(Set(oldByPage.keys).union(annotationsByPage.keys).filter { oldByPage[$0] != annotationsByPage[$0] })
        invalidateThumbnails(for: changedPages)
        scheduleMarkedTextExtraction(for: requests, loadID: annotationLoadID)
    }

    private func scheduleMarkedTextExtraction(for requests: [AnnotationMarkedTextExtractor.Request], loadID: UUID) {
        markedTextTask?.cancel(); markedTextTask = nil
        guard !requests.isEmpty else { return }
        guard let targetURL = documentURL else {
            let results = requests.map {
                AnnotationMarkedTextExtractor.Result(id: $0.id, sourceID: $0.sourceID,
                    text: AnnotationMarkedTextExtractor.extractText(quadPoints: $0.quadPoints, pageIndex: $0.pageIndex, in: document))
            }
            applyMarkedTextResults(results)
            return
        }
        markedTextTask = Task { @MainActor [weak self] in
            let results = await AnnotationMarkedTextExtractor.extractAsync(requests: requests, documentURL: targetURL)
            guard !Task.isCancelled, let self, self.annotationLoadID == loadID, self.documentURL == targetURL else { return }
            self.applyMarkedTextResults(results)
        }
    }

    private func applyMarkedTextResults(_ results: [AnnotationMarkedTextExtractor.Result]) {
        var byID: [UUID: String] = [:], bySource: [String: String] = [:]
        for r in results {
            guard let text = r.text else { continue }
            byID[r.id] = text
            if let sid = r.sourceID { bySource[sid] = text }
        }
        guard !byID.isEmpty || !bySource.isEmpty else { return }
        var updated = annotations, changed = false
        for i in updated.indices {
            if let text = byID[updated[i].id] ?? updated[i].sourceID.flatMap({ bySource[$0] }), updated[i].markedText != text {
                updated[i].markedText = text; changed = true
            }
        }
        if changed { annotations = updated }
    }

    private func creationMutation(from a: Annotation) -> AnnotationMutation? {
        let contents = a.contents ?? "", author = a.author ?? defaultAuthor, date = a.createdDate ?? Date()
        let center = PDFPagePoint(pageIndex: a.pageIndex, point: CGPoint(x: a.bounds.midX, y: a.bounds.midY))
        switch a.kind {
        case .note: return .createNote(location: center, contents: contents, author: author, color: a.color, createdAt: date)
        case .caret: return .createCaret(location: center, contents: contents, author: author, color: a.color, createdAt: date)
        default:
            guard a.quadPoints.count >= 4 else { return nil }
            let quads = stride(from: 0, through: a.quadPoints.count - 4, by: 4).map {
                PDFMarkupQuad(topLeft: a.quadPoints[$0], topRight: a.quadPoints[$0 + 1],
                              bottomLeft: a.quadPoints[$0 + 2], bottomRight: a.quadPoints[$0 + 3])
            }
            let sel = PDFMarkupSelection(pages: [.init(pageIndex: a.pageIndex, quads: quads)], selectedText: "")
            return .createMarkup(kind: a.kind, selection: sel, contents: contents, author: author, color: a.color, createdAt: date)
        }
    }
}
