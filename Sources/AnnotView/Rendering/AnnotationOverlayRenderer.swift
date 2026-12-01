import AppKit

enum PageOverlayGeometry {
    static func affineTransform(
        pageBounds: CGRect,
        localOrigin: CGPoint,
        localXBasis: CGPoint,
        localYBasis: CGPoint
    ) -> CGAffineTransform {
        let a = localXBasis.x - localOrigin.x
        let b = localXBasis.y - localOrigin.y
        let c = localYBasis.x - localOrigin.x
        let d = localYBasis.y - localOrigin.y
        return CGAffineTransform(
            a: a,
            b: b,
            c: c,
            d: d,
            tx: localOrigin.x - pageBounds.minX * a - pageBounds.minY * c,
            ty: localOrigin.y - pageBounds.minX * b - pageBounds.minY * d
        )
    }
}

enum AnnotationOverlayRenderer {
    private static let noteIconSize: CGFloat = 12

    static func draw(
        _ annotations: [Annotation],
        context: CGContext,
        dirtyRect: CGRect? = nil
    ) {
        guard !annotations.isEmpty else { return }
        for annotation in annotations {
            if let dirtyRect, !visualBounds(for: annotation).intersects(dirtyRect) {
                continue
            }
            context.saveGState()
            let color = CGColor(
                red: annotation.color.red,
                green: annotation.color.green,
                blue: annotation.color.blue,
                alpha: annotation.color.alpha
            )

            switch annotation.kind {
            case .highlight:
                // Acrobat and MuPDF composite highlight ink with multiply so
                // glyphs stay legible and the colour matches the appearance stream.
                context.setBlendMode(.multiply)
                context.setFillColor(color)
                if addHighlightQuads(for: annotation, to: context) {
                    context.fillPath(using: .evenOdd)
                }
            case .underline, .strikeout:
                context.setStrokeColor(color)
                context.setLineWidth(1)
                context.setLineCap(.butt)
                if addTextMarkupLines(for: annotation, to: context) {
                    context.strokePath()
                }
            case .note:
                drawNote(annotation, color: color, context: context)
            case .ink:
                drawInk(annotation, color: color, context: context)
            case .caret:
                drawCaret(annotation, color: color, context: context)
            }
            context.restoreGState()
        }
    }

    static func visualBounds(for annotation: Annotation) -> CGRect {
        switch annotation.kind {
        case .note:
            return noteIconRect(for: annotation).insetBy(dx: -3, dy: -3)
        case .caret:
            return caretMarkerRect(for: annotation).union(annotation.bounds).insetBy(dx: -3, dy: -3)
        case .ink:
            return inkBounds(for: annotation).insetBy(dx: -2, dy: -2)
        case .highlight, .underline, .strikeout:
            return anchorBounds(for: annotation).insetBy(dx: -2, dy: -2)
        }
    }

    private static func addHighlightQuads(
        for annotation: Annotation,
        to context: CGContext
    ) -> Bool {
        let points = annotation.quadPoints
        if points.count >= 4 {
            var added = false
            for idx in stride(from: 0, through: points.count - 4, by: 4) {
                context.move(to: points[idx])
                context.addLine(to: points[idx + 1])
                context.addLine(to: points[idx + 3])
                context.addLine(to: points[idx + 2])
                context.closePath()
                added = true
            }
            return added
        }
        let rect = annotation.bounds
        guard rect.width > 0.5, rect.height > 0.5,
              rect.width < 10_000, rect.height < 10_000,
              rect.minX.isFinite, rect.minY.isFinite else {
            return false
        }
        context.addRect(rect)
        return true
    }

