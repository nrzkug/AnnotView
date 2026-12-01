import Foundation

/// Spec-compliant PDF byte scanner & COS object parser (ISO 32000-1 §7.2–§7.3).
struct PDFLexer {
    private let data: Data
    private let count: Int
    var position: Int

    init(data: Data, offset: Int = 0) {
        self.data = data
        self.count = data.count
        self.position = max(0, min(offset, data.count))
    }

    var isAtEnd: Bool { position >= count }

    // MARK: - Character Classification (ISO 32000-1 Tables 1 & 2)

    @inline(__always)
    static func isWhitespace(_ b: UInt8) -> Bool {
        switch b {
        case 0x00, 0x09, 0x0A, 0x0C, 0x0D, 0x20:
            return true
        default:
            return false
        }
    }

    @inline(__always)
    static func isDelimiter(_ b: UInt8) -> Bool {
        switch b {
        case 0x28, 0x29, // ( )
             0x3C, 0x3E, // < >
             0x5B, 0x5D, // [ ]
             0x7B, 0x7D, // { }
             0x2F,       // /
             0x25:       // %
            return true
        default:
            return false
        }
    }

    @inline(__always)
    static func hexValue(_ b: UInt8) -> UInt8? {
        switch b {
        case 0x30...0x39: return b - 0x30
        case 0x41...0x46: return b - 0x41 + 10
        case 0x61...0x66: return b - 0x61 + 10
        default: return nil
        }
    }

    @inline(__always)
    private func byte(at index: Int) -> UInt8 {
        data[data.startIndex + index]
    }

    @inline(__always)
    private func peek() -> UInt8? {
        guard position < count else { return nil }
        return byte(at: position)
    }

    @inline(__always)
    private func peek(ahead: Int) -> UInt8? {
        let idx = position + ahead
        guard idx >= 0 && idx < count else { return nil }
        return byte(at: idx)
    }

    // MARK: - Whitespace, Comments & Lines

    mutating func skipWhitespaceAndComments() {
        while position < count {
            let b = byte(at: position)
            if Self.isWhitespace(b) {
                position += 1
            } else if b == 0x25 { // '%'
                position += 1
                while position < count {
                    let c = byte(at: position)
                    position += 1
                    if c == 0x0A || c == 0x0D {
                        if c == 0x0D && position < count && byte(at: position) == 0x0A {
                            position += 1
                        }
                        break
                    }
                }
            } else {
                break
            }
        }
    }

    /// Reads a single non-delimiter token (keyword or number) without advancing past delimiters.
    mutating func readToken() -> String? {
        skipWhitespaceAndComments()
        guard position < count else { return nil }
        let start = position
        while position < count {
            let b = byte(at: position)
            if Self.isWhitespace(b) || Self.isDelimiter(b) {
                break
            }
            position += 1
        }
        guard position > start else { return nil }
        let slice = data[(data.startIndex + start)..<(data.startIndex + position)]
        return String(decoding: slice, as: UTF8.self)
    }

    mutating func readInt() -> Int? {
        let saved = position
        skipWhitespaceAndComments()
        guard position < count else {
            position = saved
            return nil
        }
        let start = position
        var isNegative = false
        let first = byte(at: position)
        if first == 0x2D { // '-'
            isNegative = true
            position += 1
        } else if first == 0x2B { // '+'
            position += 1
        }
        var hasDigit = false
        var value: Int = 0
        while position < count {
            let b = byte(at: position)
            if b >= 0x30 && b <= 0x39 {
                hasDigit = true
                let digit = Int(b - 0x30)
                let (mul, overflow1) = value.multipliedReportingOverflow(by: 10)
                if overflow1 {
                    position = saved
                    return nil
                }
                let (next, overflow2) = isNegative
                    ? mul.subtractingReportingOverflow(digit)
                    : mul.addingReportingOverflow(digit)
                if overflow2 {
                    position = saved
                    return nil
                }
                value = next
                position += 1
            } else if Self.isWhitespace(b) || Self.isDelimiter(b) {
                break
            } else {
                position = saved
                return nil
            }
        }
        guard hasDigit, position > start else {
            position = saved
            return nil
        }
        return value
    }

