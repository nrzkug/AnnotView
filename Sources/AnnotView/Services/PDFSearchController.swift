import Observation
import AppKit
import PDFKit
import os

/// Owns one document's search query, result cursor, and navigation requests.
/// Document loading can reset this state without coupling its other concerns
/// to PDFKit's search-result bookkeeping.
@MainActor
@Observable
final class PDFSearchController {
    static let inactiveMatchColor = NSColor.systemYellow.withAlphaComponent(0.35)
    static let activeMatchColor = NSColor.systemOrange.withAlphaComponent(0.65)

    var query = "" {
        didSet {
            if oldValue != query {
                hasCompletedSearch = false
            }
        }
    }
    private(set) var results: [PDFSelection] = []
    private(set) var currentResultIndex: Int?
    private(set) var navigationID = 0
    private(set) var isSearching = false
    private(set) var hasCompletedSearch = false
    private(set) var resultsRevision = 0

    @ObservationIgnored private weak var activeDocument: PDFDocument?
    @ObservationIgnored private var activeProxy: SearchDelegateProxy?
    @ObservationIgnored private var pendingMatches: [PDFSelection] = []
    @ObservationIgnored private var searchToken = 0
    @ObservationIgnored private var onFirstMatchPage: (@MainActor (Int) -> Void)?
    @ObservationIgnored private var pendingFlushTask: Task<Void, Never>?
    @ObservationIgnored private var lastFlushInstant: ContinuousClock.Instant?

    @ObservationIgnored private static let flushBatchThreshold = 100
    @ObservationIgnored private static let flushInterval: Duration = .milliseconds(80)

    var resultSummary: String {
        if let currentResultIndex {
            return "\(currentResultIndex + 1) of \(results.count)"
        }
        if results.isEmpty {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            return (hasCompletedSearch && !isSearching && !trimmed.isEmpty) ? "No results" : ""
        }
        return "0 of \(results.count)"
    }

    func perform(in document: PDFDocument?) -> Int? {
        cancelActiveSearch()
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let document, !normalizedQuery.isEmpty else {
            reset()
            return nil
        }

        let found = document.findString(normalizedQuery, withOptions: .caseInsensitive)
        found.forEach { $0.color = Self.inactiveMatchColor }
        results = found
        currentResultIndex = found.isEmpty ? nil : 0
        isSearching = false
        hasCompletedSearch = true
        resultsRevision += 1
        return focusCurrentResult(in: document)
    }

    func performAsync(
        in document: PDFDocument?,
        onFirstMatchPage: @escaping @MainActor (Int) -> Void = { _ in }
    ) {
        cancelActiveSearch()
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let document, !normalizedQuery.isEmpty else {
            reset()
            return
        }

        searchToken += 1
        let token = searchToken
        results = []
        currentResultIndex = nil
        isSearching = true
        hasCompletedSearch = false
        lastFlushInstant = nil
        resultsRevision += 1
        self.onFirstMatchPage = onFirstMatchPage

        let proxy = SearchDelegateProxy(token: token, controller: self)
        activeDocument = document
        activeProxy = proxy
        document.delegate = proxy
        document.beginFindString(normalizedQuery, withOptions: .caseInsensitive)
    }

    func selectNext(in document: PDFDocument?) -> Int? {
        guard let document, !results.isEmpty else { return nil }
        currentResultIndex = ((currentResultIndex ?? -1) + 1) % results.count
        return focusCurrentResult(in: document)
    }

    func selectPrevious(in document: PDFDocument?) -> Int? {
        guard let document, !results.isEmpty else { return nil }
        currentResultIndex = ((currentResultIndex ?? 0) - 1 + results.count) % results.count
        return focusCurrentResult(in: document)
    }

    func reset() {
        cancelActiveSearch()
        results = []
        currentResultIndex = nil
        isSearching = false
        hasCompletedSearch = false
        resultsRevision += 1
        navigationID += 1
    }

    private func cancelActiveSearch() {
        searchToken += 1
        pendingFlushTask?.cancel()
        pendingFlushTask = nil
        lastFlushInstant = nil
        if let activeDocument {
            if activeDocument.isFinding {
                activeDocument.cancelFindString()
            }
            if activeDocument.delegate === activeProxy {
                activeDocument.delegate = nil
            }
        }
        activeProxy?.invalidate()
        activeDocument = nil
        activeProxy = nil
        pendingMatches.removeAll()
        onFirstMatchPage = nil
    }

    fileprivate func handleMatches(_ selections: [PDFSelection], token: Int) {
        guard token == searchToken, let activeDocument, !selections.isEmpty else { return }
        for selection in selections {
            selection.color = Self.inactiveMatchColor
        }

        var startIndex = 0
        if results.isEmpty && pendingMatches.isEmpty {
            let first = selections[0]
            results = [first]
            currentResultIndex = 0
            lastFlushInstant = .now
            resultsRevision += 1
            if let pageIndex = focusCurrentResult(in: activeDocument),
               let onFirstMatchPage {
                onFirstMatchPage(pageIndex)
            }
            startIndex = 1
        }

        if startIndex < selections.count {
            pendingMatches.append(contentsOf: selections[startIndex...])
            scheduleOrFlushPendingMatches(token: token)
        }
    }

