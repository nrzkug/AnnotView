import AppKit
import SwiftUI

struct ReaderCommands: Commands {
    var documentManager: PDFDocumentManager
    @Bindable var chromeState: ReaderChromeState
    var searchController: PDFSearchController
    var updater: AppUpdater
    var appearanceSettings: AppearanceSettings
    var firstResponderUndo: FirstResponderUndoState

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open PDF…") {
                if AnnotViewApplicationModel.shared.activeDocument != nil,
                   documentManager.document == nil {
                    documentManager.requestOpenPanel()
                } else {
                    NSDocumentController.shared.openDocument(nil)
                }
            }
            .keyboardShortcut("o", modifiers: .command)

            Menu("Open Recent") {
                ForEach(documentManager.recentDocuments, id: \.self) { url in
                    Button(url.lastPathComponent) {
                        if let existing = NSDocumentController.shared.document(for: url) {
                            existing.showWindows()
                        } else if AnnotViewApplicationModel.shared.activeDocument != nil,
                                  documentManager.document == nil {
                            Task { await documentManager.open(url: url) }
                        } else {
                            NSDocumentController.shared.openDocument(
                                withContentsOf: url,
                                display: true
                            ) { _, _, _ in }
                        }
                    }
                    .help(url.deletingLastPathComponent().path)
                }
                Divider()
                Button("Clear Menu") { documentManager.clearRecentDocuments() }
            }
            .disabled(documentManager.recentDocuments.isEmpty)
        }

        CommandGroup(after: .toolbar) {
            Divider()
            Button(chromeState.thumbnailSidebarIsPresented ? "Hide Sidebar" : "Show Sidebar") {
                Self.toggleSidebar(in: chromeState)
            }
            .keyboardShortcut("s", modifiers: [.control, .command])

            Button(chromeState.inspectorIsPresented ? "Hide Annotations" : "Show Annotations") {
                Self.toggleInspector(in: chromeState)
            }
            .keyboardShortcut("i", modifiers: [.option, .command])

            Divider()

            Button("Zoom In") { documentManager.requestZoom(.inwards) }
                .keyboardShortcut("+", modifiers: .command)
                .disabled(documentManager.document == nil)
            Button("Zoom Out") { documentManager.requestZoom(.outwards) }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(documentManager.document == nil)
            Button("Actual Size") { documentManager.requestZoom(.actualSize) }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(documentManager.document == nil)
            Button("Zoom to Fit") { documentManager.requestZoom(.fitPage) }
                .keyboardShortcut("9", modifiers: .command)
                .disabled(documentManager.document == nil)
        }

        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { updater.checkForUpdates() }
                .disabled(!updater.canCheckForUpdates)
        }

        CommandMenu("Navigate") {
            Button("Find…") { chromeState.presentSearch() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(documentManager.document == nil)
            Button("Find Next") { documentManager.selectNextSearchResult() }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(searchController.results.isEmpty)
            Button("Find Previous") { documentManager.selectPreviousSearchResult() }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(searchController.results.isEmpty)
            Divider()
            Button("Next Pending Annotation") { documentManager.goToNextPendingAnnotation() }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(!documentManager.hasPendingAnnotations)
            Button("Previous Pending Annotation") { documentManager.goToPreviousPendingAnnotation() }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!documentManager.hasPendingAnnotations)
        }

        CommandMenu("Annotate") {
            Picker("Tool", selection: $chromeState.annotationTool.animation()) {
                ForEach(AnnotationTool.allCases, id: \.self) { tool in
                    Text(tool.label).tag(tool)
                }
            }
            .pickerStyle(.inline)
            .disabled(documentManager.document == nil)

            Divider()

            Button("Highlight Selected Text") {
                Self.sendToActivePDFView(#selector(AnnotationPDFView.applyHighlightToSelection(_:)))
            }
            .keyboardShortcut("h", modifiers: [.control, .command])
            .disabled(!canApplyMarkup)

            Button("Underline Selected Text") {
                Self.sendToActivePDFView(#selector(AnnotationPDFView.applyUnderlineToSelection(_:)))
            }
            .keyboardShortcut("u", modifiers: [.control, .command])
            .disabled(!canApplyMarkup)

            Button("Strikethrough Selected Text") {
                Self.sendToActivePDFView(#selector(AnnotationPDFView.applyStrikethroughToSelection(_:)))
            }
            .keyboardShortcut("x", modifiers: [.control, .command])
            .disabled(!canApplyMarkup)

            Divider()

            Button(selectedDeletableAnnotations.count > 1 ? "Delete Selected Annotations" : "Delete Selected Annotation") {
                guard firstResponderUndo.activeEditableTextView() == nil else { return }
                let targets = selectedDeletableAnnotations
                guard !targets.isEmpty else { return }
                Task {
                    guard await AnnotationDeleteConfirmation.confirm(
                        count: targets.count,
                        from: NSApp.keyWindow ?? NSApp.mainWindow
                    ) else { return }
                    await documentManager.deleteAnnotations(targets)
                }
            }
            .keyboardShortcut(.delete, modifiers: [])
            .disabled(!canDeleteSelectedAnnotations)
        }

        CommandGroup(after: .help) {
            Button("Copy Debug Info") {
                AppDiagnostics.copy(
                    documentManager: documentManager,
                    appearance: appearanceSettings.appearance,
                    updater: updater
                )
            }
        }
    }

    private var canApplyMarkup: Bool {
        documentManager.document != nil
            && chromeState.hasMarkupSelection
            && !documentManager.isSavingAnnotation
            && documentManager.updatingAnnotationIDs.isEmpty
    }

    private var selectedDeletableAnnotations: [Annotation] {
        guard !documentManager.selectedAnnotationIDs.isEmpty else { return [] }
        return documentManager.annotations.filter {
            documentManager.selectedAnnotationIDs.contains($0.id) && $0.sourceID != nil
        }
    }

    private var canDeleteSelectedAnnotations: Bool {
        documentManager.document != nil
            && !firstResponderUndo.isEditingText
            && !selectedDeletableAnnotations.isEmpty
            && !documentManager.isSavingAnnotation
            && documentManager.updatingAnnotationIDs.isEmpty
    }

    @MainActor
    static func toggleSidebar(
        in chromeState: ReaderChromeState,
        reduceMotion: Bool = ReaderMotion.systemReduceMotion
    ) {
        _ = reduceMotion
        chromeState.thumbnailSidebarIsPresented.toggle()
    }

    @MainActor
    static func toggleInspector(
        in chromeState: ReaderChromeState,
        reduceMotion: Bool = ReaderMotion.systemReduceMotion
    ) {
        _ = reduceMotion
        chromeState.inspectorIsPresented.toggle()
    }

    @MainActor
    static func sendToActivePDFView(_ action: Selector) {
        if let pdfView = activePDFView() {
            NSApp.sendAction(action, to: pdfView, from: nil)
        } else {
            NSApp.sendAction(action, to: nil, from: nil)
        }
    }

    @MainActor
    static func activePDFView(in window: NSWindow? = nil) -> AnnotationPDFView? {
        if let window {
            guard let root = window.contentView else { return nil }
            return findPDFView(in: root)
        }
        if let keyRoot = NSApp?.keyWindow?.contentView,
           let match = findPDFView(in: keyRoot) {
            return match
        }
        if let mainRoot = NSApp?.mainWindow?.contentView {
            return findPDFView(in: mainRoot)
        }
        return nil
    }

    @MainActor
    private static func findPDFView(in view: NSView) -> AnnotationPDFView? {
        if let pdfView = view as? AnnotationPDFView {
            return pdfView
        }
        for subview in view.subviews {
            if let match = findPDFView(in: subview) {
                return match
            }
        }
        return nil
    }
}