    /// Reads a single-byte keyword token (such as `"n"` or `"f"` in classic xref tables)
    /// without allocating a `String`. Returns `nil` if the next token is not a single byte.
    mutating func readSingleByteToken() -> UInt8? {
        let saved = position
        skipWhitespaceAndComments()
        guard position < count else {
            position = saved
            return nil
        }
        let b = byte(at: position)
        guard !Self.isWhitespace(b), !Self.isDelimiter(b) else {
            position = saved
            return nil
        }
        let next = position + 1
        if next < count {
            let nb = byte(at: next)
            if !Self.isWhitespace(nb) && !Self.isDelimiter(nb) {
                position = saved
                return nil
            }
        }
        position = next
        return b
    }

    /// Reads until the next CR/LF/CRLF (consuming the line terminator).
    mutating func readLine() -> String? {
        guard position < count else { return nil }
        let start = position
        while position < count {
            let b = byte(at: position)
            if b == 0x0A || b == 0x0D {
                let end = position
                position += 1
                if b == 0x0D && position < count && byte(at: position) == 0x0A {
                    position += 1
                }
                let slice = data[(data.startIndex + start)..<(data.startIndex + end)]
                return String(decoding: slice, as: UTF8.self)
            }
            position += 1
        }
        let slice = data[(data.startIndex + start)..<(data.startIndex + position)]
        return String(decoding: slice, as: UTF8.self)
    }

    // MARK: - Object Parsing

    mutating func parseObject(depth: Int = 0) -> PDFObject? {
        guard depth < 128 else { return nil }
        skipWhitespaceAndComments()
        guard let b = peek() else { return nil }

        switch b {
        case 0x28: // '(' literal string
            return .string(parseLiteralString())

        case 0x3C: // '<' hex string or '<<' dict
            if peek(ahead: 1) == 0x3C {
                return parseDict(depth: depth + 1)
            } else {
                return .string(parseHexString())
            }

        case 0x5B: // '[' array
            return parseArray(depth: depth + 1)

        case 0x2F: // '/' name
            return .name(parseName())

        case 0x5D, 0x3E: // unexpected ']' or '>'
            return nil

        default:
            return parseAtomOrIndirectRef()
        }
    }

    private mutating func parseAtomOrIndirectRef() -> PDFObject? {
        let saved = position
        skipWhitespaceAndComments()
        guard position < count else { return nil }
        let start = position
        while position < count {
            let b = byte(at: position)
            if Self.isWhitespace(b) || Self.isDelimiter(b) {
                break
            }
            position += 1
        }
        let end = position
        let len = end - start
        guard len > 0 else { return nil }

        let first = byte(at: start)

        // Keywords: null, true, false (byte-matched with zero String allocation)
        if first == 0x6E && len == 4 // 'n' -> "null"
            && byte(at: start + 1) == 0x75
            && byte(at: start + 2) == 0x6C
            && byte(at: start + 3) == 0x6C
        {
            return .null
        }
        if first == 0x74 && len == 4 // 't' -> "true"
            && byte(at: start + 1) == 0x72
            && byte(at: start + 2) == 0x75
            && byte(at: start + 3) == 0x65
        {
            return .bool(true)
        }
        if first == 0x66 && len == 5 // 'f' -> "false"
            && byte(at: start + 1) == 0x61
            && byte(at: start + 2) == 0x6C
            && byte(at: start + 3) == 0x73
            && byte(at: start + 4) == 0x65
        {
            return .bool(false)
        }

        // Numeric values: leading digit, '+', '-', or '.'
        if (first >= 0x30 && first <= 0x39) || first == 0x2B || first == 0x2D || first == 0x2E {
            if let intVal = parseStrictInt64(from: start, to: end) {
                // Look ahead for `N G R` indirect reference (only if N >= 0)
                if intVal >= 0 && intVal <= Int64(Int.max) {
                    let afterFirst = position
                    skipWhitespaceAndComments()
                    if position < count {
                        let nextFirst = byte(at: position)
                        if (nextFirst >= 0x30 && nextFirst <= 0x39) || nextFirst == 0x2B {
                            let genStart = position
                            while position < count {
                                let b = byte(at: position)
                                if Self.isWhitespace(b) || Self.isDelimiter(b) { break }
                                position += 1
                            }
                            if let genVal = parseStrictInt64(from: genStart, to: position),
                               genVal >= 0 && genVal <= Int64(Int.max)
                            {
                                skipWhitespaceAndComments()
                                if position < count && byte(at: position) == 0x52 { // 'R'
                                    let afterR = position + 1
                                    if afterR == count
                                        || Self.isWhitespace(byte(at: afterR))
                                        || Self.isDelimiter(byte(at: afterR))
                                    {
                                        position = afterR
                                        return .indirectRef(objNum: Int(intVal), genNum: Int(genVal))
                                    }
                                }
                            }
                        }
                    }
                    position = afterFirst
                }
                return .int(intVal)
            }

            if let doubleVal = parseStrictDouble(from: start, to: end) {
                return .real(doubleVal)
            }
        }

        // Unknown keyword (e.g., "endobj", "endstream", "stream", "xref") — rewind so caller sees it
        position = saved
        return nil
    }

