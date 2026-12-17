import AppKit
import PDFKit
import Testing
@testable import AnnotView

@MainActor
struct TextMarkupPositionTests {
    private func makeDocument() throws -> PDFDocument {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 550, height: 300)
        let consumer = try #require(CGDataConsumer(data: data))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        // PDFKit combines the small text and distant heading into one line.
        // The last two lines have equal font sizes but very different ink heights.
        for (text, x, y, size) in [("aaaaa", 20, 220, 16), ("BIG HEADING", 240, 216, 30),
                                   ("xxxx", 20, 120, 24), ("HHHH", 20, 90, 24)] {
            let font = try #require(NSFont(name: "Helvetica", size: CGFloat(size)))
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
            context.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(line, context)
        }
        context.endPDFPage()
        context.closePDF()
        return try #require(PDFDocument(data: data as Data))
    }

    @Test func caretUsesNearbyTextEvenWhenALargerHeadingOverlapsVertically() throws {
        let document = try makeDocument()
        let page = try #require(document.page(at: 0))
        let view = AnnotationPDFView(frame: page.bounds(for: .mediaBox))
        view.document = document
        let text = try #require(document.findString("aaaaa", withOptions: []).first).bounds(for: page)
        let click = CGPoint(x: text.midX, y: text.midY)
        let point = try #require(view.insertionPoint(for: click, on: page))
        #expect(point.x == click.x)
        #expect(abs(point.y - 220) < 0.5)
    }

    @Test func singleChineseCharacterStaysCenteredAfterReopening() async throws {
        let text = NSTextView(frame: CGRect(x: 0, y: 0, width: 500, height: 300))
        text.string = "前一行文字\n文字，中文批注。"
        text.font = .systemFont(ofSize: 18)
        let data = text.dataWithPDF(inside: text.bounds)
        let document = try #require(PDFDocument(data: data))
        let page = try #require(document.page(at: 0))
        let view = AnnotationPDFView(frame: text.bounds)
        view.document = document
        let selection = try #require(document.findString("中", withOptions: []).first)
        view.setCurrentSelection(selection, animate: false)
        let bounds = selection.bounds(for: page)
        let index = page.characterIndex(at: CGPoint(x: bounds.midX, y: bounds.midY))
        try #require(index != NSNotFound)
        let glyph = page.characterBounds(at: index)
        let comma = try #require(document.findString("，", withOptions: []).first).bounds(for: page)
        let caret = try #require(view.insertionPoint(for: CGPoint(x: comma.midX, y: comma.midY), on: page))
        #expect(abs(caret.y - glyph.minY) < 1)

        let markup = try #require(view.markupSelection(for: .strikeout))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        try await SwiftPDFAnnotationWriter().createMarkup(
            in: url, kind: .strikeout, selection: markup, contents: "", author: "Test", color: .red, createdAt: Date()
        )
        let saved = try #require(try await SwiftPDFAnnotationParser().annotations(in: url).first)
        let line = try #require(AnnotationOverlayRenderer.textMarkupLine(for: saved.quadPoints, kind: saved.kind))
        #expect(abs(line.start.y - glyph.midY) < 0.1)
        #expect(AnnotationMarkedTextExtractor.extractText(quadPoints: saved.quadPoints, pageIndex: 0, in: PDFDocument(url: url)) == "中")
    }

    @Test func strikeoutCentersOnEachLinesGlyphsAndSavesTheSamePosition() throws {
        let document = try makeDocument()
        let page = try #require(document.page(at: 0))
        let view = AnnotationPDFView(frame: page.bounds(for: .mediaBox))
        view.document = document
        let selection = PDFSelection(document: document)
        for word in ["xxxx", "HHHH"] {
            selection.add(try #require(document.findString(word, withOptions: []).first))
        }
        view.setCurrentSelection(selection, animate: false)
        let original = try #require(view.markupSelection()?.pages.first?.quads)
        var request: PDFMarkupSelection?
        view.onCreateMarkupRequest = { _, markup in request = markup }
        view.applyStrikethroughToSelection(nil)
        let markup = try #require(request)
        let quads = try #require(markup.pages.first?.quads)
        try #require(quads.count == 2 && original.count == 2)
        let appearance = try #require(PDFAppearanceGenerator.markupStream(
            subtype: "StrikeOut", quads: quads, rect: PDFAppearanceGenerator.boundingRect(for: quads),
            color: .init(.red)
        ))
        guard case let .stream(_, data) = appearance else {
            Issue.record("Missing strikeout appearance stream")
            return
        }
        let commands = String(decoding: data, as: UTF8.self)
        for (quad, raw) in zip(quads, original) {
            #expect(quad.topLeft.x == raw.topLeft.x)
            #expect(quad.topRight.x == raw.topRight.x)
            let probe = CGPoint(x: (raw.topLeft.x + raw.topRight.x) / 2, y: (raw.topLeft.y + raw.bottomLeft.y) / 2)
            let index = page.characterIndex(at: probe)
            try #require(index != NSNotFound)
            let glyph = page.characterBounds(at: index)
            let line = try #require(AnnotationOverlayRenderer.textMarkupLine(for: quad.points, kind: .strikeout))
            #expect(abs(line.start.y - glyph.midY) < 0.1)
            #expect(line.start.y == line.end.y)
            let y = PDFSerializer.formatNumber(line.start.y)
            #expect(commands.contains(" \(y) m\n"))
            #expect(commands.contains(" \(y) l\n"))
        }
        #expect(AnnotationMarkedTextExtractor.extractText(quadPoints: quads.flatMap(\.points), pageIndex: 0, in: document) == "xxxx HHHH")
    }
}
