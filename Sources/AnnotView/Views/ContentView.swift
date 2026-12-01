import SwiftUI
import PDFKit
import UniformTypeIdentifiers

@MainActor
@Observable
final class ReaderChromeState {
    var thumbnailSidebarIsPresented: Bool {
        didSet { defaults.set(thumbnailSidebarIsPresented, forKey: Keys.sidebarVisible) }
    }
    var inspectorIsPresented: Bool {
        didSet { defaults.set(inspectorIsPresented, forKey: Keys.inspectorVisible) }
    }
    var searchIsPresented = false
    var searchFocusRequestID = 0
    var annotationTool: AnnotationTool = .selection

    func presentSearch() {
        searchIsPresented = true
        searchFocusRequestID &+= 1
    }
    var hasMarkupSelection = false
    var titleBarHeight: CGFloat = 52

    @ObservationIgnored private let defaults: UserDefaults

    private enum Keys {
        static let sidebarVisible = "readerSidebarVisible"
        static let inspectorVisible = "readerInspectorVisible"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            Keys.sidebarVisible: true,
            Keys.inspectorVisible: true,
        ])
        thumbnailSidebarIsPresented = defaults.bool(forKey: Keys.sidebarVisible)
        inspectorIsPresented = defaults.bool(forKey: Keys.inspectorVisible)
    }
}

/// Native macOS document layout: a source sidebar, PDF workspace, and inspector.
struct ContentView: View {
    @Environment(PDFDocumentManager.self) private var documentManager
    @Environment(ReaderChromeState.self) private var chromeState
    @Environment(PDFSearchController.self) private var searchController
    private let colorMemory = AnnotationColorMemory.shared

