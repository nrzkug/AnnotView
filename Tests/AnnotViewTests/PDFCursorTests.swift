import AppKit
import PDFKit
import Testing
@testable import AnnotView

struct PDFCursorTests {
    @Test @MainActor
    func textAndWordGapsKeepIBeamAcrossToolsAndMarkup() throws {
        let textView = NSTextView(frame: CGRect(x: 0, y: 0, width: 500, height: 300))
        textView.string = "Alpha     beta gamma"
        textView.font = .systemFont(ofSize: 18)
        let document = try #require(PDFDocument(data: textView.dataWithPDF(inside: textView.bounds)))
        let page = try #require(document.page(at: 0))
        let alpha = try #require(document.findString("Alpha", withOptions: []).first).bounds(for: page)
        let beta = try #require(document.findString("beta", withOptions: []).first).bounds(for: page)
        let view = AnnotationPDFView(frame: CGRect(x: 0, y: 0, width: 700, height: 500))
        view.document = document
        view.layoutDocumentView()
        let textPoint = CGPoint(x: alpha.midX, y: alpha.midY)
        let gapPoint = CGPoint(x: (alpha.maxX + beta.minX) / 2, y: alpha.midY)
        let line = alpha.union(beta)
        view.overlayAnnotations = [0: [Annotation(
            kind: .highlight, pageIndex: 0, bounds: line,
            quadPoints: [CGPoint(x: line.minX, y: line.maxY), CGPoint(x: line.maxX, y: line.maxY),
                         CGPoint(x: line.minX, y: line.minY), CGPoint(x: line.maxX, y: line.minY)],
            color: .yellow
        )]]
        for tool in AnnotationTool.allCases {
            view.annotationTool = tool
            for point in [textPoint, gapPoint] {
                #expect(view.cursor(at: view.convert(point, from: page)) === NSCursor.iBeam)
            }
        }
        let blank = view.convert(CGPoint(x: 400, y: 100), from: page)
        view.annotationTool = .note
        #expect(view.cursor(at: blank) === NSCursor.crosshair)
        view.annotationTool = .highlight
        #expect(view.cursor(at: blank) === NSCursor.arrow)
    }

    @Test @MainActor
    func linkAnnotationsUsePointingHandCursorInSelectionMode() throws {
        let textView = NSTextView(frame: CGRect(x: 0, y: 0, width: 500, height: 300))
        textView.string = "Reference [1] and plain text"
        textView.font = .systemFont(ofSize: 18)
        let document = try #require(PDFDocument(data: textView.dataWithPDF(inside: textView.bounds)))
        let page = try #require(document.page(at: 0))
        let refBounds = try #require(document.findString("[1]", withOptions: []).first).bounds(for: page)
        let plainBounds = try #require(document.findString("plain", withOptions: []).first).bounds(for: page)

        let textLink = PDFAnnotation(bounds: refBounds, forType: .link, withProperties: nil)
        textLink.url = URL(string: "https://example.com")
        page.addAnnotation(textLink)

        let boxLinkBounds = CGRect(x: 350, y: 60, width: 80, height: 40)
        let boxLink = PDFAnnotation(bounds: boxLinkBounds, forType: .link, withProperties: nil)
        boxLink.destination = PDFDestination(page: page, at: CGPoint(x: 0, y: 200))
        page.addAnnotation(boxLink)

        // Production rendering disables native annotation drawing while keeping Link annotations for hit testing.
        PDFKitDocumentBuilder.preparePage(page)

        let view = AnnotationPDFView(frame: CGRect(x: 0, y: 0, width: 700, height: 500))
        view.document = document
        view.layoutDocumentView()

        let textLinkPoint = view.convert(CGPoint(x: refBounds.midX, y: refBounds.midY), from: page)
        let plainTextPoint = view.convert(CGPoint(x: plainBounds.midX, y: plainBounds.midY), from: page)
        let boxLinkPoint = view.convert(CGPoint(x: boxLinkBounds.midX, y: boxLinkBounds.midY), from: page)

        view.annotationTool = .selection
        #expect(view.cursor(at: textLinkPoint) === NSCursor.pointingHand)
        #expect(view.cursor(at: boxLinkPoint) === NSCursor.pointingHand)
        #expect(view.cursor(at: plainTextPoint) === NSCursor.iBeam)

        view.annotationTool = .highlight
        #expect(view.cursor(at: textLinkPoint) === NSCursor.iBeam)
        #expect(view.cursor(at: boxLinkPoint) === NSCursor.pointingHand)

        view.annotationTool = .note
        #expect(view.cursor(at: textLinkPoint) === NSCursor.crosshair)
        #expect(view.cursor(at: boxLinkPoint) === NSCursor.crosshair)
    }
}
