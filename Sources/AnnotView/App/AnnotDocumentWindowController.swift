import AppKit
import Observation
import SwiftUI

private struct AnnotViewDocumentRootView: View {
    let documentManager: PDFDocumentManager
    let chromeState: ReaderChromeState
    let appearanceSettings: AppearanceSettings

    var body: some View {
        ContentView()
            .environment(documentManager)
            .environment(chromeState)
            .environment(documentManager.searchController)
            .preferredColorScheme(appearanceSettings.appearance.colorScheme)
            .frame(minWidth: 720, minHeight: 500)
    }
}

@MainActor
final class AnnotDocumentWindowController: NSWindowController, NSWindowDelegate {
    private var documentURLTask: Task<Void, Never>?
    private var appearanceTask: Task<Void, Never>?
    private weak var pdfDoc: AnnotPDFDocument?

    init(document: AnnotPDFDocument) {
        self.pdfDoc = document
        let appearanceSettings = AnnotViewApplicationModel.shared.appearanceSettings
        let rootView = AnnotViewDocumentRootView(
            documentManager: document.documentManager,
            chromeState: document.chromeState,
            appearanceSettings: appearanceSettings
        )
        let hostingController = NSHostingController(rootView: rootView)
        // The reader owns the top inset. A hosting safe area would otherwise
        // reserve the native title bar even when its background is transparent.
        hostingController.safeAreaRegions = []
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_200, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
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
        window.contentViewController = hostingController
        window.setFrameAutosaveName("AnnotViewReaderMainWindow")

        super.init(window: window)
        window.delegate = self

        let documentManager = document.documentManager
        documentURLTask = Task { @MainActor [weak self, weak window] in
            for await url in Observations({ documentManager.documentURL }) {
                guard let url else { continue }
                if self?.pdfDoc?.fileURL != url {
                    self?.pdfDoc?.fileURL = url
                }
                window?.title = url.lastPathComponent
                window?.representedURL = url
            }
        }
        appearanceTask = Task { @MainActor [weak window] in
            for await appearance in Observations({ appearanceSettings.appearance }) {
                window?.appearance = appearance.nsAppearance
            }
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func windowDidBecomeMain(_ notification: Notification) {
        guard let pdfDoc else { return }
        AnnotViewApplicationModel.shared.setActiveDocument(pdfDoc)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard let pdfDoc else { return }
        AnnotViewApplicationModel.shared.setActiveDocument(pdfDoc)
    }

    func windowWillClose(_ notification: Notification) {
        documentURLTask?.cancel()
        documentURLTask = nil
        appearanceTask?.cancel()
        appearanceTask = nil
        guard let pdfDoc else { return }
        if AnnotViewApplicationModel.shared.activeDocument === pdfDoc {
            let remaining = NSDocumentController.shared.documents
                .compactMap { $0 as? AnnotPDFDocument }
                .first { $0 !== pdfDoc }
            AnnotViewApplicationModel.shared.setActiveDocument(remaining)
        }
    }
}
