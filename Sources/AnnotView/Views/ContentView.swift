import PDFKit
import SwiftUI

@MainActor
@Observable
final class ReaderChromeState {
    var thumbnailSidebarIsPresented: Bool { didSet { defaults.set(thumbnailSidebarIsPresented, forKey: Keys.sidebarVisible) } }
    var inspectorIsPresented: Bool { didSet { defaults.set(inspectorIsPresented, forKey: Keys.inspectorVisible) } }
    var searchIsPresented = false
    var searchFocusRequestID = 0
    var annotationTool: AnnotationTool = .selection
    var annotationStatusFilter: Annotation.Status?
    var showsSelectionToolbar: Bool {
        didSet { defaults.set(showsSelectionToolbar, forKey: Keys.selectionToolbar) }
    }
    var hasMarkupSelection = false
    var titleBarHeight: CGFloat = 52

    @ObservationIgnored private let defaults: UserDefaults
    private enum Keys {
        static let sidebarVisible = "readerSidebarVisible", inspectorVisible = "readerInspectorVisible"
        static let selectionToolbar = "readerSelectionToolbar"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [Keys.sidebarVisible: true, Keys.inspectorVisible: true, Keys.selectionToolbar: true])
        showsSelectionToolbar = defaults.bool(forKey: Keys.selectionToolbar)
        thumbnailSidebarIsPresented = defaults.bool(forKey: Keys.sidebarVisible)
        inspectorIsPresented = defaults.bool(forKey: Keys.inspectorVisible)
    }

    @ObservationIgnored weak var pdfView: AnnotationPDFView?

    func handleReaderKey(_ event: NSEvent, in window: NSWindow, manager: PDFDocumentManager) -> Bool {
        guard !event.isARepeat, event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let source = event.window, window.attachedSheet == nil else { return false }
        let shifted = event.modifierFlags.contains(.shift)
        if event.keyCode == 53, !shifted {
            if let input = source.firstResponder as? NSTextView, input.hasMarkedText() { return false }
            return handleEscape(in: window, eventWindow: source)
        }
        guard let view = pdfView, view.window === window, let document = manager.document, view.document === document,
              source === window || source === view.annotationPopoverWindow,
              !(source.firstResponder is NSTextView), !(source.firstResponder is NSControl),
              !view.isEditingAnnotation else { return false }
        let key = event.charactersIgnoringModifiers?.lowercased()
        if shifted {
            guard key == "u", view.currentSelection == nil else { return false }
            annotationTool = annotationTool.nextMarkupTool
            return true
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            return editSelection(in: manager)
        }
        guard let key, let tool = AnnotationTool.allCases.first(where: { $0.shortcuts.contains(key) }) else { return false }
        if let kind = tool.markupKind, view.createMarkupFromActiveSelection(kind: kind) { return true }
        annotationTool = tool
        return true
    }

    @discardableResult
    func editSelection(in manager: PDFDocumentManager) -> Bool {
        guard manager.selectedAnnotationIDs.count == 1, let selected = manager.selectedAnnotations().first,
              !manager.isSavingAnnotation, !manager.updatingAnnotationIDs.contains(selected.id) else { return false }
        if pdfView?.editIfVisible(selected) != true { manager.edit(annotation: selected) }
        return true
    }

    func handleEscape(in window: NSWindow, eventWindow: NSWindow?) -> Bool {
        guard window.attachedSheet == nil, let eventWindow else { return false }
        if pdfView?.window === window, pdfView?.handleAnnotationEscape(in: eventWindow) == true { return true }
        guard eventWindow === window else { return false }
        if searchIsPresented { searchIsPresented = false; return true }
        guard annotationTool != .selection, !(window.firstResponder is NSTextView) else { return false }
        annotationTool = .selection
        return true
    }

    func presentSearch() { searchIsPresented = true; searchFocusRequestID &+= 1 }
}

