import AppKit
import SwiftUI

struct ReaderCommands: Commands {
    var documentManager: PDFDocumentManager
    @Bindable var chromeState: ReaderChromeState
    var searchController: PDFSearchController
    var updater: AppUpdater
    var appearanceSettings: AppearanceSettings
    var firstResponderUndo: FirstResponderUndoState

    private var hasEmptyActiveWindow: Bool { AnnotViewApplicationModel.shared.activeDocument != nil && documentManager.document == nil }
    private var canMutate: Bool { documentManager.document != nil && !documentManager.isSavingAnnotation && documentManager.updatingAnnotationIDs.isEmpty }
    private var selectedDeletableCount: Int { documentManager.selectedDeletableAnnotationCount }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open PDF…") {
                if hasEmptyActiveWindow { documentManager.requestOpenPanel() }
                else { NSDocumentController.shared.openDocument(nil) }
            }
            .keyboardShortcut("o", modifiers: .command)

            Menu("Open Recent") {
                ForEach(documentManager.recentDocuments, id: \.self) { url in
                    Button(url.lastPathComponent) {
                        if let existing = NSDocumentController.shared.document(for: url) { existing.showWindows() }
                        else if hasEmptyActiveWindow { Task { await documentManager.open(url: url) } }
                        else { NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, _ in } }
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
            Button(chromeState.thumbnailSidebarIsPresented ? "Hide Sidebar" : "Show Sidebar") { Self.toggleSidebar(in: chromeState) }
                .keyboardShortcut("s", modifiers: [.control, .command])
            Button(chromeState.inspectorIsPresented ? "Hide Annotations" : "Show Annotations") { Self.toggleInspector(in: chromeState) }
                .keyboardShortcut("i", modifiers: [.option, .command])
            Divider()
            zoomButton("Zoom In", .inwards, key: "+")
            zoomButton("Zoom Out", .outwards, key: "-")
            zoomButton("Actual Size", .actualSize, key: "0")
            zoomButton("Zoom to Fit", .fitPage, key: "9")
        }

        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { updater.checkForUpdates() }.disabled(!updater.canCheckForUpdates)
        }

        CommandMenu("Navigate") {
            Button("Find…") { chromeState.presentSearch() }.keyboardShortcut("f", modifiers: .command).disabled(documentManager.document == nil)
            Button("Find Next") { documentManager.selectNextSearchResult() }.keyboardShortcut("g", modifiers: .command).disabled(searchController.results.isEmpty)
            Button("Find Previous") { documentManager.selectPreviousSearchResult() }.keyboardShortcut("g", modifiers: [.command, .shift]).disabled(searchController.results.isEmpty)
            Divider()
            Button("Next Pending Annotation") { documentManager.goToNextPendingAnnotation() }.keyboardShortcut("]", modifiers: .command).disabled(!documentManager.hasPendingAnnotations)
            Button("Previous Pending Annotation") { documentManager.goToPreviousPendingAnnotation() }.keyboardShortcut("[", modifiers: .command).disabled(!documentManager.hasPendingAnnotations)
        }

        CommandMenu("Annotate") {
            Picker("Tool", selection: $chromeState.annotationTool.animation(ReaderMotion.glide(ReaderMotion.quick, reduceMotion: ReaderMotion.systemReduceMotion))) {
                ForEach(AnnotationTool.allCases, id: \.self) { Text($0.shortcutLabel).tag($0) }
            }
            .pickerStyle(.inline)
            .disabled(documentManager.document == nil)

            Divider()
            Toggle("Show Toolbar on Text Selection", isOn: $chromeState.showsSelectionToolbar)
            Button("Cycle Text Markup Tools (⇧U)") { chromeState.annotationTool = chromeState.annotationTool.nextMarkupTool }
                .disabled(documentManager.document == nil || chromeState.hasMarkupSelection || firstResponderUndo.isEditingText)
            Divider()
            Button("Highlight and Comment…") { chromeState.pdfView?.commentOnSelection(nil) }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(!canMutate || !chromeState.hasMarkupSelection || firstResponderUndo.isEditingText)
            markupButton("Highlight Selected Text", #selector(AnnotationPDFView.applyHighlightToSelection(_:)), key: "h")
            markupButton("Underline Selected Text", #selector(AnnotationPDFView.applyUnderlineToSelection(_:)), key: "u")
            markupButton("Strikethrough Selected Text", #selector(AnnotationPDFView.applyStrikethroughToSelection(_:)), key: "x")
            Divider()

            Button("Edit Selected Annotation… (↩)") { chromeState.editSelection(in: documentManager) }
                .disabled(!canMutate || firstResponderUndo.isEditingText || documentManager.selectedAnnotationIDs.count != 1)
            Button(selectedDeletableCount > 1 ? "Delete Selected Annotations" : "Delete Selected Annotation") {
                guard firstResponderUndo.activeEditableTextView() == nil else { return }
                let targets = documentManager.selectedAnnotations(onlyDeletable: true)
                guard !targets.isEmpty else { return }
                Task {
                    guard await AnnotationDeleteConfirmation.confirm(count: targets.count, from: NSApp.keyWindow ?? NSApp.mainWindow) else { return }
                    await documentManager.deleteAnnotations(targets)
                }
            }
            .keyboardShortcut(.delete, modifiers: [])
            .disabled(!canMutate || firstResponderUndo.isEditingText || selectedDeletableCount == 0)
        }

        CommandGroup(after: .help) {
            Button("Copy Debug Info") {
                AppDiagnostics.copy(documentManager: documentManager, appearance: appearanceSettings.appearance, updater: updater)
            }
        }
    }

    private func zoomButton(_ title: String, _ action: PDFDocumentManager.ZoomAction, key: KeyEquivalent) -> some View {
        Button(title) { documentManager.requestZoom(action) }.keyboardShortcut(key, modifiers: .command).disabled(documentManager.document == nil)
    }

    private func markupButton(_ title: String, _ selector: Selector, key: KeyEquivalent) -> some View {
        Button(title) { Self.sendToActivePDFView(selector) }
            .keyboardShortcut(key, modifiers: [.control, .command])
            .disabled(!canMutate || !chromeState.hasMarkupSelection || firstResponderUndo.isEditingText)
    }

    @MainActor static func toggleSidebar(in chromeState: ReaderChromeState, reduceMotion: Bool = ReaderMotion.systemReduceMotion) {
        _ = reduceMotion; chromeState.thumbnailSidebarIsPresented.toggle()
    }

    @MainActor static func toggleInspector(in chromeState: ReaderChromeState, reduceMotion: Bool = ReaderMotion.systemReduceMotion) {
        _ = reduceMotion; chromeState.inspectorIsPresented.toggle()
    }

    @MainActor static func sendToActivePDFView(_ action: Selector) {
        NSApp.sendAction(action, to: activePDFView(), from: nil)
    }

    @MainActor static func activePDFView(in window: NSWindow? = nil) -> AnnotationPDFView? {
        let windows = window.map { [$0] } ?? [NSApp?.keyWindow, NSApp?.mainWindow].compactMap { $0 }
        return windows.lazy.compactMap { $0.contentView.flatMap(findPDFView) }.first
    }

    @MainActor private static func findPDFView(in view: NSView) -> AnnotationPDFView? {
        (view as? AnnotationPDFView) ?? view.subviews.lazy.compactMap(findPDFView).first
    }
}
