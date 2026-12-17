import AppKit
import os

enum PageOverlayGeometry {
    static func affineTransform(pageBounds: CGRect, localOrigin: CGPoint, localXBasis: CGPoint, localYBasis: CGPoint) -> CGAffineTransform {
        let a = localXBasis.x - localOrigin.x, b = localXBasis.y - localOrigin.y
        let c = localYBasis.x - localOrigin.x, d = localYBasis.y - localOrigin.y
        return CGAffineTransform(
            a: a, b: b, c: c, d: d,
            tx: localOrigin.x - pageBounds.minX * a - pageBounds.minY * c,
            ty: localOrigin.y - pageBounds.minX * b - pageBounds.minY * d
        )
    }
}

enum AnnotationOverlayRenderer {
    private static let noteIconSize: CGFloat = 12
    private static let deviceRGBSpace = CGColorSpaceCreateDeviceRGB()

    private struct StampBox: @unchecked Sendable { let image: CGImage }
    private static let noteStampCache = OSAllocatedUnfairLock<[UInt32: StampBox]>(initialState: [:])

    private struct CGState {
        let ctx: CGContext
        var fill: Annotation.Color?
        var stroke: Annotation.Color?
        var width: CGFloat = -1
        var cap: CGLineCap?
        var join: CGLineJoin?

        @inline(__always) mutating func setFill(_ c: Annotation.Color) {
            guard c != fill else { return }
            ctx.setFillColor(red: c.red, green: c.green, blue: c.blue, alpha: c.alpha)
            fill = c
        }

        @inline(__always) mutating func setStroke(_ c: Annotation.Color) {
            guard c != stroke else { return }
            ctx.setStrokeColor(red: c.red, green: c.green, blue: c.blue, alpha: c.alpha)
            stroke = c
        }

        @inline(__always) mutating func setLine(width w: CGFloat, cap c: CGLineCap? = nil, join j: CGLineJoin? = nil) {
            if w != width { ctx.setLineWidth(w); width = w }
            if let c, c != cap { ctx.setLineCap(c); cap = c }
            if let j, j != join { ctx.setLineJoin(j); join = j }
        }

        mutating func invalidate() { fill = nil; stroke = nil; width = -1; cap = nil; join = nil }
    }

    private static let stampBitmapInfo: UInt32 = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

    private static func noteStampKey(for color: Annotation.Color, tier: UInt32) -> UInt32 {
        (UInt32(UInt8(clamping: Int((color.red * 255).rounded()))) << 24)
            | (UInt32(UInt8(clamping: Int((color.green * 255).rounded()))) << 16)
            | (UInt32(UInt8(clamping: Int((color.blue * 255).rounded()))) << 8)
            | tier
    }

