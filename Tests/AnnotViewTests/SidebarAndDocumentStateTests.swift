import CoreGraphics
import Foundation
import PDFKit
import Testing
@testable import AnnotView

@MainActor
struct SidebarAndDocumentStateTests {
    private func makeAnnotation(
        sourceID: String,
        inReplyTo: String? = nil,
        pageIndex: Int = 0,
        status: Annotation.Status = .none,
        contents: String? = "Comment"
    ) -> Annotation {
        Annotation(
            sourceID: sourceID,
            inReplyToSourceID: inReplyTo,
            kind: inReplyTo == nil ? .highlight : .note,
            pageIndex: pageIndex,
            bounds: CGRect(x: 10, y: 10, width: 40, height: 12),
            contents: contents,
            status: status
        )
    }

    @Test
    func pendingRootAnnotationsExcludeRepliesOfResolvedThreads() {
        let completedRoot = makeAnnotation(sourceID: "10 0", pageIndex: 0, status: .completed)
        let replyOnCompleted = makeAnnotation(sourceID: "11 0", inReplyTo: "10 0", pageIndex: 0, status: .none)
        let pendingRoot = makeAnnotation(sourceID: "12 0", pageIndex: 1, status: .none)
        let replyOnPending = makeAnnotation(sourceID: "13 0", inReplyTo: "12 0", pageIndex: 1, status: .none)
        let orphanReply = makeAnnotation(sourceID: "14 0", inReplyTo: "99 0", pageIndex: 2, status: .none)

        let pending = PDFDocumentManager.pendingRootAnnotations(in: [
            completedRoot, replyOnCompleted, pendingRoot, replyOnPending, orphanReply
        ])

        #expect(pending.map(\.sourceID) == ["12 0", "14 0"])
    }

    @Test
    func sidebarSnapshotRowDistanceTracksFlattenedOrderAcrossPages() {
        let p0a = makeAnnotation(sourceID: "1 0", pageIndex: 0)
        let p0Reply = makeAnnotation(sourceID: "2 0", inReplyTo: "1 0", pageIndex: 0)
        let p2a = makeAnnotation(sourceID: "3 0", pageIndex: 2)
        let p5a = makeAnnotation(sourceID: "4 0", pageIndex: 5)

        let snapshot = SidebarSnapshot.build(
            annotations: [p5a, p0a, p0Reply, p2a],
            annotationsRevision: 1,
            statusFilter: nil
        )
        #expect(snapshot.rowDistance(from: p0a.id, to: p0Reply.id) == 1)
        #expect(snapshot.rowDistance(from: p0a.id, to: p2a.id) == 2)
        #expect(snapshot.rowDistance(from: p0a.id, to: p5a.id) == 3)
        #expect(snapshot.rowDistance(from: p5a.id, to: p0a.id) == 3)
        #expect(snapshot.rowDistance(from: nil, to: p0a.id) == nil)
    }

    @Test
    func sidebarSnapshotExcludesRepliesFromCountsAndPreservesThreadingUnderFilters() {
        let completedRoot = makeAnnotation(sourceID: "1 0", pageIndex: 0, status: .completed, contents: "Fixed")
        let replyOnCompleted = makeAnnotation(sourceID: "2 0", inReplyTo: "1 0", pageIndex: 0, status: .none, contents: "Thanks")
        let pendingRoot = makeAnnotation(sourceID: "3 0", pageIndex: 0, status: .none, contents: "Please clarify")
        let replyOnPending = makeAnnotation(sourceID: "4 0", inReplyTo: "3 0", pageIndex: 0, status: .rejected, contents: "Disagree")
        let all = [completedRoot, replyOnCompleted, pendingRoot, replyOnPending]

        let unfiltered = SidebarSnapshot.build(annotations: all, annotationsRevision: 1, statusFilter: nil)
        #expect(unfiltered.totalCount == 2)
        #expect(unfiltered.pendingCount == 1)
        #expect(unfiltered.filteredCount == 2)
        #expect(unfiltered.threads.count == 2)
        #expect(unfiltered.threads[0].replies.map(\.sourceID) == ["2 0"])
        #expect(unfiltered.threads[1].replies.map(\.sourceID) == ["4 0"])

        // Pending filter must NOT pull in the `.none` reply of a completed root.
        let pendingOnly = SidebarSnapshot.build(annotations: all, annotationsRevision: 1, statusFilter: Annotation.Status.none)
        #expect(pendingOnly.totalCount == 2)
        #expect(pendingOnly.pendingCount == 1)
        #expect(pendingOnly.filteredCount == 1)
        #expect(pendingOnly.threads.map(\.root.sourceID) == ["3 0"])
        #expect(pendingOnly.threads[0].replies.map(\.sourceID) == ["4 0"])

        // Completed filter keeps parent + its replies threaded rather than flattening.
        let completedOnly = SidebarSnapshot.build(annotations: all, annotationsRevision: 1, statusFilter: .completed)
        #expect(completedOnly.filteredCount == 1)
        #expect(completedOnly.threads.map(\.root.sourceID) == ["1 0"])
        #expect(completedOnly.threads[0].replies.map(\.sourceID) == ["2 0"])

        // Explicit non-pending reply status still surfaces under its parent thread.
        let rejectedOnly = SidebarSnapshot.build(annotations: all, annotationsRevision: 1, statusFilter: .rejected)
        #expect(rejectedOnly.filteredCount == 1)
        #expect(rejectedOnly.threads.map(\.root.sourceID) == ["3 0"])
        #expect(rejectedOnly.threads[0].replies.map(\.sourceID) == ["4 0"])
    }

