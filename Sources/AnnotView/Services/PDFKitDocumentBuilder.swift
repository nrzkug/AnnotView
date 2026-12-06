import Foundation
import PDFKit

struct LoadedPDFDocument: @unchecked Sendable {
    let document: PDFDocument
    let outlineItems: [DocumentOutlineItem]
}

@MainActor
protocol PDFDocumentBuilding {
    func build(from data: Data) -> LoadedPDFDocument?
    func build(from url: URL) -> LoadedPDFDocument?
    func load(from data: Data) async -> LoadedPDFDocument?
    func load(from url: URL) async -> LoadedPDFDocument?
}

extension PDFDocumentBuilding {
    func build(from url: URL) -> LoadedPDFDocument? { (try? Data(contentsOf: url)).flatMap { build(from: $0) } }
    func load(from data: Data) async -> LoadedPDFDocument? { build(from: data) }
    func load(from url: URL) async -> LoadedPDFDocument? { build(from: url) }
}

@MainActor
struct PDFKitDocumentBuilder: PDFDocumentBuilding {
    nonisolated static let eagerPreparePageLimit = 12

    func build(from data: Data) -> LoadedPDFDocument? { Self.finish(PDFDocument(data: data)) }
    func build(from url: URL) -> LoadedPDFDocument? { Self.finish(PDFDocument(url: url)) }
    func load(from data: Data) async -> LoadedPDFDocument? { await Task.detached(priority: .userInitiated) { Self.finish(PDFDocument(data: data)) }.value }
    func load(from url: URL) async -> LoadedPDFDocument? { await Task.detached(priority: .userInitiated) { Self.finish(PDFDocument(url: url)) }.value }

    nonisolated private static func finish(_ document: PDFDocument?) -> LoadedPDFDocument? {
        guard let document else { return nil }
        for i in 0..<min(document.pageCount, eagerPreparePageLimit) {
            if let page = document.page(at: i) { preparePage(page) }
        }
        return LoadedPDFDocument(document: document, outlineItems: document.outlineRoot.map { makeChildren($0, in: document) } ?? [])
    }

    nonisolated static func preparePage(_ page: PDFPage) {
        guard page.displaysAnnotations else { return }
        if pageMayHaveAnnotations(page) {
            for a in page.annotations where a.type != "Link" { page.removeAnnotation(a) }
        }
        page.displaysAnnotations = false
    }

    nonisolated private static func pageMayHaveAnnotations(_ page: PDFPage) -> Bool {
        guard let pageDict = page.pageRef?.dictionary else { return true }
        var obj: CGPDFObjectRef?
        guard CGPDFDictionaryGetObject(pageDict, "Annots", &obj) else { return false }
        var arr: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(pageDict, "Annots", &arr), let arr, CGPDFArrayGetCount(arr) == 0 { return false }
        return true
    }

    nonisolated private static func makeChildren(_ outline: PDFOutline, in doc: PDFDocument) -> [DocumentOutlineItem] {
        (0..<outline.numberOfChildren).compactMap { i -> DocumentOutlineItem? in
            guard let child = outline.child(at: i) else { return nil }
            let trimmed = child.label?.trimmingCharacters(in: .whitespacesAndNewlines)
            return DocumentOutlineItem(
                title: (trimmed?.isEmpty == false ? trimmed : nil) ?? "Untitled",
                pageIndex: child.destination?.page.flatMap(doc.validPageIndex(for:)),
                children: makeChildren(child, in: doc)
            )
        }
    }
}

extension PDFDocument {
    nonisolated func validPageIndex(for page: PDFPage) -> Int? {
        let idx = index(for: page)
        return (idx != NSNotFound && idx >= 0 && idx < pageCount) ? idx : nil
    }
}