    private static func addTextMarkupLines(
        for annotation: Annotation,
        to context: CGContext
    ) -> Bool {
        let points = annotation.quadPoints
        guard points.count >= 4 else { return false }
        var added = false
        if annotation.kind == .underline {
            for idx in stride(from: 0, through: points.count - 4, by: 4) {
                context.move(to: points[idx + 2])
                context.addLine(to: points[idx + 3])
                added = true
            }
        } else if annotation.kind == .strikeout {
            let fraction: CGFloat = 3.0 / 7.0
            for idx in stride(from: 0, through: points.count - 4, by: 4) {
                let start = interpolate(from: points[idx + 2], to: points[idx], fraction: fraction)
                let end = interpolate(from: points[idx + 3], to: points[idx + 1], fraction: fraction)
                context.move(to: start)
                context.addLine(to: end)
                added = true
            }
        }
        return added
    }

    static func drawHover(for annotation: Annotation, context: CGContext) {
        context.saveGState()
        let accent = NSColor.controlAccentColor
        context.setStrokeColor(accent.withAlphaComponent(0.8).cgColor)
        context.setFillColor(accent.withAlphaComponent(0.08).cgColor)
        context.setLineWidth(0.8)
        context.setLineJoin(.round)

        if annotation.kind == .note {
            let outline = noteIconRect(for: annotation).insetBy(dx: -1.5, dy: -1.5)
            context.addPath(
                CGPath(roundedRect: outline, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)
            )
            context.strokePath()
        } else if annotation.kind == .caret {
            let outline = caretMarkerRect(for: annotation).insetBy(dx: -2, dy: -2)
            context.addPath(
                CGPath(roundedRect: outline, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)
            )
            context.strokePath()
        } else if annotation.kind == .ink {
            let outline = inkBounds(for: annotation).insetBy(dx: -2, dy: -2)
            if !outline.isEmpty {
                context.addPath(
                    CGPath(roundedRect: outline, cornerWidth: 3, cornerHeight: 3, transform: nil)
                )
                context.drawPath(using: .fillStroke)
            }
        } else {
            if addHighlightQuads(for: annotation, to: context) {
                context.drawPath(using: .fillStroke)
            }
        }
        context.restoreGState()
    }

    /// Persistent emphasis for the annotation selected from the sidebar or by
    /// clicking it in the document. Stronger than hover so it reads as a
    /// selection rather than a transient highlight.
    static func drawSelection(for annotation: Annotation, context: CGContext) {
        context.saveGState()
        let accent = NSColor.controlAccentColor
        context.setStrokeColor(accent.withAlphaComponent(1).cgColor)
        context.setFillColor(accent.withAlphaComponent(0.16).cgColor)
        context.setLineWidth(1.2)
        context.setLineJoin(.round)

        if annotation.kind == .note {
            let outline = noteIconRect(for: annotation).insetBy(dx: -2, dy: -2)
            context.addPath(
                CGPath(roundedRect: outline, cornerWidth: 3, cornerHeight: 3, transform: nil)
            )
            context.drawPath(using: .fillStroke)
        } else if annotation.kind == .caret {
            let outline = caretMarkerRect(for: annotation).insetBy(dx: -2.5, dy: -2.5)
            context.addPath(
                CGPath(roundedRect: outline, cornerWidth: 3, cornerHeight: 3, transform: nil)
            )
            context.drawPath(using: .fillStroke)
        } else if annotation.kind == .ink {
            let outline = inkBounds(for: annotation).insetBy(dx: -2.5, dy: -2.5)
            if !outline.isEmpty {
                context.addPath(
                    CGPath(roundedRect: outline, cornerWidth: 3, cornerHeight: 3, transform: nil)
                )
                context.drawPath(using: .fillStroke)
            }
        } else {
            if addHighlightQuads(for: annotation, to: context) {
                context.drawPath(using: .fillStroke)
            }
        }
        context.restoreGState()
    }

