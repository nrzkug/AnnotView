import CoreGraphics
import Foundation

typealias SwiftPDFAnnotationStatusWriter = SwiftPDFAnnotationWriter

/// Pure-Swift PDF annotation & review-status writer using append-only PDF incremental updates.
actor SwiftPDFAnnotationWriter: AnnotationWriting, AnnotationStatusUpdating {
    private let storeCache: PDFDocumentStoreCache

    init(storeCache: PDFDocumentStoreCache = .shared) {
        self.storeCache = storeCache
    }

    enum WriterError: LocalizedError {
        case unsupportedKind, emptySelection, pageIndexOutOfRange(Int), annotationNotFound(String)

        var errorDescription: String? {
            switch self {
            case .unsupportedKind: "This annotation type cannot be written."
            case .emptySelection: "Select some text before adding text markup."
            case .pageIndexOutOfRange(let i): "Page index \(i) is out of range."
            case .annotationNotFound(let id): "Annotation object \(id) was not found."
            }
        }
    }

    private struct Session {
        let writer: PDFIncrementalWriter
        let pages: [PDFPageRecord]
        var lazyIndex: [Int: (page: PDFPageRecord, genNum: Int)]?
        var deleted: Set<Int> = []
    }

    func perform(_ mutations: [AnnotationMutation], in documentURL: URL) async throws {
        guard !mutations.isEmpty else { return }
        let store = try await storeCache.store(for: documentURL)
        var session = Session(writer: PDFIncrementalWriter(store: store), pages: store.pages())
        for mutation in mutations { try apply(mutation, session: &session) }
        try await commit(session.writer, store: store, to: documentURL)
    }

    func updateStatuses(in documentURL: URL, updates: [AnnotationStatusUpdate]) async throws {
        guard !updates.isEmpty else { return }
        let store = try await storeCache.store(for: documentURL)
        let writer = PDFIncrementalWriter(store: store)
        for update in updates {
            guard let objNum = Self.parseObjectNumber(from: update.sourceID),
                  let found = writer.findAnnotationDirect(objNum: objNum) else {
                throw WriterError.annotationNotFound(update.sourceID)
            }
            var dict = found.dict
            dict["StateModel"] = .name(update.status.stateModel)
            dict["State"] = .name(update.status.pdfStateName)
            writer.setObject(.dict(dict), number: found.objNum, generation: found.genNum)
        }
        try await commit(writer, store: store, to: documentURL)
    }

    private func commit(_ writer: PDFIncrementalWriter, store: PDFDocumentStore, to url: URL) async throws {
        let suffix = try writer.saveIncrementally(to: url)
        if !suffix.isEmpty { await storeCache.update(appending: suffix, to: store, for: url) }
    }

    // MARK: - Mutation Application

    private func apply(_ mutation: AnnotationMutation, session s: inout Session) throws {
        switch mutation {
        case let .createMarkup(kind, selection, contents, author, color, createdAt):
            guard !selection.isEmpty else { throw WriterError.emptySelection }
            let (subtype, subject): (String, String) = switch kind {
            case .highlight: ("Highlight", "Highlight")
            case .underline: ("Underline", "Underline")
            case .strikeout: ("StrikeOut", "Strikethrough")
            case .note, .ink, .caret: throw WriterError.unsupportedKind
            }
            let nonEmpty = selection.pages.filter { !$0.quads.isEmpty }
            let baseNM = UUID().uuidString.uppercased()
            let apColor = Self.apColor(for: color)
            for ps in nonEmpty {
                let rect = PDFAppearanceGenerator.boundingRect(for: ps.quads)
                let quads: [PDFObject] = ps.quads.flatMap { $0.points.flatMap { [.real(Double($0.x)), .real(Double($0.y))] } }
                let nm = nonEmpty.count > 1 ? "\(baseNM)-\(ps.pageIndex)" : baseNM
                try appendAnnotation(
                    pageIndex: ps.pageIndex, subtype: subtype, subject: subject, flags: 4, rect: rect,
                    nm: nm, contents: contents, author: author, color: color, createdAt: createdAt,
                    extra: ["QuadPoints": .array(quads)],
                    appearance: PDFAppearanceGenerator.markupStream(subtype: subtype, quads: ps.quads, rect: rect, color: apColor),
                    session: &s
                )
            }

        case let .createNote(loc, contents, author, color, createdAt):
            try appendAnnotation(
                pageIndex: loc.pageIndex, subtype: "Text", subject: "Sticky Note", flags: 28,
                rect: CGRect(x: loc.point.x - 10, y: loc.point.y - 10, width: 20, height: 20),
                nm: UUID().uuidString.uppercased(), contents: contents, author: author, color: color, createdAt: createdAt,
                extra: ["Name": .name("Comment"), "Open": .bool(false)],
                appearance: PDFAppearanceGenerator.noteStream(color: Self.apColor(for: color)),
                session: &s
            )

        case let .createCaret(loc, contents, author, color, createdAt):
            try appendAnnotation(
                pageIndex: loc.pageIndex, subtype: "Caret", subject: "InsertedText", flags: 4,
                rect: CGRect(x: loc.point.x - 4.4235, y: loc.point.y - 3.6045, width: 8.847, height: 7.209),
                nm: UUID().uuidString.uppercased(), contents: contents, author: author, color: color, createdAt: createdAt,
                extra: [:],
                appearance: PDFAppearanceGenerator.caretStream(color: Self.apColor(for: color)),
                session: &s
            )

        case let .createInk(pageIndex, strokes, strokeWidth, contents, author, color, createdAt):
            let validStrokes = strokes.filter { !$0.isEmpty }
            guard !validStrokes.isEmpty, let rect = Annotation.computeInkBounds(validStrokes, strokeWidth: strokeWidth) else {
                throw WriterError.emptySelection
            }
            let width = max(0.5, strokeWidth)
            let inkList: [PDFObject] = validStrokes.map { stroke in
                .array(stroke.flatMap { [.real(Double($0.x)), .real(Double($0.y))] })
            }
            try appendAnnotation(
                pageIndex: pageIndex, subtype: "Ink", subject: "Pencil", flags: 4,
                rect: rect,
                nm: UUID().uuidString.uppercased(), contents: contents, author: author, color: color, createdAt: createdAt,
                extra: ["InkList": .array(inkList), "BS": .dict(["W": .real(Double(width))])],
                appearance: PDFAppearanceGenerator.inkStream(strokes: validStrokes, strokeWidth: width, rect: rect, color: Self.apColor(for: color)),
                session: &s
            )

        case let .update(sourceID, contents, author, color, modifiedAt):
            let found = try resolveAnnotation(sourceID: sourceID, session: s)
            var dict = found.dict
            dict["Contents"] = .string(PDFTextString.encode(normalized(contents)))
            dict["T"] = .string(PDFTextString.encode(normalized(author)))
            dict["M"] = .string(PDFTextString.encode(PDFDate.format(modifiedAt)))
            if let color {
                let existingOpacity = s.writer.resolve(dict["CA"])?.realValue ?? 1.0
                let opacity = color.alpha > 0 ? Double(color.alpha) : (existingOpacity > 0 ? existingOpacity : 1.0)
                let apMatches = dict["AP"] != nil && appearanceColorMatches(in: dict, color: color, opacity: opacity, writer: s.writer)
                dict["C"] = colorArray(color)
                dict["CA"] = .real(opacity)
                if !apMatches, let ap = regeneratedAppearance(for: dict, color: Self.apColor(for: color, opacity: opacity), writer: s.writer) {
                    let ref = s.writer.allocateObject(ap)
                    dict["AP"] = .dict(["N": .indirectRef(objNum: ref.objNum, genNum: ref.genNum)])
                }
            }
            s.writer.setObject(.dict(dict), number: found.objNum, generation: found.genNum)

        case let .move(sourceID, rect, modifiedAt):
            let found = try resolveAnnotation(sourceID: sourceID, session: s)
            var dict = found.dict
            dict["Rect"] = rectArray(rect)
            dict["M"] = .string(PDFTextString.encode(PDFDate.format(modifiedAt)))
            s.writer.setObject(.dict(dict), number: found.objNum, generation: found.genNum)

        case let .delete(sourceID):
            guard let objNum = Self.parseObjectNumber(from: sourceID), !s.deleted.contains(objNum),
                  let found = s.writer.findAnnotationWithPage(objNum: objNum, pages: s.pages, lazyIndex: &s.lazyIndex) else {
                throw WriterError.annotationNotFound(sourceID)
            }
            s.writer.removeAnnot(objNum: found.objNum, from: found.page)
            s.deleted.insert(found.objNum)
            s.lazyIndex?.removeValue(forKey: found.objNum)
        }
    }

    private func appendAnnotation(
        pageIndex: Int, subtype: String, subject: String, flags: Int64, rect: CGRect,
        nm: String, contents: String, author: String, color: Annotation.Color, createdAt: Date,
        extra: [String: PDFObject], appearance: PDFObject?, session s: inout Session
    ) throws {
        guard s.pages.indices.contains(pageIndex) else { throw WriterError.pageIndexOutOfRange(pageIndex) }
        let page = s.pages[pageIndex]
        let dateStr = PDFDate.format(createdAt)
        let opacity = color.alpha > 0 ? Double(color.alpha) : 1.0
        var dict: [String: PDFObject] = [
            "Type": .name("Annot"), "Subtype": .name(subtype), "Rect": rectArray(rect),
            "P": .indirectRef(objNum: page.pageObjNum, genNum: page.pageGenNum), "F": .int(flags),
            "Subj": .string(PDFTextString.encode(subject)), "NM": .string(PDFTextString.encode(nm)),
            "T": .string(PDFTextString.encode(normalized(author))), "Contents": .string(PDFTextString.encode(normalized(contents))),
            "C": colorArray(color), "CA": .real(opacity),
            "CreationDate": .string(PDFTextString.encode(dateStr)), "M": .string(PDFTextString.encode(dateStr)),
        ]
        for (k, v) in extra { dict[k] = v }
        if let appearance {
            let ref = s.writer.allocateObject(appearance)
            dict["AP"] = .dict(["N": .indirectRef(objNum: ref.objNum, genNum: ref.genNum)])
        }
        let annotRef = s.writer.allocateObject(.dict(dict))
        s.writer.appendAnnot(annotRef, to: page)
        if s.lazyIndex != nil { s.lazyIndex?[annotRef.objNum] = (page, annotRef.genNum) }
    }

    private func resolveAnnotation(sourceID: String, session s: Session) throws -> (objNum: Int, genNum: Int, dict: [String: PDFObject]) {
        guard let objNum = Self.parseObjectNumber(from: sourceID), !s.deleted.contains(objNum) else {
            throw WriterError.annotationNotFound(sourceID)
        }
        if let idx = s.lazyIndex, let found = s.writer.findAnnotation(objNum: objNum, in: idx) {
            return (found.objNum, found.genNum, found.dict)
        }
        if let direct = s.writer.findAnnotationDirect(objNum: objNum) { return direct }
        throw WriterError.annotationNotFound(sourceID)
    }

    // MARK: - Appearance & Formatting Helpers

    private func appearanceColorMatches(in dict: [String: PDFObject], color: Annotation.Color, opacity: Double, writer: PDFIncrementalWriter) -> Bool {
        guard writer.resolve(dict["AP"])?.dictValue?["N"] != nil,
              let comps = writer.resolve(dict["C"])?.arrayValue, comps.count == 3,
              let r = writer.resolve(comps[0])?.realValue,
              let g = writer.resolve(comps[1])?.realValue,
              let b = writer.resolve(comps[2])?.realValue else { return false }
        let existingOpacity = writer.resolve(dict["CA"])?.realValue ?? 1.0
        return abs(r - Double(color.red)) < 1e-4 && abs(g - Double(color.green)) < 1e-4
            && abs(b - Double(color.blue)) < 1e-4 && abs(existingOpacity - opacity) < 1e-4
    }

    private func regeneratedAppearance(for dict: [String: PDFObject], color: PDFAppearanceGenerator.Color, writer: PDFIncrementalWriter) -> PDFObject? {
        guard let subtype = writer.resolve(dict["Subtype"])?.nameValue else { return nil }
        switch subtype {
        case "Highlight", "Underline", "StrikeOut":
            let nums = (writer.resolve(dict["QuadPoints"])?.arrayValue ?? []).compactMap { writer.resolve($0)?.realValue }
            let quads = stride(from: 0, through: nums.count - 8, by: 8).map { b in
                PDFMarkupQuad(topLeft: CGPoint(x: nums[b], y: nums[b + 1]), topRight: CGPoint(x: nums[b + 2], y: nums[b + 3]),
                              bottomLeft: CGPoint(x: nums[b + 4], y: nums[b + 5]), bottomRight: CGPoint(x: nums[b + 6], y: nums[b + 7]))
            }
            guard !quads.isEmpty else { return nil }
            let rect = writer.resolve(dict["Rect"])?.cgRectValue ?? PDFAppearanceGenerator.boundingRect(for: quads)
            return PDFAppearanceGenerator.markupStream(subtype: subtype, quads: quads, rect: rect, color: color)
        case "Text": return PDFAppearanceGenerator.noteStream(color: color)
        case "Caret": return PDFAppearanceGenerator.caretStream(color: color)
        default: return nil
        }
    }

    static func parseObjectNumber(from sourceID: String) -> Int? {
        let token = sourceID.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").first
        guard let num = token.flatMap({ Int($0) }), num > 0 else { return nil }
        return num
    }

    private static func apColor(for c: Annotation.Color, opacity: Double? = nil) -> PDFAppearanceGenerator.Color {
        .init(red: Double(c.red), green: Double(c.green), blue: Double(c.blue), opacity: opacity ?? (c.alpha > 0 ? Double(c.alpha) : 1.0))
    }

    private func normalized(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func rectArray(_ r: CGRect) -> PDFObject { .array([.real(Double(r.minX)), .real(Double(r.minY)), .real(Double(r.maxX)), .real(Double(r.maxY))]) }
    private func colorArray(_ c: Annotation.Color) -> PDFObject { .array([.real(Double(c.red)), .real(Double(c.green)), .real(Double(c.blue))]) }
}
