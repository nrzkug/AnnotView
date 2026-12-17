import Darwin
import Foundation
import os

/// Appends PDF Incremental Updates (ISO 32000-1 §7.5.6) to an existing `PDFDocumentStore`.
final class PDFIncrementalWriter {
    enum WriterError: LocalizedError {
        case emptyOutput
        var errorDescription: String? { "Incremental PDF writer produced empty output." }
    }

    struct IndexedAnnotation {
        let page: PDFPageRecord
        let objNum: Int
        let genNum: Int
        let dict: [String: PDFObject]
    }

    private typealias WrittenEntry = (objNum: Int, genNum: Int, offset: Int)

    let store: PDFDocumentStore
    private var nextObjNum: Int
    private var updatedObjects: [Int: (genNum: Int, object: PDFObject)] = [:]
    private static let tempFileCounter = OSAllocatedUnfairLock(initialState: UInt64(0))

    init(store: PDFDocumentStore) {
        self.store = store
        self.nextObjNum = max(1, max(store.maxObjectNumber + 1, store.trailer["Size"]?.intValue ?? 0))
    }

    // MARK: - Object Allocation & Lookup

    @discardableResult
    func allocateObject(_ object: PDFObject) -> PDFIndirectRef {
        let objNum = nextObjNum
        nextObjNum += 1
        updatedObjects[objNum] = (0, object)
        return PDFIndirectRef(objNum: objNum)
    }

    func setObject(_ object: PDFObject, number objNum: Int, generation genNum: Int = 0) {
        updatedObjects[objNum] = (genNum, object)
        if objNum >= nextObjNum { nextObjNum = objNum + 1 }
    }

    func currentObject(number objNum: Int, generation genNum: Int = 0) -> PDFObject? {
        updatedObjects[objNum]?.object ?? store.object(number: objNum, generation: genNum)
    }

    func resolve(_ object: PDFObject?) -> PDFObject? {
        var current = object
        for _ in 0..<32 {
            guard case let .indirectRef(objNum, genNum) = current else { break }
            current = currentObject(number: objNum, generation: genNum)
        }
        return current
    }

    // MARK: - Page /Annots Helpers

    func pageAnnots(for page: PDFPageRecord) -> [PDFObject] {
        guard let annotsEntry = currentObject(number: page.pageObjNum, generation: page.pageGenNum)?.dictValue?["Annots"] else {
            return []
        }
        return resolve(annotsEntry)?.arrayValue ?? []
    }

    func setPageAnnots(_ annots: [PDFObject], for page: PDFPageRecord) {
        var pageDict = currentObject(number: page.pageObjNum, generation: page.pageGenNum)?.dictValue ?? page.pageDict
        if case let .indirectRef(annotsObjNum, annotsGenNum) = pageDict["Annots"] {
            setObject(.array(annots), number: annotsObjNum, generation: annotsGenNum)
            if annots.isEmpty {
                pageDict.removeValue(forKey: "Annots")
                setObject(.dict(pageDict), number: page.pageObjNum, generation: page.pageGenNum)
            }
        } else {
            pageDict["Annots"] = annots.isEmpty ? nil : .array(annots)
            setObject(.dict(pageDict), number: page.pageObjNum, generation: page.pageGenNum)
        }
    }

    func appendAnnot(_ ref: PDFIndirectRef, to page: PDFPageRecord) {
        var annots = pageAnnots(for: page)
        annots.append(.indirectRef(objNum: ref.objNum, genNum: ref.genNum))
        setPageAnnots(annots, for: page)
    }

    func annotationIndex(for pages: [PDFPageRecord]) -> [Int: (page: PDFPageRecord, genNum: Int)] {
        var index: [Int: (page: PDFPageRecord, genNum: Int)] = [:]
        for page in pages {
            for case let .indirectRef(objNum, genNum) in pageAnnots(for: page) where index[objNum] == nil {
                index[objNum] = (page, genNum)
            }
        }
        return index
    }

    func findAnnotation(objNum: Int, in index: [Int: (page: PDFPageRecord, genNum: Int)]) -> IndexedAnnotation? {
        guard let entry = index[objNum],
              let dict = currentObject(number: objNum, generation: entry.genNum)?.dictValue else { return nil }
        return IndexedAnnotation(page: entry.page, objNum: objNum, genNum: entry.genNum, dict: dict)
    }

