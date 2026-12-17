import CoreGraphics
import Dispatch
import Foundation

protocol AnnotationParsing: Sendable {
    func annotations(in documentURL: URL) async throws -> [Annotation]
}

/// Pure-Swift PDF annotation parser reading `/Annots` directly in PDF user space.
struct SwiftPDFAnnotationParser: AnnotationParsing {
    private let storeCache: PDFDocumentStoreCache

    init(storeCache: PDFDocumentStoreCache = .shared) {
        self.storeCache = storeCache
    }

    private struct RawAnnotation {
        let sourceID, inReplyToSourceID: String?
        let kind: Annotation.Kind?
        let bounds: CGRect
        let quadPoints: [CGPoint]
        let inkStrokes: [[CGPoint]]
        let strokeWidth: CGFloat
        let contents, author: String?
        let date: Date?
        let color: Annotation.Color
        let stateModel, state: String?
    }

    func annotations(in documentURL: URL) async throws -> [Annotation] {
        parseAnnotations(in: try await storeCache.store(for: documentURL))
    }

    func annotations(in data: Data) throws -> [Annotation] {
        parseAnnotations(in: try PDFDocumentStore(data: data))
    }

    func parseAnnotations(in store: PDFDocumentStore) -> [Annotation] {
        let pages = store.pages()
        guard !pages.isEmpty else { return [] }
        if pages.count < 32 {
            return pages.flatMap { parsePage($0, store: store) }
        }
        let workers = min(max(2, ProcessInfo.processInfo.activeProcessorCount), pages.count / 8)
        let chunkSize = (pages.count + workers - 1) / workers
        let chunkCount = (pages.count + chunkSize - 1) / chunkSize
        final class Box: @unchecked Sendable { var chunks: [[Annotation]]; init(_ n: Int) { chunks = Array(repeating: [], count: n) } }
        let box = Box(chunkCount)
        DispatchQueue.concurrentPerform(iterations: chunkCount) { i in
            let start = i * chunkSize, end = min(start + chunkSize, pages.count)
            var local: [Annotation] = []
            local.reserveCapacity((end - start) * 4)
            for p in start..<end { local.append(contentsOf: parsePage(pages[p], store: store)) }
            box.chunks[i] = local
        }
        var combined: [Annotation] = []
        combined.reserveCapacity(box.chunks.reduce(0) { $0 + $1.count })
        for c in box.chunks { combined.append(contentsOf: c) }
        return combined
    }

    @inline(__always)
    private func fastResolve(_ object: PDFObject?, store: PDFDocumentStore) -> PDFObject? {
        guard case let .indirectRef(objNum, genNum) = object else { return object }
        let direct = store.objectFastRead(number: objNum, generation: genNum)
        if case .indirectRef = direct { return store.resolve(direct) }
        return direct
    }

    private func parsePage(_ page: PDFPageRecord, store: PDFDocumentStore) -> [Annotation] {
        guard let annotsEntry = page.pageDict["Annots"],
              let annotsArray = fastResolve(annotsEntry, store: store)?.arrayValue,
              !annotsArray.isEmpty else { return [] }

        let raws = annotsArray.compactMap { extractRawAnnotation($0, store: store) }
        guard !raws.isEmpty else { return [] }

        let hasReplies = raws.contains { $0.inReplyToSourceID != nil }
        var byID: [String: RawAnnotation] = [:]
        var parentIDs: Set<String> = []
        if hasReplies {
            byID.reserveCapacity(raws.count)
            for r in raws {
                if let id = r.sourceID, byID[id] == nil { byID[id] = r }
                if let pid = r.inReplyToSourceID { parentIDs.insert(pid) }
            }
        }

        var output: [Annotation] = []
        output.reserveCapacity(raws.count)
        for src in raws {
            guard let kind = src.kind else { continue }
            if hasReplies, kind == .caret, let id = src.sourceID, parentIDs.contains(id) { continue }
            if (kind == .highlight || kind == .underline || kind == .strikeout), src.quadPoints.isEmpty,
               src.bounds.width < 0.5 || src.bounds.height < 0.5 || src.bounds.width > 10_000 || src.bounds.height > 10_000 {
                continue
            }
            let caretParent: RawAnnotation? = hasReplies
                ? src.inReplyToSourceID.flatMap { byID[$0] }.flatMap { $0.kind == .caret ? $0 : nil }
                : nil
            output.append(Annotation(
                sourceID: src.sourceID,
                inReplyToSourceID: caretParent == nil ? src.inReplyToSourceID : nil,
                statusTargetSourceID: caretParent?.sourceID ?? src.sourceID,
                kind: kind,
                pageIndex: page.pageIndex,
                bounds: src.bounds,
                quadPoints: src.quadPoints,
                inkStrokes: src.inkStrokes,
                strokeWidth: src.strokeWidth,
                contents: src.contents?.nilIfEmpty ?? caretParent?.contents?.nilIfEmpty,
                author: src.author?.nilIfEmpty ?? caretParent?.author?.nilIfEmpty,
                createdDate: src.date ?? caretParent?.date,
                color: src.color,
                status: Self.mapStatus(model: caretParent?.stateModel ?? src.stateModel, state: caretParent?.state ?? src.state)
            ))
        }
        return output
    }