    var body: some View {
        @Bindable var chromeState = chromeState
        ReaderContentSplitView(
            isSidebarVisible: $chromeState.thumbnailSidebarIsPresented,
            isInspectorVisible: $chromeState.inspectorIsPresented,
            chromeHeight: $chromeState.titleBarHeight,
            annotationTool: chromeState.annotationTool,
            colorRevision: colorMemory.revision
        ) {
            SidebarPaneView()
                .environment(documentManager)
                .environment(chromeState)
        } main: {
            MainReaderPaneView()
                .environment(documentManager)
                .environment(chromeState)
                .environment(searchController)
        } inspector: {
            InspectorPaneView()
                .environment(documentManager)
                .environment(chromeState)
        } tools: {
            AnnotationToolControlView(
                chromeState: chromeState,
                documentManager: documentManager
            )
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 720, minHeight: 500)
        .alert(
            "AnnotView",
            isPresented: Binding(
                get: { documentManager.errorMessage != nil },
                set: { if !$0 { documentManager.errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(documentManager.errorMessage ?? "Unknown error")
        }
        .onReceive(NotificationCenter.default.publisher(for: .annotViewToolDidChange)) { notification in
            if let view = notification.object as? AnnotationPDFView,
               view.document === documentManager.document,
               let tool = notification.userInfo?["tool"] as? AnnotationTool {
                chromeState.annotationTool = tool
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .PDFViewSelectionChanged)
                .receive(on: RunLoop.main)
        ) { notification in
            if let view = notification.object as? AnnotationPDFView,
               view.document === documentManager.document {
                let hasSelection: Bool
                if let selection = view.currentSelection,
                   let firstPage = selection.pages.first {
                    let bounds = selection.bounds(for: firstPage)
                    hasSelection = bounds.width > 0.01 && bounds.height > 0.01
                } else {
                    hasSelection = false
                }
                if chromeState.hasMarkupSelection != hasSelection {
                    chromeState.hasMarkupSelection = hasSelection
                }
            }
        }
        .onChange(of: documentManager.documentURL) {
            chromeState.hasMarkupSelection = false
        }
    }
}

private struct SidebarPaneView: View {
    @Environment(ReaderChromeState.self) private var chromeState

    var body: some View {
        ThumbnailSidebar()
            .padding(.top, chromeState.titleBarHeight + 14)
            .scrollContentBackground(.hidden)
    }
}

private struct InspectorPaneView: View {
    @Environment(ReaderChromeState.self) private var chromeState
    @State private var annotationStatusFilter: Annotation.Status?

    var body: some View {
        AnnotationSidebar(statusFilter: $annotationStatusFilter)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.top, chromeState.titleBarHeight + 14)
    }
}

private struct MainReaderPaneView: View {
    @Environment(PDFDocumentManager.self) private var documentManager
    @Environment(ReaderChromeState.self) private var chromeState
    @Environment(PDFSearchController.self) private var searchController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var searchFieldIsFocused: Bool
    @State private var escapeMonitor: Any?
    @State private var hostWindow: NSWindow?

    var body: some View {
        reader
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .underPageBackgroundColor))
            .background(PaneWindowAccessor(window: $hostWindow))
            .onAppear {
                installEscapeMonitor()
            }
            .onDisappear {
                removeEscapeMonitor()
            }
            .onChange(of: hostWindow) { _, _ in
                installEscapeMonitor()
            }
            .onChange(of: searchController.query) { _, query in
                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    searchController.reset()
                }
            }
            .onChange(of: chromeState.searchIsPresented) { _, isPresented in
                if isPresented {
                    focusSearchField(selectAll: true)
                } else {
                    searchFieldIsFocused = false
                    searchController.query = ""
                }
            }
            .onChange(of: chromeState.searchFocusRequestID) { _, _ in
                if chromeState.searchIsPresented {
                    focusSearchField(selectAll: true)
                }
            }
    }

    @ViewBuilder
    private var reader: some View {
        ZStack {
            if let document = documentManager.document {
                PDFKitPageView(
                    document: document,
                    topContentInset: chromeState.titleBarHeight,
                    annotationsByPage: documentManager.annotationsByPage,
                    annotationsRevision: documentManager.annotationsRevision,
                    focusedAnnotation: documentManager.focusedAnnotation,
                    annotationNavigationID: documentManager.annotationNavigationID,
                    annotationPresentationRequest: documentManager.annotationPresentationRequest,
                    selectedAnnotationID: documentManager.selectedAnnotationID,
                    onSelectAnnotationRequest: { id in
                        documentManager.selectAnnotation(id)
                    },
                    onDeselectAnnotationRequest: {
                        documentManager.deselectAnnotation()
                    },
                    searchResults: searchController.results,
                    searchResultsRevision: searchController.resultsRevision,
                    currentSearchResultIndex: searchController.currentResultIndex,
                    searchNavigationID: searchController.navigationID,
                    zoomAction: documentManager.zoomAction,
                    zoomRequestID: documentManager.zoomRequestID,
                    annotationTool: chromeState.annotationTool,
                    onCreateMarkupRequest: { kind, selection in
                        Task { await documentManager.createMarkup(kind: kind, selection: selection) }
                    },
                    onCreateNoteRequest: { location in
                        Task {
                            if let created = await documentManager.createNote(at: location) {
                                documentManager.edit(annotation: created)
                            }
                        }
                    },
                    onCreateInsertTextRequest: { location in
                        Task {
                            if let created = await documentManager.createCaret(at: location) {
                                documentManager.edit(annotation: created)
                            }
                        }
                    },
                    onUpdateAnnotation: { annotation, contents in
                        await documentManager.updateAnnotation(
                            annotation,
                            contents: contents
                        )
                    },
                    onUpdateStatus: { annotation, status in
                        await documentManager.updateStatus(of: annotation, to: status)
                    },
                    onMoveAnnotationRequest: { annotation, rect in
                        Task { await documentManager.move(annotation, to: rect) }
                    },
                    onDeleteAnnotation: { annotation in
                        guard await AnnotationDeleteConfirmation.confirm(
                            count: 1,
                            from: NSApp.keyWindow ?? NSApp.mainWindow
                        ) else { return false }
                        return await documentManager.deleteAnnotation(annotation)
                    },
                    selectedPageIndex: Bindable(documentManager).selectedPageIndex
                )
                .background(Color(nsColor: .underPageBackgroundColor))
                .overlay(alignment: .top) {
                    LinearGradient(
                        colors: [
                            Color(nsColor: .underPageBackgroundColor),
                            Color(nsColor: .underPageBackgroundColor).opacity(0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 18)
                    .allowsHitTesting(false)
                }
                .overlay(alignment: .bottom) {
                    // A shared container lets the stacked glass capsules sample
                    // one another and blend as they appear and disappear.
                    GlassEffectContainer(spacing: 8) {
                        VStack(spacing: 8) {
                            if documentManager.externalFileChangeDetected {
                                externalFileChangeBanner
                                    .transition(floatingCapsuleTransition)
                            }
                            if chromeState.searchIsPresented {
                                searchBar
                                    .transition(floatingCapsuleTransition)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                    .animation(
                        chromeState.searchIsPresented
                            ? ReaderMotion.settle(ReaderMotion.panel, reduceMotion: reduceMotion)
                            : ReaderMotion.glide(ReaderMotion.quick, reduceMotion: reduceMotion),
                        value: chromeState.searchIsPresented
                    )
                    .animation(
                        documentManager.externalFileChangeDetected
                            ? ReaderMotion.settle(ReaderMotion.panel, reduceMotion: reduceMotion)
                            : ReaderMotion.glide(ReaderMotion.quick, reduceMotion: reduceMotion),
                        value: documentManager.externalFileChangeDetected
                    )
                }
                .transition(.opacity)
            } else {
                ContentUnavailableView {
                    Label("No PDF Open", systemImage: "doc.richtext")
                } description: {
                    Text("Open a PDF document to read and review annotations.")
                } actions: {
                    Button("Open PDF…") {
                        documentManager.requestOpenPanel()
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .textBackgroundColor))
                .ignoresSafeArea()
                .transition(.opacity)
            }
        }
        .animation(
            ReaderMotion.glide(ReaderMotion.normal, reduceMotion: reduceMotion),
            value: documentManager.document != nil
        )
    }

    private var floatingCapsuleTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .asymmetric(
            insertion: .scale(scale: 0.94, anchor: .bottom)
                .combined(with: .offset(y: 8))
                .combined(with: .opacity),
            removal: .scale(scale: 0.96, anchor: .bottom)
                .combined(with: .offset(y: 4))
                .combined(with: .opacity)
        )
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)

                TextField("Search PDF", text: Bindable(searchController).query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .focused($searchFieldIsFocused)
                    .onSubmit {
                        let shiftHeld = NSEvent.modifierFlags.contains(.shift)
                        if searchController.hasCompletedSearch,
                           !searchController.results.isEmpty,
                           !searchController.isSearching {
                            if shiftHeld {
                                documentManager.selectPreviousSearchResult()
                            } else {
                                documentManager.selectNextSearchResult()
                            }
                        } else {
                            documentManager.performSearchAsync()
                        }
                    }
                    .onKeyPress(keys: [.return]) { press in
                        guard press.modifiers.contains(.shift),
                              searchController.hasCompletedSearch,
                              !searchController.results.isEmpty,
                              !searchController.isSearching else {
                            return .ignored
                        }
                        documentManager.selectPreviousSearchResult()
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        chromeState.searchIsPresented = false
                        return .handled
                    }
                    .onExitCommand {
                        chromeState.searchIsPresented = false
                    }

                ZStack {
                    if searchController.isSearching {
                        ProgressView()
                            .controlSize(.mini)
                            .transition(
                                reduceMotion
                                    ? .opacity
                                    : .opacity.combined(with: .scale(scale: 0.85))
                            )
                    } else if !searchController.query.isEmpty {
                        FloatingBarIconButton(
                            systemImage: "xmark.circle.fill",
                            iconSize: 12,
                            iconWeight: .regular,
                            buttonSize: 20,
                            foreground: .secondary,
                            accessibilityLabel: "Clear search",
                            help: "Clear search"
                        ) {
                            searchController.query = ""
                            focusSearchField(selectAll: false)
                        }
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .opacity.combined(with: .scale(scale: 0.85))
                        )
                    }
                }
                .frame(width: 20, height: 20)
                .animation(
                    ReaderMotion.glide(ReaderMotion.fadeOut, reduceMotion: reduceMotion),
                    value: searchController.isSearching
                )
                .animation(
                    ReaderMotion.glide(ReaderMotion.fadeOut, reduceMotion: reduceMotion),
                    value: searchController.query.isEmpty
                )
            }
            .padding(.leading, 4)
            .frame(width: 210)

            if !searchController.resultSummary.isEmpty {
                Text(searchController.resultSummary)
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 2)
                    .transition(.opacity)
            }

            Divider()
                .frame(height: 14)

            HStack(spacing: 2) {
                FloatingBarIconButton(
                    systemImage: "chevron.up",
                    iconSize: 11,
                    iconWeight: .medium,
                    buttonSize: 24,
                    foreground: .primary,
                    isDisabled: searchController.results.isEmpty,
                    accessibilityLabel: "Previous Result",
                    help: "Previous Result (⇧⌘G)"
                ) {
                    documentManager.selectPreviousSearchResult()
                }

                FloatingBarIconButton(
                    systemImage: "chevron.down",
                    iconSize: 11,
                    iconWeight: .medium,
                    buttonSize: 24,
                    foreground: .primary,
                    isDisabled: searchController.results.isEmpty,
                    accessibilityLabel: "Next Result",
                    help: "Next Result (⌘G)"
                ) {
                    documentManager.selectNextSearchResult()
                }
            }

            Divider()
                .frame(height: 14)

            FloatingBarIconButton(
                systemImage: "xmark",
                iconSize: 10.5,
                iconWeight: .semibold,
                buttonSize: 24,
                foreground: .secondary,
                accessibilityLabel: "Close Search",
                help: "Close Search (Esc)"
            ) {
                chromeState.searchIsPresented = false
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .glassEffect(.regular, in: Capsule())
        .fixedSize()
        .animation(
            ReaderMotion.glide(ReaderMotion.normal, reduceMotion: reduceMotion),
            value: searchController.resultSummary
        )
        .onAppear {
            focusSearchField(selectAll: true)
        }
        .task(id: searchController.query) {
            let trimmed = searchController.query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            documentManager.performSearchAsync()
        }
    }

    private func focusSearchField(selectAll: Bool) {
        searchFieldIsFocused = false
        DispatchQueue.main.async {
            guard chromeState.searchIsPresented else { return }
            searchFieldIsFocused = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                guard chromeState.searchIsPresented else { return }
                if !searchFieldIsFocused {
                    searchFieldIsFocused = true
                }
                if selectAll,
                   let window = hostWindow ?? NSApp.keyWindow,
                   let editor = window.firstResponder as? NSTextView,
                   !editor.string.isEmpty {
                    editor.selectAll(nil)
                }
            }
        }
    }

    private func installEscapeMonitor() {
        removeEscapeMonitor()
        let targetWindow = hostWindow
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [chromeState, weak targetWindow] event in
            guard event.keyCode == 53,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty,
                  let targetWindow,
                  event.window === targetWindow,
                  targetWindow.attachedSheet == nil else {
                return event
            }
            if chromeState.searchIsPresented {
                Task { @MainActor in
                    chromeState.searchIsPresented = false
                }
                return nil
            }
            if chromeState.annotationTool != .selection,
               !(targetWindow.firstResponder is NSTextView) {
                Task { @MainActor in
                    chromeState.annotationTool = .selection
                }
                return nil
            }
            return event
        }
    }

    private func removeEscapeMonitor() {
        if let monitor = escapeMonitor {
            NSEvent.removeMonitor(monitor)
            escapeMonitor = nil
        }
    }

    private var externalFileChangeBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.trianglehead.2.clockwise")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Text("This PDF was modified externally.")
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Button("Reload") {
                Task { await documentManager.reloadFromDisk() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            FloatingBarIconButton(
                systemImage: "xmark",
                iconSize: 10,
                iconWeight: .semibold,
                buttonSize: 22,
                foreground: .secondary,
                accessibilityLabel: "Dismiss",
                help: "Dismiss"
            ) {
                documentManager.dismissExternalFileChange()
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(height: 34)
        .glassEffect(.regular, in: Capsule())
        .fixedSize()
    }
}

private struct FloatingBarIconButton: View {
    let systemImage: String
    let iconSize: CGFloat
    let iconWeight: Font.Weight
    let buttonSize: CGFloat
    let foreground: Color
    var isDisabled = false
    let accessibilityLabel: String
    let help: String
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: iconWeight))
                .foregroundStyle(isHovering && !isDisabled ? Color.primary : foreground)
                .frame(width: buttonSize, height: buttonSize)
                .background(
                    Circle()
                        .fill(Color.primary.opacity(isHovering && !isDisabled ? 0.1 : 0))
                )
                .contentShape(Circle())
        }
        .buttonStyle(PressSinkButtonStyle(fixedWidth: buttonSize))
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.35 : 1)
        .animation(
            ReaderMotion.glide(ReaderMotion.normal, reduceMotion: reduceMotion),
            value: isDisabled
        )
        .onHover { hovering in
            ReaderMotion.perform(ReaderMotion.hover(hovering, reduceMotion: reduceMotion)) {
                isHovering = hovering
            }
        }
        .accessibilityLabel(accessibilityLabel)
        .help(help)
    }
}