    private static func cachedNoteStamp(for color: Annotation.Color, key: UInt32, tier: UInt32) -> CGImage? {
        if let existing = noteStampCache.withLock({ $0[key]?.image }) { return existing }
        let scale = CGFloat(tier), pad: CGFloat = 1.0
        let px = Int(ceil((noteIconSize + pad * 2) * scale))
        guard let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: deviceRGBSpace, bitmapInfo: stampBitmapInfo) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        drawNoteVector(in: CGRect(x: pad, y: pad, width: noteIconSize, height: noteIconSize), color: color, context: ctx)
        guard let image = ctx.makeImage() else { return nil }
        noteStampCache.withLock { if $0.count >= 32 { $0.removeAll(keepingCapacity: true) }; $0[key] = StampBox(image: image) }
        return image
    }

    static func draw(_ annotations: [Annotation], context: CGContext, dirtyRect: CGRect? = nil, isTransparentOverlay: Bool = false) {
        guard !annotations.isEmpty else { return }
        context.saveGState()
        defer { context.restoreGState() }

        let ctm = context.ctm
        let ctmScale = max(hypot(ctm.a, ctm.b), hypot(ctm.c, ctm.d))
        let noteTier: UInt32 = ctmScale > 2.25 ? 4 : 2

        var enteredMultiply = false
        var hasNonHighlights = false

        // Pass 1: highlights.
        // On a transparent overlay layer (rgba 0,0,0,0), `.normal` (NEON SIMD Source-Over) is
        // bit-for-bit identical to `.multiply` whenever no two highlight quads overlap (including AA margin).
        let useNormalForHighlights = isTransparentOverlay && highlightsAreAxisAlignedAndDisjoint(annotations, dirtyRect: dirtyRect)

        var pass1State = CGState(ctx: context)
        for a in annotations {
            if a.kind != .highlight { hasNonHighlights = true; continue }
            if let dirtyRect, !visualBounds(for: a).intersects(dirtyRect) { continue }
            if !useNormalForHighlights && !enteredMultiply {
                context.setBlendMode(.multiply)
                enteredMultiply = true
            }
            pass1State.setFill(a.color)
            drawHighlight(a, context: context)
        }

        // Pass 2 (.normal): underlines, strikeouts, cached native-BGRA note stamps, ink strokes, carets.
        guard hasNonHighlights else { return }
        if enteredMultiply { context.setBlendMode(.normal) }

        var state = CGState(ctx: context)
        var setNoteInterp = false
        var lastStampKey: UInt32 = 0
        var lastStampImage: CGImage?

        for a in annotations where a.kind != .highlight {
            if let dirtyRect, !visualBounds(for: a).intersects(dirtyRect) { continue }
            let c = a.color
            switch a.kind {
            case .highlight: break
            case .underline, .strikeout:
                drawTextMarkupFast(a, color: c, state: &state)
            case .note:
                if !setNoteInterp { context.interpolationQuality = .low; setNoteInterp = true }
                let rect = noteIconRect(for: a)
                let key = noteStampKey(for: c, tier: noteTier)
                let stamp: CGImage?
                if key == lastStampKey, let cached = lastStampImage {
                    stamp = cached
                } else {
                    stamp = cachedNoteStamp(for: c, key: key, tier: noteTier)
                    if let stamp { lastStampKey = key; lastStampImage = stamp }
                }
                if let stamp {
                    context.draw(stamp, in: rect.insetBy(dx: -1, dy: -1))
                } else {
                    drawNoteVector(in: rect, color: c, context: context)
                    state.invalidate()
                }
            case .ink:
                guard !a.inkStrokes.isEmpty else { continue }
                let w = max(0.75, a.strokeWidth)
                state.setStroke(c)
                state.setLine(width: w, cap: .round, join: .round)
                var hasPath = false, hasDots = false
                for stroke in a.inkStrokes {
                    guard let first = stroke.first else { continue }
                    if stroke.count == 1 { hasDots = true }
                    else {
                        context.move(to: first)
                        for p in stroke.dropFirst() { context.addLine(to: p) }
                        hasPath = true
                    }
                }
                if hasPath { context.strokePath() }
                if hasDots {
                    state.setFill(c)
                    let r = w * 0.5
                    for stroke in a.inkStrokes where stroke.count == 1 {
                        context.fillEllipse(in: CGRect(x: stroke[0].x - r, y: stroke[0].y - r, width: w, height: w))
                    }
                }
            case .caret:
                let opaque = Annotation.Color(red: c.red, green: c.green, blue: c.blue, alpha: 1)
                state.setFill(opaque); state.setStroke(opaque); state.setLine(width: 0.6007)
                addCaretLeafSubpath(for: a, to: context)
                context.drawPath(using: .fillStroke)
            }
        }
    }

    @inline(__always)
    private static func drawTextMarkupFast(_ a: Annotation, color c: Annotation.Color, state: inout CGState) {
        let pts = a.quadPoints
        guard pts.count >= 4 else { return }
        let tol: CGFloat = a.kind == .underline ? 0 : 1e-4
        let count = pts.count
        var i = 0
        var hasSloped = false
        while i &+ 3 < count {
            let (s, e) = markupSegment(pts, at: i, kind: a.kind)
            if abs(s.y - e.y) <= tol {
                state.setFill(c)
                state.ctx.fill(CGRect(x: min(s.x, e.x), y: s.y - 0.5, width: abs(e.x - s.x), height: 1.0))
            } else {
                if !hasSloped {
                    state.setStroke(c)
                    state.setLine(width: 1, cap: .butt)
                    hasSloped = true
                }
                state.ctx.move(to: s); state.ctx.addLine(to: e)
            }
            i &+= 4
        }
        if hasSloped { state.ctx.strokePath() }
    }

    /// Returns true if all visible highlights consist exclusively of axis-aligned quads/rects
    /// that are pairwise disjoint with a 0.5pt anti-aliasing margin.
    private static func highlightsAreAxisAlignedAndDisjoint(_ annotations: [Annotation], dirtyRect: CGRect?) -> Bool {
        var rects: [CGRect] = []
        rects.reserveCapacity(16)
        for a in annotations where a.kind == .highlight {
            if let dirtyRect, !visualBounds(for: a).intersects(dirtyRect) { continue }
            let pts = a.quadPoints
            let count = pts.count
            if count >= 4 {
                var i = 0
                while i &+ 3 < count {
                    let p0 = pts[i], p1 = pts[i &+ 1], p2 = pts[i &+ 2], p3 = pts[i &+ 3]
                    guard p0.y == p1.y && p2.y == p3.y && p0.x == p2.x && p1.x == p3.x else { return false }
                    rects.append(CGRect(x: min(p0.x, p1.x), y: min(p0.y, p2.y), width: abs(p1.x - p0.x), height: abs(p0.y - p2.y)))
                    i &+= 4
                }
            } else if isValidFallbackRect(a.bounds) {
                rects.append(a.bounds)
            }
        }
        guard rects.count > 1 else { return true }
        rects.sort { $0.minY < $1.minY }
        let margin: CGFloat = 0.5
        for i in 0..<(rects.count - 1) {
            let a = rects[i]
            let aMaxY = a.maxY + margin
            let aMinX = a.minX - margin
            let aMaxX = a.maxX + margin
            var j = i &+ 1
            while j < rects.count {
                let b = rects[j]
                if b.minY >= aMaxY { break }
                if b.minX < aMaxX && b.maxX > aMinX { return false }
                j &+= 1
            }
        }
        return true
    }

    @inline(__always)
    private static func drawHighlight(_ a: Annotation, context: CGContext) {
        let pts = a.quadPoints
        let count = pts.count
        if count >= 4 {
            var i = 0
            var hasNonAligned = false
            while i &+ 3 < count {
                let p0 = pts[i], p1 = pts[i &+ 1], p2 = pts[i &+ 2], p3 = pts[i &+ 3]
                if p0.y == p1.y && p2.y == p3.y && p0.x == p2.x && p1.x == p3.x {
                    context.fill(CGRect(x: min(p0.x, p1.x), y: min(p0.y, p2.y), width: abs(p1.x - p0.x), height: abs(p0.y - p2.y)))
                } else {
                    hasNonAligned = true
                    context.addLines(between: [p0, p1, p3, p2])
                    context.closePath()
                }
                i &+= 4
            }
            if hasNonAligned { context.fillPath(using: .evenOdd) }
            return
        }
        if isValidFallbackRect(a.bounds) { context.fill(a.bounds) }
    }

    @inline(__always)
    private static func markupSegment(_ pts: [CGPoint], at i: Int, kind: Annotation.Kind) -> (CGPoint, CGPoint) {
        guard kind == .strikeout else { return (pts[i + 2], pts[i + 3]) }
        return (
            PDFMarkupQuad.strikeoutPoint(bottom: pts[i + 2], top: pts[i]),
            PDFMarkupQuad.strikeoutPoint(bottom: pts[i + 3], top: pts[i + 1])
        )
    }

    private static func drawNoteVector(in r: CGRect, color c: Annotation.Color, context: CGContext) {
        let radius = r.width * 0.16
        context.setFillColor(red: c.red, green: c.green, blue: c.blue, alpha: 1)
        context.setStrokeColor(gray: 1, alpha: 0.88)
        context.setLineWidth(0.7)
        context.addPath(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.drawPath(using: .fillStroke)

        let fold = r.width * 0.3
        context.addLines(between: [CGPoint(x: r.maxX - fold, y: r.maxY), CGPoint(x: r.maxX - fold, y: r.maxY - fold), CGPoint(x: r.maxX, y: r.maxY - fold)])
        context.closePath()
        context.setFillColor(gray: 1, alpha: 0.7)
        context.fillPath()

        context.setStrokeColor(gray: 1, alpha: 0.9)
        context.setLineWidth(0.8)
        for frac in [0.38, 0.62] as [CGFloat] {
            let y = r.minY + r.height * frac
            context.move(to: CGPoint(x: r.minX + 2.2, y: y)); context.addLine(to: CGPoint(x: r.maxX - 2.2, y: y))
        }
        context.strokePath()
    }

    @inline(__always)
    private static func addCaretLeafSubpath(for a: Annotation, to ctx: CGContext) {
        let r = caretMarkerRect(for: a), midX = r.midX, base = r.minY, shoulder = base + 3.0035
        ctx.move(to: CGPoint(x: r.minX, y: base))
        ctx.addCurve(to: CGPoint(x: midX, y: r.maxY), control1: CGPoint(x: midX, y: base), control2: CGPoint(x: midX, y: shoulder))
        ctx.addCurve(to: CGPoint(x: r.maxX, y: base), control1: CGPoint(x: midX, y: shoulder), control2: CGPoint(x: midX, y: base))
        ctx.closePath()
    }

    private static func addHighlightQuads(for a: Annotation, to ctx: CGContext) -> Bool {
        let pts = a.quadPoints
        if pts.count >= 4 {
            for i in stride(from: 0, through: pts.count - 4, by: 4) {
                ctx.addLines(between: [pts[i], pts[i + 1], pts[i + 3], pts[i + 2]])
                ctx.closePath()
            }
            return true
        }
        guard isValidFallbackRect(a.bounds) else { return false }
        ctx.addRect(a.bounds)
        return true
    }

    static func drawHover(for a: Annotation, context: CGContext) {
        drawOutline(for: a, context: context, strokeAlpha: 0.8, fillAlpha: 0.08, lineWidth: 0.8, noteInset: 1.5, caretInset: 2, inkInset: 2, markerRadius: 2.5, fillMarkers: false)
    }

    static func drawSelection(for a: Annotation, context: CGContext) {
        drawOutline(for: a, context: context, strokeAlpha: 1, fillAlpha: 0.16, lineWidth: 1.2, noteInset: 2, caretInset: 2.5, inkInset: 2.5, markerRadius: 3, fillMarkers: true)
    }

    struct OutlineStyle {
        let path: CGPath
        let strokeColor: CGColor
        let fillColor: CGColor?
        let lineWidth: CGFloat
    }

    static func outlineStyle(for a: Annotation, isSelection: Bool, transform: CGAffineTransform) -> OutlineStyle? {
        let strokeAlpha: CGFloat = isSelection ? 1 : 0.8
        let fillAlpha: CGFloat = isSelection ? 0.16 : 0.08
        let baseLineWidth: CGFloat = isSelection ? 1.2 : 0.8
        let noteInset: CGFloat = isSelection ? 2 : 1.5
        let caretInset: CGFloat = isSelection ? 2.5 : 2
        let inkInset: CGFloat = isSelection ? 2.5 : 2
        let markerRadius: CGFloat = isSelection ? 3 : 2.5
        let fillMarkers = isSelection

        let pagePath = CGMutablePath()
        var fills = false
        func addRounded(_ rect: CGRect, radius: CGFloat, fill: Bool) -> Bool {
            guard !rect.isEmpty else { return false }
            let r = min(radius, min(rect.width, rect.height) * 0.5)
            pagePath.addRoundedRect(in: rect, cornerWidth: r, cornerHeight: r)
            fills = fill
            return true
        }
        let hasGeometry: Bool
        switch a.kind {
        case .note:
            hasGeometry = addRounded(noteIconRect(for: a).insetBy(dx: -noteInset, dy: -noteInset), radius: markerRadius, fill: fillMarkers)
        case .caret:
            hasGeometry = addRounded(caretMarkerRect(for: a).insetBy(dx: -caretInset, dy: -caretInset), radius: markerRadius, fill: fillMarkers)
        case .ink:
            hasGeometry = addRounded((a.cachedInkBounds ?? a.bounds).insetBy(dx: -inkInset, dy: -inkInset), radius: 3, fill: true)
        default:
            let pts = a.quadPoints
            if pts.count >= 4 {
                for i in stride(from: 0, through: pts.count - 4, by: 4) {
                    pagePath.addLines(between: [pts[i], pts[i + 1], pts[i + 3], pts[i + 2]])
                    pagePath.closeSubpath()
                }
                fills = true
                hasGeometry = true
            } else if isValidFallbackRect(a.bounds) {
                pagePath.addRect(a.bounds)
                fills = true
                hasGeometry = true
            } else {
                hasGeometry = false
            }
        }
        guard hasGeometry else { return nil }
        var t = transform
        guard let transformed = pagePath.copy(using: &t) else { return nil }
        let scale = max(hypot(transform.a, transform.b), hypot(transform.c, transform.d))
        let accent = NSColor.controlAccentColor
        return OutlineStyle(
            path: transformed,
            strokeColor: accent.withAlphaComponent(strokeAlpha).cgColor,
            fillColor: fills ? accent.withAlphaComponent(fillAlpha).cgColor : nil,
            lineWidth: max(0.5, baseLineWidth * scale)
        )
    }

    private static func drawOutline(
        for a: Annotation, context ctx: CGContext, strokeAlpha: CGFloat, fillAlpha: CGFloat, lineWidth: CGFloat,
        noteInset: CGFloat, caretInset: CGFloat, inkInset: CGFloat, markerRadius: CGFloat, fillMarkers: Bool
    ) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        let accent = NSColor.controlAccentColor
        ctx.setStrokeColor(accent.withAlphaComponent(strokeAlpha).cgColor)
        ctx.setFillColor(accent.withAlphaComponent(fillAlpha).cgColor)
        ctx.setLineWidth(lineWidth)
        ctx.setLineJoin(.round)

        func strokeOrFillRounded(_ rect: CGRect, radius: CGFloat, fill: Bool) {
            guard !rect.isEmpty else { return }
            let r = min(radius, min(rect.width, rect.height) * 0.5)
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil))
            ctx.drawPath(using: fill ? .fillStroke : .stroke)
        }
        switch a.kind {
        case .note: strokeOrFillRounded(noteIconRect(for: a).insetBy(dx: -noteInset, dy: -noteInset), radius: markerRadius, fill: fillMarkers)
        case .caret: strokeOrFillRounded(caretMarkerRect(for: a).insetBy(dx: -caretInset, dy: -caretInset), radius: markerRadius, fill: fillMarkers)
        case .ink: strokeOrFillRounded((a.cachedInkBounds ?? a.bounds).insetBy(dx: -inkInset, dy: -inkInset), radius: 3, fill: true)
        default: if addHighlightQuads(for: a, to: ctx) { ctx.drawPath(using: .fillStroke) }
        }
    }

    // MARK: - Geometry & Hit Testing

    static func visualBounds(for a: Annotation) -> CGRect {
        switch a.kind {
        case .note: noteIconRect(for: a).insetBy(dx: -3, dy: -3)
        case .caret: caretMarkerRect(for: a).union(a.bounds).insetBy(dx: -3, dy: -3)
        case .ink: (a.cachedInkBounds ?? a.bounds).insetBy(dx: -2, dy: -2)
        case .highlight, .underline, .strikeout: anchorBounds(for: a).insetBy(dx: -2, dy: -2)
        }
    }

    static func hitBounds(for a: Annotation) -> CGRect {
        switch a.kind {
        case .note: return noteIconRect(for: a).insetBy(dx: -3, dy: -3)
        case .caret: return caretMarkerRect(for: a).union(a.bounds).insetBy(dx: -4, dy: -4)
        case .ink:
            let r = max(4, a.strokeWidth * 0.5 + 3)
            return a.cachedInkBounds?.insetBy(dx: -r, dy: -r) ?? a.bounds.insetBy(dx: -2, dy: -2)
        case .highlight, .underline, .strikeout:
            return (a.cachedQuadBounds ?? a.bounds).insetBy(dx: -2, dy: -2)
        }
    }

    static func quadrilaterals(from a: Annotation) -> [[CGPoint]] {
        let pts = a.quadPoints
        guard pts.count >= 4 else {
            guard a.kind == .highlight, isValidFallbackRect(a.bounds) else { return [] }
            let r = a.bounds
            return [[CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY)]]
        }
        return stride(from: 0, through: pts.count - 4, by: 4).map { Array(pts[$0..<($0 + 4)]) }
    }

    static func path(for quad: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        path.addLines(between: [quad[0], quad[1], quad[3], quad[2]])
        path.closeSubpath()
        return path
    }

    static func textMarkupLine(for quad: [CGPoint], kind: Annotation.Kind) -> (start: CGPoint, end: CGPoint)? {
        guard quad.count == 4, kind == .underline || kind == .strikeout else { return nil }
        return markupSegment(quad, at: 0, kind: kind)
    }

    @inline(__always) static func noteIconRect(for a: Annotation) -> CGRect {
        CGRect(x: a.bounds.midX - noteIconSize * 0.5, y: a.bounds.midY - noteIconSize * 0.5, width: noteIconSize, height: noteIconSize)
    }

    @inline(__always) static func caretMarkerRect(for a: Annotation) -> CGRect {
        CGRect(x: a.bounds.midX - 3.8227, y: a.bounds.minY + 0.600708, width: 7.6454, height: 6.007)
    }

    @inline(__always) static func anchorBounds(for a: Annotation) -> CGRect {
        switch a.kind {
        case .note: noteIconRect(for: a)
        case .ink: a.cachedInkBounds ?? a.bounds
        default: a.cachedQuadBounds ?? a.bounds
        }
    }

    @inline(__always) static func contains(_ point: CGPoint, in a: Annotation) -> Bool {
        switch a.kind {
        case .note:
            return noteIconRect(for: a).insetBy(dx: -3, dy: -3).contains(point)
        case .caret:
            return caretMarkerRect(for: a).union(a.bounds).insetBy(dx: -4, dy: -4).contains(point)
        case .ink:
            let r = max(4, a.strokeWidth * 0.5 + 3)
            if let inkBox = a.cachedInkBounds {
                guard point.x >= inkBox.minX - r, point.x <= inkBox.maxX + r,
                      point.y >= inkBox.minY - r, point.y <= inkBox.maxY + r else { return false }
                return a.inkStrokes.contains { isPoint(point, nearPolyline: $0, tolerance: r) }
            }
            return a.bounds.width > 0.5 && a.bounds.height > 0.5 && a.bounds.insetBy(dx: -2, dy: -2).contains(point)
        case .highlight, .underline, .strikeout:
            if let quadBox = a.cachedQuadBounds {
                guard quadBox.insetBy(dx: -2, dy: -2).contains(point) else { return false }
                let pts = a.quadPoints
                for i in stride(from: 0, through: pts.count - 4, by: 4) {
                    let minX = min(min(pts[i].x, pts[i + 1].x), min(pts[i + 2].x, pts[i + 3].x)) - 2
                    let maxX = max(max(pts[i].x, pts[i + 1].x), max(pts[i + 2].x, pts[i + 3].x)) + 2
                    if point.x >= minX && point.x < maxX {
                        let minY = min(min(pts[i].y, pts[i + 1].y), min(pts[i + 2].y, pts[i + 3].y)) - 2
                        let maxY = max(max(pts[i].y, pts[i + 1].y), max(pts[i + 2].y, pts[i + 3].y)) + 2
                        if point.y >= minY && point.y < maxY { return true }
                    }
                }
                return false
            }
            return a.kind == .highlight && isValidFallbackRect(a.bounds) && a.bounds.insetBy(dx: -2, dy: -2).contains(point)
        }
    }

    @inline(__always) private static func isValidFallbackRect(_ r: CGRect) -> Bool {
        r.width > 0.5 && r.height > 0.5 && r.width < 10_000 && r.height < 10_000 && r.minX.isFinite && r.minY.isFinite
    }

    private static func isPoint(_ pt: CGPoint, nearPolyline stroke: [CGPoint], tolerance: CGFloat) -> Bool {
        guard let first = stroke.first else { return false }
        let tolSq = tolerance * tolerance
        if stroke.count == 1 { return hypot(pt.x - first.x, pt.y - first.y) <= tolerance }
        for i in 0..<(stroke.count - 1) {
            let a = stroke[i], b = stroke[i + 1], abx = b.x - a.x, aby = b.y - a.y
            let lenSq = abx * abx + aby * aby
            let t = lenSq > 0 ? max(0, min(1, ((pt.x - a.x) * abx + (pt.y - a.y) * aby) / lenSq)) : 0
            let dx = pt.x - (a.x + t * abx), dy = pt.y - (a.y + t * aby)
            if dx * dx + dy * dy <= tolSq { return true }
        }
        return false
    }
}

