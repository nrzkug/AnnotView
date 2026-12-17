import Darwin
import Foundation

/// High-throughput pointer-backed PDF byte scanner & COS object parser (ISO 32000-1 §7.2–§7.3).
struct PDFByteLexer {
    private let base: UnsafePointer<UInt8>?
    private let count: Int
    var position: Int

    init(buffer: UnsafeBufferPointer<UInt8>, offset: Int = 0) {
        self.base = buffer.baseAddress
        self.count = buffer.count
        self.position = max(0, min(offset, buffer.count))
    }

    @inline(__always) var isAtEnd: Bool { position >= count }

    // MARK: - Character Classification (ISO 32000-1 Tables 1 & 2)

    private static let wsMask: UInt64 = (1 &<< 0x00) | (1 &<< 0x09) | (1 &<< 0x0A) | (1 &<< 0x0C) | (1 &<< 0x0D) | (1 &<< 0x20)
    private static let delimLo: UInt64 = (1 &<< 0x25) | (1 &<< 0x28) | (1 &<< 0x29) | (1 &<< 0x2F) | (1 &<< 0x3C) | (1 &<< 0x3E)
    private static let delimHi: UInt64 = (1 &<< (0x5B - 64)) | (1 &<< (0x5D - 64)) | (1 &<< (0x7B - 64)) | (1 &<< (0x7D - 64))

    @inline(__always) static func isWhitespace(_ b: UInt8) -> Bool { b <= 0x20 && (wsMask & (1 &<< UInt64(b))) != 0 }
    @inline(__always) static func isDelimiter(_ b: UInt8) -> Bool {
        b < 64 ? (delimLo & (1 &<< UInt64(b))) != 0 : (b < 128 && (delimHi & (1 &<< UInt64(b &- 64))) != 0)
    }
    @inline(__always) static func isWhitespaceOrDelimiter(_ b: UInt8) -> Bool {
        b < 64 ? ((wsMask | delimLo) & (1 &<< UInt64(b))) != 0 : (b < 128 && (delimHi & (1 &<< UInt64(b &- 64))) != 0)
    }

    @inline(__always) static func hexValue(_ b: UInt8) -> UInt8? {
        if b >= 0x30 && b <= 0x39 { return b &- 0x30 }
        let lo = b | 0x20
        return (lo >= 0x61 && lo <= 0x66) ? lo &- 0x57 : nil
    }

    // MARK: - Whitespace, Comments & Tokens

    @inline(__always) mutating func skipWhitespaceAndComments() {
        guard let base else { return }
        var pos = position
        while pos < count {
            let b = base[pos]
            if Self.isWhitespace(b) {
                pos &+= 1
            } else if b == 0x25 { // '%'
                pos &+= 1
                while pos < count {
                    let c = base[pos]; pos &+= 1
                    if c == 0x0A || c == 0x0D {
                        if c == 0x0D && pos < count && base[pos] == 0x0A { pos &+= 1 }
                        break
                    }
                }
            } else { break }
        }
        position = pos
    }

    mutating func readToken() -> String? {
        skipWhitespaceAndComments()
        guard let base, position < count else { return nil }
        let start = position
        while position < count && !Self.isWhitespaceOrDelimiter(base[position]) { position &+= 1 }
        guard position > start else { return nil }
        return String(decoding: UnsafeBufferPointer(start: base.advanced(by: start), count: position - start), as: UTF8.self)
    }

    @inline(__always) mutating func readInt() -> Int? {
        let saved = position
        skipWhitespaceAndComments()
        guard let base, position < count else { position = saved; return nil }
        var pos = position, neg = false
        if base[pos] == 0x2D { neg = true; pos &+= 1 } else if base[pos] == 0x2B { pos &+= 1 }
        var hasDigit = false, val = 0
        while pos < count {
            let b = base[pos]
            if b >= 0x30 && b <= 0x39 {
                hasDigit = true
                let (m, ov1) = val.multipliedReportingOverflow(by: 10)
                let d = Int(b &- 0x30)
                let (next, ov2) = neg ? m.subtractingReportingOverflow(d) : m.addingReportingOverflow(d)
                if ov1 || ov2 { position = saved; return nil }
                val = next; pos &+= 1
            } else if Self.isWhitespaceOrDelimiter(b) { break }
            else { position = saved; return nil }
        }
        guard hasDigit else { position = saved; return nil }
        position = pos
        return val
    }

