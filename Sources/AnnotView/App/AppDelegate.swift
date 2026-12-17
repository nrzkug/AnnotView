import AppKit
import SwiftUI

@main
struct AnnotViewApp: App {
    @NSApplicationDelegateAdaptor(AnnotViewAppDelegate.self) private var appDelegate
    private let model = AnnotViewApplicationModel.shared

    var body: some Scene {
        Settings {
            AppearanceSettingsView(settings: model.appearanceSettings)
                .preferredColorScheme(model.appearanceSettings.appearance.colorScheme)
        }
        .commands {
            ReaderCommands(
                documentManager: model.documentManager, chromeState: model.chromeState,
                searchController: model.documentManager.searchController, updater: model.updater,
                appearanceSettings: model.appearanceSettings, firstResponderUndo: model.firstResponderUndo
            )
            AnnotationUndoCommands(documentManager: model.documentManager, firstResponderUndo: model.firstResponderUndo)
        }
    }
}

extension Notification.Name {
    static let annotViewFirstResponderDidChange = Notification.Name("AnnotView.firstResponderDidChange")
}

@MainActor
@Observable
final class FirstResponderUndoState {
    private(set) var isEditingText = false
    private(set) var canUndoText = false
    private(set) var canRedoText = false
    private(set) var undoMenuTitle = "Undo"
    private(set) var redoMenuTitle = "Redo"

    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var firstResponderObservation: NSKeyValueObservation?
    @ObservationIgnored private weak var observedWindow: NSWindow?

    init() {
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSWindow.willCloseNotification,
            NSPopover.didCloseNotification,
            NSText.didBeginEditingNotification, NSText.didEndEditingNotification, NSText.didChangeNotification,
            .NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange, .NSUndoManagerDidCloseUndoGroup,
            .annotViewFirstResponderDidChange,
        ]
        observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refresh()
                    if name == NSWindow.willCloseNotification || name == NSPopover.didCloseNotification {
                        DispatchQueue.main.async { self?.refresh() }
                    }
                }
            }
        }
        refresh()
    }

    isolated deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    func refresh() {
        let keyWindow = NSApp?.keyWindow
        if observedWindow !== keyWindow {
            observedWindow = keyWindow
            firstResponderObservation = keyWindow?.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.refresh() }
            }
        }
        let tv = activeEditableTextView(in: keyWindow), um = tv?.undoManager
        func assign<T: Equatable>(_ cur: inout T, _ next: T) { if cur != next { cur = next } }
        assign(&isEditingText, tv != nil)
        assign(&canUndoText, um?.canUndo ?? false)
        assign(&canRedoText, um?.canRedo ?? false)
        assign(&undoMenuTitle, um?.undoMenuItemTitle ?? "Undo")
        assign(&redoMenuTitle, um?.redoMenuItemTitle ?? "Redo")
    }

    func activeEditableTextView(in window: NSWindow? = NSApp?.keyWindow) -> NSTextView? {
        guard let tv = window?.firstResponder as? NSTextView, tv.isEditable else { return nil }
        return tv
    }
}

private struct AnnotationUndoCommands: Commands {
    var documentManager: PDFDocumentManager
    var firstResponderUndo: FirstResponderUndoState

    private var isBusy: Bool { documentManager.isSavingAnnotation || !documentManager.updatingAnnotationIDs.isEmpty }

    var body: some Commands {
        CommandGroup(replacing: .undoRedo) {
            undoButton(
                title: firstResponderUndo.isEditingText ? firstResponderUndo.undoMenuTitle : documentManager.undoAnnotationTitle,
                disabled: firstResponderUndo.isEditingText ? !firstResponderUndo.canUndoText : (isBusy || !documentManager.canUndoAnnotationChange),
                modifiers: .command,
                textAction: { $0.undo() }, docAction: { await documentManager.undoAnnotationChange() }
            )
            undoButton(
                title: firstResponderUndo.isEditingText ? firstResponderUndo.redoMenuTitle : documentManager.redoAnnotationTitle,
                disabled: firstResponderUndo.isEditingText ? !firstResponderUndo.canRedoText : (isBusy || !documentManager.canRedoAnnotationChange),
                modifiers: [.command, .shift],
                textAction: { $0.redo() }, docAction: { await documentManager.redoAnnotationChange() }
            )
        }
    }