    private func extractRawAnnotation(_ entry: PDFObject, store: PDFDocumentStore) -> RawAnnotation? {
        guard let dict = fastResolve(entry, store: store)?.dictValue,
              let subtype = fastResolve(dict["Subtype"], store: store)?.nameValue else { return nil }
        let kind = Self.mapKind(subtype)
        let irtID = dict["IRT"]?.indirectRefValue.flatMap { $0.objNum > 0 ? "\($0.objNum) 0 R" : nil }
        if kind == nil && irtID == nil { return nil }
        let sourceID = entry.indirectRefValue.flatMap { $0.objNum > 0 ? "\($0.objNum) 0 R" : nil }

        let bounds = fastResolve(dict["Rect"], store: store)?.cgRectValue ?? .zero
        let isMarkup = kind == .highlight || kind == .underline || kind == .strikeout
        let quadPoints = isMarkup ? extractQuadPoints(from: fastResolve(dict["QuadPoints"], store: store), store: store) : []
        let inkStrokes = kind == .ink ? extractInkStrokes(from: fastResolve(dict["InkList"], store: store), store: store) : []
        let strokeWidth: CGFloat = kind == .ink ? extractStrokeWidth(from: dict, store: store) : 1.5

        let contents = fastResolve(dict["Contents"], store: store)?.textString
        let author = fastResolve(dict["T"], store: store)?.textString
        let date = fastResolve(dict["CreationDate"], store: store)?.stringData.flatMap(PDFDate.parse)
            ?? fastResolve(dict["M"], store: store)?.stringData.flatMap(PDFDate.parse)

        let opacity = CGFloat(dict["CA"].flatMap { resolveNumber($0, store: store) } ?? 1.0)
        let color = extractColor(from: fastResolve(dict["C"], store: store), opacity: opacity, kind: kind ?? .highlight, store: store)
        let stateModel = dict["StateModel"].flatMap { nameOrString(fastResolve($0, store: store)) }
        let state = dict["State"].flatMap { nameOrString(fastResolve($0, store: store)) }

        return RawAnnotation(
            sourceID: sourceID, inReplyToSourceID: irtID, kind: kind, bounds: bounds,
            quadPoints: quadPoints, inkStrokes: inkStrokes, strokeWidth: strokeWidth,
            contents: contents, author: author, date: date,
            color: color,
            stateModel: stateModel, state: state
        )
    }

    @inline(__always)
    private func extractColor(from obj: PDFObject?, opacity: CGFloat, kind: Annotation.Kind, store: PDFDocumentStore) -> Annotation.Color {
        let a = max(0, min(1, opacity))
        guard let arr = obj?.arrayValue else { return kind == .strikeout ? .red : .yellow }
        switch arr.count {
        case 3:
            if let r = resolveNumber(arr[0], store: store),
               let g = resolveNumber(arr[1], store: store),
               let b = resolveNumber(arr[2], store: store) {
                return .init(red: CGFloat(r), green: CGFloat(g), blue: CGFloat(b), alpha: a)
            }
        case 1:
            if let g = resolveNumber(arr[0], store: store) {
                let v = CGFloat(g)
                return .init(red: v, green: v, blue: v, alpha: a)
            }
        case 4:
            if let c = resolveNumber(arr[0], store: store),
               let m = resolveNumber(arr[1], store: store),
               let y = resolveNumber(arr[2], store: store),
               let k = resolveNumber(arr[3], store: store) {
                return .init(
                    red: CGFloat(1 - min(1, c + k)),
                    green: CGFloat(1 - min(1, m + k)),
                    blue: CGFloat(1 - min(1, y + k)),
                    alpha: a
                )
            }
        default:
            break
        }
        var comps: [CGFloat] = []
        comps.reserveCapacity(arr.count)
        for item in arr {
            if let v = resolveNumber(item, store: store) { comps.append(CGFloat(v)) }
        }
        return Self.mapColor(comps, opacity: a, kind: kind)
    }

