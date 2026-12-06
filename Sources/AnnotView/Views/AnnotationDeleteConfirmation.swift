import AppKit

/// Confirmation sheet before deletions that permanently rewrite the PDF.
@MainActor
enum AnnotationDeleteConfirmation {
    static func confirm(count: Int, from window: NSWindow?) async -> Bool {
        await withCheckedContinuation { cont in
            let alert = NSAlert()
            alert.messageText = count == 1 ? "Delete Annotation?" : "Delete \(count) Annotations?"
            alert.informativeText = count == 1
                ? "This will permanently remove the annotation from the PDF."
                : "This will permanently remove the selected annotations from the PDF."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Delete")
            alert.addButton(withTitle: "Cancel")
            alert.buttons[0].hasDestructiveAction = true
            guard let window else { cont.resume(returning: alert.runModal() == .alertFirstButtonReturn); return }
            alert.beginSheetModal(for: window) { cont.resume(returning: $0 == .alertFirstButtonReturn) }
        }
    }

    static func confirmAndDelete(_ targets: [Annotation], in documentManager: PDFDocumentManager, from window: NSWindow? = NSApp.keyWindow) {
        guard !targets.isEmpty else { return }
        Task {
            guard await confirm(count: targets.count, from: window) else { return }
            await documentManager.deleteAnnotations(targets)
        }
    }
}
