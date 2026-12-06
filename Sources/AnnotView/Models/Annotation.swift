import CoreGraphics
import Foundation

/// Engine-neutral annotation data normalized to PDF page space.
struct Annotation: Identifiable, Hashable, Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case highlight, underline, strikeout, note, ink, caret

        var isMarkup: Bool { self == .highlight || self == .underline || self == .strikeout }

        var displayName: String {
            switch self {
            case .highlight: "Highlight"
            case .underline: "Underline"
            case .strikeout: "Strikethrough"
            case .note: "Note"
            case .ink: "Ink"
            case .caret: "Insertion"
            }
        }

        var iconName: String {
            switch self {
            case .highlight: "highlighter"
            case .underline: "underline"
            case .strikeout: "strikethrough"
            case .note: "message-square-text"
            case .ink: "pencil"
            case .caret: "text-cursor-input"
            }
        }
    }

    enum Status: String, CaseIterable, Sendable {
        case none, accepted, rejected, cancelled, completed, marked, unmarked

        static let selectableCases: [Status] = [.none, .accepted, .rejected, .cancelled, .completed]
        var stateModel: String { (self == .marked || self == .unmarked) ? "Marked" : "Review" }
        var pdfStateName: String { rawValue.capitalized }
        var displayName: String { self == .none ? "Pending" : pdfStateName }

        var help: String {
            switch self {
            case .none: "No review decision has been recorded."
            case .accepted: "The suggestion is accepted; the change may still need to be made."
            case .rejected: "The suggestion will not be used."
            case .cancelled: "The suggestion has been withdrawn."
            case .completed: "Work on this suggestion is complete."
            case .marked: "The annotation is marked."
            case .unmarked: "The annotation is unmarked."
            }
        }

        var iconName: String {
            switch self {
            case .none: "circle"
            case .accepted: "circle-check"
            case .rejected: "circle-x"
            case .cancelled: "circle-slash"
            case .completed: "circle-check-big"
            case .marked, .unmarked: "flag"
            }
        }
    }

    struct Color: Hashable, Sendable {
        var red, green, blue, alpha: CGFloat
        static let yellow = Color(red: 1, green: 0.819608, blue: 0, alpha: 0.35)
        static let green = Color(red: 0.243, green: 0.725, blue: 0.353, alpha: 1)
        static let red = Color(red: 0.9, green: 0.15, blue: 0.12, alpha: 0.9)
    }

    var id: UUID
    var sourceID, inReplyToSourceID, statusTargetSourceID: String?
    var kind: Kind
    var pageIndex: Int
    var bounds: CGRect
    var quadPoints: [CGPoint] { didSet { cachedQuadBounds = Self.computeQuadBounds(quadPoints) } }
    var inkStrokes: [[CGPoint]] { didSet { cachedInkBounds = Self.computeInkBounds(inkStrokes, strokeWidth: strokeWidth) } }
    var strokeWidth: CGFloat { didSet { if !inkStrokes.isEmpty { cachedInkBounds = Self.computeInkBounds(inkStrokes, strokeWidth: strokeWidth) } } }
    private(set) var cachedQuadBounds: CGRect?
    private(set) var cachedInkBounds: CGRect?
    var contents, markedText, author: String?
    var createdDate: Date?
    var color: Color
    var status: Status

    var hasCommentText: Bool { contents?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }

    init(
        id: UUID = UUID(), sourceID: String? = nil, inReplyToSourceID: String? = nil, statusTargetSourceID: String? = nil,
        kind: Kind, pageIndex: Int, bounds: CGRect, quadPoints: [CGPoint] = [], inkStrokes: [[CGPoint]] = [],
        strokeWidth: CGFloat = 1.5, contents: String? = nil, markedText: String? = nil, author: String? = nil,
        createdDate: Date? = nil, color: Color = .yellow, status: Status = .none
    ) {
        self.id = id; self.sourceID = sourceID; self.inReplyToSourceID = inReplyToSourceID
        self.statusTargetSourceID = statusTargetSourceID ?? sourceID; self.kind = kind; self.pageIndex = pageIndex
        self.bounds = bounds; self.quadPoints = quadPoints; self.inkStrokes = inkStrokes; self.strokeWidth = strokeWidth
        self.cachedQuadBounds = Self.computeQuadBounds(quadPoints)
        self.cachedInkBounds = Self.computeInkBounds(inkStrokes, strokeWidth: strokeWidth)
        self.contents = contents; self.markedText = markedText; self.author = author; self.createdDate = createdDate
        self.color = color; self.status = status
    }

    private static func boundingBox<S: Sequence>(of points: S) -> CGRect? where S.Element == CGPoint {
        var minX = CGFloat.greatestFiniteMagnitude, minY = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude, maxY = -CGFloat.greatestFiniteMagnitude
        var found = false
        for p in points {
            found = true
            if p.x < minX { minX = p.x }; if p.y < minY { minY = p.y }
            if p.x > maxX { maxX = p.x }; if p.y > maxY { maxY = p.y }
        }
        guard found, minX.isFinite, minY.isFinite, maxX.isFinite, maxY.isFinite else { return nil }
        return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    static func computeQuadBounds(_ points: [CGPoint]) -> CGRect? {
        let count = (points.count / 4) * 4
        return count >= 4 ? boundingBox(of: points.prefix(count)) : nil
    }

    static func computeInkBounds(_ strokes: [[CGPoint]], strokeWidth: CGFloat) -> CGRect? {
        guard !strokes.isEmpty, let box = boundingBox(of: strokes.joined()) else { return nil }
        let pad = max(0.75, strokeWidth * 0.5)
        return box.insetBy(dx: -pad, dy: -pad)
    }
}

// MARK: - Threading, Outline & Presentation Policy

struct AnnotationThread: Identifiable, Equatable {
    var id: UUID { root.id }
    let root: Annotation
    let replies: [Annotation]
}

enum AnnotationThreading {
    static func group(_ annotations: [Annotation]) -> [AnnotationThread] {
        let knownIDs = Set(annotations.compactMap(\.sourceID))
        let repliesByParent = Dictionary(grouping: annotations.filter { $0.inReplyToSourceID != nil }) { $0.inReplyToSourceID! }
        return annotations
            .filter { $0.inReplyToSourceID.map { !knownIDs.contains($0) } ?? true }
            .map { AnnotationThread(root: $0, replies: $0.sourceID.flatMap { repliesByParent[$0] } ?? []) }
    }
}

struct DocumentOutlineItem: Identifiable, Hashable, Sendable {
    let id = UUID()
    let title: String
    let pageIndex: Int?
    let children: [DocumentOutlineItem]
    var childItems: [DocumentOutlineItem]? { children.isEmpty ? nil : children }
}

enum AnnotationPresentationRequest: Sendable { case hover, documentClick, sidebarNavigation, explicitEdit }
enum AnnotationPresentationContext: Equatable, Sendable { case none, transientPreview, pinnedPreview, editor }
enum AnnotationPresentationAction: Equatable, Sendable { case ignore, dismiss, preview(pinned: Bool), editor }

enum AnnotationPresentationPolicy {
    static func action(for a: Annotation, request: AnnotationPresentationRequest, context: AnnotationPresentationContext = .none) -> AnnotationPresentationAction {
        switch request {
        case .hover: (context == .pinnedPreview || context == .editor || !a.hasCommentText) ? .ignore : .preview(pinned: false)
        case .documentClick: a.hasCommentText ? .preview(pinned: true) : .editor
        case .sidebarNavigation: a.hasCommentText ? .preview(pinned: true) : .dismiss
        case .explicitEdit: .editor
        }
    }
}