    private func parseStrictInt64(from start: Int, to end: Int) -> Int64? {
        guard start < end else { return nil }
        var idx = start
        var isNegative = false
        let first = byte(at: idx)
        if first == 0x2D {
            isNegative = true
            idx += 1
        } else if first == 0x2B {
            idx += 1
        }
        guard idx < end else { return nil }
        var value: Int64 = 0
        while idx < end {
            let b = byte(at: idx)
            guard b >= 0x30 && b <= 0x39 else { return nil }
            let digit = Int64(b - 0x30)
            let (mul, ov1) = value.multipliedReportingOverflow(by: 10)
            if ov1 { return nil }
            let (next, ov2) = isNegative
                ? mul.subtractingReportingOverflow(digit)
                : mul.addingReportingOverflow(digit)
            if ov2 { return nil }
            value = next
            idx += 1
        }
        return value
    }

    private func parseStrictDouble(from start: Int, to end: Int) -> Double? {
        guard start < end else { return nil }
        var idx = start
        var isNegative = false
        let first = byte(at: idx)
        if first == 0x2D {
            isNegative = true
            idx += 1
        } else if first == 0x2B {
            idx += 1
        }
        var hasDigit = false
        var dotCount = 0
        var mantissa: UInt64 = 0
        var fracDigits = 0
        var digitCount = 0
        var fastOverflow = false

        while idx < end {
            let b = byte(at: idx)
            if b == 0x2E { // '.'
                dotCount += 1
                if dotCount > 1 { return nil }
            } else if b >= 0x30 && b <= 0x39 {
                hasDigit = true
                digitCount += 1
                if !fastOverflow {
                    if digitCount <= 15 {
                        mantissa = mantissa * 10 + UInt64(b - 0x30)
                        if dotCount == 1 {
                            fracDigits += 1
                        }
                    } else {
                        fastOverflow = true
                    }
                }
            } else {
                return nil
            }
            idx += 1
        }
        guard hasDigit else { return nil }

        if !fastOverflow {
            var val = Double(mantissa)
            if fracDigits > 0 {
                val /= Self.pow10Table[fracDigits]
            }
            return isNegative ? -val : val
        }
        let slice = data[(data.startIndex + start)..<(data.startIndex + end)]
        return Double(String(decoding: slice, as: UTF8.self))
    }

    private static let pow10Table: [Double] = [
        1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7,
        1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
    ]

    // MARK: - Literal String (...)

