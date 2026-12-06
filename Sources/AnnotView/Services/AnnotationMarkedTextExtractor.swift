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
            var results: [Result] = []
            results.reserveCapacity(requests.count)
            for pageIndex in grouped.keys.sorted() {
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
        var parts: [String] = []
        parts.reserveCapacity(quadPoints.count / 4)
        for i in stride(from: 0, through: quadPoints.count - 4, by: 4) {
            let xs = (0..<4).map { quadPoints[i + $0].x }, ys = (0..<4).map { quadPoints[i + $0].y }
            let rect = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
            if let text = page.selection(for: rect)?.string { parts.append(text) }
        }
        let joined = parts.joined(separator: " ")
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        return joined.isEmpty ? nil : joined
    }
}
