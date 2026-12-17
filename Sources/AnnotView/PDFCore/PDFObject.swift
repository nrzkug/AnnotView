import CoreGraphics
import Foundation

// MARK: - Errors & Indirect Ref

enum PDFCoreError: Error, LocalizedError, Sendable {
    case invalidPDF(String), invalidXRef(String), invalidObject(String)
    case unsupportedFilter(String), streamDecodeFailed(String), encryptionError(String)

    var errorDescription: String? {
        switch self {
        case .invalidPDF(let m): "Invalid PDF: \(m)"
        case .invalidXRef(let m): "Invalid PDF xref: \(m)"
        case .invalidObject(let m): "Invalid PDF object: \(m)"
        case .unsupportedFilter(let m): "Unsupported PDF stream filter: \(m)"
        case .streamDecodeFailed(let m): "PDF stream decode failed: \(m)"
        case .encryptionError(let m): "PDF encryption error: \(m)"
        }
    }
}

struct PDFIndirectRef: Hashable, Sendable {
    let objNum: Int
    let genNum: Int
    init(objNum: Int, genNum: Int = 0) { self.objNum = objNum; self.genNum = genNum }
}

// MARK: - COS Object Model

enum PDFObject: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case real(Double)
    case name(String)
    case string(Data)
    case array([PDFObject])
    case dict([String: PDFObject])
    case stream(dict: [String: PDFObject], data: Data)
    case indirectRef(objNum: Int, genNum: Int)

    var boolValue: Bool? { if case .bool(let v) = self { v } else { nil } }
    var intValue: Int? { if case .int(let v) = self { Int(exactly: v) } else { nil } }
    var int64Value: Int64? { if case .int(let v) = self { v } else { nil } }
    var nameValue: String? { if case .name(let v) = self { v } else { nil } }
    var stringData: Data? { if case .string(let d) = self { d } else { nil } }
    var textString: String? { if case .string(let d) = self { PDFTextString.decode(d) } else { nil } }
    var arrayValue: [PDFObject]? { if case .array(let a) = self { a } else { nil } }
    var indirectRefValue: (objNum: Int, genNum: Int)? { if case .indirectRef(let o, let g) = self { (o, g) } else { nil } }

    var realValue: Double? {
        switch self {
        case .real(let v): v
        case .int(let v): Double(v)
        default: nil
        }
    }

    var dictValue: [String: PDFObject]? {
        switch self {
        case .dict(let d), .stream(let d, _): d
        default: nil
        }
    }

    var cgRectValue: CGRect? {
        guard case .array(let a) = self, a.count == 4,
              let x0 = a[0].realValue, let y0 = a[1].realValue,
              let x1 = a[2].realValue, let y1 = a[3].realValue else { return nil }
        return CGRect(x: min(x0, x1), y: min(y0, y1), width: abs(x1 - x0), height: abs(y1 - y0))
    }

    /// Recursively transforms strings and stream payloads (used by both decryption and encryption).
    func mappingCrypt(
        skipEncryptMetadata: Bool = false,
        mapString: (Data) -> Data,
        mapStream: ([String: PDFObject], Data) -> Data
    ) -> PDFObject {
        switch self {
        case .string(let d): return .string(mapString(d))
        case .array(let items):
            return .array(items.map { $0.mappingCrypt(skipEncryptMetadata: skipEncryptMetadata, mapString: mapString, mapStream: mapStream) })
        case .dict(let dict):
            return .dict(dict.mapValues { $0.mappingCrypt(skipEncryptMetadata: skipEncryptMetadata, mapString: mapString, mapStream: mapStream) })
        case .stream(let dict, let data):
            let newDict = dict.mapValues { $0.mappingCrypt(skipEncryptMetadata: skipEncryptMetadata, mapString: mapString, mapStream: mapStream) }
            if skipEncryptMetadata && dict["Type"]?.nameValue == "Metadata" {
                return .stream(dict: newDict, data: data)
            }
            return .stream(dict: newDict, data: mapStream(dict, data))
        default:
            return self
        }
    }
}

// MARK: - PDFTextString (PDFDocEncoding + UTF-16BE + UTF-8)

