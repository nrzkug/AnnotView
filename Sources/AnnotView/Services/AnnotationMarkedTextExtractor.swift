import CoreGraphics
import Foundation
import PDFKit

/// Extracts the underlying PDF text covered by an annotation's quad points
/// off the main thread so opening documents with many annotations does not block the UI.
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
        private var cached: (url: URL, signature: DocumentFileWatcher.Signature, document: PDFDocument)?

        func extract(requests: [Request], documentURL: URL) -> [Result] {
            guard !Task.isCancelled else { return [] }
            let currentSignature = DocumentFileWatcher.Signature.current(for: documentURL)
            let pdfDocument: PDFDocument
            if let cached,
               let currentSignature,
               cached.url == documentURL,
               cached.signature == currentSignature {
                pdfDocument = cached.document
            } else {
                guard let opened = PDFDocument(url: documentURL) else {
                    cached = nil
                    return []
                }
                if let currentSignature {
                    cached = (url: documentURL, signature: currentSignature, document: opened)
                } else {
                    cached = nil
                }
                pdfDocument = opened
            }

            let grouped = Dictionary(grouping: requests, by: \.pageIndex)
            var results: [Result] = []
            results.reserveCapacity(requests.count)

            for pageIndex in grouped.keys.sorted() {
                if Task.isCancelled { return [] }
                guard let page = pdfDocument.page(at: pageIndex),
                      let pageRequests = grouped[pageIndex] else { continue }
                for request in pageRequests {
                    if Task.isCancelled { return [] }
                    let text = extractText(quadPoints: request.quadPoints, on: page)
                    results.append(Result(id: request.id, sourceID: request.sourceID, text: text))
                }
            }
            return results
        }
    }

    static func extractAsync(
        requests: [Request],
        documentURL: URL
    ) async -> [Result] {
        guard !requests.isEmpty else { return [] }
        return await Task.detached(priority: .utility) {
            await DocumentCache.shared.extract(requests: requests, documentURL: documentURL)
        }.value
    }

    static func extractText(
        quadPoints: [CGPoint],
        pageIndex: Int,
        in document: PDFDocument?
    ) -> String? {
        guard quadPoints.count >= 4,
              let page = document?.page(at: pageIndex) else {
            return nil
        }
        return extractText(quadPoints: quadPoints, on: page)
    }

    private static func extractText(
        quadPoints: [CGPoint],
        on page: PDFPage
    ) -> String? {
        guard quadPoints.count >= 4 else { return nil }
        var parts: [String] = []
        parts.reserveCapacity(quadPoints.count / 4)
        for index in stride(from: 0, through: quadPoints.count - 4, by: 4) {
            let p0 = quadPoints[index]
            let p1 = quadPoints[index + 1]
            let p2 = quadPoints[index + 2]
            let p3 = quadPoints[index + 3]
            let minX = min(min(p0.x, p1.x), min(p2.x, p3.x))
            let maxX = max(max(p0.x, p1.x), max(p2.x, p3.x))
            let minY = min(min(p0.y, p1.y), min(p2.y, p3.y))
            let maxY = max(max(p0.y, p1.y), max(p2.y, p3.y))
            let rect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            guard let text = page.selection(for: rect)?.string else { continue }
            parts.append(text)
        }
        guard !parts.isEmpty else { return nil }
        let joined = parts.joined(separator: " ")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return joined.isEmpty ? nil : joined
    }
}
