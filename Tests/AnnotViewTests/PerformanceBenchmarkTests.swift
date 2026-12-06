import AppKit
import CoreGraphics
import Foundation
import PDFKit
import Testing
@testable import AnnotView

@Suite("Performance Benchmarks", .serialized)
struct PerformanceBenchmarkTests {

    // MARK: - Synthetic Multi-Page Annotated PDF Fixture

    private enum SyntheticPDFFixture {
        /// Builds a spec-compliant PDF with `pageCount` pages, real Helvetica text streams
        /// containing searchable tokens, `annotationsPerPage` mixed annotations per page,
        /// and optional `paddingBytes` (simulating a large image-heavy PDF).
        static func buildPDFData(
            pageCount: Int,
            annotationsPerPage: Int,
            paddingBytes: Int = 0
        ) -> Data {
            var data = Data()
            data.reserveCapacity(pageCount * (256 + annotationsPerPage * 360) + paddingBytes + 65_536)
            data.append(contentsOf: "%PDF-1.4\n%\u{E2}\u{E3}\u{CF}\u{D3}\n".utf8)

            var offsets: [Int: Int] = [:]
            offsets.reserveCapacity(pageCount * (2 + annotationsPerPage) + 8)

            func beginObj(_ num: Int) {
                offsets[num] = data.count
                data.append(contentsOf: "\(num) 0 obj\n".utf8)
            }

            func endObj() {
                data.append(contentsOf: "\nendobj\n".utf8)
            }

            let catalogObj = 1
            let pagesObj = 2
            let fontObj = 3
            var nextObj = 4

            var paddingObj: Int?
            if paddingBytes > 0 {
                paddingObj = nextObj
                nextObj += 1
            }

            var pageObjNums: [Int] = []
            pageObjNums.reserveCapacity(pageCount)

            // Reserve page, content, and annotation object numbers up front.
            struct PageLayout {
                let pageObj: Int
                let contentObj: Int
                let annotObjs: [Int]
            }
            var layouts: [PageLayout] = []
            layouts.reserveCapacity(pageCount)
            for _ in 0..<pageCount {
                let pObj = nextObj
                let cObj = nextObj + 1
                nextObj += 2
                var aObjs: [Int] = []
                aObjs.reserveCapacity(annotationsPerPage)
                for _ in 0..<annotationsPerPage {
                    aObjs.append(nextObj)
                    nextObj += 1
                }
                pageObjNums.append(pObj)
                layouts.append(PageLayout(pageObj: pObj, contentObj: cObj, annotObjs: aObjs))
            }

            // 1: Catalog
            beginObj(catalogObj)
            if let paddingObj {
                data.append(contentsOf: "<< /Type /Catalog /Pages \(pagesObj) 0 R /MetadataBlob \(paddingObj) 0 R >>".utf8)
            } else {
                data.append(contentsOf: "<< /Type /Catalog /Pages \(pagesObj) 0 R >>".utf8)
            }
            endObj()

            // 2: Pages tree
            beginObj(pagesObj)
            let kidsStr = pageObjNums.map { "\($0) 0 R" }.joined(separator: " ")
            data.append(contentsOf: "<< /Type /Pages /Count \(pageCount) /Kids [\(kidsStr)] /MediaBox [0 0 612 792] >>".utf8)
            endObj()

            // 3: Standard Type1 Helvetica font
            beginObj(fontObj)
            data.append(contentsOf: "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>".utf8)
            endObj()

            // Optional large binary blob to simulate a multi-MB PDF
            if let paddingObj {
                beginObj(paddingObj)
                data.append(contentsOf: "<< /Length \(paddingBytes) >>\nstream\n".utf8)
                let chunk = Data(repeating: 0x41, count: min(paddingBytes, 65_536))
                var remaining = paddingBytes
                while remaining > 0 {
                    let n = min(remaining, chunk.count)
                    if n == chunk.count {
                        data.append(chunk)
                    } else {
                        data.append(chunk.prefix(n))
                    }
                    remaining -= n
                }
                data.append(contentsOf: "\nendstream".utf8)
                endObj()
            }

            // Pages, content streams, and annotations
            for (pageIndex, layout) in layouts.enumerated() {
                // Content stream with searchable text
                let streamText = """
                BT
                /F1 11 Tf
                72 720 Td
                (Page \(pageIndex + 1): benchmark needle alpha beta gamma delta) Tj
                0 -18 Td
                (Second line on page \(pageIndex + 1) with another benchmark needle occurrence.) Tj
                ET
                """
                let streamBytes = Data(streamText.utf8)
                beginObj(layout.contentObj)
                data.append(contentsOf: "<< /Length \(streamBytes.count) >>\nstream\n".utf8)
                data.append(streamBytes)
                data.append(contentsOf: "\nendstream".utf8)
                endObj()

                // Page object
                beginObj(layout.pageObj)
                let annotsField: String
                if layout.annotObjs.isEmpty {
                    annotsField = ""
                } else {
                    let refs = layout.annotObjs.map { "\($0) 0 R" }.joined(separator: " ")
                    annotsField = " /Annots [\(refs)]"
                }
                data.append(
                    contentsOf: "<< /Type /Page /Parent \(pagesObj) 0 R /Resources << /Font << /F1 \(fontObj) 0 R >> >> /Contents \(layout.contentObj) 0 R\(annotsField) >>".utf8
                )
                endObj()

                // Mixed annotations
                for (aIdx, annotObj) in layout.annotObjs.enumerated() {
                    let yBase = 680.0 - Double((aIdx % 25) * 24)
                    let xBase = 72.0 + Double((aIdx / 25) * 140)
                    let kindIndex = aIdx % 5
                    beginObj(annotObj)
                    switch kindIndex {
                    case 0: // Highlight with 3 quads
                        let q = "\(xBase) \(yBase + 12) \(xBase + 120) \(yBase + 12) \(xBase) \(yBase) \(xBase + 120) \(yBase) \(xBase) \(yBase - 2) \(xBase + 110) \(yBase - 2) \(xBase) \(yBase - 14) \(xBase + 110) \(yBase - 14) \(xBase) \(yBase - 16) \(xBase + 90) \(yBase - 16) \(xBase) \(yBase - 28) \(xBase + 90) \(yBase - 28)"
                        data.append(contentsOf: "<< /Type /Annot /Subtype /Highlight /P \(layout.pageObj) 0 R /Rect [\(xBase) \(yBase - 28) \(xBase + 120) \(yBase + 12)] /QuadPoints [\(q)] /C [1 0.82 0] /CA 0.35 /T (Reviewer) /Contents (Highlight note \(pageIndex)-\(aIdx)) /CreationDate (D:20260115103000Z) /M (D:20260115103500Z) >>".utf8)
                    case 1: // Underline with 2 quads
                        let q = "\(xBase) \(yBase + 12) \(xBase + 110) \(yBase + 12) \(xBase) \(yBase) \(xBase + 110) \(yBase) \(xBase) \(yBase - 2) \(xBase + 95) \(yBase - 2) \(xBase) \(yBase - 14) \(xBase + 95) \(yBase - 14)"
                        data.append(contentsOf: "<< /Type /Annot /Subtype /Underline /P \(layout.pageObj) 0 R /Rect [\(xBase) \(yBase - 14) \(xBase + 110) \(yBase + 12)] /QuadPoints [\(q)] /C [0.24 0.72 0.35] /CA 1 /T (Reviewer) /Contents (Underline \(pageIndex)-\(aIdx)) /CreationDate (D:20260115103000Z) /M (D:20260115103500Z) >>".utf8)
                    case 2: // StrikeOut with 2 quads
                        let q = "\(xBase) \(yBase + 12) \(xBase + 100) \(yBase + 12) \(xBase) \(yBase) \(xBase + 100) \(yBase) \(xBase) \(yBase - 2) \(xBase + 80) \(yBase - 2) \(xBase) \(yBase - 14) \(xBase + 80) \(yBase - 14)"
                        data.append(contentsOf: "<< /Type /Annot /Subtype /StrikeOut /P \(layout.pageObj) 0 R /Rect [\(xBase) \(yBase - 14) \(xBase + 100) \(yBase + 12)] /QuadPoints [\(q)] /C [0.9 0.15 0.12] /CA 0.9 /T (Reviewer) /Contents (Strikeout \(pageIndex)-\(aIdx)) /CreationDate (D:20260115103000Z) /M (D:20260115103500Z) >>".utf8)
                    case 3: // Sticky Note
                        data.append(contentsOf: "<< /Type /Annot /Subtype /Text /P \(layout.pageObj) 0 R /Rect [\(xBase) \(yBase) \(xBase + 20) \(yBase + 20)] /C [1 0.82 0] /CA 1 /T (Reviewer) /Contents (Sticky note \(pageIndex)-\(aIdx)) /CreationDate (D:20260115103000Z) /M (D:20260115103500Z) >>".utf8)
                    default: // Caret
                        data.append(contentsOf: "<< /Type /Annot /Subtype /Caret /P \(layout.pageObj) 0 R /Rect [\(xBase) \(yBase) \(xBase + 8.85) \(yBase + 7.21)] /C [0.1 0.45 0.9] /CA 1 /T (Reviewer) /Contents (Insert \(pageIndex)-\(aIdx)) /CreationDate (D:20260115103000Z) /M (D:20260115103500Z) >>".utf8)
                    }
                    endObj()
                }
            }

            // Classic xref table
            let xrefOffset = data.count
            let totalObjs = nextObj
            data.append(contentsOf: "xref\n0 \(totalObjs)\n".utf8)
            data.append(contentsOf: "0000000000 65535 f \n".utf8)
            for objNum in 1..<totalObjs {
                let off = offsets[objNum] ?? 0
                let padded = String(format: "%010d 00000 n \n", off)
                data.append(contentsOf: padded.utf8)
            }
            data.append(contentsOf: "trailer\n<< /Size \(totalObjs) /Root \(catalogObj) 0 R >>\nstartxref\n\(xrefOffset)\n%%EOF\n".utf8)
            return data
        }