    fileprivate func handleMatch(_ selection: PDFSelection, token: Int) {
        guard token == searchToken, let activeDocument else { return }
        selection.color = Self.inactiveMatchColor

        if results.isEmpty && pendingMatches.isEmpty {
            results = [selection]
            currentResultIndex = 0
            lastFlushInstant = .now
            resultsRevision += 1
            if let pageIndex = focusCurrentResult(in: activeDocument),
               let onFirstMatchPage {
                onFirstMatchPage(pageIndex)
            }
        } else {
            pendingMatches.append(selection)
            scheduleOrFlushPendingMatches(token: token)
        }
    }

    fileprivate func handleSearchEnd(token: Int) {
        guard token == searchToken else { return }
        pendingFlushTask?.cancel()
        pendingFlushTask = nil
        flushPendingMatches()
        isSearching = false
        hasCompletedSearch = true
        if let activeDocument, activeDocument.delegate === activeProxy {
            activeDocument.delegate = nil
        }
        activeProxy?.invalidate()
        activeDocument = nil
        activeProxy = nil
        onFirstMatchPage = nil
    }

    private func scheduleOrFlushPendingMatches(token: Int) {
        let now = ContinuousClock.now
        let elapsedEnough = lastFlushInstant.map { now - $0 >= Self.flushInterval } ?? true
        if pendingMatches.count >= Self.flushBatchThreshold && elapsedEnough {
            pendingFlushTask?.cancel()
            pendingFlushTask = nil
            flushPendingMatches()
            return
        }
        guard pendingFlushTask == nil else { return }
        pendingFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.flushInterval)
            guard !Task.isCancelled, let self, self.searchToken == token else { return }
            self.pendingFlushTask = nil
            self.flushPendingMatches()
        }
    }

    private func flushPendingMatches() {
        guard !pendingMatches.isEmpty else { return }
        results.append(contentsOf: pendingMatches)
        pendingMatches.removeAll(keepingCapacity: true)
        lastFlushInstant = .now
        resultsRevision += 1
    }

    private func focusCurrentResult(in document: PDFDocument) -> Int? {
        guard let currentResultIndex, results.indices.contains(currentResultIndex) else {
            return nil
        }
        navigationID += 1
        return results[currentResultIndex].pages.first.flatMap(document.validPageIndex(for:))
    }
}

private struct UncheckedSelectionBox: @unchecked Sendable {
    let selection: PDFSelection
}

private final class SearchDelegateProxy: NSObject, PDFDocumentDelegate, @unchecked Sendable {
    private struct BufferState {
        var pending: [UncheckedSelectionBox] = []
        var drainScheduled = false
        var invalidated = false
    }

    let token: Int
    weak var controller: PDFSearchController?
    private let buffer = OSAllocatedUnfairLock(initialState: BufferState())

    init(token: Int, controller: PDFSearchController) {
        self.token = token
        self.controller = controller
    }

    func invalidate() {
        buffer.withLock { state in
            state.invalidated = true
            state.pending.removeAll()
            state.drainScheduled = false
        }
    }

    func didMatchString(_ instance: PDFSelection) {
        let box = UncheckedSelectionBox(selection: instance)
        let token = self.token
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                controller?.handleMatch(box.selection, token: token)
            }
            return
        }

        let shouldScheduleDrain = buffer.withLock { state -> Bool in
            guard !state.invalidated else { return false }
            state.pending.append(box)
            if state.drainScheduled {
                return false
            }
            state.drainScheduled = true
            return true
        }

        if shouldScheduleDrain {
            Task { @MainActor [weak self] in
                self?.drainBufferedMatchesOnMainActor()
            }
        }
    }

    @objc func documentDidEndDocumentFind(_ notification: Notification) {
        let token = self.token
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                drainBufferedMatchesOnMainActor()
                controller?.handleSearchEnd(token: token)
            }
        } else {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.drainBufferedMatchesOnMainActor()
                self.controller?.handleSearchEnd(token: token)
            }
        }
    }

    @MainActor
    private func drainBufferedMatchesOnMainActor() {
        let batch = buffer.withLock { state -> [UncheckedSelectionBox] in
            state.drainScheduled = false
            guard !state.invalidated, !state.pending.isEmpty else { return [] }
            let drained = state.pending
            state.pending.removeAll(keepingCapacity: true)
            return drained
        }
        guard !batch.isEmpty else { return }
        controller?.handleMatches(batch.map(\.selection), token: token)
    }
}