    private mutating func parseLiteralString() -> Data {
        // Consume '('
        position += 1
        let start = position

        // Fast path: unescaped, non-nested literal string without CR
        while position < count {
            let b = byte(at: position)
            if b == 0x29 { // ')'
                let slice = data[(data.startIndex + start)..<(data.startIndex + position)]
                position += 1
                return Data(slice)
            }
            if b == 0x28 || b == 0x5C || b == 0x0D { // '(', '\', CR
                break
            }
            position += 1
        }

        if position >= count {
            let slice = data[(data.startIndex + start)..<(data.startIndex + position)]
            return Data(slice)
        }

        var bytes: [UInt8] = Array(data[(data.startIndex + start)..<(data.startIndex + position)])
        var parenDepth = 1

        while position < count && parenDepth > 0 {
            let b = byte(at: position)
            position += 1

            switch b {
            case 0x28: // '('
                parenDepth += 1
                bytes.append(b)

            case 0x29: // ')'
                parenDepth -= 1
                if parenDepth > 0 {
                    bytes.append(b)
                }

            case 0x5C: // '\'
                guard position < count else { break }
                let esc = byte(at: position)
                position += 1
                switch esc {
                case 0x6E: bytes.append(0x0A) // \n
                case 0x72: bytes.append(0x0D) // \r
                case 0x74: bytes.append(0x09) // \t
                case 0x62: bytes.append(0x08) // \b
                case 0x66: bytes.append(0x0C) // \f
                case 0x28: bytes.append(0x28) // \(
                case 0x29: bytes.append(0x29) // \)
                case 0x5C: bytes.append(0x5C) // \\
                case 0x0D: // \<CR> or \<CR><LF> line continuation
                    if position < count && byte(at: position) == 0x0A {
                        position += 1
                    }
                case 0x0A: // \<LF> line continuation
                    break
                case 0x30...0x37: // Octal \d, \dd, \ddd
                    var val = Int(esc - 0x30)
                    for _ in 0..<2 {
                        if position < count {
                            let next = byte(at: position)
                            if next >= 0x30 && next <= 0x37 {
                                val = (val << 3) | Int(next - 0x30)
                                position += 1
                            } else {
                                break
                            }
                        }
                    }
                    bytes.append(UInt8(val & 0xFF))
                default:
                    // Per ISO 32000-1 §7.3.4.2, unknown escape ignores the backslash
                    bytes.append(esc)
                }

            case 0x0D: // Unescaped CR or CRLF normalizes to LF (0x0A)
                if position < count && byte(at: position) == 0x0A {
                    position += 1
                }
                bytes.append(0x0A)

            default:
                bytes.append(b)
            }
        }

        return Data(bytes)
    }

    // MARK: - Hex String <...>

    private mutating func parseHexString() -> Data {
        // Consume '<'
        position += 1
        var bytes: [UInt8] = []
        var highNibble: UInt8?

        while position < count {
            let b = byte(at: position)
            position += 1
            if b == 0x3E { // '>'
                break
            }
            if Self.isWhitespace(b) {
                continue
            }
            if let v = Self.hexValue(b) {
                if let hi = highNibble {
                    bytes.append((hi << 4) | v)
                    highNibble = nil
                } else {
                    highNibble = v
                }
            }
        }

        // Odd number of hex digits: pad trailing 0
        if let hi = highNibble {
            bytes.append(hi << 4)
        }

        return Data(bytes)
    }

    // MARK: - Name /...

    private mutating func parseName() -> String {
        // Consume '/'
        position += 1
        let start = position

        // Fast path: no `#XX` hex escapes (true for >99.9% of PDF names)
        var hasHashEscape = false
        while position < count {
            let b = byte(at: position)
            if Self.isWhitespace(b) || Self.isDelimiter(b) {
                break
            }
            if b == 0x23 { // '#'
                hasHashEscape = true
                break
            }
            position += 1
        }

        if !hasHashEscape {
            let slice = data[(data.startIndex + start)..<(data.startIndex + position)]
            return String(decoding: slice, as: UTF8.self)
        }

        var bytes: [UInt8] = Array(data[(data.startIndex + start)..<(data.startIndex + position)])
        while position < count {
            let b = byte(at: position)
            if Self.isWhitespace(b) || Self.isDelimiter(b) {
                break
            }
            if b == 0x23, // '#'
               position + 2 < count,
               let hi = Self.hexValue(byte(at: position + 1)),
               let lo = Self.hexValue(byte(at: position + 2))
            {
                bytes.append((hi << 4) | lo)
                position += 3
            } else {
                bytes.append(b)
                position += 1
            }
        }

        return String(bytes: bytes, encoding: .utf8)
            ?? String(bytes: bytes, encoding: .isoLatin1)
            ?? ""
    }

