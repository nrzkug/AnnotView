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
                documentManager: model.documentManager,
                chromeState: model.chromeState,
                searchController: model.documentManager.searchController,
                updater: model.updater,
                appearanceSettings: model.appearanceSettings,
                firstResponderUndo: model.firstResponderUndo
            )
            AnnotationUndoCommands(
                documentManager: model.documentManager,
                firstResponderUndo: model.firstResponderUndo
            )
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
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSText.didBeginEditingNotification,
            NSText.didEndEditingNotification,
            NSText.didChangeNotification,
            .NSUndoManagerDidUndoChange,
            .NSUndoManagerDidRedoChange,
            .NSUndoManagerDidCloseUndoGroup,
            .annotViewFirstResponderDidChange,
        ]
        observers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refresh()
                }
            }
        }
        refresh()
    }

    isolated deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func refresh() {
        let keyWindow = NSApp?.keyWindow
        if observedWindow !== keyWindow {
            observedWindow = keyWindow
            firstResponderObservation = keyWindow?.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.refresh()
                }
            }
        }

        let textView = activeEditableTextView(in: keyWindow)
        let nextIsEditing = textView != nil
        let undoManager = textView?.undoManager
        let nextCanUndo = undoManager?.canUndo ?? false
        let nextCanRedo = undoManager?.canRedo ?? false
        let nextUndoTitle = undoManager?.undoMenuItemTitle ?? "Undo"
        let nextRedoTitle = undoManager?.redoMenuItemTitle ?? "Redo"

        if isEditingText != nextIsEditing { isEditingText = nextIsEditing }
        if canUndoText != nextCanUndo { canUndoText = nextCanUndo }
        if canRedoText != nextCanRedo { canRedoText = nextCanRedo }
        if undoMenuTitle != nextUndoTitle { undoMenuTitle = nextUndoTitle }
        if redoMenuTitle != nextRedoTitle { redoMenuTitle = nextRedoTitle }
    }

    func activeEditableTextView(in window: NSWindow? = NSApp?.keyWindow) -> NSTextView? {
        guard let textView = window?.firstResponder as? NSTextView,
              textView.isEditable else { return nil }
        return textView
    }
}

private struct AnnotationUndoCommands: Commands {
    var documentManager: PDFDocumentManager
    var firstResponderUndo: FirstResponderUndoState

    var body: some Commands {
        CommandGroup(replacing: .undoRedo) {
            Button(firstResponderUndo.isEditingText ? firstResponderUndo.undoMenuTitle : documentManager.undoAnnotationTitle) {
                if let undoManager = firstResponderUndo.activeEditableTextView()?.undoManager {
                    undoManager.undo()
                    firstResponderUndo.refresh()
                    return
                }
                Task { await documentManager.undoAnnotationChange() }
            }
            .keyboardShortcut("z", modifiers: .command)
            .disabled(undoIsDisabled)

            Button(firstResponderUndo.isEditingText ? firstResponderUndo.redoMenuTitle : documentManager.redoAnnotationTitle) {
                if let undoManager = firstResponderUndo.activeEditableTextView()?.undoManager {
                    undoManager.redo()
                    firstResponderUndo.refresh()
                    return
                }
                Task { await documentManager.redoAnnotationChange() }
            }
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .disabled(redoIsDisabled)
        }
    }

    private var undoIsDisabled: Bool {
        if firstResponderUndo.isEditingText {
            return !firstResponderUndo.canUndoText
        }
        return documentManager.isSavingAnnotation
            || !documentManager.updatingAnnotationIDs.isEmpty
            || !documentManager.canUndoAnnotationChange
    }

    private var redoIsDisabled: Bool {
        if firstResponderUndo.isEditingText {
            return !firstResponderUndo.canRedoText
        }
        return documentManager.isSavingAnnotation
            || !documentManager.updatingAnnotationIDs.isEmpty
            || !documentManager.canRedoAnnotationChange
    }
}

@MainActor
@Observable
final class AnnotViewApplicationModel {
    static let shared = AnnotViewApplicationModel()

    private(set) var activeDocument: AnnotPDFDocument?
    var documentManager: PDFDocumentManager
    var chromeState: ReaderChromeState
    let appearanceSettings = AppearanceSettings()
    let updater = AppUpdater()
    let firstResponderUndo = FirstResponderUndoState()

    private let defaultDocumentManager = PDFDocumentManager()
    private let defaultChromeState = ReaderChromeState()

    private init() {
        self.documentManager = defaultDocumentManager
        self.chromeState = defaultChromeState
    }

    func setActiveDocument(_ doc: AnnotPDFDocument?) {
        self.activeDocument = doc
        if let doc {
            self.documentManager = doc.documentManager
            self.chromeState = doc.chromeState
        } else {
            self.documentManager = defaultDocumentManager
            self.chromeState = defaultChromeState
        }
    }

}

final class AnnotViewAppDelegate: NSObject, NSApplicationDelegate {
    private var documentController: PDFDocumentController?
    private var openedInitialDocument = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        documentController = PDFDocumentController()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        AnnotViewApplicationModel.shared.appearanceSettings.applyToApplication()
        NSApp.activate(ignoringOtherApps: true)
        AnnotViewApplicationModel.shared.updater.start()

        if let path = CommandLine.arguments.dropFirst().first(where: {
            !$0.hasPrefix("-") && $0.lowercased().hasSuffix(".pdf")
        }) {
            openedInitialDocument = true
            let url = URL(fileURLWithPath: path)
            NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, _ in }
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if !self.openedInitialDocument && NSDocumentController.shared.documents.isEmpty {
                NSDocumentController.shared.openDocument(nil)
            }
        }
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        openedInitialDocument = true
        let url = URL(fileURLWithPath: filename)
        NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, _ in }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if !urls.isEmpty {
            openedInitialDocument = true
        }
        for url in urls {
            NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, _ in }
        }
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        let hasCommandLinePDF = CommandLine.arguments.dropFirst().contains(where: {
            !$0.hasPrefix("-") && $0.lowercased().hasSuffix(".pdf")
        })
        if hasCommandLinePDF { return false }
        if !NSDocumentController.shared.documents.isEmpty { return false }
        return true
    }

    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        NSDocumentController.shared.openDocument(nil)
        return true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            NSDocumentController.shared.openDocument(nil)
            return false
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