extension AnnotationTool {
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

    var opticalIconSize: CGFloat {
        switch self {
        case .note: 17.5
        case .selection, .highlight, .underline, .strikeout, .insertText: 20
        }
    }

    private static let cachedToolbarIcons: [AnnotationTool: NSImage] = {
        var cache: [AnnotationTool: NSImage] = [:]
        for tool in AnnotationTool.allCases {
            guard let image = Bundle.module.image(forResource: tool.iconName)?.copy() as? NSImage else {
                continue
            }
            let size = tool.opticalIconSize
            image.size = NSSize(width: size, height: size)
            image.isTemplate = true
            cache[tool] = image
        }
        return cache
    }()

    /// Pre-sized template image so AppKit-backed pickers (`.tabs`, `.segmented`)
    /// respect the target point size instead of using the SVG's 24pt intrinsic size.
    var toolbarIcon: NSImage? {
        Self.cachedToolbarIcons[self]
    }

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

private struct PaneWindowAccessor: NSViewRepresentable {
    @Binding var window: NSWindow?

    func makeNSView(context: Context) -> WindowObserverView {
        let view = WindowObserverView()
        view.onWindowChange = { newWindow in
            DispatchQueue.main.async {
                if self.window !== newWindow {
                    self.window = newWindow
                }
            }
        }
        return view
    }

