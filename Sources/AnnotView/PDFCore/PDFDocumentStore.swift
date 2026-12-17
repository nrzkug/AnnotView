import CoreGraphics
import Foundation
import os

struct PDFPageRecord: Sendable {
    let pageIndex, pageObjNum, pageGenNum: Int
    let pageDict: [String: PDFObject]
    let mediaBox, cropBox: CGRect
    let rotation: Int // normalized 0, 90, 180, 270
}

/// Compact 16-byte packed xref entry: `kind`: 0 = absent, 1 = free, 2 = inUse, 3 = compressed.
private struct PDFXRefEntry: Sendable {
    var field1: Int64
    var field2: UInt32
    var kind: UInt8

    static let absent = PDFXRefEntry(field1: 0, field2: 0, kind: 0)
    var isPresent: Bool { kind != 0 }
    var isFree: Bool { kind == 1 }

    static func free(_ nextFree: Int, gen: Int) -> Self { .init(field1: Int64(nextFree), field2: UInt32(clamping: gen), kind: 1) }
    static func inUse(_ offset: Int, gen: Int) -> Self { .init(field1: Int64(offset), field2: UInt32(clamping: gen), kind: 2) }
    static func compressed(_ stm: Int, idx: Int) -> Self { .init(field1: Int64(stm), field2: UInt32(clamping: idx), kind: 3) }
}

/// Pure-Swift PDF document parser & random-access COS object store.
final class PDFDocumentStore: @unchecked Sendable {
    var rawData: Data {
        if segments.count == 1 { return segments[0] }
        var combined = Data(capacity: byteCount)
        for seg in segments { combined.append(seg) }
        return combined
    }

    let byteCount: Int
    var segmentCount: Int { segments.count }
    var isEncrypted: Bool { securityHandler != nil }
    let lastByte: UInt8?
    let pdfHeaderOffset, maxObjectNumber, lastStartXRef: Int
    let trailer: [String: PDFObject]
    let usesXRefStreams: Bool
    let securityHandler: PDFSecurityHandler?
    let encryptObjNum: Int?

    private static let maxDenseTableSize = 262_144

    private struct ParsedObjectStream {
        let decoded: Data
        let first: Int
        let offsets: [Int: Int]
    }

    private struct CacheState {
        var objects: [Int: PDFObject] = [:]
        var objStmCache: [Int: ParsedObjectStream] = [:]
        var cachedPages: [PDFPageRecord]?
        var cachedPageIndexByObjNum: [Int: Int] = [:]
        var cachedPageTreeNodeObjNums: Set<Int> = []
    }

    private let segments: [Data]
    private let segmentStartOffsets: [Int]
    private let denseXRef: [PDFXRefEntry]
    private let sparseXRef: [Int: PDFXRefEntry]
    private let cacheLock: OSAllocatedUnfairLock<CacheState>

    convenience init(url: URL, password: String = "") throws {
        try self.init(data: try Data(contentsOf: url, options: .mappedIfSafe), password: password)
    }

    private static let pdfHeaderBytes: [UInt8] = Array("%PDF-".utf8)