struct SidebarPaneView: View {
    @Environment(ReaderChromeState.self) private var chromeState
    var body: some View {
        ThumbnailSidebar()
            .padding(.top, chromeState.titleBarHeight + 14)
            .scrollContentBackground(.hidden)
    }
}

struct InspectorPaneView: View {
    @Environment(ReaderChromeState.self) private var chromeState
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        @Bindable var chromeState = chromeState
        AnnotationSidebar(statusFilter: $chromeState.annotationStatusFilter, topChromeHeight: chromeState.titleBarHeight)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .scrollContentBackground(.hidden)
            .background((colorScheme == .dark ? Color.white.opacity(0.028) : Color.white.opacity(0.48)).ignoresSafeArea())
    }
}

struct MainReaderPaneView: View {
    @Environment(PDFDocumentManager.self) private var documentManager
    @Environment(ReaderChromeState.self) private var chromeState
    @Environment(PDFSearchController.self) private var searchController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var readerKeyMonitor: Any?
    @State private var windowRef = WeakWindowRef()

    var body: some View {
        reader
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .underPageBackgroundColor))
            .background(WindowAccessor { window in
                guard windowRef.window !== window else { return }
                windowRef.window = window
                installReaderKeyMonitor()
            })
            .alert("AnnotView", isPresented: Binding(get: { documentManager.errorMessage != nil }, set: { if !$0 { documentManager.errorMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(documentManager.errorMessage ?? "Unknown error") }
            .onReceive(NotificationCenter.default.publisher(for: .annotViewToolDidChange)) { n in
                if let view = n.object as? AnnotationPDFView, view.document === documentManager.document,
                   let tool = n.userInfo?["tool"] as? AnnotationTool { chromeState.annotationTool = tool }
            }
            .onReceive(NotificationCenter.default.publisher(for: .PDFViewSelectionChanged).receive(on: RunLoop.main)) { n in
                guard let view = n.object as? AnnotationPDFView, view.document === documentManager.document else { return }
                let hasSel = view.currentSelection.flatMap { s in s.pages.first.map { s.bounds(for: $0) } }
                    .map { $0.width > 0.01 && $0.height > 0.01 } ?? false
                if !hasSel { view.hideSelectionToolbar() }
                if chromeState.hasMarkupSelection != hasSel { chromeState.hasMarkupSelection = hasSel }
            }
            .onChange(of: documentManager.documentURL) { chromeState.hasMarkupSelection = false }
            .onAppear { installReaderKeyMonitor() }
            .onDisappear { removeReaderKeyMonitor() }
    }

    @ViewBuilder
    private var reader: some View {
        ZStack {
            if let document = documentManager.document {
                PDFKitPageView(document: document, documentManager: documentManager, chromeState: chromeState, searchController: searchController)
                    .background(Color(nsColor: .underPageBackgroundColor))
                    .overlay(alignment: .top) {
                        LinearGradient(colors: [Color(nsColor: .underPageBackgroundColor), Color(nsColor: .underPageBackgroundColor).opacity(0)],
                                       startPoint: .top, endPoint: .bottom)
                            .frame(height: 18).allowsHitTesting(false)
                    }
                    .overlay(alignment: .bottom) {
                        ZStack {
                            if documentManager.externalFileChangeDetected || chromeState.searchIsPresented {
                                VStack(spacing: 8) {
                                    if documentManager.externalFileChangeDetected {
                                        ExternalFileChangeBanner(documentManager: documentManager)
                                            .transition(capsuleTransition)
                                    }
                                    if chromeState.searchIsPresented {
                                        SearchBarView(
                                            documentManager: documentManager,
                                            chromeState: chromeState,
                                            searchController: searchController,
                                            windowRef: windowRef
                                        )
                                        .transition(capsuleTransition)
                                    }
                                }
                                .padding([.horizontal, .bottom], 16)
                            }
                        }
                        .animation(capsuleAnimation(chromeState.searchIsPresented), value: chromeState.searchIsPresented)
                        .animation(capsuleAnimation(documentManager.externalFileChangeDetected), value: documentManager.externalFileChangeDetected)
                    }
                    .transition(.opacity)
            } else {
                ContentUnavailableView {
                    Label("No PDF Open", systemImage: "doc.richtext")
                } description: {
                    Text("Open a PDF document to read and review annotations.")
                } actions: {
                    Button("Open PDF…") { documentManager.requestOpenPanel() }.buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .textBackgroundColor))
                .ignoresSafeArea()
                .transition(.opacity)
            }
        }
        .animation(ReaderMotion.glide(ReaderMotion.normal, reduceMotion: reduceMotion), value: documentManager.document != nil)
    }

    private func capsuleAnimation(_ visible: Bool) -> Animation? {
        visible ? ReaderMotion.settle(ReaderMotion.panel, reduceMotion: reduceMotion)
            : ReaderMotion.glide(ReaderMotion.quick, reduceMotion: reduceMotion)
    }

    private var capsuleTransition: AnyTransition {
        reduceMotion ? .opacity : .asymmetric(
            insertion: .offset(y: 10).combined(with: .opacity),
            removal: .offset(y: 6).combined(with: .opacity)
        )
    }

    private func installReaderKeyMonitor() {
        removeReaderKeyMonitor()
        guard let targetWindow = windowRef.window else { return }
        readerKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [chromeState, weak targetWindow, weak documentManager] event in
            guard let targetWindow, let documentManager else { return event }
            return chromeState.handleReaderKey(event, in: targetWindow, manager: documentManager) ? nil : event
        }
    }

    private func removeReaderKeyMonitor() {
        if let m = readerKeyMonitor { NSEvent.removeMonitor(m); readerKeyMonitor = nil }
    }
}

