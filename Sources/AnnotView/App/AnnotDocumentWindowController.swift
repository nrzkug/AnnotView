import AppKit
import Observation
import SwiftUI

private struct AppearanceAwarePane<Content: View>: View {
    let appearanceSettings: AppearanceSettings
    @ViewBuilder let content: () -> Content
    var body: some View { content().preferredColorScheme(appearanceSettings.appearance.colorScheme) }
}

@MainActor
final class AnnotDocumentWindowController: NSWindowController, NSWindowDelegate {
    private var observationTasks: [Task<Void, Never>] = []
    private weak var pdfDoc: AnnotPDFDocument?

    init(document: AnnotPDFDocument) {
        self.pdfDoc = document
        let appearanceSettings = AnnotViewApplicationModel.shared.appearanceSettings
        let dm = document.documentManager, cs = document.chromeState, cm = AnnotationColorMemory.shared
        func pane<V: View>(@ViewBuilder _ content: @escaping () -> V) -> some View {
            AppearanceAwarePane(appearanceSettings: appearanceSettings) {
                content().environment(dm).environment(cs).environment(dm.searchController)
            }
        }

        // Host ReaderSplitViewController directly as NSWindow.contentViewController (no outer NSHostingView).
        let splitVC = ReaderSplitViewController(
            sidebar: pane { SidebarPaneView() },
            main: pane { MainReaderPaneView() },
            inspector: pane { InspectorPaneView() },
            tools: AppearanceAwarePane(appearanceSettings: appearanceSettings) {
                AnnotationToolControlView(chromeState: cs, documentManager: dm)
            },
            sidebarVisible: cs.thumbnailSidebarIsPresented,
            inspectorVisible: cs.inspectorIsPresented,
            annotationTool: cs.annotationTool,
            colorRevision: cm.revision,
            statusFilter: cs.annotationStatusFilter,
            hasAnnotations: dm.hasAnnotations,
            onSidebarChange: { if cs.thumbnailSidebarIsPresented != $0 { cs.thumbnailSidebarIsPresented = $0 } },
            onInspectorChange: { if cs.inspectorIsPresented != $0 { cs.inspectorIsPresented = $0 } },
            onChromeHeightChange: { if cs.titleBarHeight != $0 { cs.titleBarHeight = $0 } },
            onStatusFilterChange: { if cs.annotationStatusFilter != $0 { cs.annotationStatusFilter = $0 } }
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_200, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.title = document.fileURL?.lastPathComponent ?? "AnnotView"
        window.representedURL = document.fileURL
        window.titleVisibility = .visible
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.appearance = appearanceSettings.appearance.nsAppearance
        window.minSize = NSSize(width: 720, height: 500)
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.contentViewController = splitVC
        window.setFrameAutosaveName("AnnotViewReaderMainWindow")

        super.init(window: window)
        window.delegate = self
        if AnnotViewApplicationModel.shared.activeDocument == nil {
            AnnotViewApplicationModel.shared.setActiveDocument(document)
        }

        observationTasks = [
            Task { @MainActor [weak self, weak window] in
                for await url in Observations({ dm.documentURL }) {
                    guard let url else { continue }
                    if self?.pdfDoc?.fileURL != url { self?.pdfDoc?.fileURL = url }
                    window?.title = url.lastPathComponent
                    window?.representedURL = url
                }
            },
            Task { @MainActor [weak window] in
                for await appearance in Observations({ appearanceSettings.appearance }) {
                    window?.appearance = appearance.nsAppearance
                }
            },
            Task { @MainActor [weak splitVC] in
                for await s in Observations({
                    (cs.thumbnailSidebarIsPresented, cs.inspectorIsPresented, cs.annotationTool, cm.revision, cs.annotationStatusFilter, dm.hasAnnotations)
                }) {
                    splitVC?.updateState(sidebarVisible: s.0, inspectorVisible: s.1, annotationTool: s.2, colorRevision: s.3, statusFilter: s.4, hasAnnotations: s.5)
                }
            },
        ]
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    isolated deinit { observationTasks.forEach { $0.cancel() } }

    func windowDidBecomeMain(_ notification: Notification) { if let pdfDoc { AnnotViewApplicationModel.shared.setActiveDocument(pdfDoc) } }
    func windowDidBecomeKey(_ notification: Notification) { if let pdfDoc { AnnotViewApplicationModel.shared.setActiveDocument(pdfDoc) } }

    func windowWillClose(_ notification: Notification) {
        observationTasks.forEach { $0.cancel() }
        observationTasks.removeAll()
        guard let pdfDoc, AnnotViewApplicationModel.shared.activeDocument === pdfDoc else { return }
        let remaining = NSDocumentController.shared.documents.compactMap { $0 as? AnnotPDFDocument }.first { $0 !== pdfDoc }
        AnnotViewApplicationModel.shared.setActiveDocument(remaining)
    }
}