    func findAnnotationDirect(objNum: Int) -> (objNum: Int, genNum: Int, dict: [String: PDFObject])? {
        guard objNum > 0 else { return nil }
        let genNum = updatedObjects[objNum]?.genNum ?? store.generationNumber(forObjNum: objNum)
        guard let dict = currentObject(number: objNum, generation: genNum)?.dictValue,
              dict["Subtype"] != nil || dict["Type"]?.nameValue == "Annot" else { return nil }
        return (objNum, genNum, dict)
    }

    func findAnnotationWithPage(
        objNum: Int, pages: [PDFPageRecord], lazyIndex: inout [Int: (page: PDFPageRecord, genNum: Int)]?
    ) -> IndexedAnnotation? {
        if let index = lazyIndex { return findAnnotation(objNum: objNum, in: index) }
        if let direct = findAnnotationDirect(objNum: objNum),
           let pageObjNum = direct.dict["P"]?.indirectRefValue?.objNum,
           let page = store.page(forObjNum: pageObjNum),
           let gen = pageAnnots(for: page).compactMap(\.indirectRefValue).first(where: { $0.objNum == objNum })?.genNum {
            return IndexedAnnotation(page: page, objNum: objNum, genNum: gen, dict: direct.dict)
        }
        let built = annotationIndex(for: pages)
        lazyIndex = built
        return findAnnotation(objNum: objNum, in: built)
    }

    @discardableResult
    func removeAnnot(objNum: Int, from page: PDFPageRecord) -> Bool {
        var annots = pageAnnots(for: page)
        let before = annots.count
        annots.removeAll { $0.indirectRefValue?.objNum == objNum }
        guard annots.count != before else { return false }
        setPageAnnots(annots, for: page)
        return true
    }

    // MARK: - Build & Save Incremental PDF

    func buildIncrementalSuffix() -> Data {
        guard !updatedObjects.isEmpty else { return Data() }
        let baseCount = store.byteCount, headerOffset = store.pdfHeaderOffset
        var suffix = Data()
        if let last = store.lastByte, last != 0x0A && last != 0x0D { suffix.append(0x0A) }

        var written: [WrittenEntry] = []
        written.reserveCapacity(updatedObjects.count + 1)
        for objNum in updatedObjects.keys.sorted() {
            guard let entry = updatedObjects[objNum] else { continue }
            written.append((objNum, entry.genNum, (baseCount + suffix.count) - headerOffset))
            let prepared: PDFObject
            if let handler = store.securityHandler {
                prepared = entry.object.mappingCrypt(
                    mapString: { handler.encryptString($0, objNum: objNum, genNum: entry.genNum) },
                    mapStream: { _, data in handler.encryptStream(data, objNum: objNum, genNum: entry.genNum) }
                )
            } else {
                prepared = entry.object
            }
            suffix.append(PDFSerializer.serializeIndirectObject(objNum: objNum, genNum: entry.genNum, object: prepared))
            if suffix.last != 0x0A { suffix.append(0x0A) }
        }

        let xrefOffset = (baseCount + suffix.count) - headerOffset
        if store.usesXRefStreams {
            appendXRefStream(to: &suffix, xrefOffset: xrefOffset, entries: written)
        } else {
            appendClassicXRef(to: &suffix, entries: written)
        }
        suffix.append(contentsOf: "startxref\n\(xrefOffset)\n%%EOF\n".utf8)
        return suffix
    }

    func buildData() -> Data {
        let suffix = buildIncrementalSuffix()
        let baseData = store.rawData
        guard !suffix.isEmpty else { return baseData }
        var output = Data(capacity: baseData.count + suffix.count)
        output.append(baseData)
        output.append(suffix)
        return output
    }

    @discardableResult
    func saveIncrementally(to destinationURL: URL) throws -> Data {
        let suffix = buildIncrementalSuffix()
        guard !suffix.isEmpty else { return Data() }

        let target = destinationURL.resolvingSymlinksInPath()
        let targetPath = target.path
        var st = Darwin.stat()
        if stat(targetPath, &st) == 0, Int64(st.st_size) == Int64(store.byteCount) {
            let seq = Self.tempFileCounter.withLock { $0 &+= 1; return $0 }
            let tempPath = "\(target.deletingLastPathComponent().path)/.annota-tmp-\(getpid())-\(seq).pdf"
            if clonefile(targetPath, tempPath, 0) == 0 {
                let fd = Darwin.open(tempPath, O_WRONLY | O_APPEND)
                if fd >= 0 {
                    var ok = true
                    suffix.withUnsafeBytes { buf in
                        guard let base = buf.baseAddress else { return }
                        var off = 0
                        while off < buf.count {
                            let n = Darwin.write(fd, base.advanced(by: off), buf.count - off)
                            if n > 0 { off += n } else if n < 0 && errno == EINTR { continue } else { ok = false; break }
                        }
                    }
                    let closed = Darwin.close(fd) == 0
                    var outStat = Darwin.stat()
                    if ok && closed && stat(tempPath, &outStat) == 0,
                       Int64(outStat.st_size) == Int64(store.byteCount + suffix.count),
                       Darwin.rename(tempPath, targetPath) == 0 {
                        return suffix
                    }
                }
                _ = Darwin.unlink(tempPath)
            }
        }
        try Self.saveAtomically(buildData(), to: destinationURL)
        return suffix
    }

