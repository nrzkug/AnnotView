import AppKit

@MainActor
final class PDFDocumentController: NSDocumentController {
    private var openPanelIsPresented = false
    private weak var activeOpenPanel: NSOpenPanel?
    private var inFlightURLs: Set<URL> = []

    override var defaultType: String? { "PDF document" }
    override func documentClass(forType typeName: String) -> AnyClass? { AnnotPDFDocument.self }

    func cancelActiveOpenPanel() {
        guard let panel = activeOpenPanel else { return }
        activeOpenPanel = nil
        panel.cancel(nil)
    }

    override func openDocument(_ sender: Any?) {
        if openPanelIsPresented { NSApp.activate(ignoringOtherApps: true); return }
        guard NSApp.modalWindow == nil else { return }
        super.openDocument(sender)
    }

    override func beginOpenPanel(completionHandler: @escaping ([URL]?) -> Void) {
        guard !openPanelIsPresented else { completionHandler(nil); return }
        openPanelIsPresented = true
        super.beginOpenPanel { [weak self] urls in
            completionHandler(urls)
            Task { @MainActor in
                self?.activeOpenPanel = nil
                self?.openPanelIsPresented = false
            }
        }
    }

    override func beginOpenPanel(_ openPanel: NSOpenPanel, forTypes inTypes: [String]?, completionHandler: @escaping (Int) -> Void) {
        activeOpenPanel = openPanel
        super.beginOpenPanel(openPanel, forTypes: inTypes) { [weak self] result in
            Task { @MainActor in
                if self?.activeOpenPanel === openPanel { self?.activeOpenPanel = nil }
            }
            completionHandler(result)
        }
    }

    override func openDocument(
        withContentsOf url: URL,
        display displayDocument: Bool,
        completionHandler: @escaping (NSDocument?, Bool, (any Error)?) -> Void
    ) {
        cancelActiveOpenPanel()
        let normalized = url.standardizedFileURL.resolvingSymlinksInPath()
        if let existing = document(for: normalized) ?? document(for: url) {
            if displayDocument { existing.showWindows() }
            completionHandler(existing, true, nil)
            return
        }
        guard inFlightURLs.insert(normalized).inserted else {
            completionHandler(nil, true, nil)
            return
        }
        super.openDocument(withContentsOf: normalized, display: displayDocument) { [weak self] doc, wasOpen, err in
            Task { @MainActor in self?.inFlightURLs.remove(normalized) }
            completionHandler(doc, wasOpen, err)
        }
    }
}