    @inline(__always) mutating func readSingleByteToken() -> UInt8? {
        let saved = position
        skipWhitespaceAndComments()
        guard let base, position < count else { position = saved; return nil }
        let b = base[position]
        let next = position &+ 1
        guard !Self.isWhitespaceOrDelimiter(b), next == count || Self.isWhitespaceOrDelimiter(base[next]) else {
            position = saved; return nil
        }
        position = next
        return b
    }

    mutating func consumeKeyword(_ literal: StaticString) -> Bool {
        guard let base else { return false }
        let saved = position
        skipWhitespaceAndComments()
        let len = literal.utf8CodeUnitCount
        guard position &+ len <= count else { position = saved; return false }
        let matched = literal.withUTF8Buffer { buf in
            (0..<len).allSatisfy { base[position &+ $0] == buf[$0] }
        }
        let after = position &+ len
        guard matched, after == count || Self.isWhitespaceOrDelimiter(base[after]) else {
            position = saved; return false
        }
        position = after
        return true
    }

    // MARK: - Object Parsing

    mutating func parseObject(depth: Int = 0) -> PDFObject? {
        guard depth < 128 else { return nil }
        skipWhitespaceAndComments()
        guard let base, position < count else { return nil }
        switch base[position] {
        case 0x28: return .string(parseLiteralString())
        case 0x3C: return (position &+ 1 < count && base[position &+ 1] == 0x3C) ? parseDict(depth: depth &+ 1) : .string(parseHexString())
        case 0x5B: return parseArray(depth: depth &+ 1)
        case 0x2F: return .name(parseName())
        case 0x5D, 0x3E: return nil
        default: return parseAtomOrIndirectRef()
        }
    }

    private mutating func parseAtomOrIndirectRef() -> PDFObject? {
        guard let base else { return nil }
        let saved = position
        skipWhitespaceAndComments()
        guard position < count else { return nil }
        let start = position
        let first = base[start]

        if (first >= 0x30 && first <= 0x39) || first == 0x2D || first == 0x2B || first == 0x2E {
            var pos = start, neg = false
            if first == 0x2D { neg = true; pos &+= 1 } else if first == 0x2B { pos &+= 1 }
            var hasDigit = false, dots = 0, frac = 0, digits = 0, mantissa: UInt64 = 0, overflow = false
            while pos < count {
                let b = base[pos]
                if b >= 0x30 && b <= 0x39 {
                    hasDigit = true; digits &+= 1
                    if !overflow {
                        if (dots == 0 && digits <= 18) || digits <= 15 {
                            mantissa = mantissa &* 10 &+ UInt64(b &- 0x30)
                            if dots == 1 { frac &+= 1 }
                        } else { overflow = true }
                    }
                    pos &+= 1
                } else if b == 0x2E && dots == 0 {
                    dots = 1; if digits > 15 { overflow = true }; pos &+= 1
                } else if Self.isWhitespaceOrDelimiter(b) { break }
                else { position = saved; return nil }
            }
            guard hasDigit else { position = saved; return nil }
            position = pos

            if dots == 0 {
                let intVal: Int64? = !overflow
                    ? (neg ? -Int64(bitPattern: mantissa) : Int64(bitPattern: mantissa))
                    : Int64(String(decoding: UnsafeBufferPointer(start: base.advanced(by: start), count: pos - start), as: UTF8.self))
                if let intVal {
                    if !neg && intVal <= Int64(Int.max), let gen = consumeIndirectRefSuffix(base: base) {
                        return .indirectRef(objNum: Int(intVal), genNum: gen)
                    }
                    return .int(intVal)
                }
            } else if !overflow {
                let val = frac > 0 ? Double(mantissa) / Self.pow10[frac] : Double(mantissa)
                return .real(neg ? -val : val)
            }
            let str = String(decoding: UnsafeBufferPointer(start: base.advanced(by: start), count: pos - start), as: UTF8.self)
            if let d = Double(str) { return .real(d) }
            position = saved
            return nil
        }

        if consumeKeyword("null") { return .null }
        if consumeKeyword("true") { return .bool(true) }
        if consumeKeyword("false") { return .bool(false) }
        position = saved
        return nil
    }