    static func saveAtomically(_ data: Data, to destinationURL: URL) throws {
        guard !data.isEmpty else { throw WriterError.emptyOutput }
        try data.write(to: destinationURL.resolvingSymlinksInPath(), options: .atomic)
    }

    // MARK: - XRef Table & Stream

    private func baseTrailerDict(size: Int) -> [String: PDFObject] {
        var dict: [String: PDFObject] = ["Size": .int(Int64(size))]
        for key in ["Root", "Info", "ID", "Encrypt"] {
            if let value = store.trailer[key] { dict[key] = value }
        }
        if store.lastStartXRef > 0 { dict["Prev"] = .int(Int64(store.lastStartXRef)) }
        return dict
    }

    private func appendClassicXRef(to output: inout Data, entries: [WrittenEntry]) {
        output.append(contentsOf: "xref\n".utf8)
        var line: [UInt8] = Array(repeating: 0x20, count: 20)
        line[17] = 0x6E // 'n'
        line[18] = 0x20
        line[19] = 0x0A
        for sub in groupIntoSubsections(entries) {
            guard let first = sub.first else { continue }
            output.append(contentsOf: "\(first.objNum) \(sub.count)\n".utf8)
            for e in sub {
                var off = max(0, e.offset)
                for i in stride(from: 9, through: 0, by: -1) { line[i] = UInt8(0x30 &+ (off % 10)); off /= 10 }
                var gen = max(0, e.genNum)
                for i in stride(from: 15, through: 11, by: -1) { line[i] = UInt8(0x30 &+ (gen % 10)); gen /= 10 }
                output.append(contentsOf: line)
            }
        }
        let size = max(store.trailer["Size"]?.intValue ?? 0, max(nextObjNum, (entries.map(\.objNum).max() ?? 0) + 1))
        output.append(contentsOf: "trailer\n".utf8)
        output.append(PDFSerializer.serialize(.dict(baseTrailerDict(size: size))))
        output.append(0x0A)
    }

    private func appendXRefStream(to output: inout Data, xrefOffset: Int, entries: [WrittenEntry]) {
        let xrefObjNum = nextObjNum
        let all = (entries + [(xrefObjNum, 0, xrefOffset)]).sorted { $0.objNum < $1.objNum }
        let offsetWidth = (all.map(\.offset).max() ?? 0) > 0xFFFF_FFFF ? 8 : 4
        var indexArray: [PDFObject] = []
        var streamData = Data(capacity: all.count * (offsetWidth + 3))

        for sub in groupIntoSubsections(all) {
            guard let first = sub.first else { continue }
            indexArray += [.int(Int64(first.objNum)), .int(Int64(sub.count))]
            for e in sub {
                streamData.append(1)
                for s in stride(from: (offsetWidth - 1) * 8, through: 0, by: -8) { streamData.append(UInt8((UInt64(e.offset) >> s) & 0xFF)) }
                streamData.append(contentsOf: [UInt8((e.genNum >> 8) & 0xFF), UInt8(e.genNum & 0xFF)])
            }
        }

        let size = max(store.trailer["Size"]?.intValue ?? 0, xrefObjNum + 1)
        var dict = baseTrailerDict(size: size)
        dict["Type"] = .name("XRef")
        dict["W"] = .array([.int(1), .int(Int64(offsetWidth)), .int(2)])
        dict["Index"] = .array(indexArray)
        dict["Length"] = .int(Int64(streamData.count))

        output.append(PDFSerializer.serializeIndirectObject(objNum: xrefObjNum, genNum: 0, object: .stream(dict: dict, data: streamData)))
        if output.last != 0x0A { output.append(0x0A) }
    }

    private func groupIntoSubsections(_ entries: [WrittenEntry]) -> [[WrittenEntry]] {
        var result: [[WrittenEntry]] = []
        for entry in entries {
            if let last = result.last?.last, entry.objNum == last.objNum + 1 {
                result[result.count - 1].append(entry)
            } else {
                result.append([entry])
            }
        }
        return result
    }
}
