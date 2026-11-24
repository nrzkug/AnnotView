import SwiftUI
import PDFKit
import UniformTypeIdentifiers

@MainActor
final class ReaderChromeState: ObservableObject {
    @Published var thumbnailSidebarIsPresented: Bool {
        didSet { defaults.set(thumbnailSidebarIsPresented, forKey: Keys.sidebarVisible) }
    }
    @Published var inspectorIsPresented: Bool {
        didSet { defaults.set(inspectorIsPresented, forKey: Keys.inspectorVisible) }
    }
    @Published var searchIsPresented = false
    @Published var annotationTool: AnnotationTool = .selection
    @Published var hasMarkupSelection = false
    @Published var titleBarHeight: CGFloat = 52

    private let defaults: UserDefaults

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
    @EnvironmentObject private var documentManager: PDFDocumentManager
    @EnvironmentObject private var chromeState: ReaderChromeState
    @EnvironmentObject private var searchController: PDFSearchController
    @ObservedObject private var colorMemory = AnnotationColorMemory.shared

    var body: some View {
        ReaderContentSplitView(
            isSidebarVisible: $chromeState.thumbnailSidebarIsPresented,
            isInspectorVisible: $chromeState.inspectorIsPresented,
            chromeHeight: $chromeState.titleBarHeight,
            annotationTool: chromeState.annotationTool,
            colorRevision: colorMemory.revision
        ) {
            SidebarPaneView()
                .environmentObject(documentManager)
                .environmentObject(chromeState)
        } main: {
            MainReaderPaneView()
                .environmentObject(documentManager)
                .environmentObject(chromeState)
                .environmentObject(searchController)
        } inspector: {
            InspectorPaneView()
                .environmentObject(documentManager)
                .environmentObject(chromeState)
        } tools: {
            AnnotationToolControlView(chromeState: chromeState)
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
                chromeState.hasMarkupSelection = view.markupSelection() != nil
            }
        }
        .onChange(of: documentManager.documentURL) {
            chromeState.hasMarkupSelection = false
        }
    }
}

private struct SidebarPaneView: View {
    @EnvironmentObject private var chromeState: ReaderChromeState

    var body: some View {
        ThumbnailSidebar()
            .padding(.top, chromeState.titleBarHeight + 14)
            .scrollContentBackground(.hidden)
    }
}

private struct InspectorPaneView: View {
    @EnvironmentObject private var chromeState: ReaderChromeState
    @State private var annotationStatusFilter: Annotation.Status?

    var body: some View {
        AnnotationSidebar(statusFilter: $annotationStatusFilter)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.top, chromeState.titleBarHeight + 14)
    }
}

private struct MainReaderPaneView: View {
    @EnvironmentObject private var documentManager: PDFDocumentManager
    @EnvironmentObject private var chromeState: ReaderChromeState
    @EnvironmentObject private var searchController: PDFSearchController
    @FocusState private var searchFieldIsFocused: Bool

    var body: some View {
        reader
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .underPageBackgroundColor))
            .onChange(of: searchController.query) { _, query in
                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    searchController.reset()
                }
            }
            .onChange(of: chromeState.searchIsPresented) { _, isPresented in
                searchFieldIsFocused = isPresented
                if !isPresented {
                    searchController.query = ""
                }
            }
    }

    @ViewBuilder
    private var reader: some View {
        if let document = documentManager.document {
            PDFKitPageView(
                document: document,
                topContentInset: chromeState.titleBarHeight,
                annotationsByPage: documentManager.annotationsByPage,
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
                    Task { await documentManager.createNote(at: location) }
                },
                onCreateInsertTextRequest: { location in
                    Task { await documentManager.createCaret(at: location) }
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
                selectedPageIndex: $documentManager.selectedPageIndex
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
                VStack(spacing: 8) {
                    if documentManager.externalFileChangeDetected {
                        externalFileChangeBanner
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    if chromeState.searchIsPresented {
                        searchBar
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
                .animation(.snappy(duration: 0.2), value: chromeState.searchIsPresented)
                .animation(.snappy(duration: 0.2), value: documentManager.externalFileChangeDetected)
            }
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
        }
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)

                TextField("Search PDF", text: $searchController.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .focused($searchFieldIsFocused)
                    .onSubmit {
                        if !searchController.results.isEmpty && !searchController.isSearching {
                            documentManager.selectNextSearchResult()
                        } else {
                            documentManager.performSearchAsync()
                        }
                    }
                    .onExitCommand {
                        chromeState.searchIsPresented = false
                    }

                if searchController.isSearching {
                    ProgressView()
                        .controlSize(.mini)
                } else if !searchController.query.isEmpty {
                    Button {
                        searchController.query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                    .help("Clear search")
                }
            }
            .padding(.leading, 4)
            .frame(width: 210)

            if !searchController.resultSummary.isEmpty {
                Text(searchController.resultSummary)
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 2)
            }

            Divider()
                .frame(height: 14)

            HStack(spacing: 2) {
                Button {
                    documentManager.selectPreviousSearchResult()
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(searchController.results.isEmpty)
                .opacity(searchController.results.isEmpty ? 0.35 : 1)
                .accessibilityLabel("Previous Result")
                .help("Previous Result (⇧⌘G)")

                Button {
                    documentManager.selectNextSearchResult()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(searchController.results.isEmpty)
                .opacity(searchController.results.isEmpty ? 0.35 : 1)
                .accessibilityLabel("Next Result")
                .help("Next Result (⌘G)")
            }

            Divider()
                .frame(height: 14)

            Button {
                chromeState.searchIsPresented = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close Search")
            .help("Close Search (Esc)")
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(.regularMaterial, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
        .fixedSize()
        .task(id: searchController.query) {
            let trimmed = searchController.query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            documentManager.performSearchAsync()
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
            Button {
                documentManager.dismissExternalFileChange()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
            .help("Dismiss")
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(height: 34)
        .background(.regularMaterial, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
        .fixedSize()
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

private struct AnnotationToolControlView: View {
    @ObservedObject var chromeState: ReaderChromeState

    var body: some View {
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
    }

    private var annotationToolPicker: some View {
        Picker("Annotation Tool", selection: $chromeState.annotationTool.animation()) {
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
