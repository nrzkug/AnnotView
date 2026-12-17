import CoreGraphics
import Foundation
import PDFKit

/// Extracts the underlying PDF text covered by an annotation's quad points off the main thread.
enum AnnotationMarkedTextExtractor {
    struct Request: Sendable {
        let id: UUID
        let sourceID: String?
        let pageIndex: Int
        let quadPoints: [CGPoint]
    }

    struct Result: Sendable {
        let id: UUID
        let sourceID: String?
        let text: String?
    }

    private actor DocumentCache {
        static let shared = DocumentCache()
        private var cached: (path: String, signature: PDFFileSignature, document: PDFDocument)?
        private var evictionTask: Task<Void, Never>?

        private func cancelEviction() { evictionTask?.cancel(); evictionTask = nil }

        func invalidate(for url: URL) {
            if cached?.path == url.resolvingSymlinksInPath().path { cached = nil; cancelEviction() }
        }

        func extract(requests: [Request], documentURL: URL) -> [Result] {
            cancelEviction()
            guard !Task.isCancelled else { return [] }
            let path = documentURL.resolvingSymlinksInPath().path
            let sig = PDFFileSignature.current(atPath: path)
            let pdfDocument: PDFDocument
            if let cached, let sig, cached.path == path, cached.signature == sig {
                pdfDocument = cached.document
            } else {
                guard let opened = PDFDocument(url: documentURL) else { cached = nil; return [] }
                cached = sig.map { (path, $0, opened) }
                pdfDocument = opened
            }
            defer {
                evictionTask = Task {
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled else { return }
                    cached = nil; evictionTask = nil
                }
            }

            let grouped = Dictionary(grouping: requests, by: \.pageIndex)
            let sortedPages = grouped.keys.sorted()

            if sortedPages.count >= 8 {
                let workerCount = min(4, max(2, ProcessInfo.processInfo.activeProcessorCount), sortedPages.count / 4)
                let chunkSize = (sortedPages.count + workerCount - 1) / workerCount
                let chunks: [[Int]] = stride(from: 0, to: sortedPages.count, by: chunkSize).map {
                    Array(sortedPages[$0..<min($0 + chunkSize, sortedPages.count)])
                }
                final class ResultBox: @unchecked Sendable {
                    var batches: [[Result]]
                    init(_ n: Int) { batches = Array(repeating: [], count: n) }
                }
                final class DocBox: @unchecked Sendable { let doc: PDFDocument; init(_ d: PDFDocument) { doc = d } }
                let primaryBox = DocBox(pdfDocument)
                let box = ResultBox(chunks.count)
                DispatchQueue.concurrentPerform(iterations: chunks.count) { idx in
                    let pageIndices = chunks[idx]
                    guard let doc = idx == 0 ? primaryBox.doc : PDFDocument(url: documentURL) else { return }
                    var local: [Result] = []
                    local.reserveCapacity(pageIndices.count * 2)
                    for pageIndex in pageIndices {
                        guard let page = doc.page(at: pageIndex) else { continue }
                        for req in grouped[pageIndex] ?? [] {
                            local.append(Result(id: req.id, sourceID: req.sourceID, text: extractText(quadPoints: req.quadPoints, on: page)))
                        }
                    }
                    box.batches[idx] = local
                }
                if Task.isCancelled { return [] }
                var combined: [Result] = []
                combined.reserveCapacity(requests.count)
                for batch in box.batches { combined.append(contentsOf: batch) }
                return combined
            }

            var results: [Result] = []
            results.reserveCapacity(requests.count)
            for pageIndex in sortedPages {
                if Task.isCancelled { return [] }
                guard let page = pdfDocument.page(at: pageIndex) else { continue }
                for req in grouped[pageIndex] ?? [] {
                    if Task.isCancelled { return [] }
                    results.append(Result(id: req.id, sourceID: req.sourceID, text: extractText(quadPoints: req.quadPoints, on: page)))
                }
            }
            return results
        }
    }

    static func invalidateCache(for documentURL: URL) {
        Task { await DocumentCache.shared.invalidate(for: documentURL) }
    }

    static func extractAsync(requests: [Request], documentURL: URL) async -> [Result] {
        guard !requests.isEmpty else { return [] }
        return await DocumentCache.shared.extract(requests: requests, documentURL: documentURL)
    }

    static func extractText(quadPoints: [CGPoint], pageIndex: Int, in document: PDFDocument?) -> String? {
        guard quadPoints.count >= 4, let page = document?.page(at: pageIndex) else { return nil }
        return extractText(quadPoints: quadPoints, on: page)
    }

    private static func extractText(quadPoints: [CGPoint], on page: PDFPage) -> String? {
        guard quadPoints.count >= 4 else { return nil }
        var collapsed = ""
        collapsed.reserveCapacity(64)
        var pendingSpace = false
        for i in stride(from: 0, through: quadPoints.count - 4, by: 4) {
            let p0 = quadPoints[i], p1 = quadPoints[i + 1], p2 = quadPoints[i + 2], p3 = quadPoints[i + 3]
            let minX = min(min(p0.x, p1.x), min(p2.x, p3.x))
            let maxX = max(max(p0.x, p1.x), max(p2.x, p3.x))
            let minY = min(min(p0.y, p1.y), min(p2.y, p3.y))
            let maxY = max(max(p0.y, p1.y), max(p2.y, p3.y))
            let rect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            guard let text = page.selection(for: rect)?.string, !text.isEmpty else { continue }
            if !collapsed.isEmpty { pendingSpace = true }
            for scalar in text.unicodeScalars {
                if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                    if !collapsed.isEmpty { pendingSpace = true }
                } else {
                    if pendingSpace { collapsed.append(" "); pendingSpace = false }
                    collapsed.unicodeScalars.append(scalar)
                }
            }
        }
        return collapsed.isEmpty ? nil : collapsed
    }
}
