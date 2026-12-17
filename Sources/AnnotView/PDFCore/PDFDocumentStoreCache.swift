import Darwin
import Foundation

/// POSIX `stat` file metadata used to detect on-disk replacements or edits.
struct PDFFileSignature: Equatable, Sendable {
    let size: Int64
    let inode: UInt64
    let mtimeSec: Int
    let mtimeNsec: Int

    static func current(atPath path: String) -> PDFFileSignature? {
        var st = Darwin.stat()
        guard stat(path, &st) == 0 else { return nil }
        return PDFFileSignature(
            size: Int64(st.st_size), inode: UInt64(st.st_ino),
            mtimeSec: st.st_mtimespec.tv_sec, mtimeNsec: st.st_mtimespec.tv_nsec
        )
    }
}

/// Bounded LRU cache of parsed `PDFDocumentStore` instances keyed by canonical file path.
actor PDFDocumentStoreCache {
    static let shared = PDFDocumentStoreCache()

    private struct Entry {
        let store: PDFDocumentStore
        let signature: PDFFileSignature
        let password: String
    }

    private let maxEntries = 2
    private let maxTotalBytes = 32 * 1_024 * 1_024
    private static let maxIncrementalSegments = 16
    private var entries: [String: Entry] = [:]
    private var lruKeys: [String] = []

    func store(for url: URL, password: String = "") throws -> PDFDocumentStore {
        let key = url.resolvingSymlinksInPath().path
        let sig = PDFFileSignature.current(atPath: key)
        if let sig, let cached = entries[key], cached.signature == sig, cached.password == password {
            touch(key)
            return cached.store
        }
        let parsed = try PDFDocumentStore(url: url, password: password)
        if let updatedSig = PDFFileSignature.current(atPath: key) ?? sig {
            insert(Entry(store: parsed, signature: updatedSig, password: password), for: key)
        } else {
            remove(key)
        }
        return parsed
    }

    func update(appending suffix: Data, to baseStore: PDFDocumentStore, for url: URL, password: String = "") {
        let key = url.resolvingSymlinksInPath().path
        guard let sig = PDFFileSignature.current(atPath: key) else { remove(key); return }
        if baseStore.segmentCount < Self.maxIncrementalSegments,
           let merged = PDFDocumentStore(appending: suffix, to: baseStore) {
            insert(Entry(store: merged, signature: sig, password: password), for: key)
            return
        }
        if let remapped = try? PDFDocumentStore(url: url, password: password) {
            insert(Entry(store: remapped, signature: sig, password: password), for: key)
            return
        }
        let baseData = baseStore.rawData
        var nextData = Data(capacity: baseData.count + suffix.count)
        nextData.append(baseData)
        nextData.append(suffix)
        if let parsed = try? PDFDocumentStore(data: nextData, password: password) {
            insert(Entry(store: parsed, signature: sig, password: password), for: key)
        } else {
            remove(key)
        }
    }

    func invalidate(for url: URL) { remove(url.resolvingSymlinksInPath().path) }

    private func touch(_ key: String) {
        lruKeys.removeAll { $0 == key }
        lruKeys.append(key)
    }

    private func insert(_ entry: Entry, for key: String) {
        entries[key] = entry
        touch(key)
        while lruKeys.count > maxEntries
            || (lruKeys.count > 1 && entries.values.reduce(0) { $0 + $1.store.byteCount } > maxTotalBytes) {
            entries.removeValue(forKey: lruKeys.removeFirst())
        }
    }

    private func remove(_ key: String) {
        entries.removeValue(forKey: key)
        lruKeys.removeAll { $0 == key }
    }
}
