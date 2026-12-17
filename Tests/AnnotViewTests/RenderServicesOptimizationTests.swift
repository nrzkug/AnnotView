import AppKit
import PDFKit
import Testing
@testable import AnnotView

@Suite("Render & Services Optimization and UX Tests")
struct RenderServicesOptimizationTests {
    // MARK: - Helpers

    private static func makeSyntheticPDFData(pageCount: Int, textPerPage: (Int) -> String) -> Data {
        let data = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            return Data()
        }
        let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
        for idx in 0..<pageCount {
            ctx.beginPDFPage(nil)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: CGColor(gray: 0, alpha: 1),
            ]
            let attrStr = NSAttributedString(string: textPerPage(idx), attributes: attrs)
            let line = CTLineCreateWithAttributedString(attrStr)
            ctx.textPosition = CGPoint(x: 72, y: 700)
            CTLineDraw(line, ctx)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return data as Data
    }

    private static func makeTempPDFURL(pageCount: Int, textPerPage: (Int) -> String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("AnnotView-RenderServices-\(UUID().uuidString).pdf")
        let data = makeSyntheticPDFData(pageCount: pageCount, textPerPage: textPerPage)
        try data.write(to: url)
        return url
    }

    // MARK: - Overlay DirtyRect Culling & AnchorBounds

    @Test
    func overlayDirtyRectCullingSkipsOffscreenAnnotations() throws {
        let rectA = CGRect(x: 20, y: 20, width: 60, height: 20)
        let rectB = CGRect(x: 300, y: 300, width: 60, height: 20)
        let annotA = Annotation(
            kind: .highlight,
            pageIndex: 0,
            bounds: rectA,
            quadPoints: [
                CGPoint(x: rectA.minX, y: rectA.maxY),
                CGPoint(x: rectA.maxX, y: rectA.maxY),
                CGPoint(x: rectA.minX, y: rectA.minY),
                CGPoint(x: rectA.maxX, y: rectA.minY),
            ],
            color: Annotation.Color(red: 1, green: 0, blue: 0, alpha: 1)
        )
        let annotB = Annotation(
            kind: .highlight,
            pageIndex: 0,
            bounds: rectB,
            quadPoints: [
                CGPoint(x: rectB.minX, y: rectB.maxY),
                CGPoint(x: rectB.maxX, y: rectB.maxY),
                CGPoint(x: rectB.minX, y: rectB.minY),
                CGPoint(x: rectB.maxX, y: rectB.minY),
            ],
            color: Annotation.Color(red: 0, green: 0, blue: 1, alpha: 1)
        )

        let width = 400
        let height = 400
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        let context = try #require(CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))

        // Only draw dirtyRect around annotA; annotB must be culled.
        AnnotationOverlayRenderer.draw(
            [annotA, annotB],
            context: context,
            dirtyRect: CGRect(x: 0, y: 0, width: 120, height: 120)
        )

        func pixelAt(x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
            // CGContext origin is bottom-left; row 0 in buffer is top (y = height - 1).
            let row = height - 1 - y
            let offset = (row * width + x) * 4
            return (pixels[offset], pixels[offset + 1], pixels[offset + 2])
        }

        let insideA = pixelAt(x: 50, y: 30)
        let insideB = pixelAt(x: 330, y: 310)
        #expect(insideA.r > 200 && insideA.g < 50 && insideA.b < 50)
        #expect(insideB.r == 255 && insideB.g == 255 && insideB.b == 255)
    }

    @Test
    func transparentOverlayFastPathIsBitIdenticalToMultiply() throws {
        func makeHighlight(_ rect: CGRect, color: Annotation.Color = .yellow) -> Annotation {
            Annotation(
                kind: .highlight,
                pageIndex: 0,
                bounds: rect,
                quadPoints: [
                    CGPoint(x: rect.minX, y: rect.maxY),
                    CGPoint(x: rect.maxX, y: rect.maxY),
                    CGPoint(x: rect.minX, y: rect.minY),
                    CGPoint(x: rect.maxX, y: rect.minY),
                ],
                color: color
            )
        }
        let width = 300, height = 300
        func render(_ list: [Annotation], transparent: Bool) throws -> [UInt8] {
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            let ctx = try #require(CGContext(
                data: &pixels, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            AnnotationOverlayRenderer.draw(list, context: ctx, isTransparentOverlay: transparent)
            return pixels
        }

        // Disjoint highlights (fast .normal path)
        let disjoint = [
            makeHighlight(CGRect(x: 20, y: 20, width: 120, height: 14), color: .yellow),
            makeHighlight(CGRect(x: 20, y: 50, width: 140, height: 14), color: .green),
            Annotation(kind: .note, pageIndex: 0, bounds: CGRect(x: 200, y: 100, width: 20, height: 20), color: .yellow),
        ]
        #expect(try render(disjoint, transparent: true) == render(disjoint, transparent: false))

        // Overlapping highlights (must fall back to .multiply and still match bit-for-bit)
        let overlapping = [
            makeHighlight(CGRect(x: 20, y: 20, width: 120, height: 20), color: .yellow),
            makeHighlight(CGRect(x: 60, y: 25, width: 120, height: 20), color: Annotation.Color(red: 0.2, green: 0.7, blue: 0.9, alpha: 0.4)),
        ]
        #expect(try render(overlapping, transparent: true) == render(overlapping, transparent: false))
    }

    @Test @MainActor
    func overlaySkipsRedrawWhenOnlyNonVisualFieldsChange() throws {
        let data = Self.makeSyntheticPDFData(pageCount: 1) { _ in "Page 1" }
        let doc = try #require(PDFDocument(data: data))
        let page0 = try #require(doc.page(at: 0))
        let pdfView = AnnotationPDFView(frame: CGRect(x: 0, y: 0, width: 400, height: 400))
        pdfView.document = doc

        let initial = Annotation(
            sourceID: "10 0 R", kind: .highlight, pageIndex: 0,
            bounds: CGRect(x: 20, y: 20, width: 80, height: 12),
            contents: "Old comment", markedText: nil, color: .yellow, status: .none
        )
        let overlay = AnnotationPageOverlayView(
            pdfView: pdfView, page: page0, pageIndex: 0, annotations: [initial],
            hoveredAnnotationID: nil, transientAnnotationID: nil, selectedAnnotationID: nil
        )
        #expect(overlay.displayInvalidationCount == 0)
        #expect(!overlay.isHidden)

        // Updating markedText / contents / status should NOT trigger a CPU redraw
        var metadataUpdated = initial
        metadataUpdated.markedText = "Extracted text"
        metadataUpdated.contents = "Edited comment"
        metadataUpdated.status = .accepted
        overlay.annotations = [metadataUpdated]
        #expect(overlay.displayInvalidationCount == 0)

        // Moving bounds MUST trigger a CPU redraw
        var moved = metadataUpdated
        moved.bounds = CGRect(x: 40, y: 40, width: 80, height: 12)
        overlay.annotations = [moved]
        #expect(overlay.displayInvalidationCount == 1)

        // Clearing annotations hides the overlay (releasing full-page backing store)
        overlay.annotations = []
        #expect(overlay.isHidden)
    }

    @Test
    func anchorBoundsComputesMultiQuadUnionWithoutCGPath() {
        let annot = Annotation(
            kind: .highlight,
            pageIndex: 0,
            bounds: .zero,
            quadPoints: [
                CGPoint(x: 10, y: 40), CGPoint(x: 50, y: 40), CGPoint(x: 10, y: 20), CGPoint(x: 50, y: 20),
                CGPoint(x: 30, y: 80), CGPoint(x: 90, y: 80), CGPoint(x: 30, y: 60), CGPoint(x: 90, y: 60),
            ],
            color: .yellow
        )
        let bounds = AnnotationOverlayRenderer.anchorBounds(for: annot)
        #expect(bounds == CGRect(x: 10, y: 20, width: 80, height: 60))
    }

    // MARK: - Page-Scoped Overlay Invalidation

    @Test @MainActor
    func overlayInvalidationOnlyMarksAffectedPagesDirty() throws {
        let data = Self.makeSyntheticPDFData(pageCount: 2) { "Page \($0 + 1)" }
        let doc = try #require(PDFDocument(data: data))
        let page0 = try #require(doc.page(at: 0))
        let page1 = try #require(doc.page(at: 1))
        let pdfView = AnnotationPDFView(frame: CGRect(x: 0, y: 0, width: 400, height: 400))
        pdfView.document = doc

        let annot0 = Annotation(kind: .note, pageIndex: 0, bounds: CGRect(x: 50, y: 50, width: 20, height: 20), color: .yellow)
        let annot1 = Annotation(kind: .note, pageIndex: 1, bounds: CGRect(x: 50, y: 50, width: 20, height: 20), color: .yellow)

        let overlay0 = AnnotationPageOverlayView(
            pdfView: pdfView,
            page: page0,
            pageIndex: 0,
            annotations: [annot0],
            hoveredAnnotationID: nil,
            transientAnnotationID: nil,
            selectedAnnotationID: nil
        )
        let overlay1 = AnnotationPageOverlayView(
            pdfView: pdfView,
            page: page1,
            pageIndex: 1,
            annotations: [annot1],
            hoveredAnnotationID: nil,
            transientAnnotationID: nil,
            selectedAnnotationID: nil
        )

        #expect(overlay0.displayInvalidationCount == 0)
        #expect(overlay1.displayInvalidationCount == 0)

        overlay0.hoveredAnnotationID = annot0.id
        overlay1.hoveredAnnotationID = annot0.id

        #expect(overlay0.displayInvalidationCount == 1)
        #expect(overlay1.displayInvalidationCount == 0)

        overlay0.selectedAnnotationID = annot1.id
        overlay1.selectedAnnotationID = annot1.id

        #expect(overlay0.displayInvalidationCount == 1)
        #expect(overlay1.displayInvalidationCount == 1)
    }

    // MARK: - Throttled Async Search

    @Test @MainActor
    func asyncSearchThrottlesRevisionsAcrossManyPages() async throws {
        let pageCount = 24
        let data = Self.makeSyntheticPDFData(pageCount: pageCount) { idx in
            "Needle match on page \(idx + 1) and another Needle here"
        }
        let doc = try #require(PDFDocument(data: data))
        let controller = PDFSearchController()
        controller.query = "Needle"

        let startRevision = controller.resultsRevision
        controller.performAsync(in: doc)

        let deadline = ContinuousClock.now + .seconds(5)
        while !controller.hasCompletedSearch && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(controller.hasCompletedSearch == true)
        #expect(controller.isSearching == false)
        #expect(controller.results.count == pageCount * 2)
        // With throttling, revision bumps should be far fewer than the 24 per-page flushes.
        let revisionDelta = controller.resultsRevision - startRevision
        #expect(revisionDelta < pageCount)
    }

    // MARK: - Concurrent Multi-Core Thumbnail Rasterizer

    @Test @MainActor
    func concurrentThumbnailBatchRendersAllPages() async throws {
        let url = try Self.makeTempPDFURL(pageCount: 12) { "Thumbnail Page \($0 + 1)" }
        defer { try? FileManager.default.removeItem(at: url) }
        let doc = try #require(PDFDocument(url: url))
        let cache = PageThumbnailCache()

        let tasks = (0..<12).map { pageIndex in
            Task { @MainActor in
                let image = await cache.renderPageAsync(
                    pageIndex: pageIndex,
                    scale: 0.25,
                    document: doc,
                    documentURL: url,
                    annotations: []
                )
                return (pageIndex, image)
            }
        }
        var renderedCount = 0
        for task in tasks {
            let (pageIndex, image) = await task.value
            if let image, image.size.width > 0, image.size.height > 0 {
                renderedCount += 1
                #expect(cache.cachedThumbnail(for: pageIndex, scale: 0.25) != nil)
            }
        }
        #expect(renderedCount == 12)
    }

    // MARK: - Lazy Document Builder Page Preparation

    @Test @MainActor
    func documentBuilderPreparesInitialWindowEagerlyAndLaterPagesOnDemand() throws {
        let pageCount = PDFKitDocumentBuilder.eagerPreparePageLimit + 6
        let data = Self.makeSyntheticPDFData(pageCount: pageCount) { "Page \($0 + 1)" }
        let loaded = try #require(PDFKitDocumentBuilder().build(from: data))

        let firstPage = try #require(loaded.document.page(at: 0))
        #expect(firstPage.displaysAnnotations == false)

        let laterIndex = PDFKitDocumentBuilder.eagerPreparePageLimit + 3
        let laterPage = try #require(loaded.document.page(at: laterIndex))
        #expect(laterPage.displaysAnnotations == true)

        PDFKitDocumentBuilder.preparePage(laterPage)
        #expect(laterPage.displaysAnnotations == false)
    }

    // MARK: - Page-Grouped Marked Text Extraction

    @Test
    func markedTextExtractorGroupsRequestsByPage() async throws {
        let url = try Self.makeTempPDFURL(pageCount: 3) { idx in
            "Page\(idx)Marker Hello World"
        }
        defer { try? FileManager.default.removeItem(at: url) }
        let doc = try #require(PDFDocument(url: url))

        var requests: [AnnotationMarkedTextExtractor.Request] = []
        for pageIndex in [2, 0, 1, 0] {
            let page = try #require(doc.page(at: pageIndex))
            let match = try #require(doc.findString("Page\(pageIndex)Marker", withOptions: []).first)
            let b = match.bounds(for: page)
            requests.append(AnnotationMarkedTextExtractor.Request(
                id: UUID(),
                sourceID: "\(pageIndex) 0 R",
                pageIndex: pageIndex,
                quadPoints: [
                    CGPoint(x: b.minX, y: b.maxY),
                    CGPoint(x: b.maxX, y: b.maxY),
                    CGPoint(x: b.minX, y: b.minY),
                    CGPoint(x: b.maxX, y: b.minY),
                ]
            ))
        }

        let results = await AnnotationMarkedTextExtractor.extractAsync(requests: requests, documentURL: url)
        #expect(results.count == 4)
        for req in requests {
            let res = try #require(results.first(where: { $0.id == req.id }))
            #expect(res.text?.contains("Page\(req.pageIndex)Marker") == true)
        }
    }

    // MARK: - UX #5, #11, #12, #21 on AnnotationPDFView

    @Test @MainActor
    func stickyNoteToolShowsCrosshairOverPlainText() throws {
        let data = Self.makeSyntheticPDFData(pageCount: 1) { _ in "Plain selectable text" }
        let doc = try #require(PDFDocument(data: data))
        let page = try #require(doc.page(at: 0))
        let match = try #require(doc.findString("Plain", withOptions: []).first)
        let bounds = match.bounds(for: page)

        let view = AnnotationPDFView(frame: CGRect(x: 0, y: 0, width: 700, height: 500))
        view.document = doc
        view.layoutDocumentView()

        let textViewPoint = view.convert(CGPoint(x: bounds.midX, y: bounds.midY), from: page)
        view.annotationTool = .selection
        #expect(view.cursor(at: textViewPoint) === NSCursor.iBeam)

        view.annotationTool = .note
        #expect(view.cursor(at: textViewPoint) === NSCursor.crosshair)
    }

    @Test @MainActor
    func noteDragClampsToPageBounds() {
        let pageBounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        let tooFarLeftBottom = CGRect(x: -40, y: -30, width: 20, height: 20)
        let clampedLB = AnnotationPDFView.clampedBounds(tooFarLeftBottom, within: pageBounds)
        #expect(clampedLB == CGRect(x: 0, y: 0, width: 20, height: 20))

        let tooFarRightTop = CGRect(x: 650, y: 810, width: 20, height: 20)
        let clampedRT = AnnotationPDFView.clampedBounds(tooFarRightTop, within: pageBounds)
        #expect(clampedRT == CGRect(x: 592, y: 772, width: 20, height: 20))
    }

    @Test @MainActor
    func canvasDeleteKeyDeletesSelectedAnnotation() async throws {
        let data = Self.makeSyntheticPDFData(pageCount: 1) { _ in "Delete target page" }
        let doc = try #require(PDFDocument(data: data))
        let view = AnnotationPDFView(frame: CGRect(x: 0, y: 0, width: 500, height: 400))
        view.document = doc

        let note = Annotation(
            sourceID: "10 0 R",
            kind: .note,
            pageIndex: 0,
            bounds: CGRect(x: 100, y: 100, width: 20, height: 20),
            contents: "Remove me",
            color: .yellow
        )
        view.overlayAnnotations = [0: [note]]
        view.selectedAnnotationID = note.id

        var deletedID: UUID?
        view.onDeleteAnnotation = { annotation in
            deletedID = annotation.id
            return true
        }

        let deleteEvent = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\u{7F}",
            charactersIgnoringModifiers: "\u{7F}",
            isARepeat: false,
            keyCode: 51
        ))
        view.keyDown(with: deleteEvent)

        try await Task.sleep(for: .milliseconds(30))
        #expect(deletedID == note.id)
    }

    @Test @MainActor
    func contextMenuIncludesCopyCommentAndSetStatusSubmenu() throws {
        let data = Self.makeSyntheticPDFData(pageCount: 1) { _ in "Context menu page" }
        let doc = try #require(PDFDocument(data: data))
        let page = try #require(doc.page(at: 0))
        let view = AnnotationPDFView(frame: CGRect(x: 0, y: 0, width: 700, height: 500))
        view.document = doc
        view.layoutDocumentView()

        let note = Annotation(
            sourceID: "12 0 R",
            kind: .note,
            pageIndex: 0,
            bounds: CGRect(x: 120, y: 650, width: 20, height: 20),
            contents: "Check this paragraph",
            color: .yellow,
            status: .accepted
        )
        view.overlayAnnotations = [0: [note]]

        let viewPoint = view.convert(CGPoint(x: 130, y: 660), from: page)
        let event = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: viewPoint,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))

        let menu = try #require(view.menu(for: event))
        let titles = menu.items.map(\.title)
        #expect(titles.contains("Copy Comment"))
        #expect(titles.contains("Edit Annotation…"))
        #expect(titles.contains("Set Status"))
        #expect(titles.contains("Delete Annotation"))

        let statusItem = try #require(menu.items.first(where: { $0.title == "Set Status" }))
        let submenu = try #require(statusItem.submenu)
        #expect(submenu.items.count == Annotation.Status.selectableCases.count)
    }
}