enum PDFTextString {
    /// Complete 256-entry ISO 32000-1 Table D.2 (PDFDocEncoding) -> Unicode scalar map.
    private static let pdfDocEncodingTable: [UInt32] = {
        var t = (0..<256).map(UInt32.init)
        let diacritics: [UInt32] = [0x02D8, 0x02C7, 0x02C6, 0x02D9, 0x02DD, 0x02DB, 0x02DA, 0x02DC]
        for (i, v) in diacritics.enumerated() { t[0x18 + i] = v }
        let high: [UInt32] = [
            0x2022, 0x2020, 0x2021, 0x2026, 0x2014, 0x2013, 0x0192, 0x2044,
            0x2039, 0x203A, 0x2212, 0x2030, 0x201E, 0x201C, 0x201D, 0x2018,
            0x2019, 0x201A, 0x2122, 0xFB01, 0xFB02, 0x0141, 0x0152, 0x0160,
            0x0178, 0x017D, 0x0131, 0x0142, 0x0153, 0x0161, 0x017E, 0xFFFD,
            0x20AC,
        ]
        for (i, v) in high.enumerated() { t[0x80 + i] = v }
        t[0x7F] = 0xFFFD
        t[0xAD] = 0xFFFD
        return t
    }()

    private static let unicodeToPDFDocEncoding: [UInt32: UInt8] = {
        var map = [UInt32: UInt8](minimumCapacity: 256)
        for (byte, scalar) in pdfDocEncodingTable.enumerated() where scalar != 0xFFFD {
            map[scalar] = UInt8(byte)
        }
        return map
    }()

    static func decode(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }
        return data.withUnsafeBytes { rawBuf in
            let bytes = rawBuf.bindMemory(to: UInt8.self)
            let count = bytes.count
            if count >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF { return decodeUTF16(bytes, bigEndian: true) }
            if count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
                return String(decoding: bytes[3..<count], as: UTF8.self)
            }
            if count >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE { return decodeUTF16(bytes, bigEndian: false) }
            if bytes.allSatisfy({ ($0 >= 0x20 && $0 <= 0x7E) || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }) {
                return String(decoding: bytes, as: UTF8.self)
            }
            var scalars = String.UnicodeScalarView()
            scalars.reserveCapacity(count)
            for b in bytes {
                if let scalar = Unicode.Scalar(pdfDocEncodingTable[Int(b)]) { scalars.append(scalar) }
            }
            return String(scalars)
        }
    }

    private static func decodeUTF16(_ bytes: UnsafeBufferPointer<UInt8>, bigEndian: Bool) -> String {
        guard bytes.count >= 4 else { return "" }
        var units: [UInt16] = []
        units.reserveCapacity((bytes.count - 2) / 2)
        for i in stride(from: 2, to: bytes.count - 1, by: 2) {
            let b0 = UInt16(bytes[i]), b1 = UInt16(bytes[i + 1])
            units.append(bigEndian ? ((b0 << 8) | b1) : ((b1 << 8) | b0))
        }
        return String(decoding: units, as: UTF16.self)
    }

    static func encode(_ string: String) -> Data {
        var pdfDocBytes: [UInt8] = []
        pdfDocBytes.reserveCapacity(string.unicodeScalars.count)
        var canUsePDFDoc = true
        for scalar in string.unicodeScalars {
            if let b = unicodeToPDFDocEncoding[scalar.value] { pdfDocBytes.append(b) }
            else { canUsePDFDoc = false; break }
        }
        if canUsePDFDoc {
            let bom = (pdfDocBytes.count >= 2 && ((pdfDocBytes[0] == 0xFE && pdfDocBytes[1] == 0xFF) || (pdfDocBytes[0] == 0xFF && pdfDocBytes[1] == 0xFE)))
                || (pdfDocBytes.count >= 3 && pdfDocBytes[0] == 0xEF && pdfDocBytes[1] == 0xBB && pdfDocBytes[2] == 0xBF)
            if !bom { return Data(pdfDocBytes) }
        }
        var out = Data([0xFE, 0xFF])
        if let encoded = string.data(using: .utf16BigEndian) { out.append(encoded) }
        return out
    }
}

// MARK: - PDFDate