    @Test
    func sidebarSnapshotCacheBuildsOnlyOncePerRevisionAndFilter() {
        let cache = SidebarSnapshotCache()
        let items = [makeAnnotation(sourceID: "1 0", status: .none)]

        _ = cache.snapshot(annotations: items, annotationsRevision: 1, statusFilter: nil)
        _ = cache.snapshot(annotations: items, annotationsRevision: 1, statusFilter: nil)
        #expect(cache.buildCount == 1)

        _ = cache.snapshot(annotations: items, annotationsRevision: 1, statusFilter: Annotation.Status.none)
        #expect(cache.buildCount == 2)

        // Switching back to an already-computed filter within the same revision hits the per-filter cache.
        _ = cache.snapshot(annotations: items, annotationsRevision: 1, statusFilter: nil)
        #expect(cache.buildCount == 2)

        _ = cache.snapshot(annotations: items, annotationsRevision: 2, statusFilter: Annotation.Status.none)
        #expect(cache.buildCount == 3)
    }

    @Test
    func selectionTapTrackerSuppressesOnlyImmediatePostSelectionTap() {
        let tracker = SidebarSelectionTapTracker()
        let rowA = UUID()
        let rowB = UUID()

        // Clicking an already-selected row without a prior selection change is NOT suppressed.
        #expect(!tracker.consumeSuppressedTap(for: rowA))

        // Selecting rowA on mouseDown suppresses the matching mouseUp tap exactly once.
        tracker.recordSelectionChange(ids: [rowA])
        #expect(tracker.consumeSuppressedTap(for: rowA))
        #expect(!tracker.consumeSuppressedTap(for: rowA))

        // Selecting rowA does not suppress a tap on rowB.
        tracker.recordSelectionChange(ids: [rowA])
        #expect(!tracker.consumeSuppressedTap(for: rowB))
    }

    @Test
    func documentManagerPendingNavigationAndPageCountsIgnoreReplies() async throws {
        let root1 = makeAnnotation(sourceID: "1 0", pageIndex: 0, status: .completed)
        let reply1 = makeAnnotation(sourceID: "2 0", inReplyTo: "1 0", pageIndex: 0, status: .none)
        let root2 = makeAnnotation(sourceID: "3 0", pageIndex: 1, status: .none)
        let reply2 = makeAnnotation(sourceID: "4 0", inReplyTo: "3 0", pageIndex: 1, status: .none)

        let manager = PDFDocumentManager(
            annotationParser: StubAnnotationParser(annotations: [root1, reply1, root2, reply2]),
            displayDocumentPreparer: StubDisplayPreparer(),
            recentDocumentStore: StubRecentStore(),
            documentBuilder: StubDocumentBuilder(pageCount: 2)
        )
        let url = URL(fileURLWithPath: "/tmp/reply-pending-test.pdf")
        await manager.open(url: url)

        #expect(manager.hasPendingAnnotations)
        #expect(manager.pendingCountByPage == [1: 1])

        manager.goToNextPendingAnnotation()
        #expect(manager.selectedAnnotationID == manager.annotations.first(where: { $0.sourceID == "3 0" })?.id)

        // Cycling again stays on root2 and never jumps to reply1 or reply2.
        manager.goToNextPendingAnnotation()
        #expect(manager.selectedAnnotationID == manager.annotations.first(where: { $0.sourceID == "3 0" })?.id)
    }

