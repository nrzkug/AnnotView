import CommonCrypto
import CryptoKit
import Foundation

enum PDFSecurityError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedFilter(String), unsupportedVersion(v: Int, r: Int), unsupportedCryptFilter(String)
    case missingRequiredEntry(String), invalidEntry(String), passwordRequired, cryptoFailure(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedFilter(let f): "Unsupported PDF security filter: /\(f)"
        case .unsupportedVersion(let v, let r): "Unsupported PDF encryption version /V \(v) /R \(r)"
        case .unsupportedCryptFilter(let m): "Unsupported PDF crypt filter method: /\(m)"
        case .missingRequiredEntry(let k): "Missing required /\(k) entry in /Encrypt dictionary"
        case .invalidEntry(let d): "Invalid /Encrypt dictionary entry: \(d)"
        case .passwordRequired: "This PDF requires a password to open"
        case .cryptoFailure(let d): "PDF cryptographic operation failed: \(d)"
        }
    }
}

/// Pure-Swift ISO 32000-1 / 32000-2 Standard Security Handler (`/Filter /Standard`).
struct PDFSecurityHandler: Sendable {
    enum CryptMethod: Equatable, Sendable { case none, rc4, aes128, aes256 }

    static let standardPadding: [UInt8] = [
        0x28, 0xBF, 0x4E, 0x5E, 0x4E, 0x75, 0x8A, 0x41, 0x64, 0x00, 0x4E, 0x56, 0xFF, 0xFA, 0x01, 0x08,
        0x2E, 0x2E, 0x00, 0xB6, 0xD0, 0x68, 0x3E, 0x80, 0x2F, 0x0C, 0xA9, 0xFE, 0x64, 0x53, 0x69, 0x7A,
    ]

    let version, revision: Int
    let encryptMetadata: Bool
    let permissions: Int32
    let fileEncryptionKey: Data
    let stringMethod, streamMethod: CryptMethod

    private struct R2to4Params {
        let oValue, uValue: Data
        let pBits: UInt32
        let fileID: Data?
        let keyLengthBytes, revision: Int
        let encryptMetadata: Bool
    }

    init(encryptDict: [String: PDFObject], fileID: Data?, password: String = "") throws {
        if let filter = encryptDict["Filter"]?.nameValue, filter != "Standard" {
            throw PDFSecurityError.unsupportedFilter(filter)
        }
        let v = encryptDict["V"]?.intValue ?? 0
        guard let r = encryptDict["R"]?.intValue else { throw PDFSecurityError.missingRequiredEntry("R") }
        guard [1, 2, 4, 5].contains(v), [2, 3, 4, 5, 6].contains(r) else {
            throw PDFSecurityError.unsupportedVersion(v: v, r: r)
        }
        guard let rawP = encryptDict["P"]?.int64Value else { throw PDFSecurityError.missingRequiredEntry("P") }
        let pBits = UInt32(truncatingIfNeeded: rawP)
        (version, revision, permissions) = (v, r, Int32(bitPattern: pBits))
        encryptMetadata = r >= 4 ? (encryptDict["EncryptMetadata"]?.boolValue ?? true) : true

        let (strM, stmM, keyLen) = try Self.resolveCryptMethods(encryptDict: encryptDict, version: v, revision: r)
        (stringMethod, streamMethod) = (strM, stmM)

        guard let oData = encryptDict["O"]?.stringData else { throw PDFSecurityError.missingRequiredEntry("O") }
        guard let uData = encryptDict["U"]?.stringData else { throw PDFSecurityError.missingRequiredEntry("U") }

        if r <= 4 {
            let minU = r == 2 ? 32 : 16
            guard oData.count >= 32, uData.count >= minU else {
                throw PDFSecurityError.invalidEntry("Invalid /O or /U length for R=\(r)")
            }
            let params = R2to4Params(
                oValue: Data(oData.prefix(32)), uValue: Data(uData.prefix(32)),
                pBits: pBits, fileID: fileID, keyLengthBytes: keyLen, revision: r, encryptMetadata: encryptMetadata
            )
            let pwd = Data(password.utf8)
            guard let key = Self.authenticateUser(password: pwd, params) ?? Self.authenticateOwner(password: pwd, params) else {
                throw PDFSecurityError.passwordRequired
            }
            fileEncryptionKey = key
        } else {
            guard uData.count >= 48 else { throw PDFSecurityError.invalidEntry("/U must be >= 48 bytes for R=\(r)") }
            let pwd = Data(password.utf8.prefix(127))
            guard let key = try Self.authenticateR5R6(
                password: pwd, revision: r, uValue: uData, oValue: oData,
                ueValue: encryptDict["UE"]?.stringData, oeValue: encryptDict["OE"]?.stringData
            ) else {
                throw PDFSecurityError.passwordRequired
            }
            fileEncryptionKey = key
        }
    }