    init(data: Data, password: String = "") throws {
        let headerOffset: Int
        if data.count >= 5,
           data.withUnsafeBytes({ raw in
               guard let b = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
               return b[0] == 0x25 && b[1] == 0x50 && b[2] == 0x44 && b[3] == 0x46 && b[4] == 0x2D
           }) {
            headerOffset = 0
        } else if let found = PDFLexer.indexOf(Self.pdfHeaderBytes, in: data, from: 0) {
            headerOffset = found
        } else {
            throw PDFCoreError.invalidPDF("Missing %PDF- header")
        }
        (segments, segmentStartOffsets, byteCount, lastByte, pdfHeaderOffset) = ([data], [0], data.count, data.last, headerOffset)

        var parsedXRef: [Int: PDFXRefEntry] = [:]
        var parsedTrailer: [String: PDFObject] = [:]
        var detectedXRefStreams = false
        var detectedStartXRef = 0

        if let startXRef = Self.findStartXRef(in: data) {
            detectedStartXRef = startXRef
            let ok = Self.parseXRefChain(in: data, headerOffset: headerOffset, initialOffset: startXRef,
                                         xrefTable: &parsedXRef, trailer: &parsedTrailer, usesXRefStreams: &detectedXRefStreams)
            if !ok || parsedTrailer["Root"] == nil {
                Self.repairXRef(in: data, headerOffset: headerOffset, xrefTable: &parsedXRef, trailer: &parsedTrailer)
            }
        } else {
            Self.repairXRef(in: data, headerOffset: headerOffset, xrefTable: &parsedXRef, trailer: &parsedTrailer)
        }

        guard !parsedXRef.isEmpty else { throw PDFCoreError.invalidXRef("No objects found in PDF") }

        let maxObj = max(parsedXRef.keys.max() ?? 0, max(0, (parsedTrailer["Size"]?.intValue ?? 0) - 1))
        var dense = [PDFXRefEntry](repeating: .absent, count: min(maxObj + 1, Self.maxDenseTableSize))
        var sparse: [Int: PDFXRefEntry] = [:]
        Self.mergeXRef(parsedXRef, dense: &dense, sparse: &sparse)

        (denseXRef, sparseXRef, trailer, usesXRefStreams, lastStartXRef, maxObjectNumber) =
            (dense, sparse, parsedTrailer, detectedXRefStreams, detectedStartXRef, maxObj)
        cacheLock = OSAllocatedUnfairLock(initialState: CacheState())

        if let encryptRef = parsedTrailer["Encrypt"] {
            encryptObjNum = encryptRef.indirectRefValue?.objNum
            guard let rawEncryptDict = Self.readRaw(encryptRef, in: data, headerOffset: headerOffset, xref: parsedXRef)?.dictValue else {
                throw PDFCoreError.encryptionError("Unable to resolve /Encrypt dictionary")
            }
            let resolvedEncrypt = Self.resolveDictRaw(rawEncryptDict, in: data, headerOffset: headerOffset, xref: parsedXRef, depth: 0)
            let fileIDData = parsedTrailer["ID"]
                .flatMap { Self.readRaw($0, in: data, headerOffset: headerOffset, xref: parsedXRef)?.arrayValue?.first?.stringData }
            securityHandler = try PDFSecurityHandler(encryptDict: resolvedEncrypt, fileID: fileIDData, password: password)
        } else {
            (encryptObjNum, securityHandler) = (nil, nil)
        }
    }