/// Isolated search bar view so keystrokes and result-count updates do not invalidate `MainReaderPaneView` or `PDFKitPageView`.
private struct SearchBarView: View {
    let documentManager: PDFDocumentManager
    let chromeState: ReaderChromeState
    let searchController: PDFSearchController
    let windowRef: WeakWindowRef
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var searchFieldIsFocused: Bool
    @State private var focusSearchTask: Task<Void, Never>?

    var body: some View {
        let iconTransition = ReaderMotion.transition(reduceMotion: reduceMotion, scale: 0.85)
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                TextField("Search PDF", text: Bindable(searchController).query)
                    .textFieldStyle(.plain).font(.system(size: 12.5)).focused($searchFieldIsFocused)
                    .onSubmit {
                        if searchController.hasCompletedSearch, !searchController.results.isEmpty, !searchController.isSearching {
                            if NSEvent.modifierFlags.contains(.shift) { documentManager.selectPreviousSearchResult() }
                            else { documentManager.selectNextSearchResult() }
                        } else {
                            documentManager.performSearchAsync()
                        }
                    }
                    .onKeyPress(keys: [.return]) { press in
                        guard press.modifiers.contains(.shift), searchController.hasCompletedSearch,
                              !searchController.results.isEmpty, !searchController.isSearching else { return .ignored }
                        documentManager.selectPreviousSearchResult()
                        return .handled
                    }
                    .onKeyPress(.escape) { chromeState.searchIsPresented = false; return .handled }
                    .onExitCommand { chromeState.searchIsPresented = false }

                ZStack {
                    if searchController.isSearching {
                        ProgressView().controlSize(.mini).transition(iconTransition)
                    } else if !searchController.query.isEmpty {
                        ReaderIconButton(systemName: "xmark.circle.fill", help: "Clear search", size: 20, iconSize: 12, iconWeight: .regular, foreground: .secondary, cornerRadius: 10, hoverOpacity: 0.1) {
                            searchController.query = ""; focusSearchField(selectAll: false)
                        }
                        .transition(iconTransition)
                    }
                }
                .frame(width: 20, height: 20)
                .animation(ReaderMotion.glide(ReaderMotion.fadeOut, reduceMotion: reduceMotion), value: searchController.isSearching)
                .animation(ReaderMotion.glide(ReaderMotion.fadeOut, reduceMotion: reduceMotion), value: searchController.query.isEmpty)
            }
            .padding(.leading, 4).frame(width: 210)

