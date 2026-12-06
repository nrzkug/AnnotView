import Foundation

@MainActor
protocol RecentDocumentStoring {
    func load() -> [URL]
    func record(_ url: URL) -> [URL]
    func clear()
}

@MainActor
final class UserDefaultsRecentDocumentStore: RecentDocumentStoring {
    private let defaults: UserDefaults
    private let fileManager: FileManager
    private let key: String
    private let maximumCount: Int

    init(defaults: UserDefaults = .standard, fileManager: FileManager = .default, key: String = "recentDocumentPaths", maximumCount: Int = 10) {
        precondition(maximumCount > 0)
        (self.defaults, self.fileManager, self.key, self.maximumCount) = (defaults, fileManager, key, maximumCount)
    }

    func load() -> [URL] {
        (defaults.stringArray(forKey: key) ?? []).filter(fileManager.fileExists(atPath:)).map(URL.init(fileURLWithPath:))
    }

    func record(_ url: URL) -> [URL] {
        let std = url.standardizedFileURL
        var docs = load()
        docs.removeAll { $0.standardizedFileURL == std }
        docs.insert(std, at: 0)
        docs = Array(docs.prefix(maximumCount))
        defaults.set(docs.map(\.path), forKey: key)
        return docs
    }

    func clear() { defaults.removeObject(forKey: key) }
}