        static func makeTempPDFURL(
            name: String,
            pageCount: Int,
            annotationsPerPage: Int,
            paddingBytes: Int = 0
        ) throws -> (dir: URL, fileURL: URL, data: Data) {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("AnnotViewBench-\(name)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let fileURL = dir.appendingPathComponent("\(name).pdf")
            let data = buildPDFData(
                pageCount: pageCount,
                annotationsPerPage: annotationsPerPage,
                paddingBytes: paddingBytes
            )
            try data.write(to: fileURL)
            return (dir, fileURL, data)
        }
    }

    private static func ms(_ duration: Duration) -> Double {
        let c = duration.components
        return Double(c.seconds) * 1_000.0 + Double(c.attoseconds) / 1e15
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let mid = sorted.count / 2
        if sorted.count % 2 == 0 {
            return (sorted[mid - 1] + sorted[mid]) / 2.0
        }
        return sorted[mid]
    }

    // MARK: - 1. Cold Store Parse + Annotation Parse (200 pages, 1,000 annotations)

    @Test
    func benchStoreAndAnnotationParse() throws {
        let data = SyntheticPDFFixture.buildPDFData(pageCount: 200, annotationsPerPage: 5)
        let parser = SwiftPDFAnnotationParser()
        let clock = ContinuousClock()

        var storeSamples: [Double] = []
        var parseSamples: [Double] = []
        var totalAnnotations = 0

        for _ in 0..<5 {
            let t0 = clock.now
            let store = try PDFDocumentStore(data: data)
            let t1 = clock.now
            let annots = parser.parseAnnotations(in: store)
            let t2 = clock.now
            storeSamples.append(Self.ms(t0.duration(to: t1)))
            parseSamples.append(Self.ms(t1.duration(to: t2)))
            totalAnnotations = annots.count
        }

        #expect(totalAnnotations == 1_000)
        print(
            String(
                format: "[BENCH] 1_StoreParse(200p/1000a): median=%.2fms | 1_AnnotParse(200p/1000a): median=%.2fms",
                Self.median(storeSamples),
                Self.median(parseSamples)
            )
        )
    }

