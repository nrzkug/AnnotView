import Foundation

protocol PDFDisplayDocumentPreparing: Sendable {
    func displayData(for documentURL: URL) async throws -> Data
}

/// Strips non-link annotations via an in-memory incremental update and returns PDF bytes.
actor SwiftPDFDisplayDocumentPreparer: PDFDisplayDocumentPreparing {
    private let storeCache: PDFDocumentStoreCache

    init(storeCache: PDFDocumentStoreCache = .shared) { self.storeCache = storeCache }

    func displayData(for documentURL: URL) async throws -> Data {
        try stripAnnotations(in: try await storeCache.store(for: documentURL))
    }

    func stripAnnotations(in store: PDFDocumentStore) throws -> Data {
        let writer = PDFIncrementalWriter(store: store)
        for page in store.pages() {
            let existing = writer.pageAnnots(for: page)
            guard !existing.isEmpty else { continue }
            let links = existing.filter {
                store.resolve($0)?.dictValue.flatMap { store.resolve($0["Subtype"])?.nameValue } == "Link"
            }
            if links.count != existing.count { writer.setPageAnnots(links, for: page) }
        }
        let data = writer.buildData()
        guard !data.isEmpty else { throw PDFIncrementalWriter.WriterError.emptyOutput }
        return data
    }
}