    @inline(__always)
    private func resolveNumber(_ item: PDFObject, store: PDFDocumentStore) -> Double? {
        item.realValue ?? fastResolve(item, store: store)?.realValue
    }

    private func extractPointPairs(from array: [PDFObject], store: PDFDocumentStore) -> [CGPoint] {
        var pts: [CGPoint] = []
        pts.reserveCapacity(array.count / 2)
        var pendingX: Double?
        for item in array {
            guard let v = resolveNumber(item, store: store) else { continue }
            if let x = pendingX { pts.append(CGPoint(x: x, y: v)); pendingX = nil } else { pendingX = v }
        }
        return pts
    }

    private func extractQuadPoints(from object: PDFObject?, store: PDFDocumentStore) -> [CGPoint] {
        guard let arr = object?.arrayValue, arr.count >= 8 else { return [] }
        var pts = extractPointPairs(from: arr, store: store)
        pts.removeLast(pts.count % 4)
        return pts
    }

    private func extractInkStrokes(from object: PDFObject?, store: PDFDocumentStore) -> [[CGPoint]] {
        guard let strokeArrays = object?.arrayValue, !strokeArrays.isEmpty else { return [] }
        return strokeArrays.compactMap { strokeObj in
            guard let coords = fastResolve(strokeObj, store: store)?.arrayValue, coords.count >= 2 else { return nil }
            let pts = extractPointPairs(from: coords, store: store)
            return pts.isEmpty ? nil : pts
        }
    }

    private func extractStrokeWidth(from dict: [String: PDFObject], store: PDFDocumentStore) -> CGFloat {
        if let w = fastResolve(dict["BS"], store: store)?.dictValue?["W"].flatMap({ fastResolve($0, store: store)?.realValue }), w > 0 {
            return CGFloat(w)
        }
        if let border = fastResolve(dict["Border"], store: store)?.arrayValue, border.count >= 3,
           let w = fastResolve(border[2], store: store)?.realValue, w > 0 {
            return CGFloat(w)
        }
        return 1.5
    }

    private func nameOrString(_ obj: PDFObject?) -> String? { obj?.nameValue ?? obj?.textString }

    private static func mapStatus(model: String?, state: String?) -> Annotation.Status {
        guard let state else { return .none }
        switch state {
        case "Accepted": return .accepted
        case "Rejected": return .rejected
        case "Cancelled": return .cancelled
        case "Completed": return .completed
        case "Marked": return (model == "Marked" || model?.lowercased() == "marked") ? .marked : .none
        case "Unmarked": return (model == "Marked" || model?.lowercased() == "marked") ? .unmarked : .none
        default:
            return switch (model?.lowercased(), state.lowercased()) {
            case ("marked", "marked"): .marked
            case ("marked", "unmarked"): .unmarked
            case (_, "accepted"): .accepted
            case (_, "rejected"): .rejected
            case (_, "cancelled"): .cancelled
            case (_, "completed"): .completed
            default: .none
            }
        }
    }

    private static func mapKind(_ value: String) -> Annotation.Kind? {
        switch value {
        case "Highlight": .highlight
        case "Underline": .underline
        case "StrikeOut": .strikeout
        case "Text": .note
        case "Ink": .ink
        case "Caret": .caret
        default:
            switch value.lowercased() {
            case "highlight": .highlight
            case "underline": .underline
            case "strikeout": .strikeout
            case "text": .note
            case "ink": .ink
            case "caret": .caret
            default: nil
            }
        }
    }

    private static func mapColor(_ c: [CGFloat], opacity: CGFloat, kind: Annotation.Kind) -> Annotation.Color {
        let a = max(0, min(1, opacity))
        switch c.count {
        case 1: return .init(red: c[0], green: c[0], blue: c[0], alpha: a)
        case 3: return .init(red: c[0], green: c[1], blue: c[2], alpha: a)
        case 4: return .init(red: 1 - min(1, c[0] + c[3]), green: 1 - min(1, c[1] + c[3]), blue: 1 - min(1, c[2] + c[3]), alpha: a)
        default: return kind == .strikeout ? .red : .yellow
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
