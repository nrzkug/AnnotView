import AppKit
import Observation
import os
import PDFKit

/// Owns one document's search query, result cursor, and throttled async find-in-document stream.
@MainActor
@Observable
final class PDFSearchController {
    static let inactiveMatchColor = NSColor.systemYellow.withAlphaComponent(0.35)
    static let activeMatchColor = NSColor.systemOrange.withAlphaComponent(0.65)

    var query = "" { didSet { if oldValue != query { hasCompletedSearch = false } } }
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
        if let idx = currentResultIndex { return "\(idx + 1) of \(results.count)" }
        if !results.isEmpty { return "0 of \(results.count)" }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return (hasCompletedSearch && !isSearching && !trimmed.isEmpty) ? "No results" : ""
    }

    func perform(in document: PDFDocument?) -> Int? {
        detachActiveSearch(cancelFind: true)
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let document, !q.isEmpty else { reset(); return nil }
        let found = document.findString(q, withOptions: .caseInsensitive)
        found.forEach { $0.color = Self.inactiveMatchColor }
        results = found
        currentResultIndex = found.isEmpty ? nil : 0
        isSearching = false; hasCompletedSearch = true; resultsRevision += 1
        return focusCurrentResult(in: document)
    }

    func performAsync(in document: PDFDocument?, onFirstMatchPage: @escaping @MainActor (Int) -> Void = { _ in }) {
        detachActiveSearch(cancelFind: true)
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let document, !q.isEmpty else { reset(); return }
        searchToken += 1
        results = []; currentResultIndex = nil; isSearching = true; hasCompletedSearch = false
        lastFlushInstant = nil; resultsRevision += 1
        self.onFirstMatchPage = onFirstMatchPage
        let proxy = SearchDelegateProxy(token: searchToken, controller: self)
        activeDocument = document; activeProxy = proxy
        document.delegate = proxy
        document.beginFindString(q, withOptions: .caseInsensitive)
    }

    func selectNext(in document: PDFDocument?) -> Int? { stepResult(by: 1, in: document) }
    func selectPrevious(in document: PDFDocument?) -> Int? { stepResult(by: -1, in: document) }

    private func stepResult(by delta: Int, in document: PDFDocument?) -> Int? {
        guard let document, !results.isEmpty else { return nil }
        let base = currentResultIndex ?? (delta > 0 ? -1 : 0)
        currentResultIndex = (base + delta + results.count) % results.count
        return focusCurrentResult(in: document)
    }

    func reset() {
        detachActiveSearch(cancelFind: true)
        results = []; currentResultIndex = nil; isSearching = false; hasCompletedSearch = false
        resultsRevision += 1; navigationID += 1
    }

    private func detachActiveSearch(cancelFind: Bool) {
        if cancelFind { searchToken += 1 }
        pendingFlushTask?.cancel(); pendingFlushTask = nil
        if cancelFind { lastFlushInstant = nil; pendingMatches.removeAll() }
        if let doc = activeDocument {
            if cancelFind && doc.isFinding { doc.cancelFindString() }
            if doc.delegate === activeProxy { doc.delegate = nil }
        }
        activeProxy?.invalidate()
        activeDocument = nil; activeProxy = nil; onFirstMatchPage = nil
    }

    fileprivate func handleMatches(_ selections: [PDFSelection], token: Int) {
        guard token == searchToken, let activeDocument, !selections.isEmpty else { return }
        selections.forEach { $0.color = Self.inactiveMatchColor }
        var start = 0
        if results.isEmpty && pendingMatches.isEmpty {
            results = [selections[0]]
            currentResultIndex = 0; lastFlushInstant = .now; resultsRevision += 1
            if let page = focusCurrentResult(in: activeDocument) { onFirstMatchPage?(page) }
            start = 1
        }
        if start < selections.count {
            pendingMatches.append(contentsOf: selections[start...])
            scheduleOrFlushPendingMatches(token: token)
        }
    }

    fileprivate func handleSearchEnd(token: Int) {
        guard token == searchToken else { return }
        pendingFlushTask?.cancel(); pendingFlushTask = nil
        flushPendingMatches()
        isSearching = false; hasCompletedSearch = true
        detachActiveSearch(cancelFind: false)
    }

    private func scheduleOrFlushPendingMatches(token: Int) {
        let elapsedEnough = lastFlushInstant.map { ContinuousClock.now - $0 >= Self.flushInterval } ?? true
        if pendingMatches.count >= Self.flushBatchThreshold && elapsedEnough {
            pendingFlushTask?.cancel(); pendingFlushTask = nil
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
        lastFlushInstant = .now; resultsRevision += 1
    }

    private func focusCurrentResult(in document: PDFDocument) -> Int? {
        guard let idx = currentResultIndex, results.indices.contains(idx) else { return nil }
        navigationID += 1
        return results[idx].pages.first.flatMap(document.validPageIndex(for:))
    }
}

private final class SearchDelegateProxy: NSObject, PDFDocumentDelegate, @unchecked Sendable {
    private struct Box: @unchecked Sendable { let s: PDFSelection }
    private struct State { var pending: [Box] = []; var drainScheduled = false; var invalidated = false }
    let token: Int
    weak var controller: PDFSearchController?
    private let buffer = OSAllocatedUnfairLock(initialState: State())

    init(token: Int, controller: PDFSearchController) {
        self.token = token; self.controller = controller
    }

    func invalidate() {
        buffer.withLock { $0.invalidated = true; $0.pending.removeAll(); $0.drainScheduled = false }
    }

    func didMatchString(_ instance: PDFSelection) {
        let box = Box(s: instance)
        if Thread.isMainThread {
            MainActor.assumeIsolated { controller?.handleMatches([box.s], token: token) }
            return
        }
        let schedule = buffer.withLock { s -> Bool in
            guard !s.invalidated else { return false }
            s.pending.append(box)
            guard !s.drainScheduled else { return false }
            s.drainScheduled = true
            return true
        }
        if schedule { Task { @MainActor [weak self] in self?.drainOnMainActor() } }
    }

    @objc func documentDidEndDocumentFind(_ notification: Notification) {
        let finish: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.drainOnMainActor()
            self.controller?.handleSearchEnd(token: self.token)
        }
        if Thread.isMainThread { MainActor.assumeIsolated(finish) } else { Task { @MainActor in finish() } }
    }

    @MainActor
    private func drainOnMainActor() {
        let batch = buffer.withLock { s -> [Box] in
            s.drainScheduled = false
            guard !s.invalidated, !s.pending.isEmpty else { return [] }
            let out = s.pending; s.pending.removeAll(keepingCapacity: true)
            return out
        }
        if !batch.isEmpty { controller?.handleMatches(batch.map(\.s), token: token) }
    }
}