    // MARK: - Public Encrypt / Decrypt API

    func decryptString(_ data: Data, objNum: Int, genNum: Int) -> Data { crypt(data, method: stringMethod, objNum: objNum, genNum: genNum, encrypt: false) }
    func decryptStream(_ data: Data, objNum: Int, genNum: Int) -> Data { crypt(data, method: streamMethod, objNum: objNum, genNum: genNum, encrypt: false) }
    func encryptString(_ data: Data, objNum: Int, genNum: Int) -> Data { crypt(data, method: stringMethod, objNum: objNum, genNum: genNum, encrypt: true) }
    func encryptStream(_ data: Data, objNum: Int, genNum: Int) -> Data { crypt(data, method: streamMethod, objNum: objNum, genNum: genNum, encrypt: true) }

    // MARK: - Crypt Method Resolution

    private static func resolveCryptMethods(
        encryptDict: [String: PDFObject], version: Int, revision: Int
    ) throws -> (CryptMethod, CryptMethod, Int) {
        if version == 1 { return (.rc4, .rc4, 5) }
        if version == 2 { return (.rc4, .rc4, max(5, min(16, (encryptDict["Length"]?.intValue ?? 40) / 8))) }

        let cfDict = encryptDict["CF"]?.dictValue ?? [:]
        func resolveFilter(_ name: String) throws -> (CryptMethod, Int?) {
            if name == "Identity" { return (.none, nil) }
            guard let d = cfDict[name]?.dictValue else { throw PDFSecurityError.unsupportedCryptFilter(name) }
            let cfm = d["CFM"]?.nameValue ?? "None"
            let method: CryptMethod = switch cfm {
            case "None": .none
            case "V2": .rc4
            case "AESV2": .aes128
            case "AESV3": .aes256
            default: throw PDFSecurityError.unsupportedCryptFilter(cfm)
            }
            let len = d["Length"]?.intValue.flatMap { $0 > 0 ? ($0 < 40 ? $0 : $0 / 8) : nil }
            return (method, len)
        }

        let (stmM, stmLen) = try resolveFilter(encryptDict["StmF"]?.nameValue ?? "Identity")
        let (strM, strLen) = try resolveFilter(encryptDict["StrF"]?.nameValue ?? "Identity")
        if version == 5 || revision >= 5 { return (strM, stmM, 32) }
        let topLen = encryptDict["Length"]?.intValue.map { $0 < 40 ? $0 : $0 / 8 }
        return (strM, stmM, max(5, min(16, stmLen ?? strLen ?? topLen ?? 16)))
    }

    // MARK: - Per-Object Encryption / Decryption

    private func crypt(_ data: Data, method: CryptMethod, objNum: Int, genNum: Int, encrypt: Bool) -> Data {
        switch method {
        case .none:
            return data
        case .rc4:
            guard !data.isEmpty else { return data }
            return Self.rc4(key: deriveObjectKey(objNum: objNum, genNum: genNum, isAES: false), data: data)
        case .aes128, .aes256:
            let key = method == .aes256 ? fileEncryptionKey : deriveObjectKey(objNum: objNum, genNum: genNum, isAES: true)
            return encrypt ? Self.aesEncryptWithIVPrefix(data: data, key: key) : Self.aesDecryptWithIVPrefix(data: data, key: key)
        }
    }

    private func deriveObjectKey(objNum: Int, genNum: Int, isAES: Bool) -> Data {
        var input = Data(capacity: fileEncryptionKey.count + 9)
        input.append(fileEncryptionKey)
        input.append(contentsOf: [
            UInt8(objNum & 0xFF), UInt8((objNum >> 8) & 0xFF), UInt8((objNum >> 16) & 0xFF),
            UInt8(genNum & 0xFF), UInt8((genNum >> 8) & 0xFF),
        ])
        if isAES { input.append(contentsOf: [0x73, 0x41, 0x6C, 0x54]) } // "sAlT"
        return Data(Data(Insecure.MD5.hash(data: input)).prefix(min(fileEncryptionKey.count + 5, 16)))
    }