    /// Incrementally appends `suffix` onto `base` without copying base segments.
    init?(appending suffix: Data, to base: PDFDocumentStore) {
        guard !suffix.isEmpty, let newStartXRef = Self.findStartXRef(in: suffix) else { return nil }
        let baseCount = base.byteCount
        let filePos = base.pdfHeaderOffset + newStartXRef
        guard filePos >= baseCount, filePos < baseCount + suffix.count else { return nil }

        var sectionEntries: [Int: PDFXRefEntry] = [:]
        var sectionTrailer: [String: PDFObject] = [:]
        guard let isStream = Self.parseXRefSection(in: suffix, filePos: filePos - baseCount,
                                                   entries: &sectionEntries, trailer: &sectionTrailer) else { return nil }

        var mergedTrailer = base.trailer
        for (k, v) in sectionTrailer { mergedTrailer[k] = v }

        let nextMaxObj = max(base.maxObjectNumber, max(sectionEntries.keys.max() ?? 0, max(0, (mergedTrailer["Size"]?.intValue ?? 0) - 1)))
        let nextDenseCount = min(nextMaxObj + 1, Self.maxDenseTableSize)
        var nextDense = base.denseXRef
        if nextDense.count < nextDenseCount {
            nextDense.append(contentsOf: repeatElement(.absent, count: nextDenseCount - nextDense.count))
        }
        var nextSparse = base.sparseXRef
        Self.mergeXRef(sectionEntries, dense: &nextDense, sparse: &nextSparse)

        (segments, segmentStartOffsets) = (base.segments + [suffix], base.segmentStartOffsets + [baseCount])
        (byteCount, lastByte, pdfHeaderOffset) = (baseCount + suffix.count, suffix.last ?? base.lastByte, base.pdfHeaderOffset)
        (denseXRef, sparseXRef, trailer, usesXRefStreams, lastStartXRef, maxObjectNumber) =
            (nextDense, nextSparse, mergedTrailer, isStream, newStartXRef, nextMaxObj)
        (securityHandler, encryptObjNum) = (base.securityHandler, base.encryptObjNum)

        var state = base.cacheLock.withLock { $0 }
        let preservedPages = state.cachedPages
        let pageIdxMap = state.cachedPageIndexByObjNum
        let treeNodes = state.cachedPageTreeNodeObjNums
        state.cachedPages = nil; state.cachedPageIndexByObjNum = [:]; state.cachedPageTreeNodeObjNums = []
        for objNum in sectionEntries.keys {
            state.objects.removeValue(forKey: objNum)
            state.objStmCache.removeValue(forKey: objNum)
        }
        cacheLock = OSAllocatedUnfairLock(initialState: state)

        if var pages = preservedPages, !sectionEntries.keys.contains(where: { treeNodes.contains($0) }) {
            var valid = true
            for objNum in sectionEntries.keys {
                guard let idx = pageIdxMap[objNum] else { continue }
                let old = pages[idx]
                guard let dict = self.object(number: objNum, generation: old.pageGenNum)?.dictValue else { valid = false; break }
                pages[idx] = PDFPageRecord(
                    pageIndex: old.pageIndex, pageObjNum: old.pageObjNum, pageGenNum: old.pageGenNum, pageDict: dict,
                    mediaBox: self.resolveRect(dict["MediaBox"]) ?? old.mediaBox,
                    cropBox: self.resolveRect(dict["CropBox"]) ?? old.cropBox,
                    rotation: self.resolve(dict["Rotate"])?.intValue.map(Self.snapRotation) ?? old.rotation
                )
            }
            if valid {
                let finalPages = pages
                cacheLock.withLock {
                    $0.cachedPages = finalPages
                    $0.cachedPageIndexByObjNum = pageIdxMap
                    $0.cachedPageTreeNodeObjNums = treeNodes
                }
            }
        }
    }

    private static func mergeXRef(_ entries: [Int: PDFXRefEntry], dense: inout [PDFXRefEntry], sparse: inout [Int: PDFXRefEntry]) {
        for (objNum, entry) in entries {
            if objNum >= 0 && objNum < dense.count { dense[objNum] = entry } else { sparse[objNum] = entry }
        }
    }

    private static func snapRotation(_ rot: Int) -> Int { (((rot % 360) + 360) % 360 / 90) * 90 }

