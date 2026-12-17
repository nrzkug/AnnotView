import CoreGraphics
import Foundation

struct AnnotationHistoryOperation {
    enum Mutation {
        case delete(snapshots: [Annotation], sourceIDs: [String])
        case restore(snapshots: [Annotation])
        case update(sourceID: String, value: Annotation, inverse: Annotation)
        case move(sourceID: String, rect: CGRect, inverseRect: CGRect)
        case statusUpdate(previous: [AnnotationStatusUpdate], inverse: [AnnotationStatusUpdate])
    }

    let actionName: String
    let mutation: Mutation

    func remappingSourceIDs(_ map: [String: String]) -> AnnotationHistoryOperation {
        guard !map.isEmpty else { return self }
        func remap(_ a: Annotation) -> Annotation {
            var copy = a
            if let id = copy.sourceID, let next = map[id] { copy.sourceID = next }
            if let id = copy.statusTargetSourceID, let next = map[id] { copy.statusTargetSourceID = next }
            if let id = copy.inReplyToSourceID, let next = map[id] { copy.inReplyToSourceID = next }
            return copy
        }
        func remapStatus(_ list: [AnnotationStatusUpdate]) -> [AnnotationStatusUpdate] {
            list.map { AnnotationStatusUpdate(sourceID: map[$0.sourceID] ?? $0.sourceID, status: $0.status) }
        }
        let next: Mutation = switch mutation {
        case let .delete(snaps, ids):
            .delete(snapshots: snaps.map(remap), sourceIDs: { var s = Set<String>(); return ids.map { map[$0] ?? $0 }.filter { s.insert($0).inserted } }())
        case let .restore(snaps): .restore(snapshots: snaps.map(remap))
        case let .update(id, val, inv): .update(sourceID: map[id] ?? id, value: remap(val), inverse: remap(inv))
        case let .move(id, rect, inv): .move(sourceID: map[id] ?? id, rect: rect, inverseRect: inv)
        case let .statusUpdate(prev, inv): .statusUpdate(previous: remapStatus(prev), inverse: remapStatus(inv))
        }
        return AnnotationHistoryOperation(actionName: actionName, mutation: next)
    }
}

enum AnnotationHistoryError: LocalizedError {
    case documentUnavailable, unsupportedSnapshot, recreatedAnnotationsMissing, updatedAnnotationMissing

    var errorDescription: String? {
        switch self {
        case .documentUnavailable: "The PDF is no longer available."
        case .unsupportedSnapshot: "An annotation type in the history cannot be restored."
        case .recreatedAnnotationsMissing: "The restored annotations could not be found."
        case .updatedAnnotationMissing: "The updated annotation could not be found."
        }
    }
}

/// Bounded undo/redo stack for annotation edits, deletions, creations, and moves.
@MainActor
struct AnnotationHistoryStore {
    let maxEntries: Int
    private var undoStack: [AnnotationHistoryOperation] = []
    private var redoStack: [AnnotationHistoryOperation] = []

    init(maxEntries: Int = 100) { self.maxEntries = maxEntries }

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var undoTitle: String { undoStack.last.map { "Undo \($0.actionName)" } ?? "Undo" }
    var redoTitle: String { redoStack.last.map { "Redo \($0.actionName)" } ?? "Redo" }

    mutating func record(_ operation: AnnotationHistoryOperation) {
        if case let .delete(_, ids) = operation.mutation, ids.isEmpty { return }
        pushUndo(operation)
        redoStack.removeAll()
    }

    mutating func popUndo() -> AnnotationHistoryOperation? { undoStack.popLast() }
    mutating func popRedo() -> AnnotationHistoryOperation? { redoStack.popLast() }
    mutating func pushUndo(_ op: AnnotationHistoryOperation) { appendBounded(op, to: &undoStack) }
    mutating func pushRedo(_ op: AnnotationHistoryOperation) { appendBounded(op, to: &redoStack) }

    /// Folds the initial comment of a newly created annotation into its creation undo entry
    /// so a single Command+Z removes the annotation and Redo restores it with its comment.
    @discardableResult
    mutating func updateTopCreation(matchingSourceID sourceID: String, with updated: Annotation) -> Bool {
        guard let last = undoStack.last,
              case let .delete(snapshots, sourceIDs) = last.mutation,
              let idx = snapshots.firstIndex(where: { $0.sourceID == sourceID }) else { return false }
        var nextSnapshots = snapshots
        nextSnapshots[idx] = updated
        undoStack[undoStack.count - 1] = AnnotationHistoryOperation(
            actionName: last.actionName,
            mutation: .delete(snapshots: nextSnapshots, sourceIDs: sourceIDs)
        )
        return true
    }

    /// Drops the trailing creation entry (and any status/edit entries above it exclusively
    /// targeting the same annotation) when a newly created empty annotation is cancelled.
    mutating func dropTopOperations(forDiscardedSourceID sourceID: String) {
        var cursor = undoStack.count - 1
        while cursor >= 0 {
            switch undoStack[cursor].mutation {
            case let .delete(snapshots, sourceIDs):
                if snapshots.count == 1, snapshots[0].sourceID == sourceID || sourceIDs == [sourceID] {
                    undoStack.removeSubrange(cursor..<undoStack.count)
                }
                return
            case let .statusUpdate(previous, _) where previous.allSatisfy({ $0.sourceID == sourceID }):
                cursor -= 1
            case let .update(id, _, _) where id == sourceID:
                cursor -= 1
            default:
                return
            }
        }
    }

    mutating func remapSourceIDs(_ map: [String: String]) {
        guard !map.isEmpty else { return }
        undoStack = undoStack.map { $0.remappingSourceIDs(map) }
        redoStack = redoStack.map { $0.remappingSourceIDs(map) }
    }

    mutating func clear() { undoStack.removeAll(); redoStack.removeAll() }

    private func appendBounded(_ op: AnnotationHistoryOperation, to stack: inout [AnnotationHistoryOperation]) {
        stack.append(op)
        if stack.count > maxEntries { stack.removeFirst(stack.count - maxEntries) }
    }
}
