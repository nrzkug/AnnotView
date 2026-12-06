import Foundation

/// Pure-Swift PDF stream filter decoder & Flate encoder (ISO 32000-1 §7.4).
enum PDFStreamFilter {
    static func decode(_ data: Data, filter: PDFObject?, decodeParms: PDFObject?) throws -> Data {
        guard let filter, filter != .null else { return data }
        let names: [String]
        let parmsList: [[String: PDFObject]?]
        switch filter {
        case .name(let name):
            names = [name]
            parmsList = [decodeParms?.dictValue]
        case .array(let arr):
            names = arr.compactMap(\.nameValue)
            if case .array(let pArr) = decodeParms {
                parmsList = (0..<names.count).map { $0 < pArr.count ? pArr[$0].dictValue : nil }
            } else {
                parmsList = [decodeParms?.dictValue] + Array(repeating: nil, count: max(0, names.count - 1))
            }
        default:
            throw PDFCoreError.unsupportedFilter("Unexpected /Filter type")
        }

        var current = data
        for (idx, name) in names.enumerated() {
            let parms = idx < parmsList.count ? parmsList[idx] : nil
            switch name {
            case "FlateDecode", "Fl":
                current = try applyPredictorIfNeeded(try flateDecode(current), parms: parms)
            case "ASCIIHexDecode", "AHx":
                current = asciiHexDecode(current)
            case "ASCII85Decode", "A85":
                current = try ascii85Decode(current)
            case "LZWDecode", "LZW":
                let early = (parms?["EarlyChange"]?.intValue ?? 1) != 0
                current = try applyPredictorIfNeeded(try lzwDecode(current, earlyChange: early), parms: parms)
            case "Identity":
                break
            default:
                throw PDFCoreError.unsupportedFilter(name)
            }
        }
        return current
    }

    // MARK: - FlateDecode / FlateEncode

    static func flateDecode(_ data: Data) throws -> Data {
        guard !data.isEmpty else { return Data() }
        var deflateStart = 0
        if data.count >= 2 {
            let cmf = data[data.startIndex], flg = data[data.startIndex + 1]
            if (cmf & 0x0F) == 8 && (cmf >> 4) <= 7 && ((Int(cmf) << 8) + Int(flg)) % 31 == 0 {
                deflateStart = (flg & 0x20) != 0 ? 6 : 2
            }
        }
        if deflateStart > 0 && deflateStart < data.count {
            let stripped = data.subdata(in: (data.startIndex + deflateStart)..<data.endIndex)
            if let decoded = try? (stripped as NSData).decompressed(using: .zlib) as Data { return decoded }
            if stripped.count > 4,
               let decoded = try? (stripped.dropLast(4) as NSData).decompressed(using: .zlib) as Data { return decoded }
        }
        do {
            return try (data as NSData).decompressed(using: .zlib) as Data
        } catch {
            throw PDFCoreError.streamDecodeFailed("zlib inflate failed: \(error.localizedDescription)")
        }
    }

    static func flateEncode(_ data: Data) throws -> Data {
        let deflated: Data
        do {
            deflated = try (data as NSData).compressed(using: .zlib) as Data
        } catch {
            throw PDFCoreError.streamDecodeFailed("zlib deflate failed: \(error.localizedDescription)")
        }
        var out = Data(capacity: 2 + deflated.count + 4)
        out.append(contentsOf: [0x78, 0x9C])
        out.append(deflated)
        var s1: UInt32 = 1, s2: UInt32 = 0
        for b in data { s1 = (s1 + UInt32(b)) % 65521; s2 = (s2 + s1) % 65521 }
        let adler = (s2 << 16) | s1
        out.append(contentsOf: [UInt8((adler >> 24) & 0xFF), UInt8((adler >> 16) & 0xFF), UInt8((adler >> 8) & 0xFF), UInt8(adler & 0xFF)])
        return out
    }

    // MARK: - ASCIIHexDecode & ASCII85Decode