    /// Inline lookahead for `<gen> R` after a non-negative integer; never mutates `position` on miss.
    @inline(__always)
    private mutating func consumeIndirectRefSuffix(base: UnsafePointer<UInt8>) -> Int? {
        var pos = position
        // Skip whitespace (and rare comments)
        while pos < count {
            let b = base[pos]
            if Self.isWhitespace(b) { pos &+= 1 }
            else if b == 0x25 {
                pos &+= 1
                while pos < count {
                    let c = base[pos]; pos &+= 1
                    if c == 0x0A || c == 0x0D {
                        if c == 0x0D && pos < count && base[pos] == 0x0A { pos &+= 1 }
                        break
                    }
                }
            } else { break }
        }
        // Fast reject: next token must start with ASCII digit
        guard pos < count else { return nil }
        let gFirst = base[pos]
        guard gFirst >= 0x30 && gFirst <= 0x39 else { return nil }
        var gen = Int(gFirst &- 0x30)
        pos &+= 1
        while pos < count {
            let b = base[pos]
            if b >= 0x30 && b <= 0x39 {
                gen = gen &* 10 &+ Int(b &- 0x30)
                if gen > 65_535 { return nil }
                pos &+= 1
            } else if Self.isWhitespaceOrDelimiter(b) {
                break
            } else {
                return nil
            }
        }
        // Skip whitespace before 'R'
        while pos < count {
            let b = base[pos]
            if Self.isWhitespace(b) { pos &+= 1 }
            else if b == 0x25 {
                pos &+= 1
                while pos < count {
                    let c = base[pos]; pos &+= 1
                    if c == 0x0A || c == 0x0D {
                        if c == 0x0D && pos < count && base[pos] == 0x0A { pos &+= 1 }
                        break
                    }
                }
            } else { break }
        }
        guard pos < count, base[pos] == 0x52 else { return nil }
        let after = pos &+ 1
        guard after == count || Self.isWhitespaceOrDelimiter(base[after]) else { return nil }
        position = after
        return gen
    }

    private static let pow10: [Double] = [
        1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
    ]

    private mutating func parseLiteralString() -> Data {
        guard let base else { return Data() }
        position &+= 1
        let start = position
        var pos = start
        // Fast path: unescaped, non-nested literal string without CR
        while pos < count {
            let b = base[pos]
            if b == 0x29 { position = pos &+ 1; return Data(bytes: base.advanced(by: start), count: pos - start) }
            if b == 0x28 || b == 0x5C || b == 0x0D { break }
            pos &+= 1
        }
        if pos >= count { position = pos; return Data(bytes: base.advanced(by: start), count: pos - start) }

        var bytes = [UInt8](UnsafeBufferPointer(start: base.advanced(by: start), count: pos - start))
        var depth = 1
        while pos < count && depth > 0 {
            let b = base[pos]; pos &+= 1
            switch b {
            case 0x28: depth &+= 1; bytes.append(b)
            case 0x29: depth &-= 1; if depth > 0 { bytes.append(b) }
            case 0x5C:
                guard pos < count else { break }
                let esc = base[pos]; pos &+= 1
                switch esc {
                case 0x6E: bytes.append(0x0A)
                case 0x72: bytes.append(0x0D)
                case 0x74: bytes.append(0x09)
                case 0x62: bytes.append(0x08)
                case 0x66: bytes.append(0x0C)
                case 0x0D: if pos < count && base[pos] == 0x0A { pos &+= 1 }
                case 0x0A: break
                case 0x30...0x37:
                    var val = Int(esc &- 0x30)
                    for _ in 0..<2 where pos < count && base[pos] >= 0x30 && base[pos] <= 0x37 {
                        val = (val << 3) | Int(base[pos] &- 0x30); pos &+= 1
                    }
                    bytes.append(UInt8(val & 0xFF))
                default: bytes.append(esc)
                }
            case 0x0D:
                if pos < count && base[pos] == 0x0A { pos &+= 1 }
                bytes.append(0x0A)
            default: bytes.append(b)
            }
        }
        position = pos
        return Data(bytes)
    }