    // MARK: - 2. 20x Incremental Write + Cache Update on 20MB / 200-Page PDF

    @Test
    func benchIncrementalWriteAndCacheUpdate() async throws {
        let fixture = try SyntheticPDFFixture.makeTempPDFURL(
            name: "20mb-200p",
            pageCount: 200,
            annotationsPerPage: 5,
            paddingBytes: 20 * 1_024 * 1_024
        )
        defer { try? FileManager.default.removeItem(at: fixture.dir) }

        let cache = PDFDocumentStoreCache()
        let writer = SwiftPDFAnnotationWriter(storeCache: cache)
        let statusWriter = SwiftPDFAnnotationStatusWriter(storeCache: cache)
        let parser = SwiftPDFAnnotationParser(storeCache: cache)

        // Warm cache once (simulates already-open document)
        let initialAnnotations = try await parser.annotations(in: fixture.fileURL)
        #expect(initialAnnotations.count == 1_000)
        let targetSourceIDs = initialAnnotations.prefix(10).compactMap(\.sourceID)
        #expect(targetSourceIDs.count == 10)

        let clock = ContinuousClock()
        let start = clock.now

        // 20 incremental mutations: 6 creates, 5 updates, 4 moves, 3 status updates, 2 deletes
        for i in 0..<6 {
            let pageIdx = (i * 31) % 200
            if i % 2 == 0 {
                let quad = PDFMarkupQuad(
                    topLeft: CGPoint(x: 80, y: 700),
                    topRight: CGPoint(x: 220, y: 700),
                    bottomLeft: CGPoint(x: 80, y: 688),
                    bottomRight: CGPoint(x: 220, y: 688)
                )
                let sel = PDFMarkupSelection(
                    pages: [PDFMarkupPageSelection(pageIndex: pageIdx, quads: [quad])],
                    selectedText: "benchmark"
                )
                try await writer.createMarkup(
                    in: fixture.fileURL,
                    kind: .highlight,
                    selection: sel,
                    contents: "Created \(i)",
                    author: "Bench",
                    color: .yellow,
                    createdAt: Date()
                )
            } else {
                try await writer.createNote(
                    in: fixture.fileURL,
                    location: PDFPagePoint(pageIndex: pageIdx, point: CGPoint(x: 120, y: 640)),
                    contents: "Note \(i)",
                    author: "Bench",
                    color: .yellow,
                    createdAt: Date()
                )
            }
        }
        for i in 0..<5 {
            try await writer.update(
                in: fixture.fileURL,
                sourceID: targetSourceIDs[i],
                contents: "Updated text \(i)",
                author: "Bench",
                color: nil,
                modifiedAt: Date()
            )
        }
        for i in 0..<4 {
            try await writer.move(
                in: fixture.fileURL,
                sourceID: targetSourceIDs[i],
                rect: CGRect(x: 100 + Double(i * 5), y: 500, width: 20, height: 20),
                modifiedAt: Date()
            )
        }
        for i in 0..<3 {
            try await statusWriter.updateStatuses(
                in: fixture.fileURL,
                updates: [AnnotationStatusUpdate(sourceID: targetSourceIDs[i], status: .accepted)]
            )
        }
        for i in 8..<10 {
            try await writer.delete(in: fixture.fileURL, sourceID: targetSourceIDs[i])
        }

        let elapsed = Self.ms(start.duration(to: clock.now))
        let afterAnnotations = try await parser.annotations(in: fixture.fileURL)
        #expect(afterAnnotations.count == 1_004) // +6 created, -2 deleted

        print(
            String(
                format: "[BENCH] 2_IncrementalWrite20x(20MB/200p/1000a): total=%.2fms (avg=%.2fms/op)",
                elapsed,
                elapsed / 20.0
            )
        )
    }