enum PDFDate {
    private static let utcCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }()

    static func parse(_ data: Data) -> Date? {
        guard !data.isEmpty else { return nil }
        return data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            if bytes.count >= 2 && ((bytes[0] == 0xFE && bytes[1] == 0xFF) || (bytes[0] == 0xFF && bytes[1] == 0xFE)) {
                return parse(PDFTextString.decode(data))
            }
            if bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
                return parseUTF8Bytes(UnsafeBufferPointer(rebasing: bytes[3...]))
            }
            return parseUTF8Bytes(bytes)
        }
    }

    static func parse(_ raw: String) -> Date? {
        var mutable = raw
        return mutable.withUTF8 { parseUTF8Bytes($0) }
    }

    private static func parseUTF8Bytes(_ utf8: UnsafeBufferPointer<UInt8>) -> Date? {
        guard let base = utf8.baseAddress, !utf8.isEmpty else { return nil }
        var idx = 0, end = utf8.count
        func isWS(_ b: UInt8) -> Bool { b == 0x20 || (b >= 0x09 && b <= 0x0D) }
        while idx < end && isWS(base[idx]) { idx &+= 1 }
        while end > idx && isWS(base[end &- 1]) { end &-= 1 }
        guard idx < end else { return nil }
        if idx + 1 < end, (base[idx] == 0x44 || base[idx] == 0x64), base[idx + 1] == 0x3A { idx += 2 }

        func readDigits(_ count: Int) -> Int? {
            guard idx + count <= end else { return nil }
            var val = 0
            for off in 0..<count {
                let b = base[idx + off]
                guard b >= 0x30 && b <= 0x39 else { return nil }
                val = val * 10 + Int(b - 0x30)
            }
            idx += count
            return val
        }

        guard let year = readDigits(4) else { return nil }
        let month = readDigits(2) ?? 1, day = readDigits(2) ?? 1
        let hour = readDigits(2) ?? 0, minute = readDigits(2) ?? 0, second = readDigits(2) ?? 0
        guard (1...12).contains(month), (1...31).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...60).contains(second) else { return nil }

        var tzOffset = 0
        if idx < end {
            let s = base[idx]
            if s == 0x2B || s == 0x2D {
                idx += 1
                let tzHour = readDigits(2) ?? 0
                if idx < end && (base[idx] == 0x27 || base[idx] == 0x3A) { idx += 1 }
                tzOffset = (s == 0x2B ? 1 : -1) * (tzHour * 3600 + (readDigits(2) ?? 0) * 60)
            }
        }
        // Howard Hinnant's civil-to-days
        let y = year - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let days = era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468
        let total = Int64(days) * 86_400 + Int64(hour * 3_600 + minute * 60 + min(second, 59) - tzOffset)
        return Date(timeIntervalSince1970: TimeInterval(total))
    }

    static func format(_ date: Date) -> String {
        let c = utcCalendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "D:%04d%02d%02d%02d%02d%02dZ",
                      c.year ?? 1970, c.month ?? 1, c.day ?? 1, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }
}

// MARK: - PDFSerializer

enum PDFSerializer {
    private static let hexDigits = Array("0123456789ABCDEF".utf8)

    static func serialize(_ object: PDFObject) -> Data {
        var out = Data()
        appendSerialized(object, to: &out)
        return out
    }

    static func serializeIndirectObject(objNum: Int, genNum: Int, object: PDFObject) -> Data {
        var out = Data("\(objNum) \(genNum) obj\n".utf8)
        appendSerialized(object, to: &out)
        out.append(contentsOf: "\nendobj\n".utf8)
        return out
    }

    static func formatNumber(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        let v = abs(value) < 1e-9 ? 0.0 : value
        if v == v.rounded() && abs(v) < 1e15 { return String(Int64(v)) }
        if abs(v) < 1_000_000_000.0 {
            let intScaled = Int64((v * 1_000_000.0).rounded(.toNearestOrEven))
            if intScaled == 0 { return "0" }
            let negative = intScaled < 0
            let absScaled = negative ? UInt64(bitPattern: -intScaled) : UInt64(bitPattern: intScaled)
            let whole = absScaled / 1_000_000
            var frac = absScaled % 1_000_000
            if frac == 0 { return negative ? "-\(whole)" : "\(whole)" }
            var buf: [UInt8] = []
            buf.reserveCapacity(20)
            if negative { buf.append(0x2D) }
            if whole == 0 {
                buf.append(0x30)
            } else {
                var w = whole
                let wholeStart = buf.count
                while w > 0 { buf.append(UInt8(0x30 &+ (w % 10))); w /= 10 }
                buf[wholeStart..<buf.count].reverse()
            }
            buf.append(0x2E)
            var digits = 6
            while frac % 10 == 0 { frac /= 10; digits &-= 1 }
            let fracStart = buf.count
            for _ in 0..<digits {
                buf.append(UInt8(0x30 &+ (frac % 10)))
                frac /= 10
            }
            buf[fracStart..<buf.count].reverse()
            return String(decoding: buf, as: UTF8.self)
        }
        var s = String(format: "%.6f", v)
        if s.contains(".") {
            while s.last == "0" { s.removeLast() }
            if s.last == "." { s.removeLast() }
        }
        return (s == "-0" || s.isEmpty) ? "0" : s
    }