    private mutating func parseHexString() -> Data {
        guard let base else { return Data() }
        position &+= 1
        var bytes: [UInt8] = [], high: UInt8?
        while position < count {
            let b = base[position]; position &+= 1
            if b == 0x3E { break }
            if let v = Self.hexValue(b) {
                if let hi = high { bytes.append((hi << 4) | v); high = nil } else { high = v }
            }
        }
        if let hi = high { bytes.append(hi << 4) }
        return Data(bytes)
    }

    private mutating func parseName() -> String {
        guard let base else { return "" }
        position &+= 1
        let start = position
        var pos = start, hasHash = false
        while pos < count && !Self.isWhitespaceOrDelimiter(base[pos]) {
            if base[pos] == 0x23 { hasHash = true; break }
            pos &+= 1
        }
        if !hasHash {
            position = pos
            return String(decoding: UnsafeBufferPointer(start: base.advanced(by: start), count: pos - start), as: UTF8.self)
        }
        var bytes = [UInt8](UnsafeBufferPointer(start: base.advanced(by: start), count: pos - start))
        while pos < count && !Self.isWhitespaceOrDelimiter(base[pos]) {
            let b = base[pos]
            if b == 0x23, pos &+ 2 < count, let hi = Self.hexValue(base[pos &+ 1]), let lo = Self.hexValue(base[pos &+ 2]) {
                bytes.append((hi << 4) | lo); pos &+= 3
            } else {
                bytes.append(b); pos &+= 1
            }
        }
        position = pos
        return String(bytes: bytes, encoding: .utf8) ?? String(bytes: bytes, encoding: .isoLatin1) ?? ""
    }

    private mutating func parseArray(depth: Int) -> PDFObject {
        guard let base else { return .array([]) }
        position &+= 1
        var items: [PDFObject] = []
        items.reserveCapacity(8)
        while position < count {
            skipWhitespaceAndComments()
            guard position < count else { break }
            if base[position] == 0x5D { position &+= 1; break }
            if let item = parseObject(depth: depth) { items.append(item) }
            else if readToken() == nil { position &+= 1 }
        }
        return .array(items)
    }

    private mutating func parseDict(depth: Int) -> PDFObject {
        guard let base else { return .dict([:]) }
        position &+= 2
        var dict: [String: PDFObject] = [:]
        dict.reserveCapacity(12)
        while position < count {
            skipWhitespaceAndComments()
            guard position < count else { break }
            let b = base[position]
            if b == 0x3E && position &+ 1 < count && base[position &+ 1] == 0x3E { position &+= 2; break }
            guard b == 0x2F else { if readToken() == nil { position &+= 1 }; continue }
            let key = parseName()
            skipWhitespaceAndComments()
            if position &+ 1 < count && base[position] == 0x3E && base[position &+ 1] == 0x3E { position &+= 2; break }
            if let val = parseObject(depth: depth) {
                dict[key] = (val == .null) ? nil : val
            }
        }
        return .dict(dict)
    }

    // MARK: - Indirect Object

    mutating func parseIndirectObject(
        lengthResolver: ((PDFObject) -> Int?)? = nil
    ) -> (objNum: Int, genNum: Int, object: PDFObject)? {
        skipWhitespaceAndComments()
        guard let objNum = readInt(), let genNum = readInt(), consumeKeyword("obj") else { return nil }
        if consumeKeyword("endobj") { return (objNum, genNum, .null) }
        guard var obj = parseObject() else { return (objNum, genNum, .null) }
        if case .dict(let dict) = obj, consumeKeyword("stream") {
            obj = .stream(dict: dict, data: readStreamBody(dict: dict, lengthResolver: lengthResolver))
        }
        _ = consumeKeyword("endobj")
        return (objNum, genNum, obj)
    }