    // MARK: - 3. Overlay Rendering & Hit-Testing (100 annotations/page x 100 frames)

    @Test
    func benchOverlayRenderAndHitTest() throws {
        var annotations: [Annotation] = []
        annotations.reserveCapacity(100)

        for i in 0..<100 {
            let y = CGFloat(720 - (i % 40) * 16)
            let x = CGFloat(40 + (i / 40) * 180)
            switch i % 5 {
            case 0:
                let quads: [CGPoint] = (0..<3).flatMap { q -> [CGPoint] in
                    let qy = y - CGFloat(q * 12)
                    return [
                        CGPoint(x: x, y: qy + 10),
                        CGPoint(x: x + 150, y: qy + 10),
                        CGPoint(x: x, y: qy),
                        CGPoint(x: x + 150, y: qy),
                    ]
                }
                annotations.append(
                    Annotation(
                        kind: .highlight,
                        pageIndex: 0,
                        bounds: CGRect(x: x, y: y - 24, width: 150, height: 34),
                        quadPoints: quads,
                        color: .yellow
                    )
                )
            case 1:
                let quads: [CGPoint] = [
                    CGPoint(x: x, y: y + 10),
                    CGPoint(x: x + 140, y: y + 10),
                    CGPoint(x: x, y: y),
                    CGPoint(x: x + 140, y: y),
                ]
                annotations.append(
                    Annotation(
                        kind: .underline,
                        pageIndex: 0,
                        bounds: CGRect(x: x, y: y, width: 140, height: 10),
                        quadPoints: quads,
                        color: .green
                    )
                )
            case 2:
                let quads: [CGPoint] = [
                    CGPoint(x: x, y: y + 10),
                    CGPoint(x: x + 130, y: y + 10),
                    CGPoint(x: x, y: y),
                    CGPoint(x: x + 130, y: y),
                ]
                annotations.append(
                    Annotation(
                        kind: .strikeout,
                        pageIndex: 0,
                        bounds: CGRect(x: x, y: y, width: 130, height: 10),
                        quadPoints: quads,
                        color: .red
                    )
                )
            case 3:
                annotations.append(
                    Annotation(
                        kind: .note,
                        pageIndex: 0,
                        bounds: CGRect(x: x, y: y, width: 20, height: 20),
                        color: .yellow
                    )
                )
            default:
                let stroke = (0..<12).map { s in
                    CGPoint(x: x + CGFloat(s * 8), y: y + CGFloat((s % 3) * 4))
                }
                annotations.append(
                    Annotation(
                        kind: .ink,
                        pageIndex: 0,
                        bounds: CGRect(x: x, y: y, width: 96, height: 12),
                        inkStrokes: [stroke],
                        strokeWidth: 2,
                        color: .red
                    )
                )
            }
        }

        let context = try #require(
            CGContext(
                data: nil,
                width: 1224,
                height: 1584,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        context.scaleBy(x: 2, y: 2)

        let clock = ContinuousClock()
        let renderStart = clock.now
        for _ in 0..<100 {
            AnnotationOverlayRenderer.draw(annotations, context: context)
        }
        let renderElapsed = Self.ms(renderStart.duration(to: clock.now))

        var probePoints: [CGPoint] = []
        probePoints.reserveCapacity(1_000)
        for i in 0..<1_000 {
            probePoints.append(CGPoint(x: CGFloat((i * 37) % 600), y: CGFloat((i * 53) % 780)))
        }

        let hitStart = clock.now
        var hits = 0
        for pt in probePoints {
            if annotations.last(where: { AnnotationOverlayRenderer.contains(pt, in: $0) }) != nil {
                hits += 1
            }
        }
        let hitElapsed = Self.ms(hitStart.duration(to: clock.now))
        #expect(hits > 0)

        let spatialIndex = AnnotationSpatialIndex(annotations: annotations)
        let spatialStart = clock.now
        var spatialHits = 0
        for pt in probePoints {
            if spatialIndex.hitTest(pt, in: annotations) != nil {
                spatialHits += 1
            }
        }
        let spatialElapsed = Self.ms(spatialStart.duration(to: clock.now))
        #expect(spatialHits == hits)
        for pt in probePoints {
            let expectedID = annotations.last(where: { AnnotationOverlayRenderer.contains(pt, in: $0) })?.id
            let indexedID = spatialIndex.hitTest(pt, in: annotations)?.id
            #expect(indexedID == expectedID)
        }

        print(
            String(
                format: "[BENCH] 3_OverlayDraw(100a x 100f): total=%.2fms (%.3fms/frame) | 3_HitTest(linear)=%.2fms | 3_HitTest(spatial)=%.2fms",
                renderElapsed,
                renderElapsed / 100.0,
                hitElapsed,
                spatialElapsed
            )
        )
    }

    // MARK: - 4. Thumbnail Batch Render (24 pages concurrently)

    @Test
    @MainActor
    func benchThumbnailBatchRender() async throws {
        let fixture = try SyntheticPDFFixture.makeTempPDFURL(
            name: "thumb-200p",
            pageCount: 200,
            annotationsPerPage: 5
        )
        defer { try? FileManager.default.removeItem(at: fixture.dir) }

        let pdfDoc = try #require(PDFDocument(url: fixture.fileURL))
        let parser = SwiftPDFAnnotationParser()
        let allAnnots = try await parser.annotations(in: fixture.fileURL)
        let byPage = Dictionary(grouping: allAnnots, by: \.pageIndex)
        let thumbCache = PageThumbnailCache()

        let clock = ContinuousClock()
        let start = clock.now
        let tasks: [Task<Bool, Never>] = (0..<24).map { pageIndex in
            let pageAnnots = byPage[pageIndex] ?? []
            return Task { @MainActor in
                let img = await thumbCache.renderPageAsync(
                    pageIndex: pageIndex,
                    scale: 0.5,
                    document: pdfDoc,
                    documentURL: fixture.fileURL,
                    annotations: pageAnnots
                )
                return img != nil
            }
        }
        var renderedCount = 0
        for task in tasks {
            if await task.value { renderedCount += 1 }
        }
        let elapsed = Self.ms(start.duration(to: clock.now))
        #expect(renderedCount == 24)
        print(String(format: "[BENCH] 4_ThumbnailBatch(24p): total=%.2fms (%.2fms/page)", elapsed, elapsed / 24.0))
    }

    // MARK: - 5. Async Search (200 pages / 400 matches)

    @Test
    @MainActor
    func benchAsyncSearch() async throws {
        let data = SyntheticPDFFixture.buildPDFData(pageCount: 200, annotationsPerPage: 0)
        let pdfDoc = try #require(PDFDocument(data: data))
        let controller = PDFSearchController()
        controller.query = "benchmark needle"

        let clock = ContinuousClock()
        let start = clock.now
        var firstMatchMs: Double?
        controller.performAsync(in: pdfDoc) { _ in
            if firstMatchMs == nil {
                firstMatchMs = Self.ms(start.duration(to: clock.now))
            }
        }

        let deadline = clock.now.advanced(by: .seconds(10))
        while controller.isSearching && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let totalMs = Self.ms(start.duration(to: clock.now))

        #expect(!controller.isSearching)
        #expect(controller.results.count == 400)
        print(
            String(
                format: "[BENCH] 5_AsyncSearch(200p/400m): total=%.2fms | firstMatch=%.2fms | revisions=%d",
                totalMs,
                firstMatchMs ?? -1,
                controller.resultsRevision
            )
        )
    }

    // MARK: - 6. Document Open via PDFKitDocumentBuilder (200 pages / 500 annotations)

    @Test
    @MainActor
    func benchDocumentOpen() async throws {
        let fixture = try SyntheticPDFFixture.makeTempPDFURL(
            name: "open-200p",
            pageCount: 200,
            annotationsPerPage: 3
        )
        defer { try? FileManager.default.removeItem(at: fixture.dir) }

        let builder = PDFKitDocumentBuilder()
        let clock = ContinuousClock()
        var samples: [Double] = []
        for _ in 0..<3 {
            let t0 = clock.now
            let loaded = await builder.load(from: fixture.fileURL)
            let t1 = clock.now
            #expect(loaded?.document.pageCount == 200)
            samples.append(Self.ms(t0.duration(to: t1)))
        }
        print(String(format: "[BENCH] 6_DocumentOpen(200p/600a): median=%.2fms", Self.median(samples)))
    }

    // MARK: - 7. Memory-Mapped Large PDF Store Footprint (50MB / 200 pages / 1000 annotations)

    private static func currentPhysFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kerr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        return kerr == KERN_SUCCESS ? info.phys_footprint : 0
    }