    func updateNSView(_ nsView: WindowObserverView, context: Context) {
        if let currentWindow = nsView.window, window !== currentWindow {
            DispatchQueue.main.async {
                self.window = currentWindow
            }
        }
    }

    final class WindowObserverView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window)
        }
    }
}

struct AnnotationToolControlView: View {
    @Bindable var chromeState: ReaderChromeState
    let documentManager: PDFDocumentManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var isEnabled: Bool {
        documentManager.document != nil
    }

    var body: some View {
        let enabled = isEnabled
        Group {
            if #available(macOS 27.0, *) {
                annotationToolPicker
                    .pickerStyle(.tabs)
                    .labelStyle(.iconOnly)
                    .fixedSize()
                    .padding(.horizontal, 3)
                    .glassEffect(.regular, in: Capsule())
            } else {
                annotationToolPicker
                    .pickerStyle(.segmented)
                    .labelStyle(.iconOnly)
                    .fixedSize()
            }
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
        .animation(
            ReaderMotion.glide(ReaderMotion.normal, reduceMotion: reduceMotion),
            value: enabled
        )
    }

    private var annotationToolPicker: some View {
        Picker(
            "Annotation Tool",
            selection: $chromeState.annotationTool.animation(
                ReaderMotion.glide(ReaderMotion.quick, reduceMotion: reduceMotion)
            )
        ) {
            ForEach(AnnotationTool.allCases, id: \.self) { tool in
                Label {
                    Text(tool.label)
                } icon: {
                    if let icon = tool.toolbarIcon {
                        Image(nsImage: icon)
                    } else {
                        let size = tool.opticalIconSize
                        Image(tool.iconName, bundle: .module)
                            .resizable()
                            .scaledToFit()
                            .frame(width: size, height: size)
                    }
                }
                .tag(tool)
                .help(tool.label)
            }
        }
    }
}