    private func undoButton(
        title: String, disabled: Bool, modifiers: EventModifiers,
        textAction: @escaping (UndoManager) -> Void, docAction: @escaping () async -> Void
    ) -> some View {
        Button(title) {
            if let um = firstResponderUndo.activeEditableTextView()?.undoManager {
                textAction(um); firstResponderUndo.refresh()
            } else {
                Task { await docAction() }
            }
        }
        .keyboardShortcut("z", modifiers: modifiers)
        .disabled(disabled)
    }
}

@MainActor
@Observable
final class AnnotViewApplicationModel {
    static let shared = AnnotViewApplicationModel()

    private let defaultDocumentManager = PDFDocumentManager()
    private let defaultChromeState = ReaderChromeState()
    private(set) var activeDocument: AnnotPDFDocument?
    var documentManager: PDFDocumentManager
    var chromeState: ReaderChromeState
    let appearanceSettings = AppearanceSettings()
    let updater = AppUpdater()
    let firstResponderUndo = FirstResponderUndoState()

    private init() {
        documentManager = defaultDocumentManager
        chromeState = defaultChromeState
    }

    func setActiveDocument(_ doc: AnnotPDFDocument?) {
        activeDocument = doc
        documentManager = doc?.documentManager ?? defaultDocumentManager
        chromeState = doc?.chromeState ?? defaultChromeState
    }
}

final class AnnotViewAppDelegate: NSObject, NSApplicationDelegate {
    private var documentController: PDFDocumentController?
    private(set) var openedInitialDocument = false
    private var initialOpenPanelTask: Task<Void, Never>?

    private var cliPDFPath: String? {
        CommandLine.arguments.dropFirst().first { !$0.hasPrefix("-") && $0.lowercased().hasSuffix(".pdf") }
    }

    private var isLaunchingToOpenDocuments: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else { return false }
        return event.eventID == AEEventID(kAEOpenDocuments)
    }

    @MainActor private func cancelInitialOpenPanelFallback() {
        initialOpenPanelTask?.cancel()
        initialOpenPanelTask = nil
    }

    @MainActor private func openPDF(at url: URL) {
        openedInitialDocument = true
        cancelInitialOpenPanelFallback()
        (NSDocumentController.shared as? PDFDocumentController)?.cancelActiveOpenPanel()
        NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, _ in }
    }

    func applicationWillFinishLaunching(_ notification: Notification) { documentController = PDFDocumentController() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        AnnotViewApplicationModel.shared.appearanceSettings.applyToApplication()
        NSApp.activate(ignoringOtherApps: true)
        AnnotViewApplicationModel.shared.updater.start()
        if let path = cliPDFPath { openPDF(at: URL(fileURLWithPath: path)); return }
        guard !openedInitialDocument, !isLaunchingToOpenDocuments else { return }
        // Give Launch Services a brief window to deliver an open-document Apple Event
        // before falling back to an Open Panel on bare app launch.
        initialOpenPanelTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self,
                  !self.openedInitialDocument,
                  NSDocumentController.shared.documents.isEmpty,
                  !NSApp.windows.contains(where: { $0 is NSOpenPanel && $0.isVisible }) else { return }
            NSDocumentController.shared.openDocument(nil)
        }
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        openPDF(at: URL(fileURLWithPath: filename)); return true
    }

    func application(_ application: NSApplication, open urls: [URL]) { urls.forEach(openPDF(at:)) }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        cliPDFPath == nil && !openedInitialDocument && !isLaunchingToOpenDocuments && NSDocumentController.shared.documents.isEmpty
    }

    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        guard !openedInitialDocument, NSDocumentController.shared.documents.isEmpty else { return false }
        cancelInitialOpenPanelFallback()
        NSDocumentController.shared.openDocument(nil)
        return true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            cancelInitialOpenPanelFallback()
            NSDocumentController.shared.openDocument(nil)
            return false
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