    @Test
    func benchMappedStoreFootprint50MB() throws {
        let fixture = try SyntheticPDFFixture.makeTempPDFURL(
            name: "50mb-mmap",
            pageCount: 200,
            annotationsPerPage: 5,
            paddingBytes: 50 * 1_024 * 1_024
        )
        defer { try? FileManager.default.removeItem(at: fixture.dir) }

        let before = Self.currentPhysFootprintBytes()
        let clock = ContinuousClock()
        let t0 = clock.now
        let store = try PDFDocumentStore(url: fixture.fileURL)
        let parser = SwiftPDFAnnotationParser()
        let annots = parser.parseAnnotations(in: store)
        let elapsed = Self.ms(t0.duration(to: clock.now))
        let after = Self.currentPhysFootprintBytes()

        #expect(annots.count == 1_000)
        let deltaMB = Double(after > before ? after - before : 0) / (1_024.0 * 1_024.0)
        // A 50 MB PDF opened via mmap must NOT copy the 50 MB blob into dirty heap RAM.
        #expect(deltaMB < 20.0)
        print(
            String(
                format: "[BENCH] 7_MappedStore50MB(200p/1000a): time=%.2fms | phys_footprint_delta=%.2fMB",
                elapsed,
                deltaMB
            )
        )
    }
}
