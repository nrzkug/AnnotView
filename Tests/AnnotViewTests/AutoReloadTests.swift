import AppKit
import Foundation
import PDFKit
import Testing
@testable import AnnotView

@Suite(.serialized)
struct AutoReloadTests {
    @MainActor
    private func writePDF(to url: URL, pageCount: Int) throws {
        let document = PDFDocument()
        for i in 0..<pageCount {
            let image = NSImage(size: NSSize(width: 612, height: 792))
            image.lockFocus()
            NSColor.white.setFill()
            NSRect(origin: .zero, size: image.size).fill()
            image.unlockFocus()
            document.insert(try #require(PDFPage(image: image)), at: i)
        }
        let data = try #require(document.dataRepresentation())
        // Write a replacement file like most build tools do (new inode), not an in-place edit.
        try data.write(to: url, options: .atomic)
    }

    private func makeDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AnnotViewAutoReload-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @MainActor
    private func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    @Test
    func detectsIncompletePDF() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("partial.pdf")
        try Data("%PDF-1.7\n1 0 obj\n<<>>\nendobj\n".utf8).write(to: url)
        #expect(!PDFDocumentManager.isCompletePDF(at: url))
        try Data("%PDF-1.7\n1 0 obj\n<<>>\nendobj\ntrailer\n<<>>\n%%EOF\n".utf8).write(to: url)
        #expect(PDFDocumentManager.isCompletePDF(at: url))
        #expect(!PDFDocumentManager.isCompletePDF(at: dir.appendingPathComponent("missing.pdf")))
    }

    @Test @MainActor
    func reloadsAutomaticallyWhenEnabled() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("doc.pdf")
        try writePDF(to: url, pageCount: 3)

        let manager = PDFDocumentManager(autoReloadEnabled: { true })
        await manager.open(url: url)
        #expect(manager.pageCount == 3)
        manager.selectedPageIndex = 2
        let original = manager.document
        try await Task.sleep(for: .milliseconds(200)) // let the watcher attach

        try writePDF(to: url, pageCount: 4)
        #expect(await waitUntil { manager.document !== original && manager.pageCount == 4 })
        #expect(!manager.externalFileChangeDetected)
        #expect(manager.selectedPageIndex == 2)
        manager.close()
    }

    @Test @MainActor
    func showsBannerWhenDisabled() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("doc.pdf")
        try writePDF(to: url, pageCount: 2)

        let manager = PDFDocumentManager(autoReloadEnabled: { false })
        await manager.open(url: url)
        let original = manager.document
        try await Task.sleep(for: .milliseconds(200))

        try writePDF(to: url, pageCount: 3)
        #expect(await waitUntil { manager.externalFileChangeDetected })
        #expect(manager.document === original)
        manager.close()
    }

    @Test @MainActor
    func waitsWhileAnnotationEditorIsActive() async throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("doc.pdf")
        try writePDF(to: url, pageCount: 2)

        let manager = PDFDocumentManager(autoReloadEnabled: { true })
        var editing = true
        manager.isAnnotationEditorActive = { editing }
        await manager.open(url: url)
        let original = manager.document
        try await Task.sleep(for: .milliseconds(200))

        try writePDF(to: url, pageCount: 3)
        try await Task.sleep(for: .milliseconds(1200))
        #expect(manager.document === original)

        editing = false
        #expect(await waitUntil { manager.pageCount == 3 })
        manager.close()
    }

    @Test @MainActor
    func persistsAutoReloadSetting() throws {
        let suiteName = "AutoReloadTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = AppearanceSettings(defaults: defaults, key: "a", authorKey: "b", autoReloadKey: "c")
        #expect(!settings.autoReloadChangedFiles)
        settings.autoReloadChangedFiles = true
        #expect(defaults.bool(forKey: "c"))
    }
}