            if !searchController.resultSummary.isEmpty {
                Text(searchController.resultSummary)
                    .font(.system(size: 11)).monospacedDigit().contentTransition(.numericText())
                    .foregroundStyle(.secondary).lineLimit(1).padding(.horizontal, 2).transition(.opacity)
            }
            Divider().frame(height: 14)
            HStack(spacing: 2) {
                ReaderIconButton(systemName: "chevron.up", help: "Previous Result (⇧⌘G)", accessibilityLabel: "Previous Result", isDisabled: searchController.results.isEmpty, iconSize: 11, cornerRadius: 12, hoverOpacity: 0.1) {
                    documentManager.selectPreviousSearchResult()
                }
                ReaderIconButton(systemName: "chevron.down", help: "Next Result (⌘G)", accessibilityLabel: "Next Result", isDisabled: searchController.results.isEmpty, iconSize: 11, cornerRadius: 12, hoverOpacity: 0.1) {
                    documentManager.selectNextSearchResult()
                }
            }
            Divider().frame(height: 14)
            ReaderIconButton(systemName: "xmark", help: "Close Search (Esc)", accessibilityLabel: "Close Search", iconSize: 10.5, iconWeight: .semibold, foreground: .secondary, cornerRadius: 12, hoverOpacity: 0.1) {
                chromeState.searchIsPresented = false
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 10).frame(height: 36).glassEffect(.regular, in: Capsule()).fixedSize()
        .onAppear { focusSearchField(selectAll: true) }
        .onDisappear {
            focusSearchTask?.cancel(); focusSearchTask = nil
            searchFieldIsFocused = false
            searchController.query = ""
            searchController.reset()
        }
        .onChange(of: searchController.query) { _, q in if q.trimmedNilIfEmpty == nil { searchController.reset() } }
        .onChange(of: chromeState.searchFocusRequestID) { _, _ in
            if chromeState.searchIsPresented { focusSearchField(selectAll: true) }
        }
        .task(id: searchController.query) {
            guard searchController.query.trimmedNilIfEmpty != nil else { return }
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, !searchController.isSearching, !searchController.hasCompletedSearch else { return }
            documentManager.performSearchAsync()
        }
    }

    private func focusSearchField(selectAll: Bool) {
        if searchFieldIsFocused {
            if selectAll, let editor = (windowRef.window ?? NSApp.keyWindow)?.firstResponder as? NSTextView, !editor.string.isEmpty {
                editor.selectAll(nil)
            }
            return
        }
        focusSearchTask?.cancel()
        focusSearchTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled, chromeState.searchIsPresented else { return }
            searchFieldIsFocused = true
            if selectAll {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, chromeState.searchIsPresented else { return }
                if let editor = (windowRef.window ?? NSApp.keyWindow)?.firstResponder as? NSTextView, !editor.string.isEmpty {
                    editor.selectAll(nil)
                }
            }
        }
    }
}

private struct ExternalFileChangeBanner: View {
    let documentManager: PDFDocumentManager

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.trianglehead.2.clockwise").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            Text("This PDF was modified externally.").font(.system(size: 12)).lineLimit(1)
            Button("Reload") { Task { await documentManager.reloadFromDisk() } }.buttonStyle(.borderedProminent).controlSize(.small)
            ReaderIconButton(systemName: "xmark", help: "Dismiss", size: 22, iconSize: 10, iconWeight: .semibold, foreground: .secondary, cornerRadius: 11, hoverOpacity: 0.1) {
                documentManager.dismissExternalFileChange()
            }
        }
        .padding(.leading, 12).padding(.trailing, 8).frame(height: 34).glassEffect(.regular, in: Capsule()).fixedSize()
    }
}

extension AnnotationTool {
    var shortcut: String {
        switch self {
        case .selection: "v"
        case .insertText: "i"
        case .highlight: "h"
        case .underline: "u"
        case .strikeout: "x"
        case .note: "n"
        }
    }