    // MARK: - Array [...]

    private mutating func parseArray(depth: Int) -> PDFObject {
        // Consume '['
        position += 1
        var items: [PDFObject] = []

        while position < count {
            skipWhitespaceAndComments()
            guard let b = peek() else { break }
            if b == 0x5D { // ']'
                position += 1
                break
            }
            if let item = parseObject(depth: depth) {
                items.append(item)
            } else {
                // Skip unexpected token to avoid infinite loop
                if readToken() == nil {
                    position += 1
                }
            }
        }

        return .array(items)
    }

    // MARK: - Dictionary <<...>>

    private mutating func parseDict(depth: Int) -> PDFObject {
        // Consume '<<'
        position += 2
        var dict: [String: PDFObject] = [:]

        while position < count {
            skipWhitespaceAndComments()
            guard let b = peek() else { break }
            if b == 0x3E && peek(ahead: 1) == 0x3E { // '>>'
                position += 2
                break
            }
            guard b == 0x2F else {
                // Malformed entry; attempt recovery
                if readToken() == nil {
                    position += 1
                }
                continue
            }
            let key = parseName()
            skipWhitespaceAndComments()
            if peek() == 0x3E && peek(ahead: 1) == 0x3E {
                position += 2
                break
            }
            if let val = parseObject(depth: depth) {
                if val != .null {
                    dict[key] = val
                } else {
                    // Per ISO 32000-1 §7.3.7, a dictionary entry whose value is null is equivalent to absent,
                    // though storing .null is harmless if not present. Omit null entries cleanly.
                    dict.removeValue(forKey: key)
                }
            }
        }

        return .dict(dict)
    }

    /// Matches an exact ASCII keyword token at the current position (after skipping whitespace/comments)
    /// without allocating a `String`. Advances `position` past the keyword on match; leaves `position` unchanged otherwise.
    private mutating func consumeKeyword(_ bytes: [UInt8]) -> Bool {
        let saved = position
        skipWhitespaceAndComments()
        let len = bytes.count
        guard position + len <= count else {
            position = saved
            return false
        }
        for i in 0..<len {
            if byte(at: position + i) != bytes[i] {
                position = saved
                return false
            }
        }
        let after = position + len
        if after < count {
            let nb = byte(at: after)
            if !Self.isWhitespace(nb) && !Self.isDelimiter(nb) {
                position = saved
                return false
            }
        }
        position = after
        return true
    }

    private static let kwObj: [UInt8] = [0x6F, 0x62, 0x6A] // "obj"
    private static let kwEndObj: [UInt8] = [0x65, 0x6E, 0x64, 0x6F, 0x62, 0x6A] // "endobj"
    private static let kwStream: [UInt8] = [0x73, 0x74, 0x72, 0x65, 0x61, 0x6D] // "stream"

    // MARK: - Indirect Object (N G obj ... [stream ... endstream] ... endobj)

    mutating func parseIndirectObject(
        lengthResolver: ((PDFObject) -> Int?)? = nil
    ) -> (objNum: Int, genNum: Int, object: PDFObject)? {
        skipWhitespaceAndComments()
        guard let objNum = readInt(),
              let genNum = readInt(),
              consumeKeyword(Self.kwObj)
        else { return nil }

        // Empty indirect object (`N G obj endobj`) -> `.null`
        if consumeKeyword(Self.kwEndObj) {
            return (objNum, genNum, .null)
        }

        guard var obj = parseObject() else {
            return (objNum, genNum, .null)
        }

        // Check for stream following a dictionary
        if case .dict(let dict) = obj {
            if consumeKeyword(Self.kwStream) {
                let streamData = readStreamBody(dict: dict, lengthResolver: lengthResolver)
                obj = .stream(dict: dict, data: streamData)
            }
        }

        // Consume optional trailing `endobj`
        _ = consumeKeyword(Self.kwEndObj)

        return (objNum, genNum, obj)
    }