    // MARK: - R = 2, 3, 4 Authentication

    private static func padPassword(_ password: Data) -> Data {
        var padded = Data(password.prefix(32))
        if padded.count < 32 { padded.append(contentsOf: standardPadding.prefix(32 - padded.count)) }
        return padded
    }

    private static func rc4Rounds<S: Sequence>(_ data: Data, key: Data, xorValues: S) -> Data where S.Element == UInt8 {
        let keyBytes = Array(key)
        return xorValues.reduce(data) { acc, x in rc4(key: Data(keyBytes.map { $0 ^ x }), data: acc) }
    }

    private static func computeEncryptionKey(password: Data, _ p: R2to4Params) -> Data {
        var input = Data(capacity: 72 + (p.fileID?.count ?? 0))
        input.append(padPassword(password))
        input.append(p.oValue.prefix(32))
        input.append(contentsOf: [
            UInt8(p.pBits & 0xFF), UInt8((p.pBits >> 8) & 0xFF),
            UInt8((p.pBits >> 16) & 0xFF), UInt8((p.pBits >> 24) & 0xFF),
        ])
        if let id = p.fileID, !id.isEmpty { input.append(id) }
        if p.revision >= 4 && !p.encryptMetadata { input.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF]) }

        var hash = Data(Insecure.MD5.hash(data: input))
        let n = p.revision == 2 ? 5 : p.keyLengthBytes
        if p.revision >= 3 {
            for _ in 0..<50 { hash = Data(Insecure.MD5.hash(data: Data(hash.prefix(n)))) }
        }
        return Data(hash.prefix(n))
    }

    private static func authenticateUser(password: Data, _ p: R2to4Params) -> Data? {
        let key = computeEncryptionKey(password: password, p)
        if p.revision == 2 {
            return rc4(key: key, data: Data(standardPadding)) == Data(p.uValue.prefix(32)) ? key : nil
        }
        var hashInput = Data(standardPadding)
        if let id = p.fileID, !id.isEmpty { hashInput.append(id) }
        let initial = rc4(key: key, data: Data(Insecure.MD5.hash(data: hashInput)))
        let result = rc4Rounds(initial, key: key, xorValues: UInt8(1)...UInt8(19))
        return result == Data(p.uValue.prefix(16)) ? key : nil
    }

    private static func authenticateOwner(password: Data, _ p: R2to4Params) -> Data? {
        var hash = Data(Insecure.MD5.hash(data: padPassword(password)))
        if p.revision >= 3 { for _ in 0..<50 { hash = Data(Insecure.MD5.hash(data: hash)) } }
        let rc4Key = Data(hash.prefix(p.revision == 2 ? 5 : p.keyLengthBytes))
        let oPrefix = Data(p.oValue.prefix(32))
        let userPwd = p.revision == 2
            ? rc4(key: rc4Key, data: oPrefix)
            : rc4Rounds(oPrefix, key: rc4Key, xorValues: (UInt8(0)...UInt8(19)).reversed())
        return authenticateUser(password: userPwd, p)
    }

    // MARK: - R = 5, 6 Authentication (ISO 32000-2 Algorithms 2.A & 2.B)

    private static func authenticateR5R6(
        password: Data, revision: Int, uValue: Data, oValue: Data, ueValue: Data?, oeValue: Data?
    ) throws -> Data? {
        let zeroIV = Data(repeating: 0, count: 16)
        func check(entry: Data, encryptedKey: Data?, missingKeyName: String?, uKey: Data) throws -> Data? {
            let bytes = Array(entry)
            let hash = try computeHashR5R6(password: password, salt: Data(bytes[32..<40]), uKey: uKey, revision: revision)
            guard hash == Data(bytes[0..<32]) else { return nil }
            guard let encryptedKey, encryptedKey.count == 32 else {
                if let missingKeyName { throw PDFSecurityError.missingRequiredEntry(missingKeyName) }
                return nil
            }
            let intermediate = try computeHashR5R6(password: password, salt: Data(bytes[40..<48]), uKey: uKey, revision: revision)
            return try ccCrypt(algorithm: CCAlgorithm(kCCAlgorithmAES), operation: CCOperation(kCCDecrypt),
                               options: 0, key: intermediate, iv: zeroIV, data: encryptedKey)
        }
        if let key = try check(entry: uValue, encryptedKey: ueValue, missingKeyName: "UE", uKey: Data()) { return key }
        if oValue.count >= 48 {
            return try check(entry: oValue, encryptedKey: oeValue, missingKeyName: nil, uKey: Data(uValue.prefix(48)))
        }
        return nil
    }

    static func computeHashR5R6(password: Data, salt: Data, uKey: Data, revision: Int) throws -> Data {
        var k = Data(SHA256.hash(data: password + salt + uKey))
        guard revision != 5 else { return k }
        var round = 0, lastByte: UInt8 = 0
        repeat {
            let chunk = password + k + uKey
            var k1 = Data(capacity: chunk.count * 64)
            for _ in 0..<64 { k1.append(chunk) }
            let e = try ccCrypt(
                algorithm: CCAlgorithm(kCCAlgorithmAES), operation: CCOperation(kCCEncrypt), options: 0,
                key: Data(k.prefix(16)), iv: Data(k.dropFirst(16).prefix(16)), data: k1
            )
            let mod3 = e.prefix(16).reduce(0) { $0 + Int($1) } % 3
            k = mod3 == 0 ? Data(SHA256.hash(data: e)) : (mod3 == 1 ? Data(SHA384.hash(data: e)) : Data(SHA512.hash(data: e)))
            lastByte = e.last ?? 0
            round += 1
        } while round < 64 || Int(lastByte) > round - 32
        return Data(k.prefix(32))
    }

    // MARK: - Cryptographic Primitives

    static func rc4(key: Data, data: Data) -> Data {
        guard !key.isEmpty, !data.isEmpty else { return data }
        return (try? ccCrypt(algorithm: CCAlgorithm(kCCAlgorithmRC4), operation: CCOperation(kCCEncrypt),
                             options: 0, key: key, iv: nil, data: data)) ?? data
    }

    private static func aesDecryptWithIVPrefix(data: Data, key: Data) -> Data {
        guard data.count > 16 else { return Data() }
        let aligned = ((data.count - 16) / 16) * 16
        guard aligned > 0 else { return Data() }
        guard let raw = try? ccCrypt(
            algorithm: CCAlgorithm(kCCAlgorithmAES), operation: CCOperation(kCCDecrypt), options: 0,
            key: key, iv: Data(data.prefix(16)), data: Data(data.dropFirst(16).prefix(aligned))
        ) else { return Data() }
        if let pad = raw.last, (1...16).contains(pad), raw.count >= Int(pad),
           raw.suffix(Int(pad)).allSatisfy({ $0 == pad }) {
            return Data(raw.dropLast(Int(pad)))
        }
        return raw
    }

    private static func aesEncryptWithIVPrefix(data: Data, key: Data) -> Data {
        let iv = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        guard let ct = try? ccCrypt(
            algorithm: CCAlgorithm(kCCAlgorithmAES), operation: CCOperation(kCCEncrypt),
            options: CCOptions(kCCOptionPKCS7Padding), key: key, iv: iv, data: data
        ) else { return Data() }
        return iv + ct
    }

    private static func ccCrypt(
        algorithm: CCAlgorithm, operation: CCOperation, options: CCOptions, key: Data, iv: Data?, data: Data
    ) throws -> Data {
        let outCap = data.count + kCCBlockSizeAES128
        var out = Data(count: outCap)
        var written: size_t = 0
        let emptyByte: UInt8 = 0
        let status: CCCryptorStatus = withUnsafePointer(to: emptyByte) { emptyPtr in
            out.withUnsafeMutableBytes { outBuf in
                data.withUnsafeBytes { dataBuf in
                    key.withUnsafeBytes { keyBuf in
                        let run: (UnsafeRawPointer?) -> CCCryptorStatus = { ivPtr in
                            CCCrypt(operation, algorithm, options, keyBuf.baseAddress, key.count, ivPtr,
                                    dataBuf.baseAddress ?? UnsafeRawPointer(emptyPtr), data.count,
                                    outBuf.baseAddress, outCap, &written)
                        }
                        return iv?.withUnsafeBytes { run($0.baseAddress) } ?? run(nil)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw PDFSecurityError.cryptoFailure("CCCrypt status \(status)") }
        out.count = written
        return out
    }
}