    @Test
    func sidebarSnapshotPageIndexResolvesRootsAndRepliesForAutoExpand() {
        let rootOnPage2 = makeAnnotation(sourceID: "20 0", pageIndex: 2, status: .none)
        let replyOnPage2 = makeAnnotation(sourceID: "21 0", inReplyTo: "20 0", pageIndex: 2, status: .none)
        let rootOnPage5 = makeAnnotation(sourceID: "22 0", pageIndex: 5, status: .completed)

        let snapshot = SidebarSnapshot.build(
            annotations: [rootOnPage2, replyOnPage2, rootOnPage5],
            annotationsRevision: 1,
            statusFilter: nil
        )

        #expect(snapshot.pageIndex(of: rootOnPage2.id) == 2)
        #expect(snapshot.pageIndex(of: replyOnPage2.id) == 2)
        #expect(snapshot.pageIndex(of: rootOnPage5.id) == 5)
        #expect(snapshot.pageIndex(of: UUID()) == nil)
    }

    @Test
    func sidebarSnapshotCountsTrackBothPendingAndTotalChanges() {
        let a = makeAnnotation(sourceID: "30 0", pageIndex: 0, status: .none)
        let b = makeAnnotation(sourceID: "31 0", pageIndex: 0, status: .completed)
        let c = makeAnnotation(sourceID: "32 0", pageIndex: 1, status: .none)

        let initial = SidebarSnapshot.build(annotations: [a, b, c], annotationsRevision: 1, statusFilter: nil)
        #expect(initial.totalCount == 3)
        #expect(initial.pendingCount == 2)

        // Removing a pending annotation changes both totalCount and pendingCount.
        let afterDelete = SidebarSnapshot.build(annotations: [a, b], annotationsRevision: 2, statusFilter: nil)
        #expect(afterDelete.totalCount == 2)
        #expect(afterDelete.pendingCount == 1)

        // Resolving the remaining pending annotation keeps totalCount == 2 and sets pendingCount == 0.
        let resolvedA = makeAnnotation(sourceID: "30 0", pageIndex: 0, status: .completed)
        let allReviewed = SidebarSnapshot.build(annotations: [resolvedA, b], annotationsRevision: 3, statusFilter: nil)
        #expect(allReviewed.totalCount == 2)
        #expect(allReviewed.pendingCount == 0)
    }

    @Test
    func chromeStatePresentSearchIncrementsFocusRequests() {
        let suiteName = "SidebarAndDocumentStateTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let chrome = ReaderChromeState(defaults: defaults)
        #expect(!chrome.searchIsPresented)
        #expect(chrome.searchFocusRequestID == 0)

        chrome.presentSearch()
        #expect(chrome.searchIsPresented)
        #expect(chrome.searchFocusRequestID == 1)

        chrome.presentSearch()
        #expect(chrome.searchIsPresented)
        #expect(chrome.searchFocusRequestID == 2)
    }
}

private struct StubAnnotationParser: AnnotationParsing {
    let annotations: [Annotation]
    func annotations(in url: URL) async throws -> [Annotation] { annotations }
}

private struct StubDisplayPreparer: PDFDisplayDocumentPreparing {
    func displayData(for url: URL) async throws -> Data { Data() }
}

private struct StubRecentStore: RecentDocumentStoring {
    func load() -> [URL] { [] }
    func record(_ url: URL) -> [URL] { [url] }
    func clear() {}
}

private struct StubDocumentBuilder: PDFDocumentBuilding {
    let pageCount: Int

    @MainActor
    func build(from data: Data) -> LoadedPDFDocument? {
        makeLoaded()
    }

    @MainActor
    func build(from url: URL) -> LoadedPDFDocument? {
        makeLoaded()
    }

    @MainActor
    private func makeLoaded() -> LoadedPDFDocument {
        let document = PDFDocument()
        for index in 0..<pageCount {
            let page = PDFPage()
            page.setBounds(CGRect(x: 0, y: 0, width: 612, height: 792), for: .mediaBox)
            document.insert(page, at: index)
        }
        return LoadedPDFDocument(document: document, outlineItems: [])
    }
}