    static func asciiHexDecode(_ data: Data) -> Data {
        var out: [UInt8] = []
        out.reserveCapacity(data.count / 2)
        var high: UInt8?
        for b in data {
            if b == 0x3E { break }
            if PDFByteLexer.isWhitespace(b) { continue }
            guard let v = PDFByteLexer.hexValue(b) else { continue }
            if let hi = high { out.append((hi << 4) | v); high = nil } else { high = v }
        }
        if let hi = high { out.append(hi << 4) }
        return Data(out)
    }

    static func ascii85Decode(_ data: Data) throws -> Data {
        var out: [UInt8] = []
        out.reserveCapacity(data.count * 4 / 5)
        var acc: UInt64 = 0
        var count = 0

        for b in data {
            if PDFByteLexer.isWhitespace(b) { continue }
            if b == 0x7E { break } // '~'
            if b == 0x7A { // 'z'
                guard count == 0 else { throw PDFCoreError.streamDecodeFailed("Invalid 'z' inside ASCII85 group") }
                out.append(contentsOf: [0, 0, 0, 0])
                continue
            }
            guard b >= 0x21 && b <= 0x75 else { throw PDFCoreError.streamDecodeFailed("Invalid ASCII85 byte \(b)") }
            acc = acc * 85 + UInt64(b - 0x21)
            count += 1
            if count == 5 {
                let v = UInt32(truncatingIfNeeded: acc)
                out.append(contentsOf: [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
                acc = 0; count = 0
            }
        }
        if count > 0 {
            guard count >= 2 else { throw PDFCoreError.streamDecodeFailed("Truncated 1-byte ASCII85 group") }
            for _ in count..<5 { acc = acc * 85 + 84 }
            let v = UInt32(truncatingIfNeeded: acc)
            for shift in 0..<(count - 1) { out.append(UInt8((v >> (24 - shift * 8)) & 0xFF)) }
        }
        return Data(out)
    }

    // MARK: - LZWDecode (ISO 32000-1 §7.4.4)

    static func lzwDecode(_ data: Data, earlyChange: Bool = true) throws -> Data {
        let bytes = Array(data)
        var bitPos = 0
        let totalBits = bytes.count * 8

        func readBits(_ width: Int) -> Int? {
            guard bitPos + width <= totalBits else { return nil }
            var val = 0
            for _ in 0..<width {
                val = (val << 1) | Int((bytes[bitPos >> 3] >> (7 - (bitPos & 7))) & 1)
                bitPos += 1
            }
            return val
        }

        var table: [[UInt8]] = []
        var codeSize = 9
        func resetTable() {
            table = (0..<256).map { [UInt8($0)] } + [[], []]
            codeSize = 9
        }
        resetTable()

        var out: [UInt8] = []
        var prevSeq: [UInt8]?
        while let code = readBits(codeSize) {
            if code == 257 { break }
            if code == 256 { resetTable(); prevSeq = nil; continue }
            let entry: [UInt8]
            if code < table.count {
                entry = table[code]
            } else if code == table.count, let prev = prevSeq, let first = prev.first {
                entry = prev + [first]
            } else {
                throw PDFCoreError.streamDecodeFailed("Invalid LZW code \(code)")
            }
            out.append(contentsOf: entry)
            if let prev = prevSeq, let first = entry.first, table.count < 4096 {
                table.append(prev + [first])
                if table.count >= (1 << codeSize) - (earlyChange ? 1 : 0) && codeSize < 12 { codeSize += 1 }
            }
            prevSeq = entry
        }
        return Data(out)
    }

    // MARK: - Predictors (ISO 32000-1 §7.4.4.4)

    private static func applyPredictorIfNeeded(_ data: Data, parms: [String: PDFObject]?) throws -> Data {
        let predictor = parms?["Predictor"]?.intValue ?? 1
        guard predictor > 1 else { return data }
        let colors = max(1, parms?["Colors"]?.intValue ?? 1)
        let bpc = max(1, parms?["BitsPerComponent"]?.intValue ?? 8)
        let columns = max(1, parms?["Columns"]?.intValue ?? 1)
        if predictor == 2 { return decodeTIFFPredictor(data, colors: colors, bpc: bpc, columns: columns) }
        if (10...15).contains(predictor) { return try decodePNGPredictor(data, colors: colors, bpc: bpc, columns: columns) }
        throw PDFCoreError.streamDecodeFailed("Unsupported predictor \(predictor)")
    }

    private static func decodeTIFFPredictor(_ data: Data, colors: Int, bpc: Int, columns: Int) -> Data {
        let rowBytes = (columns * colors * bpc + 7) / 8
        guard rowBytes > 0 else { return data }
        var bytes = Array(data)
        let rowCount = bytes.count / rowBytes

        if bpc == 8 {
            for row in 0..<rowCount where colors < rowBytes {
                let s = row * rowBytes
                for i in colors..<rowBytes { bytes[s + i] &+= bytes[s + i - colors] }
            }
            return Data(bytes)
        }
        if bpc == 16 {
            let step = colors * 2
            for row in 0..<rowCount {
                let s = row * rowBytes
                for i in stride(from: step, to: rowBytes - 1, by: 2) {
                    let prev = (UInt16(bytes[s + i - step]) << 8) | UInt16(bytes[s + i - step + 1])
                    let sum = ((UInt16(bytes[s + i]) << 8) | UInt16(bytes[s + i + 1])) &+ prev
                    bytes[s + i] = UInt8(sum >> 8); bytes[s + i + 1] = UInt8(sum & 0xFF)
                }
            }
            return Data(bytes)
        }
        let mask = (1 << bpc) - 1
        var out = [UInt8](repeating: 0, count: bytes.count)
        for row in 0..<rowCount {
            let s = row * rowBytes
            var prev = [Int](repeating: 0, count: colors), bitOff = 0
            for idx in 0..<(columns * colors) {
                let c = idx % colors, bi = s + (bitOff >> 3), shift = 8 - bpc - (bitOff & 7)
                let val = (prev[c] + ((Int(bytes[bi]) >> shift) & mask)) & mask
                prev[c] = val
                out[bi] |= UInt8(val << shift)
                bitOff += bpc
            }
        }
        return Data(out)
    }

    private static func decodePNGPredictor(_ data: Data, colors: Int, bpc: Int, columns: Int) throws -> Data {
        let bpp = max(1, (colors * bpc + 7) / 8)
        let rowBytes = (columns * colors * bpc + 7) / 8
        guard rowBytes > 0, !data.isEmpty else { return Data() }

        let src = Array(data)
        var out: [UInt8] = []
        out.reserveCapacity((src.count / (rowBytes + 1) + 1) * rowBytes)
        var prevRow = [UInt8](repeating: 0, count: rowBytes)
        var currRow = [UInt8](repeating: 0, count: rowBytes)
        var offset = 0

        while offset < src.count {
            let filterType = src[offset]; offset += 1
            let avail = min(rowBytes, src.count - offset)
            guard avail > 0 else { break }
            guard filterType <= 4 else {
                throw PDFCoreError.streamDecodeFailed("Unknown PNG predictor filter type \(filterType)")
            }
            for i in 0..<avail {
                let raw = src[offset + i]
                let a = i >= bpp ? Int(currRow[i - bpp]) : 0
                let b = Int(prevRow[i])
                let c = i >= bpp ? Int(prevRow[i - bpp]) : 0
                let pred: UInt8
                switch filterType {
                case 0: pred = 0
                case 1: pred = UInt8(a)
                case 2: pred = UInt8(b)
                case 3: pred = UInt8((a + b) >> 1)
                default:
                    let p = a + b - c
                    let pa = abs(p - a), pb = abs(p - b), pc = abs(p - c)
                    pred = UInt8(pa <= pb && pa <= pc ? a : (pb <= pc ? b : c))
                }
                currRow[i] = raw &+ pred
            }
            out.append(contentsOf: currRow[0..<avail])
            swap(&prevRow, &currRow)
            offset += avail
        }
        return Data(out)
    }
}