    private mutating func readStreamBody(
        dict: [String: PDFObject],
        lengthResolver: ((PDFObject) -> Int?)?
    ) -> Data {
        // ISO 32000-1 §7.3.8.1: `stream` is followed by CRLF or LF (some generators emit CR only).
        if position < count {
            let b = byte(at: position)
            if b == 0x0D {
                position += 1
                if position < count && byte(at: position) == 0x0A {
                    position += 1
                }
            } else if b == 0x0A {
                position += 1
            }
        }

        let streamStart = position
        let endstreamBytes: [UInt8] = Array("endstream".utf8)

        // Try declared /Length first
        var resolvedLength: Int?
        if let lengthObj = dict["Length"] {
            if let directLen = lengthObj.intValue {
                resolvedLength = directLen
            } else if let resolver = lengthResolver {
                resolvedLength = resolver(lengthObj)
            }
        }

        if let len = resolvedLength, len >= 0, streamStart + len <= count {
            // Verify `endstream` appears right after streamStart + len (allowing whitespace/EOL)
            var checkPos = streamStart + len
            while checkPos < count && Self.isWhitespace(byte(at: checkPos)) {
                checkPos += 1
            }
            if matches(endstreamBytes, at: checkPos) {
                let body = data[(data.startIndex + streamStart)..<(data.startIndex + streamStart + len)]
                position = checkPos + endstreamBytes.count
                return Data(body)
            }
        }

        // Fallback: scan forward for `endstream`
        if let foundPos = Self.indexOf(endstreamBytes, in: data, from: streamStart) {
            var streamEnd = foundPos
            // Strip a single trailing EOL before `endstream`
            if streamEnd > streamStart && byte(at: streamEnd - 1) == 0x0A {
                streamEnd -= 1
                if streamEnd > streamStart && byte(at: streamEnd - 1) == 0x0D {
                    streamEnd -= 1
                }
            } else if streamEnd > streamStart && byte(at: streamEnd - 1) == 0x0D {
                streamEnd -= 1
            }
            let body = data[(data.startIndex + streamStart)..<(data.startIndex + streamEnd)]
            position = foundPos + endstreamBytes.count
            return Data(body)
        }

        // Last resort: if declared length was in bounds even without `endstream`, return it
        if let len = resolvedLength, len >= 0, streamStart + len <= count {
            let body = data[(data.startIndex + streamStart)..<(data.startIndex + streamStart + len)]
            position = streamStart + len
            return Data(body)
        }

        return Data()
    }

    private func matches(_ needle: [UInt8], at offset: Int) -> Bool {
        guard offset >= 0 && offset + needle.count <= count else { return false }
        for i in 0..<needle.count {
            if byte(at: offset + i) != needle[i] { return false }
        }
        return true
    }

    // MARK: - Byte Search Utilities

    static func indexOf(_ needle: [UInt8], in data: Data, from start: Int = 0) -> Int? {
        guard !needle.isEmpty, start >= 0, start + needle.count <= data.count else { return nil }
        return data.withUnsafeBytes { rawBuf -> Int? in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let n = needle.count
            let limit = data.count - n
            let first = needle[0]
            var i = start
            while i <= limit {
                if base[i] == first {
                    var matched = true
                    var j = 1
                    while j < n {
                        if base[i + j] != needle[j] {
                            matched = false
                            break
                        }
                        j += 1
                    }
                    if matched { return i }
                }
                i += 1
            }
            return nil
        }
    }

    static func lastIndexOf(_ needle: [UInt8], in data: Data, searchLimit: Int? = nil) -> Int? {
        guard !needle.isEmpty, data.count >= needle.count else { return nil }
        let minIndex = max(0, searchLimit.map { data.count - $0 } ?? 0)
        return data.withUnsafeBytes { rawBuf -> Int? in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let n = needle.count
            let first = needle[0]
            var i = data.count - n
            while i >= minIndex {
                if base[i] == first {
                    var matched = true
                    var j = 1
                    while j < n {
                        if base[i + j] != needle[j] {
                            matched = false
                            break
                        }
                        j += 1
                    }
                    if matched { return i }
                }
                i -= 1
            }
            return nil
        }
    }
}