    private static let endstreamBytes: [UInt8] = Array("endstream".utf8)

    private mutating func readStreamBody(dict: [String: PDFObject], lengthResolver: ((PDFObject) -> Int?)?) -> Data {
        guard let base else { return Data() }
        if position < count {
            if base[position] == 0x0D { position &+= 1; if position < count && base[position] == 0x0A { position &+= 1 } }
            else if base[position] == 0x0A { position &+= 1 }
        }
        let streamStart = position
        let endstream = Self.endstreamBytes
        let resolvedLen = dict["Length"].flatMap { $0.intValue ?? lengthResolver?($0) }

        if let len = resolvedLen, len >= 0, streamStart &+ len <= count {
            var check = streamStart &+ len
            while check < count && Self.isWhitespace(base[check]) { check &+= 1 }
            if check &+ endstream.count <= count && memcmp(base.advanced(by: check), endstream, endstream.count) == 0 {
                position = check &+ endstream.count
                return Data(bytes: base.advanced(by: streamStart), count: len)
            }
        }
        if let found = Self.indexOf(endstream, base: base, count: count, from: streamStart) {
            var end = found
            if end > streamStart && base[end &- 1] == 0x0A { end &-= 1; if end > streamStart && base[end &- 1] == 0x0D { end &-= 1 } }
            else if end > streamStart && base[end &- 1] == 0x0D { end &-= 1 }
            position = found &+ endstream.count
            return Data(bytes: base.advanced(by: streamStart), count: end - streamStart)
        }
        if let len = resolvedLen, len >= 0, streamStart &+ len <= count {
            position = streamStart &+ len
            return Data(bytes: base.advanced(by: streamStart), count: len)
        }
        return Data()
    }

    static func indexOf(_ needle: [UInt8], base: UnsafePointer<UInt8>, count: Int, from start: Int) -> Int? {
        guard !needle.isEmpty, start >= 0, start &+ needle.count <= count else { return nil }
        return needle.withUnsafeBytes { nBuf -> Int? in
            guard let ptr = memmem(base.advanced(by: start), count - start, nBuf.baseAddress, needle.count) else { return nil }
            return UnsafePointer(ptr.assumingMemoryBound(to: UInt8.self)) - base
        }
    }
}

/// `Data`-backed convenience wrapper around `PDFByteLexer`.
struct PDFLexer {
    private let data: Data
    var position: Int

    init(data: Data, offset: Int = 0) {
        self.data = data
        self.position = max(0, min(offset, data.count))
    }

    private mutating func withByteLexer<R>(_ body: (inout PDFByteLexer) -> R) -> R {
        let start = position
        var end = start
        let r = data.withUnsafeBytes { raw in
            var inner = PDFByteLexer(buffer: raw.bindMemory(to: UInt8.self), offset: start)
            let res = body(&inner)
            end = inner.position
            return res
        }
        position = end
        return r
    }

    mutating func readInt() -> Int? { withByteLexer { $0.readInt() } }
    mutating func parseObject(depth: Int = 0) -> PDFObject? { withByteLexer { $0.parseObject(depth: depth) } }
    mutating func parseIndirectObject(lengthResolver: ((PDFObject) -> Int?)? = nil) -> (objNum: Int, genNum: Int, object: PDFObject)? {
        withByteLexer { $0.parseIndirectObject(lengthResolver: lengthResolver) }
    }

    static func indexOf(_ needle: [UInt8], in data: Data, from start: Int = 0) -> Int? {
        guard !needle.isEmpty, start >= 0, start + needle.count <= data.count else { return nil }
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            return PDFByteLexer.indexOf(needle, base: base, count: raw.count, from: start)
        }
    }

    static func lastIndexOf(_ needle: [UInt8], in data: Data, searchLimit: Int? = nil) -> Int? {
        guard !needle.isEmpty, data.count >= needle.count else { return nil }
        let minIdx = max(0, searchLimit.map { data.count - $0 } ?? 0)
        return data.range(of: Data(needle), options: .backwards, in: (data.startIndex + minIdx)..<data.endIndex)
            .map { $0.lowerBound - data.startIndex }
    }
}