    var nextMarkupTool: AnnotationTool {
        switch self {
        case .highlight: .underline
        case .underline: .strikeout
        default: .highlight
        }
    }

    var shortcuts: [String] { self == .note ? [shortcut, "s"] : [shortcut] }
    var shortcutLabel: String { "\(label) (\(shortcuts.joined(separator: " / ").uppercased()))" }

    var label: String {
        switch self {
        case .selection: "Select"
        case .highlight: "Highlight"
        case .underline: "Underline"
        case .strikeout: "Strikethrough"
        case .note: "Sticky Note"
        case .insertText: "Insert Text"
        }
    }

    var iconName: String {
        switch self {
        case .selection: "mouse-pointer-2"
        case .highlight: "highlighter"
        case .underline: "underline"
        case .strikeout: "strikethrough"
        case .note: "message-square-text"
        case .insertText: "text-cursor-input"
        }
    }

    var opticalIconSize: CGFloat { self == .note ? 17.5 : 20 }

    private static let cachedToolbarIcons: [AnnotationTool: NSImage] = Dictionary(uniqueKeysWithValues: AnnotationTool.allCases.compactMap { tool in
        let sz = tool.opticalIconSize
        return NSImage.bundleTemplateIcon(tool.iconName, size: NSSize(width: sz, height: sz)).map { (tool, $0) }
    })

    var toolbarIcon: NSImage? { Self.cachedToolbarIcons[self] }

    var annotationKind: Annotation.Kind? {
        switch self {
        case .selection: nil
        case .highlight: .highlight
        case .underline: .underline
        case .strikeout: .strikeout
        case .note: .note
        case .insertText: .caret
        }
    }
}

@MainActor private final class WeakWindowRef { weak var window: NSWindow? }

private struct WindowAccessor: NSViewRepresentable {
    let onWindowChange: @MainActor (NSWindow?) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let v = ObserverView(); v.onWindowChange = onWindowChange; return v
    }
    func updateNSView(_ nsView: ObserverView, context: Context) {
        nsView.onWindowChange = onWindowChange
        if nsView.lastReportedWindow !== nsView.window {
            nsView.lastReportedWindow = nsView.window
            DispatchQueue.main.async { [weak nsView] in onWindowChange(nsView?.window) }
        }
    }
    final class ObserverView: NSView {
        var onWindowChange: (@MainActor (NSWindow?) -> Void)?
        weak var lastReportedWindow: NSWindow?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            lastReportedWindow = window
            let cb = onWindowChange
            DispatchQueue.main.async { [weak self] in cb?(self?.window) }
        }
    }
}

struct AnnotationToolControlView: View {
    @Bindable var chromeState: ReaderChromeState
    let documentManager: PDFDocumentManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var isEnabled: Bool { documentManager.document != nil }

    var body: some View {
        let enabled = isEnabled
        let picker = Picker("Annotation Tool", selection: $chromeState.annotationTool.animation(ReaderMotion.glide(ReaderMotion.quick, reduceMotion: reduceMotion))) {
            ForEach(AnnotationTool.allCases, id: \.self) { tool in
                Label { Text(tool.label) } icon: {
                    if let icon = tool.toolbarIcon { Image(nsImage: icon) }
                    else { Image(tool.iconName, bundle: .module).resizable().scaledToFit().frame(width: tool.opticalIconSize, height: tool.opticalIconSize) }
                }
                .tag(tool).help(tool.shortcutLabel)
            }
        }
        .labelStyle(.iconOnly)
        .fixedSize()

        Group {
            if #available(macOS 27.0, *) {
                picker.pickerStyle(.tabs).padding(.horizontal, 3).glassEffect(.regular, in: Capsule())
            } else {
                picker.pickerStyle(.segmented)
            }
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
        .animation(ReaderMotion.glide(ReaderMotion.normal, reduceMotion: reduceMotion), value: enabled)
    }
}
