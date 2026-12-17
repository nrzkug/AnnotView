import AppKit
import PDFKit
import Testing
@testable import AnnotView

@MainActor
struct AnnotationHistoryRegressionTests {
    private func makeDoc(pages: Int) throws -> (URL, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("HistoryRegression-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("p.pdf")
        let document = PDFDocument()
        for i in 0..<pages {
            let image = NSImage(size: NSSize(width: 612, height: 792))
            image.lockFocus(); NSColor.white.setFill(); NSRect(origin: .zero, size: image.size).fill(); image.unlockFocus()
            document.insert(PDFPage(image: image)!, at: i)
        }
        #expect(document.write(to: url))
        return (directory, url)
    }

    @Test func contentsRoundTripSpecialCharacters() async throws {
        let (dir, url) = try makeDoc(pages: 1)
        defer { try? FileManager.default.removeItem(at: dir) }
        let manager = PDFDocumentManager()
        await manager.open(url: url)
        let note = try #require(await manager.createNote(at: PDFPagePoint(pageIndex: 0, point: CGPoint(x: 100, y: 100))))
        let text = "a/b \\ c\td \u{1F600} é \"q\" \\\" end"
        #expect(await manager.updateAnnotation(note, contents: text))
        #expect(manager.annotations.first?.contents == text)
    }

    @Test func undoingMultiPageDeleteKeepsStatusAndHistoryOnTheRightAnnotation() async throws {
        let (dir, url) = try makeDoc(pages: 2)
        defer { try? FileManager.default.removeItem(at: dir) }
        let manager = PDFDocumentManager()
        await manager.open(url: url)
        let a = try #require(await manager.createNote(at: PDFPagePoint(pageIndex: 0, point: CGPoint(x: 100, y: 100))))
        #expect(await manager.updateAnnotation(a, contents: "A-page0"))
        let b = try #require(await manager.createNote(at: PDFPagePoint(pageIndex: 1, point: CGPoint(x: 100, y: 100))))
        #expect(await manager.updateAnnotation(b, contents: "B-page1"))
        let liveB = try #require(manager.annotations.first { $0.contents == "B-page1" })
        #expect(await manager.updateStatus(of: liveB, to: .accepted))
        let a2 = try #require(manager.annotations.first { $0.contents == "A-page0" })
        let b2 = try #require(manager.annotations.first { $0.contents == "B-page1" })
        // Delete in reverse document order (page 1 first)
        #expect(await manager.deleteAnnotations([b2, a2]))
        await manager.undoAnnotationChange()
        let rB = manager.annotations.first { $0.contents == "B-page1" }
        let rA = manager.annotations.first { $0.contents == "A-page0" }
        #expect(rB?.status == .accepted)
        #expect(rA?.status == Annotation.Status.none)
        // Undo B's status change (with remapped sourceID), then B's edit; neither may touch A.
        await manager.undoAnnotationChange()
        #expect(manager.annotations.first { $0.pageIndex == 1 }?.status == Annotation.Status.none)
        #expect(manager.annotations.first { $0.pageIndex == 1 }?.contents == "B-page1")
        #expect(manager.annotations.first { $0.pageIndex == 0 }?.contents == "A-page0")

        await manager.undoAnnotationChange()
        #expect(manager.annotations.first { $0.pageIndex == 1 }?.contents == nil)
        #expect(manager.annotations.first { $0.pageIndex == 0 }?.contents == "A-page0")
    }

    @Test func statusChangeSupportsUndoAndRedo() async throws {
        let (dir, url) = try makeDoc(pages: 1)
        defer { try? FileManager.default.removeItem(at: dir) }
        let manager = PDFDocumentManager()
        await manager.open(url: url)

        let first = try #require(await manager.createNote(at: PDFPagePoint(pageIndex: 0, point: CGPoint(x: 80, y: 80))))
        let second = try #require(await manager.createNote(at: PDFPagePoint(pageIndex: 0, point: CGPoint(x: 160, y: 160))))
        #expect(await manager.updateStatus(of: [first, second], to: .completed))
        #expect(manager.annotations.allSatisfy { $0.status == .completed })
        #expect(manager.undoAnnotationTitle == "Undo Change Statuses")

        await manager.undoAnnotationChange()
        #expect(manager.annotations.allSatisfy { $0.status == .none })

        await manager.redoAnnotationChange()
        #expect(manager.annotations.allSatisfy { $0.status == .completed })
    }

    @Test func deletingInkAndQuadlessMarkupSupportsUndoAndRedo() async throws {
        let (dir, url) = try makeDoc(pages: 1)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Seed an Ink annotation and a Highlight without QuadPoints directly into the PDF.
        let writer = SwiftPDFAnnotationWriter()
        try await writer.perform([
            .createInk(
                pageIndex: 0,
                strokes: [[CGPoint(x: 80, y: 200), CGPoint(x: 120, y: 240), CGPoint(x: 180, y: 220)]],
                strokeWidth: 2.5,
                contents: "Freehand mark",
                author: "Reviewer",
                color: .red,
                createdAt: Date()
            )
        ], in: url)

        let store = try await PDFDocumentStoreCache.shared.store(for: url)
        let inc = PDFIncrementalWriter(store: store)
        let page = try #require(store.pages().first)
        let quadlessHighlight: PDFObject = .dict([
            "Type": .name("Annot"),
            "Subtype": .name("Highlight"),
            "Rect": .array([.real(100), .real(400), .real(220), .real(418)]),
            "Contents": .string(PDFTextString.encode("Legacy highlight")),
            "T": .string(PDFTextString.encode("Reviewer")),
            "C": .array([.real(1), .real(0.8), .real(0)]),
            "CA": .real(0.4),
        ])
        let ref = inc.allocateObject(quadlessHighlight)
        inc.appendAnnot(ref, to: page)
        let suffix = try inc.saveIncrementally(to: url)
        await PDFDocumentStoreCache.shared.update(appending: suffix, to: store, for: url)

        let manager = PDFDocumentManager()
        await manager.open(url: url)
        #expect(manager.annotations.count == 2)
        let ink = try #require(manager.annotations.first { $0.kind == .ink })
        let legacyHighlight = try #require(manager.annotations.first { $0.kind == .highlight })
        #expect(legacyHighlight.quadPoints.isEmpty)

        // Deleting both in one batch must record undo even with Ink + quadless markup.
        #expect(await manager.deleteAnnotations([ink, legacyHighlight]))
        #expect(manager.annotations.isEmpty)
        #expect(manager.canUndoAnnotationChange)

        await manager.undoAnnotationChange()
        #expect(manager.annotations.count == 2)
        let restoredInk = try #require(manager.annotations.first { $0.kind == .ink })
        let restoredHighlight = try #require(manager.annotations.first { $0.kind == .highlight })
        #expect(restoredInk.contents == "Freehand mark")
        #expect(restoredInk.inkStrokes.first?.count == 3)
        #expect(restoredHighlight.contents == "Legacy highlight")
        #expect(restoredHighlight.bounds == legacyHighlight.bounds)

        await manager.redoAnnotationChange()
        #expect(manager.annotations.isEmpty)
    }

    @Test func coalescedInitialCommentAndNoOpEditKeepUndoSingleStep() async throws {
        let (dir, url) = try makeDoc(pages: 1)
        defer { try? FileManager.default.removeItem(at: dir) }
        let manager = PDFDocumentManager()
        await manager.open(url: url)

        // New note + initial comment coalesces into one Add Annotation undo step.
        let note = try #require(await manager.createNote(at: PDFPagePoint(pageIndex: 0, point: CGPoint(x: 140, y: 300))))
        #expect(await manager.updateAnnotation(note, contents: "Initial note", coalesceWithCreation: true))
        #expect(manager.undoAnnotationTitle == "Undo Add Annotation")

        // Saving identical text must not push a no-op Edit Annotation entry.
        let savedNote = try #require(manager.annotations.first)
        #expect(await manager.updateAnnotation(savedNote, contents: "  Initial note  "))
        #expect(manager.undoAnnotationTitle == "Undo Add Annotation")

        // Single Command+Z removes the newly created note completely.
        await manager.undoAnnotationChange()
        #expect(manager.annotations.isEmpty)

        // Redo restores the note with its initial comment intact.
        await manager.redoAnnotationChange()
        #expect(manager.annotations.count == 1)
        #expect(manager.annotations.first?.contents == "Initial note")
    }

    @Test func discardingCreatedAnnotationRemovesItWithoutPollutingUndoStack() async throws {
        let (dir, url) = try makeDoc(pages: 1)
        defer { try? FileManager.default.removeItem(at: dir) }
        let manager = PDFDocumentManager()
        await manager.open(url: url)

        let kept = try #require(await manager.createNote(at: PDFPagePoint(pageIndex: 0, point: CGPoint(x: 100, y: 100))))
        #expect(await manager.updateAnnotation(kept, contents: "Keep me", coalesceWithCreation: true))

        let cancelledCaret = try #require(await manager.createCaret(at: PDFPagePoint(pageIndex: 0, point: CGPoint(x: 200, y: 200))))
        #expect(manager.annotations.count == 2)

        #expect(await manager.discardCreatedAnnotation(cancelledCaret))
        #expect(manager.annotations.count == 1)
        #expect(manager.annotations.first?.contents == "Keep me")

        // Next Command+Z undoes the previous kept note, never resurrecting the cancelled caret.
        await manager.undoAnnotationChange()
        #expect(manager.annotations.isEmpty)
    }
}
