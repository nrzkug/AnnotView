import AppKit
import UniformTypeIdentifiers

@MainActor
protocol PDFDocumentPicking: AnyObject {
    func pickDocument() -> URL?
    func cancel()
}

@MainActor
final class AppKitPDFDocumentPicker: PDFDocumentPicking {
    private var activePanel: NSOpenPanel?

    func pickDocument() -> URL? {
        guard activePanel == nil, NSApp.modalWindow == nil,
              !NSApp.windows.contains(where: { $0 is NSOpenPanel && $0.isVisible }) else { return nil }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.title = "Open PDF"
        activePanel = panel
        let response = panel.runModal()
        if activePanel === panel { activePanel = nil }
        return response == .OK ? panel.url : nil
    }

    func cancel() { activePanel?.cancel(nil); activePanel = nil }
}