    /// Acrobat QuadPoints are grouped as four points per marked text segment.
    static func quadrilaterals(from annotation: Annotation) -> [[CGPoint]] {
        let points = annotation.quadPoints
        guard points.count >= 4 else {
            // Text markup lines must never guess their position from Rect.
            guard annotation.kind == .highlight else { return [] }
            let rect = annotation.bounds
            guard rect.width > 0.5, rect.height > 0.5,
                  rect.width < 10_000, rect.height < 10_000,
                  rect.minX.isFinite, rect.minY.isFinite else {
                return []
            }
            return [[
                CGPoint(x: rect.minX, y: rect.maxY),
                CGPoint(x: rect.maxX, y: rect.maxY),
                CGPoint(x: rect.minX, y: rect.minY),
                CGPoint(x: rect.maxX, y: rect.minY)
            ]]
        }
        return stride(from: 0, through: points.count - 4, by: 4).map {
            Array(points[$0..<($0 + 4)])
        }
    }

    /// Acrobat uses Z-order: top-left, top-right, bottom-left, bottom-right.
    /// A Core Graphics polygon must instead walk around the perimeter.
    static func path(for quad: [CGPoint]) -> CGPath {
        let ordered = [quad[0], quad[1], quad[3], quad[2]]
        let path = CGMutablePath()
        path.move(to: ordered[0])
        for point in ordered.dropFirst() {
            path.addLine(to: point)
        }
        path.closeSubpath()
        return path
    }

    static func textMarkupLine(
        for quad: [CGPoint],
        kind: Annotation.Kind
    ) -> (start: CGPoint, end: CGPoint)? {
        guard quad.count == 4 else { return nil }
        if kind == .underline {
            return (quad[2], quad[3])
        }
        guard kind == .strikeout else { return nil }

        // Acrobat places its strike at 3/7 of the quad height above the
        // lower edge (its generated appearance streams use this consistently).
        return (
            interpolate(from: quad[2], to: quad[0], fraction: 3.0 / 7.0),
            interpolate(from: quad[3], to: quad[1], fraction: 3.0 / 7.0)
        )
    }

    static func noteIconRect(for annotation: Annotation) -> CGRect {
        let center = CGPoint(x: annotation.bounds.midX, y: annotation.bounds.midY)
        return CGRect(
            x: center.x - noteIconSize / 2,
            y: center.y - noteIconSize / 2,
            width: noteIconSize,
            height: noteIconSize
        )
    }

    static func anchorBounds(for annotation: Annotation) -> CGRect {
        if annotation.kind == .note { return noteIconRect(for: annotation) }
        if annotation.kind == .ink { return inkBounds(for: annotation) }
        let points = annotation.quadPoints
        if points.count >= 4 {
            let quadCount = (points.count / 4) * 4
            var minX = CGFloat.greatestFiniteMagnitude
            var minY = CGFloat.greatestFiniteMagnitude
            var maxX = -CGFloat.greatestFiniteMagnitude
            var maxY = -CGFloat.greatestFiniteMagnitude
            for idx in 0..<quadCount {
                let p = points[idx]
                if p.x < minX { minX = p.x }
                if p.y < minY { minY = p.y }
                if p.x > maxX { maxX = p.x }
                if p.y > maxY { maxY = p.y }
            }
            if minX.isFinite, minY.isFinite, maxX.isFinite, maxY.isFinite {
                return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            }
        }
        return annotation.bounds
    }

