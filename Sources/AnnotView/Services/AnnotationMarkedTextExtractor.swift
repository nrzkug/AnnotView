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

    static func extractAsync(
        requests: [Request],
        documentURL: URL
    ) async -> [Result] {
        guard !requests.isEmpty else { return [] }
        return await Task.detached(priority: .utility) {
            guard !Task.isCancelled,
                  let pdfDocument = PDFDocument(url: documentURL) else {
                return []
            }
            var results: [Result] = []
            results.reserveCapacity(requests.count)
            for request in requests {
                if Task.isCancelled { return [] }
                let text = extractText(
                    quadPoints: request.quadPoints,
                    pageIndex: request.pageIndex,
                    in: pdfDocument
                )
                results.append(Result(id: request.id, sourceID: request.sourceID, text: text))
            }
            return results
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
        var parts: [String] = []
        for index in stride(from: 0, through: quadPoints.count - 4, by: 4) {
            let quad = quadPoints[index...index + 3]
            let xs = quad.map(\.x)
            let ys = quad.map(\.y)
            let rect = CGRect(
                x: xs.min() ?? 0,
                y: ys.min() ?? 0,
                width: (xs.max() ?? 0) - (xs.min() ?? 0),
                height: (ys.max() ?? 0) - (ys.min() ?? 0)
            )
            guard let text = page.selection(for: rect)?.string else { continue }
            parts.append(text)
        }
        let joined = parts.joined(separator: " ")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return joined.isEmpty ? nil : joined
    }
}
