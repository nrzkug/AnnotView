import CoreGraphics
import Foundation

enum AnnotationTool: String, CaseIterable, Sendable {
    case selection, note, highlight, underline, strikeout, insertText

    var markupKind: Annotation.Kind? {
        switch self {
        case .highlight: .highlight
        case .underline: .underline
        case .strikeout: .strikeout
        case .selection, .note, .insertText: nil
        }
    }
}

extension Notification.Name {
    static let annotViewToolDidChange = Notification.Name("annotViewToolDidChange")
}

struct PDFMarkupQuad: Equatable, Sendable {
    let topLeft, topRight, bottomLeft, bottomRight: CGPoint
    var points: [CGPoint] { [topLeft, topRight, bottomLeft, bottomRight] }

    // Acrobat places the stroke three sevenths of the way up each side.
    static let strikeoutFraction: CGFloat = 3.0 / 7.0

    static func strikeoutPoint(bottom: CGPoint, top: CGPoint) -> CGPoint {
        CGPoint(x: bottom.x + (top.x - bottom.x) * strikeoutFraction,
                y: bottom.y + (top.y - bottom.y) * strikeoutFraction)
    }
}

struct PDFMarkupPageSelection: Equatable, Sendable {
    let pageIndex: Int
    let quads: [PDFMarkupQuad]
}

struct PDFMarkupSelection: Equatable, Sendable {
    let pages: [PDFMarkupPageSelection]
    let selectedText: String
    var isEmpty: Bool { pages.allSatisfy(\.quads.isEmpty) }
}

struct PDFPagePoint: Equatable, Sendable {
    let pageIndex: Int
    let point: CGPoint
}

enum AnnotationMutation: Sendable {
    case createMarkup(kind: Annotation.Kind, selection: PDFMarkupSelection, contents: String, author: String, color: Annotation.Color, createdAt: Date)
    case createNote(location: PDFPagePoint, contents: String, author: String, color: Annotation.Color, createdAt: Date)
    case createCaret(location: PDFPagePoint, contents: String, author: String, color: Annotation.Color, createdAt: Date)
    case createInk(pageIndex: Int, strokes: [[CGPoint]], strokeWidth: CGFloat, contents: String, author: String, color: Annotation.Color, createdAt: Date)
    case update(sourceID: String, contents: String, author: String, color: Annotation.Color?, modifiedAt: Date)
    case move(sourceID: String, rect: CGRect, modifiedAt: Date)
    case delete(sourceID: String)
}

protocol AnnotationWriting: Sendable {
    func perform(_ mutations: [AnnotationMutation], in documentURL: URL) async throws
}

extension AnnotationWriting {
    func createMarkup(in url: URL, kind: Annotation.Kind, selection: PDFMarkupSelection, contents: String, author: String, color: Annotation.Color, createdAt: Date) async throws {
        try await perform([.createMarkup(kind: kind, selection: selection, contents: contents, author: author, color: color, createdAt: createdAt)], in: url)
    }

    func createNote(in url: URL, location: PDFPagePoint, contents: String, author: String, color: Annotation.Color, createdAt: Date) async throws {
        try await perform([.createNote(location: location, contents: contents, author: author, color: color, createdAt: createdAt)], in: url)
    }

    func createCaret(in url: URL, location: PDFPagePoint, contents: String, author: String, color: Annotation.Color, createdAt: Date) async throws {
        try await perform([.createCaret(location: location, contents: contents, author: author, color: color, createdAt: createdAt)], in: url)
    }

    func update(in url: URL, sourceID: String, contents: String, author: String, color: Annotation.Color? = nil, modifiedAt: Date) async throws {
        try await perform([.update(sourceID: sourceID, contents: contents, author: author, color: color, modifiedAt: modifiedAt)], in: url)
    }

    func move(in url: URL, sourceID: String, rect: CGRect, modifiedAt: Date) async throws {
        try await perform([.move(sourceID: sourceID, rect: rect, modifiedAt: modifiedAt)], in: url)
    }

    func delete(in url: URL, sourceID: String) async throws {
        try await perform([.delete(sourceID: sourceID)], in: url)
    }
}

struct AnnotationStatusUpdate: Sendable {
    let sourceID: String
    let status: Annotation.Status
}

protocol AnnotationStatusUpdating: Sendable {
    func updateStatuses(in documentURL: URL, updates: [AnnotationStatusUpdate]) async throws
}

extension AnnotationStatusUpdating {
    func updateStatus(in documentURL: URL, sourceID: String, status: Annotation.Status) async throws {
        try await updateStatuses(in: documentURL, updates: [AnnotationStatusUpdate(sourceID: sourceID, status: status)])
    }
}
