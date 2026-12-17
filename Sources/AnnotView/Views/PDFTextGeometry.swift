import PDFKit

/// Measures visible text in page coordinates. PDFKit's selection bounds include
/// font padding, which can vary even between equal-sized runs on the same line.
enum PDFTextGeometry {
    static func strikeoutBounds(in line: CGRect, on page: PDFPage) -> CGRect {
        let centers = glyphs(in: line, on: page).map(\.midY).sorted()
        guard !centers.isEmpty else { return line }
        let center = (centers[(centers.count - 1) / 2] + centers[centers.count / 2]) / 2

        // Trim only the excess padding. Keep the largest quad inside the original
        // selection that puts the Acrobat stroke through the median glyph center.
        let fraction = PDFMarkupQuad.strikeoutFraction
        let height = min((center - line.minY) / fraction, (line.maxY - center) / (1 - fraction))
        return CGRect(x: line.minX, y: center - height * fraction, width: line.width, height: height)
    }

    static func insertionPoint(for point: CGPoint, on page: PDFPage) -> CGPoint? {
        guard let line = page.selectionForLine(at: point)?.bounds(for: page),
              line.width > 0, line.height > 0, line.insetBy(dx: -4, dy: -4).contains(point) else {
            let index = page.characterIndex(at: point)
            guard index != NSNotFound else { return nil }
            let glyph = page.characterBounds(at: index)
            guard !glyph.isEmpty, glyph.insetBy(dx: -4, dy: -4).contains(point) else { return nil }
            return CGPoint(x: point.x, y: glyph.minY)
        }

        // PDFKit may group separate columns into one line. Prefer the nearby
        // run, widening the search only for a click in a large word gap.
        let radius = 4 * line.height
        let local = line.intersection(CGRect(x: point.x - radius, y: line.minY, width: 2 * radius, height: line.height))
        var samples = glyphs(in: local, on: page)
        if samples.isEmpty && local != line { samples = glyphs(in: line, on: page) }
        let bottoms = samples.map(\.minY).sorted()
        // The upper quartile keeps descenders from pulling the marker down.
        let baseline = bottoms.isEmpty ? line.minY : bottoms[bottoms.count * 3 / 4]
        return CGPoint(x: point.x, y: baseline)
    }

    private static func glyphs(in bounds: CGRect, on page: PDFPage) -> [CGRect] {
        guard !bounds.isEmpty, bounds.width.isFinite, bounds.height.isFinite else { return [] }
        // Probe spatially: PDFKit's text ranges can include synthetic line breaks
        // that don't have corresponding characterBounds indices.
        let count = Int(min(40, max(1, ceil(4 * bounds.width / bounds.height))))
        var seen = Set<Int>()
        var samples: [CGRect] = []
        for i in 0..<count {
            let x = bounds.minX + (CGFloat(i) + 0.5) * bounds.width / CGFloat(count)
            let index = page.characterIndex(at: CGPoint(x: x, y: bounds.midY))
            guard index != NSNotFound, seen.insert(index).inserted else { continue }
            let glyph = page.characterBounds(at: index)
            // Ignore synthetic spaces, small punctuation and neighboring rows.
            guard glyph.width > 0, glyph.width <= 2 * bounds.height,
                  glyph.height >= 0.2 * bounds.height, glyph.height <= 1.25 * bounds.height,
                  abs(glyph.midY - bounds.midY) <= 0.35 * bounds.height,
                  glyph.midX >= bounds.minX, glyph.midX <= bounds.maxX else { continue }
            samples.append(glyph)
        }
        return samples
    }
}
