import Foundation

/// Pure-Swift PDF annotation review-status writer using incremental updates.
actor SwiftPDFAnnotationStatusWriter: AnnotationStatusUpdating {
    private let storeCache: PDFDocumentStoreCache

    init(storeCache: PDFDocumentStoreCache = .shared) {
        self.storeCache = storeCache
    }

    enum StatusWriterError: LocalizedError {
        case annotationNotFound(String)

        var errorDescription: String? {
            switch self {
            case .annotationNotFound(let sourceID):
                "Annotation object \(sourceID) was not found."
            }
        }
    }

    func updateStatuses(
        in documentURL: URL,
        updates: [AnnotationStatusUpdate]
    ) async throws {
        guard !updates.isEmpty else { return }

        let store = try await storeCache.store(for: documentURL)
        let writer = PDFIncrementalWriter(store: store)
        let annotIndex = writer.annotationIndex(for: store.pages())

        for update in updates {
            guard let targetObjNum = SwiftPDFAnnotationWriter.parseObjectNumber(from: update.sourceID),
                  let found = writer.findAnnotation(objNum: targetObjNum, in: annotIndex) else {
                throw StatusWriterError.annotationNotFound(update.sourceID)
            }

            var dict = found.dict
            dict["StateModel"] = .name(update.status.stateModel)
            dict["State"] = .name(update.status.pdfStateName)
            writer.setObject(.dict(dict), number: found.objNum, generation: found.genNum)
        }

        let suffix = try writer.saveIncrementally(to: documentURL)
        if !suffix.isEmpty {
            await storeCache.update(appending: suffix, to: store, for: documentURL)
        }
    }
}
