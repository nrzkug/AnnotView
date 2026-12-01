import AppKit
import Testing
@testable import AnnotView

@Suite(.serialized)
@MainActor
struct AppUndoAndCommandsTests {
    @Test
    func firstResponderUndoStateTracksEditableTextViewUndoAndRedo() async throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
        textView.isEditable = true
        textView.allowsUndo = true
        window.contentView?.addSubview(textView)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        let state = FirstResponderUndoState()
        window.makeFirstResponder(nil)
        #expect(state.activeEditableTextView(in: window) == nil)

        window.makeFirstResponder(textView)
        #expect(state.activeEditableTextView(in: window) === textView)

        textView.insertText("Hello", replacementRange: NSRange(location: 0, length: 0))
        textView.breakUndoCoalescing()
        try await Task.sleep(for: .milliseconds(30))
        state.refresh()

        if NSApp.keyWindow === window {
            #expect(state.isEditingText)
            #expect(state.canUndoText)
            textView.undoManager?.undo()
            state.refresh()
            #expect(state.canRedoText)
        }
    }

    @Test
    func activePDFViewFindsNestedAnnotationPDFViewEvenWhenAnotherControlHasFocus() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 500))
        let pdfView = AnnotationPDFView(frame: NSRect(x: 0, y: 0, width: 400, height: 500))
        let textField = NSTextField(frame: NSRect(x: 420, y: 20, width: 160, height: 24))
        container.addSubview(pdfView)
        container.addSubview(textField)
        window.contentView = container
        window.makeFirstResponder(textField)
        defer { window.close() }

        #expect(ReaderCommands.activePDFView(in: window) === pdfView)
    }

    @Test
    func presentSearchIncrementsFocusRequestIDOnRepeatedCalls() {
        let suiteName = "AppUndoAndCommandsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let chrome = ReaderChromeState(defaults: defaults)
        #expect(!chrome.searchIsPresented)
        let initialID = chrome.searchFocusRequestID

        chrome.presentSearch()
        #expect(chrome.searchIsPresented)
        #expect(chrome.searchFocusRequestID == initialID + 1)

        chrome.presentSearch()
        #expect(chrome.searchIsPresented)
        #expect(chrome.searchFocusRequestID == initialID + 2)
    }
}