    static func contains(_ point: CGPoint, in annotation: Annotation) -> Bool {
        if annotation.kind == .note {
            return noteIconRect(for: annotation).insetBy(dx: -3, dy: -3).contains(point)
        }
        if annotation.kind == .caret {
            return caretMarkerRect(for: annotation)
                .union(annotation.bounds)
                .insetBy(dx: -4, dy: -4)
                .contains(point)
        }
        if annotation.kind == .ink {
            let hitRadius = max(4, annotation.strokeWidth * 0.5 + 3)
            if !annotation.inkStrokes.isEmpty {
                for stroke in annotation.inkStrokes {
                    if isPoint(point, nearPolyline: stroke, tolerance: hitRadius) {
                        return true
                    }
                }
                return false
            }
            let rect = annotation.bounds
            guard rect.width > 0.5, rect.height > 0.5 else { return false }
            return rect.insetBy(dx: -2, dy: -2).contains(point)
        }
        let points = annotation.quadPoints
        if points.count >= 4 {
            for index in stride(from: 0, through: points.count - 4, by: 4) {
                let p0 = points[index]
                let p1 = points[index + 1]
                let p2 = points[index + 2]
                let p3 = points[index + 3]
                let minX = min(min(p0.x, p1.x), min(p2.x, p3.x))
                let maxX = max(max(p0.x, p1.x), max(p2.x, p3.x))
                let minY = min(min(p0.y, p1.y), min(p2.y, p3.y))
                let maxY = max(max(p0.y, p1.y), max(p2.y, p3.y))
                let hitBox = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
                    .insetBy(dx: -2, dy: -2)
                if hitBox.contains(point) {
                    return true
                }
            }
            return false
        }
        guard annotation.kind == .highlight else { return false }
        let rect = annotation.bounds
        guard rect.width > 0.5, rect.height > 0.5,
              rect.width < 10_000, rect.height < 10_000,
              rect.minX.isFinite, rect.minY.isFinite else {
            return false
        }
        return rect.insetBy(dx: -2, dy: -2).contains(point)
    }

    private static func drawTextMarkupLine(
        for quad: [CGPoint],
        kind: Annotation.Kind,
        context: CGContext
    ) {
        guard let line = textMarkupLine(for: quad, kind: kind) else { return }
        context.move(to: line.start)
        context.addLine(to: line.end)
        context.strokePath()
    }