    @inline(__always)
    private func segmentLocation(for filePos: Int) -> (data: Data, localOffset: Int)? {
        guard filePos >= 0 && filePos < byteCount else { return nil }
        if segments.count == 1 { return (segments[0], filePos) }
        var lo = 0, hi = segments.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) >> 1
            if segmentStartOffsets[mid] <= filePos { lo = mid } else { hi = mid - 1 }
        }
        return (segments[lo], filePos - segmentStartOffsets[lo])
    }

    @inline(__always)
    private func xrefEntry(for objNum: Int) -> PDFXRefEntry? {
        if objNum >= 0 && objNum < denseXRef.count {
            let e = denseXRef[objNum]
            return e.isPresent ? e : nil
        }
        return sparseXRef[objNum]
    }

    // MARK: - Public Object Access

    func generationNumber(forObjNum objNum: Int) -> Int {
        guard let e = xrefEntry(for: objNum), e.kind == 1 || e.kind == 2 else { return 0 }
        return Int(e.field2)
    }

    func object(number objNum: Int, generation genNum: Int = 0) -> PDFObject? {
        loadObject(number: objNum, generation: genNum, depth: 0, cache: true)
    }

    func objectFastRead(number objNum: Int, generation genNum: Int = 0) -> PDFObject? {
        loadObject(number: objNum, generation: genNum, depth: 0, cache: false)
    }

    private func loadObject(number objNum: Int, generation genNum: Int, depth: Int, cache: Bool) -> PDFObject? {
        guard objNum > 0, depth < 16 else { return nil }
        if cache, let cached = cacheLock.withLock({ $0.objects[objNum] }) { return cached }
        guard let entry = xrefEntry(for: objNum) else { return nil }

        let result: PDFObject?
        switch entry.kind {
        case 2: // inUse
            guard let loc = segmentLocation(for: pdfHeaderOffset + Int(entry.field1)) else { return nil }
            let parsed = loc.data.withUnsafeBytes { raw -> (objNum: Int, genNum: Int, object: PDFObject)? in
                var lexer = PDFByteLexer(buffer: raw.bindMemory(to: UInt8.self), offset: loc.localOffset)
                return lexer.parseIndirectObject { self.resolve($0, depth: depth + 1)?.intValue }
            }
            guard let parsed else { return nil }
            let effectiveGen = genNum == 0 ? parsed.genNum : Int(entry.field2)
            result = decryptIfNeeded(parsed.object, objNum: objNum, genNum: effectiveGen)
        case 3: // compressed
            result = loadFromObjectStream(objStmNum: Int(entry.field1), targetObjNum: objNum, depth: depth + 1)
        default:
            result = nil
        }
        if cache, let result { cacheLock.withLock { $0.objects[objNum] = result } }
        return result
    }

    @inline(__always) func resolve(_ object: PDFObject?) -> PDFObject? { resolve(object, depth: 0) }

    private func resolve(_ object: PDFObject?, depth: Int) -> PDFObject? {
        guard case .indirectRef(let firstObj, let firstGen) = object else { return object }
        var current = loadObject(number: firstObj, generation: firstGen, depth: depth, cache: true)
        guard case .indirectRef = current else { return current }
        var visited: Set<Int> = [firstObj]
        while case .indirectRef(let objNum, let genNum) = current {
            guard visited.insert(objNum).inserted else { return nil }
            current = loadObject(number: objNum, generation: genNum, depth: depth, cache: true)
        }
        return current
    }

    func decodedStreamData(for object: PDFObject) throws -> Data {
        guard let resolved = resolve(object), case .stream(let dict, let data) = resolved else {
            throw PDFCoreError.invalidObject("Expected stream object")
        }
        return try PDFStreamFilter.decode(data, filter: resolve(dict["Filter"]), decodeParms: resolve(dict["DecodeParms"]))
    }

    // MARK: - Page Tree Traversal

    func pages() -> [PDFPageRecord] {
        if let cached = cacheLock.withLock({ $0.cachedPages }) { return cached }
        var records: [PDFPageRecord] = []
        var pageIndexByObjNum: [Int: Int] = [:]
        var treeNodes: Set<Int> = []
        var visited: Set<Int> = []
        var localObjects: [Int: PDFObject] = [:]

        func resolvePageNode(_ obj: PDFObject?) -> PDFObject? {
            guard case .indirectRef(let num, let gen) = obj else { return obj }
            if let existing = localObjects[num] { return existing }
            guard let loaded = loadObject(number: num, generation: gen, depth: 0, cache: false) else { return nil }
            if case .indirectRef = loaded { return resolve(loaded) }
            localObjects[num] = loaded
            return loaded
        }

        func walk(_ nodeObj: PDFObject, media: CGRect?, crop: CGRect?, rot: Int) {
            let ref = nodeObj.indirectRefValue
            if let r = ref { guard visited.insert(r.objNum).inserted else { return } }
            let objNum = ref?.objNum ?? 0, genNum = ref?.genNum ?? 0
            guard let dict = resolvePageNode(nodeObj)?.dictValue else { return }
            let m = resolveRect(dict["MediaBox"]) ?? media
            let c = resolveRect(dict["CropBox"]) ?? crop
            let r = resolve(dict["Rotate"])?.intValue ?? rot
            let type = resolve(dict["Type"])?.nameValue
            if type == "Pages" || (type != "Page" && dict["Kids"] != nil) {
                if objNum > 0 { treeNodes.insert(objNum) }
                let kids = resolve(dict["Kids"])?.arrayValue ?? []
                if records.isEmpty, let count = resolve(dict["Count"])?.intValue, count > 0 {
                    records.reserveCapacity(count)
                    pageIndexByObjNum.reserveCapacity(count)
                    localObjects.reserveCapacity(count + 8)
                }
                for kid in kids { walk(kid, media: m, crop: c, rot: r) }
            } else {
                let finalMedia = m ?? CGRect(x: 0, y: 0, width: 612, height: 792)
                if objNum > 0 { pageIndexByObjNum[objNum] = records.count }
                records.append(PDFPageRecord(
                    pageIndex: records.count, pageObjNum: objNum, pageGenNum: genNum, pageDict: dict,
                    mediaBox: finalMedia, cropBox: c ?? finalMedia, rotation: Self.snapRotation(r)
                ))
            }
        }

        if let pagesRef = resolve(trailer["Root"])?.dictValue?["Pages"] {
            walk(pagesRef, media: nil, crop: nil, rot: 0)
        }
        let (finalRecs, finalMap, finalNodes, loadedObjs) = (records, pageIndexByObjNum, treeNodes, localObjects)
        cacheLock.withLock {
            if $0.objects.capacity < $0.objects.count + loadedObjs.count {
                $0.objects.reserveCapacity($0.objects.count + loadedObjs.count)
            }
            for (k, v) in loadedObjs where $0.objects[k] == nil { $0.objects[k] = v }
            $0.cachedPages = finalRecs
            $0.cachedPageIndexByObjNum = finalMap
            $0.cachedPageTreeNodeObjNums = finalNodes
        }
        return finalRecs
    }

    func page(forObjNum objNum: Int) -> PDFPageRecord? {
        let all = pages()
        guard let idx = cacheLock.withLock({ $0.cachedPageIndexByObjNum[objNum] }), all.indices.contains(idx) else { return nil }
        return all[idx]
    }

    private func resolveRect(_ obj: PDFObject?) -> CGRect? {
        guard let arr = resolve(obj)?.arrayValue, arr.count == 4,
              let x0 = resolve(arr[0])?.realValue, let y0 = resolve(arr[1])?.realValue,
              let x1 = resolve(arr[2])?.realValue, let y1 = resolve(arr[3])?.realValue else { return nil }
        return CGRect(x: min(x0, x1), y: min(y0, y1), width: abs(x1 - x0), height: abs(y1 - y0))
    }

    // MARK: - Compressed Object Streams & Decryption

    private func loadFromObjectStream(objStmNum: Int, targetObjNum: Int, depth: Int) -> PDFObject? {
        let stream: ParsedObjectStream
        if let cached = cacheLock.withLock({ $0.objStmCache[objStmNum] }) {
            stream = cached
        } else {
            guard let stmObj = loadObject(number: objStmNum, generation: 0, depth: depth, cache: true),
                  case .stream(let dict, let raw) = stmObj,
                  let decoded = try? PDFStreamFilter.decode(raw, filter: resolve(dict["Filter"], depth: depth),
                                                            decodeParms: resolve(dict["DecodeParms"], depth: depth)) else { return nil }
            let n = resolve(dict["N"], depth: depth)?.intValue ?? 0
            let first = resolve(dict["First"], depth: depth)?.intValue ?? 0
            guard n > 0, first >= 0, first <= decoded.count else { return nil }

            let offsets: [Int: Int] = decoded.withUnsafeBytes { rawBuf in
                let bytes = rawBuf.bindMemory(to: UInt8.self)
                var hdr = PDFByteLexer(buffer: bytes, offset: 0)
                var table = [Int: Int](minimumCapacity: n)
                for _ in 0..<n {
                    guard let num = hdr.readInt(), let rel = hdr.readInt() else { break }
                    table[num] = rel
                }
                return table
            }
            let built = ParsedObjectStream(decoded: decoded, first: first, offsets: offsets)
            cacheLock.withLock { $0.objStmCache[objStmNum] = built }
            stream = built
        }
        guard let rel = stream.offsets[targetObjNum] else { return nil }
        let pos = stream.first + rel
        guard pos >= stream.first, pos < stream.decoded.count else { return nil }
        return stream.decoded.withUnsafeBytes { rawBuf in
            var lex = PDFByteLexer(buffer: rawBuf.bindMemory(to: UInt8.self), offset: pos)
            return lex.parseObject()
        }
    }

    private func decryptIfNeeded(_ object: PDFObject, objNum: Int, genNum: Int) -> PDFObject {
        guard let handler = securityHandler, objNum != encryptObjNum else { return object }
        if case .stream(let dict, _) = object, dict["Type"]?.nameValue == "XRef" { return object }
        return object.mappingCrypt(
            skipEncryptMetadata: !handler.encryptMetadata,
            mapString: { handler.decryptString($0, objNum: objNum, genNum: genNum) },
            mapStream: { dict, data in
                Self.isIdentityCryptStream(dict) ? data : handler.decryptStream(data, objNum: objNum, genNum: genNum)
            }
        )
    }

    private static func isIdentityCryptStream(_ dict: [String: PDFObject]) -> Bool {
        if dict["Filter"]?.nameValue == "Crypt" {
            return (dict["DecodeParms"]?.dictValue?["Name"]?.nameValue ?? "Identity") == "Identity"
        }
        if case .array(let filters) = dict["Filter"], filters.first?.nameValue == "Crypt" {
            let parm = dict["DecodeParms"]?.arrayValue?.first?.dictValue
            return (parm?["Name"]?.nameValue ?? "Identity") == "Identity"
        }
        return false
    }

    // MARK: - XRef & Trailer Parsing

    private static func findStartXRef(in data: Data) -> Int? {
        let needle = Array("startxref".utf8)
        guard let pos = PDFLexer.lastIndexOf(needle, in: data, searchLimit: 4096)
            ?? PDFLexer.lastIndexOf(needle, in: data, searchLimit: nil) else { return nil }
        var lexer = PDFLexer(data: data, offset: pos + needle.count)
        return lexer.readInt()
    }

    /// Parses either a classic xref table or an xref stream at `filePos`. Returns `isStream` on success, `nil` on failure.
    private static func parseXRefSection(
        in data: Data, filePos: Int, entries: inout [Int: PDFXRefEntry], trailer: inout [String: PDFObject]
    ) -> Bool? {
        guard filePos >= 0 && filePos < data.count else { return nil }
        let classicResult: Bool? = data.withUnsafeBytes { raw in
            let buf = raw.bindMemory(to: UInt8.self)
            var lexer = PDFByteLexer(buffer: buf, offset: filePos)
            return lexer.consumeKeyword("xref") ? parseClassicXRefSection(lexer: &lexer, buffer: buf, entries: &entries, trailer: &trailer) : nil
        }
        if let ok = classicResult { return ok ? false : nil }
        return parseXRefStreamSection(in: data, filePos: filePos, entries: &entries, trailer: &trailer) ? true : nil
    }

    private static func parseXRefChain(
        in data: Data, headerOffset: Int, initialOffset: Int,
        xrefTable: inout [Int: PDFXRefEntry], trailer: inout [String: PDFObject], usesXRefStreams: inout Bool
    ) -> Bool {
        var visited: Set<Int> = []
        var nextOffset: Int? = initialOffset
        var isFirst = true, parsedAny = false

        while let offset = nextOffset, offset >= 0, visited.insert(offset).inserted {
            var sectionTrailer: [String: PDFObject] = [:]
            guard let isStream = parseXRefSection(in: data, filePos: headerOffset + offset,
                                                  entries: &xrefTable, trailer: &sectionTrailer) else { break }
            parsedAny = true
            if isFirst && isStream { usesXRefStreams = true }

            if !isStream, let stmOff = sectionTrailer["XRefStm"]?.intValue, visited.insert(stmOff).inserted {
                var stmEntries: [Int: PDFXRefEntry] = [:], stmTrailer: [String: PDFObject] = [:]
                if parseXRefStreamSection(in: data, filePos: headerOffset + stmOff, entries: &stmEntries, trailer: &stmTrailer) {
                    for (num, entry) in stmEntries where xrefTable[num]?.isFree ?? true { xrefTable[num] = entry }
                }
            }
            for (k, v) in sectionTrailer where trailer[k] == nil { trailer[k] = v }
            isFirst = false
            nextOffset = sectionTrailer["Prev"]?.intValue
        }
        return parsedAny
    }

    private static func parseClassicXRefSection(
        lexer: inout PDFByteLexer, buffer: UnsafeBufferPointer<UInt8>,
        entries: inout [Int: PDFXRefEntry], trailer: inout [String: PDFObject]
    ) -> Bool {
        let base = buffer.baseAddress
        let len = buffer.count
        while !lexer.isAtEnd {
            lexer.skipWhitespaceAndComments()
            if lexer.consumeKeyword("trailer") {
                guard let dict = lexer.parseObject()?.dictValue else { return false }
                trailer = dict
                return true
            }
            guard let startObj = lexer.readInt(), let count = lexer.readInt(), startObj >= 0, count >= 0 else { return false }
            if entries.capacity < entries.count + count { entries.reserveCapacity(entries.count + count) }
            for i in 0..<count {
                let objNum = startObj &+ i
                if let base {
                    var p = lexer.position
                    while p < len && (base[p] == 0x20 || base[p] == 0x0A || base[p] == 0x0D || base[p] == 0x09) { p &+= 1 }
                    if p &+ 18 <= len, base[p &+ 10] == 0x20, base[p &+ 16] == 0x20 {
                        let flag = base[p &+ 17]
                        if (flag == 0x6E || flag == 0x66) && (p &+ 18 == len || PDFByteLexer.isWhitespace(base[p &+ 18])) {
                            var f1 = 0, ok = true
                            for d in 0..<10 {
                                let c = base[p &+ d]
                                if c >= 0x30 && c <= 0x39 { f1 = f1 &* 10 &+ Int(c &- 0x30) } else { ok = false; break }
                            }
                            if ok {
                                var f2 = 0
                                for d in 11..<16 {
                                    let c = base[p &+ d]
                                    if c >= 0x30 && c <= 0x39 { f2 = f2 &* 10 &+ Int(c &- 0x30) } else { ok = false; break }
                                }
                                if ok {
                                    lexer.position = p &+ 18
                                    if entries[objNum] == nil {
                                        entries[objNum] = flag == 0x6E ? .inUse(f1, gen: f2) : .free(f1, gen: f2)
                                    }
                                    continue
                                }
                            }
                        }
                    }
                }
                guard let f1 = lexer.readInt(), let f2 = lexer.readInt(), let flag = lexer.readSingleByteToken() else { return false }
                if entries[objNum] == nil {
                    if flag == 0x6E { entries[objNum] = .inUse(f1, gen: f2) }
                    else if flag == 0x66 { entries[objNum] = .free(f1, gen: f2) }
                }
            }
        }
        return false
    }

    private static func parseXRefStreamSection(
        in data: Data, filePos: Int, entries: inout [Int: PDFXRefEntry], trailer: inout [String: PDFObject]
    ) -> Bool {
        guard filePos >= 0 && filePos < data.count else { return false }
        var lexer = PDFLexer(data: data, offset: filePos)
        guard let parsed = lexer.parseIndirectObject(),
              case .stream(let dict, let raw) = parsed.object, dict["Type"]?.nameValue == "XRef",
              let decoded = try? PDFStreamFilter.decode(raw, filter: dict["Filter"], decodeParms: dict["DecodeParms"]),
              let w = dict["W"]?.arrayValue, w.count == 3,
              let w0 = w[0].intValue, let w1 = w[1].intValue, let w2 = w[2].intValue,
              w0 >= 0, w1 >= 0, w2 >= 0, w0 + w1 + w2 > 0 else { return false }

        let entrySize = w0 + w1 + w2
        var ranges: [(Int, Int)] = []
        if let idx = dict["Index"]?.arrayValue, idx.count >= 2 {
            for i in stride(from: 0, to: idx.count - 1, by: 2) {
                if let s = idx[i].intValue, let c = idx[i + 1].intValue { ranges.append((s, c)) }
            }
        } else if let size = dict["Size"]?.intValue, size > 0 {
            ranges.append((0, size))
        }

        decoded.withUnsafeBytes { rawBuf in
            let bytes = rawBuf.bindMemory(to: UInt8.self)
            var cursor = 0
            func readBE(_ width: Int) -> Int {
                var v = 0
                for _ in 0..<width where cursor < bytes.count { v = (v << 8) | Int(bytes[cursor]); cursor += 1 }
                return v
            }
            for (start, count) in ranges {
                for i in 0..<count {
                    guard cursor + entrySize <= bytes.count else { break }
                    let type = w0 == 0 ? 1 : readBE(w0), f2 = readBE(w1), f3 = readBE(w2)
                    let objNum = start + i
                    guard entries[objNum] == nil else { continue }
                    switch type {
                    case 0: entries[objNum] = .free(f2, gen: f3)
                    case 1: entries[objNum] = .inUse(f2, gen: f3)
                    case 2: entries[objNum] = .compressed(f2, idx: f3)
                    default: break
                    }
                }
            }
        }
        for key in ["Root", "Info", "ID", "Encrypt", "Size", "Prev"] {
            if let v = dict[key] { trailer[key] = v }
        }
        return true
    }

    // MARK: - Fallback XRef Repair & Pre-Decryption Resolution

    private static func repairXRef(
        in data: Data, headerOffset: Int, xrefTable: inout [Int: PDFXRefEntry], trailer: inout [String: PDFObject]
    ) {
        var catalogRef: (Int, Int)?
        data.withUnsafeBytes { rawBuf in
            let bytes = rawBuf.bindMemory(to: UInt8.self)
            var i = headerOffset
            while i < bytes.count {
                if i == headerOffset || bytes[i - 1] == 0x0A || bytes[i - 1] == 0x0D || bytes[i - 1] == 0x20 {
                    let b = bytes[i]
                    if b >= 0x30 && b <= 0x39 {
                        var lex = PDFByteLexer(buffer: bytes, offset: i)
                        if let objNum = lex.readInt(), let gen = lex.readInt(), lex.consumeKeyword("obj"), objNum > 0, gen >= 0 {
                            xrefTable[objNum] = .inUse(i - headerOffset, gen: gen)
                            if let d = lex.parseObject()?.dictValue {
                                let t = d["Type"]?.nameValue
                                if t == "Catalog" { catalogRef = (objNum, gen) }
                                else if t == "XRef" {
                                    for k in ["Root", "Info", "ID", "Encrypt", "Size"] { if let v = d[k] { trailer[k] = v } }
                                }
                            }
                            i = max(i + 1, lex.position); continue
                        }
                    } else if b == 0x74 {
                        var lex = PDFByteLexer(buffer: bytes, offset: i)
                        if lex.consumeKeyword("trailer"), let d = lex.parseObject()?.dictValue {
                            for (k, v) in d { trailer[k] = v }
                            i = max(i + 7, lex.position); continue
                        }
                    }
                }
                i += 1
            }
        }
        if trailer["Root"] == nil, let (cObj, cGen) = catalogRef {
            trailer["Root"] = .indirectRef(objNum: cObj, genNum: cGen)
        }
    }

    private static func readRaw(_ obj: PDFObject, in data: Data, headerOffset: Int, xref: [Int: PDFXRefEntry]) -> PDFObject? {
        var current: PDFObject? = obj, visited: Set<Int> = []
        while case .indirectRef(let num, _) = current {
            guard visited.insert(num).inserted, let e = xref[num], e.kind == 2 else { return nil }
            let pos = headerOffset + Int(e.field1)
            guard pos >= 0 && pos < data.count else { return nil }
            var lex = PDFLexer(data: data, offset: pos)
            current = lex.parseIndirectObject()?.object
        }
        return current
    }

    private static func resolveDictRaw(
        _ dict: [String: PDFObject], in data: Data, headerOffset: Int, xref: [Int: PDFXRefEntry], depth: Int
    ) -> [String: PDFObject] {
        guard depth < 8 else { return dict }
        return dict.mapValues { v in
            let r = readRaw(v, in: data, headerOffset: headerOffset, xref: xref) ?? v
            if case .dict(let sub) = r { return .dict(resolveDictRaw(sub, in: data, headerOffset: headerOffset, xref: xref, depth: depth + 1)) }
            return r
        }
    }
}