    static func appendName(_ name: String, to out: inout Data) {
        out.append(0x2F)
        var s = name
        s.withUTF8 { utf8 in
            guard let base = utf8.baseAddress else { return }
            var runStart = 0
            for i in 0..<utf8.count {
                let b = base[i]
                if b < 0x21 || b > 0x7E || b == 0x23 || PDFByteLexer.isDelimiter(b) {
                    if i > runStart { out.append(base.advanced(by: runStart), count: i - runStart) }
                    out.append(contentsOf: [0x23, hexDigits[Int(b >> 4)], hexDigits[Int(b & 0x0F)]])
                    runStart = i &+ 1
                }
            }
            if runStart < utf8.count { out.append(base.advanced(by: runStart), count: utf8.count - runStart) }
        }
    }

    static func appendLiteralString(_ data: Data, to out: inout Data) {
        out.append(0x28)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = raw.count
            var runStart = 0
            for i in 0..<count {
                let b = base[i]
                if b >= 0x20 && b <= 0x7E && b != 0x5C && b != 0x28 && b != 0x29 { continue }
                if i > runStart { out.append(base.advanced(by: runStart), count: i - runStart) }
                switch b {
                case 0x5C, 0x28, 0x29: out.append(contentsOf: [0x5C, b])
                case 0x0A: out.append(contentsOf: [0x5C, 0x6E])
                case 0x0D: out.append(contentsOf: [0x5C, 0x72])
                case 0x09: out.append(contentsOf: [0x5C, 0x74])
                default: out.append(contentsOf: [0x5C, 0x30 + ((b >> 6) & 7), 0x30 + ((b >> 3) & 7), 0x30 + (b & 7)])
                }
                runStart = i &+ 1
            }
            if runStart < count { out.append(base.advanced(by: runStart), count: count - runStart) }
        }
        out.append(0x29)
    }

    private static func appendSerialized(_ object: PDFObject, to out: inout Data) {
        switch object {
        case .null: out.append(contentsOf: "null".utf8)
        case .bool(let v): out.append(contentsOf: (v ? "true" : "false").utf8)
        case .int(let v): out.append(contentsOf: "\(v)".utf8)
        case .real(let v): out.append(contentsOf: formatNumber(v).utf8)
        case .name(let name): appendName(name, to: &out)
        case .string(let data): appendLiteralString(data, to: &out)
        case .array(let items):
            out.append(0x5B)
            for (idx, item) in items.enumerated() {
                if idx > 0 { out.append(0x20) }
                appendSerialized(item, to: &out)
            }
            out.append(0x5D)
        case .dict(let dict):
            appendDict(dict, to: &out)
        case .stream(var dict, let data):
            dict["Length"] = .int(Int64(data.count))
            appendDict(dict, to: &out)
            out.append(contentsOf: "\nstream\n".utf8)
            out.append(data)
            out.append(contentsOf: "\nendstream".utf8)
        case .indirectRef(let objNum, let genNum):
            out.append(contentsOf: "\(objNum) \(genNum) R".utf8)
        }
    }

    private static func appendDict(_ dict: [String: PDFObject], to out: inout Data) {
        out.append(contentsOf: "<<".utf8)
        for key in dict.keys.sorted() {
            guard let val = dict[key] else { continue }
            out.append(0x20)
            appendName(key, to: &out)
            out.append(0x20)
            appendSerialized(val, to: &out)
        }
        out.append(contentsOf: " >>".utf8)
    }
}