    private static func drawNote(
        _ annotation: Annotation,
        color: CGColor,
        context: CGContext
    ) {
        let iconRect = noteIconRect(for: annotation)
        let radius = iconRect.width * 0.16
        context.setFillColor(color.copy(alpha: 1) ?? color)
        context.addPath(
            CGPath(roundedRect: iconRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        )
        context.fillPath()

        context.setStrokeColor(CGColor(gray: 1, alpha: 0.88))
        context.setLineWidth(0.7)
        context.addPath(CGPath(roundedRect: iconRect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.strokePath()

        let fold = iconRect.width * 0.3
        let foldPath = CGMutablePath()
        foldPath.move(to: CGPoint(x: iconRect.maxX - fold, y: iconRect.maxY))
        foldPath.addLine(to: CGPoint(x: iconRect.maxX - fold, y: iconRect.maxY - fold))
        foldPath.addLine(to: CGPoint(x: iconRect.maxX, y: iconRect.maxY - fold))
        context.setFillColor(CGColor(gray: 1, alpha: 0.7))
        context.addPath(foldPath)
        context.fillPath()

        context.setStrokeColor(CGColor(gray: 1, alpha: 0.9))
        context.setLineWidth(0.8)
        for fraction in [CGFloat(0.38), CGFloat(0.62)] {
            let y = iconRect.minY + iconRect.height * fraction
            context.move(to: CGPoint(x: iconRect.minX + 2.2, y: y))
            context.addLine(to: CGPoint(x: iconRect.maxX - 2.2, y: y))
        }
        context.strokePath()
    }

    /// Acrobat's caret glyph: a leaf drawn with two cubic Beziers, 7.6454 wide
    /// by 6.007 tall, its base 0.6pt above the rect's bottom edge, centered
    /// horizontally. The same path Acrobat writes into the /AP appearance.
    static func caretMarkerRect(for annotation: Annotation) -> CGRect {
        let width: CGFloat = 7.6454
        let height: CGFloat = 6.007
        return CGRect(
            x: annotation.bounds.midX - width / 2,
            y: annotation.bounds.minY + 0.600708,
            width: width,
            height: height
        )
    }

    private static func drawCaret(
        _ annotation: Annotation,
        color: CGColor,
        context: CGContext
    ) {
        let rect = caretMarkerRect(for: annotation)
        let ink = color.copy(alpha: 1) ?? color
        let midX = rect.midX
        let base = rect.minY
        let apex = rect.maxY
        let shoulderY = base + 3.0035

        let leaf = CGMutablePath()
        leaf.move(to: CGPoint(x: rect.minX, y: base))
        leaf.addCurve(
            to: CGPoint(x: midX, y: apex),
            control1: CGPoint(x: midX, y: base),
            control2: CGPoint(x: midX, y: shoulderY)
        )
        leaf.addCurve(
            to: CGPoint(x: rect.maxX, y: base),
            control1: CGPoint(x: midX, y: shoulderY),
            control2: CGPoint(x: midX, y: base)
        )
        leaf.closeSubpath()

        context.setFillColor(ink)
        context.addPath(leaf)
        context.fillPath()
        context.setStrokeColor(ink)
        context.setLineWidth(0.6007)
        context.addPath(leaf)
        context.strokePath()
    }

    private static func drawInk(
        _ annotation: Annotation,
        color: CGColor,
        context: CGContext
    ) {
        guard !annotation.inkStrokes.isEmpty else { return }
        let width = max(0.75, annotation.strokeWidth)
        context.setStrokeColor(color)
        context.setFillColor(color)
        context.setLineWidth(width)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        for stroke in annotation.inkStrokes {
            guard let first = stroke.first else { continue }
            if stroke.count == 1 {
                let radius = width * 0.5
                context.fillEllipse(in: CGRect(
                    x: first.x - radius,
                    y: first.y - radius,
                    width: width,
                    height: width
                ))
            } else {
                context.move(to: first)
                for point in stroke.dropFirst() {
                    context.addLine(to: point)
                }
                context.strokePath()
            }
        }
    }

    private static func inkBounds(for annotation: Annotation) -> CGRect {
        var minX = CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude
        var foundPoint = false
        for stroke in annotation.inkStrokes {
            for point in stroke {
                foundPoint = true
                minX = min(minX, point.x)
                minY = min(minY, point.y)
                maxX = max(maxX, point.x)
                maxY = max(maxY, point.y)
            }
        }
        guard foundPoint else { return annotation.bounds }
        let pad = max(0.75, annotation.strokeWidth * 0.5)
        return CGRect(
            x: minX - pad,
            y: minY - pad,
            width: max(0, maxX - minX) + pad * 2,
            height: max(0, maxY - minY) + pad * 2
        )
    }

    private static func isPoint(
        _ point: CGPoint,
        nearPolyline stroke: [CGPoint],
        tolerance: CGFloat
    ) -> Bool {
        guard let first = stroke.first else { return false }
        let tolSq = tolerance * tolerance
        if stroke.count == 1 {
            let dx = point.x - first.x
            let dy = point.y - first.y
            return dx * dx + dy * dy <= tolSq
        }
        for idx in 0..<(stroke.count - 1) {
            let a = stroke[idx]
            let b = stroke[idx + 1]
            let abx = b.x - a.x
            let aby = b.y - a.y
            let lenSq = abx * abx + aby * aby
            let t: CGFloat
            if lenSq > 0 {
                t = max(0, min(1, ((point.x - a.x) * abx + (point.y - a.y) * aby) / lenSq))
            } else {
                t = 0
            }
            let cx = a.x + t * abx
            let cy = a.y + t * aby
            let dx = point.x - cx
            let dy = point.y - cy
            if dx * dx + dy * dy <= tolSq {
                return true
            }
        }
        return false
    }

    private static func interpolate(
        from start: CGPoint,
        to end: CGPoint,
        fraction: CGFloat
    ) -> CGPoint {
        CGPoint(
            x: start.x + (end.x - start.x) * fraction,
            y: start.y + (end.y - start.y) * fraction
        )
    }
}