/// Lightweight 16-band Y-spatial index for O(1) amortized annotation hit-testing on dense pages.
struct AnnotationSpatialIndex: Sendable {
    private static let bandCount = 16
    private let minY, maxY, invBandHeight: CGFloat
    private let bands: [[Int]]

    init(annotations: [Annotation]) {
        guard !annotations.isEmpty else { (minY, maxY, invBandHeight, bands) = (0, 0, 0, []); return }
        let boxes = annotations.map(AnnotationOverlayRenderer.hitBounds(for:))
        let loY = boxes.map(\.minY).min() ?? 0, hiY = boxes.map(\.maxY).max() ?? 0
        guard loY.isFinite, hiY.isFinite, hiY > loY else {
            (minY, maxY, invBandHeight, bands) = (loY.isFinite ? loY : 0, hiY.isFinite ? hiY : 0, 0, [Array(annotations.indices.reversed())])
            return
        }
        let invH = CGFloat(Self.bandCount) / (hiY - loY)
        var buckets = Array(repeating: [Int](), count: Self.bandCount)
        for idx in annotations.indices.reversed() {
            let b0 = max(0, min(Self.bandCount - 1, Int((boxes[idx].minY - loY) * invH)))
            let b1 = max(0, min(Self.bandCount - 1, Int((boxes[idx].maxY - loY) * invH)))
            for b in b0...b1 { buckets[b].append(idx) }
        }
        (minY, maxY, invBandHeight, bands) = (loY, hiY, invH, buckets)
    }

    @inline(__always)
    func hitTest(_ point: CGPoint, in annotations: [Annotation]) -> Annotation? {
        guard !bands.isEmpty, point.y >= minY, point.y <= maxY else { return nil }
        let idx = invBandHeight > 0 ? max(0, min(bands.count - 1, Int((point.y - minY) * invBandHeight))) : 0
        for i in bands[idx] where i < annotations.count {
            if AnnotationOverlayRenderer.contains(point, in: annotations[i]) { return annotations[i] }
        }
        return nil
    }
}
