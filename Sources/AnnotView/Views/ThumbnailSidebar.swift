import PDFKit
import SwiftUI

struct ThumbnailSidebar: View {
    private enum Mode: String, CaseIterable { case thumbnails = "Pages", outline = "Outline" }

    @Environment(PDFDocumentManager.self) private var documentManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var mode: Mode = .thumbnails
    @State private var sidebarWidth: CGFloat = 220
    @State private var cachedAspectRatio: CGFloat = 0.77
    @State private var pageSelectionTapTracker = ThumbnailSelectionTapTracker()
    @State private var deferredScrollTask: Task<Void, Never>?

    private var hasOutline: Bool { !documentManager.outlineItems.isEmpty }

    private func computeAspectRatio(for document: PDFDocument) -> CGFloat {
        guard let page = document.page(at: 0) else { return 0.77 }
        let b = page.bounds(for: .cropBox)
        let (w, h) = page.rotation % 180 != 0 ? (b.height, b.width) : (b.width, b.height)
        return (w > 0 && h > 0) ? min(max(w / h, 0.55), 1.6) : 0.77
    }

    private var thumbnailMediaHeight: CGFloat {
        min(340, max(108, (max(112, sidebarWidth - 48) / cachedAspectRatio).rounded()))
    }

    private func cancelDeferredScroll() { deferredScrollTask?.cancel(); deferredScrollTask = nil }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Sidebar", selection: $mode.animation(ReaderMotion.glide(ReaderMotion.normal, reduceMotion: reduceMotion))) {
                ForEach(Mode.allCases, id: \.self) { opt in
                    Text(opt.rawValue).tag(opt).disabled(opt == .outline && !hasOutline)
                }
            }
            .pickerStyle(.segmented).labelsHidden().controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
            .frame(maxWidth: .infinity).frame(height: 40).padding(.horizontal, 10)
            .onChange(of: hasOutline) { _, has in
                if !has { ReaderMotion.perform(ReaderMotion.glide(ReaderMotion.normal, reduceMotion: reduceMotion)) { mode = .thumbnails } }
            }

            Divider()

            ZStack {
                if let document = documentManager.document, mode == .thumbnails {
                    let pending = documentManager.pendingCountByPage, mediaH = thumbnailMediaHeight
                    ScrollViewReader { proxy in
                        List(selection: Binding(
                            get: { documentManager.selectedPageIndex },
                            set: { idx in
                                if idx != documentManager.selectedPageIndex { pageSelectionTapTracker.recordSelectionChange(pageIndex: idx) }
                                documentManager.navigateToPage(idx)
                            }
                        )) {
                            ForEach(0..<document.pageCount, id: \.self) { idx in
                                PageThumbnailItem(
                                    pageIndex: idx,
                                    pendingCount: pending[idx] ?? 0,
                                    mediaHeight: mediaH,
                                    thumbnailRevision: documentManager.thumbnailRevision(for: idx)
                                )
                                .equatable()
                                .id(idx)
                                .onTapGesture {
                                    if documentManager.selectedPageIndex == idx, !pageSelectionTapTracker.consumeSuppressedTap(for: idx) {
                                        documentManager.navigateToPage(idx)
                                    }
                                }
                            }
                        }
                        .onAppear {
                            cachedAspectRatio = computeAspectRatio(for: document)
                            proxy.scrollTo(documentManager.selectedPageIndex, anchor: .center)
                        }
                        .onChange(of: documentManager.documentURL) { _, _ in
                            cancelDeferredScroll(); cachedAspectRatio = computeAspectRatio(for: document)
                        }
                        .onChange(of: documentManager.selectedPageIndex) { oldIdx, idx in
                            cancelDeferredScroll()
                            if abs(idx - oldIdx) > 3 {
                                if reduceMotion { proxy.scrollTo(idx, anchor: .center) }
                                else {
                                    deferredScrollTask = Task { @MainActor in
                                        try? await Task.sleep(for: .milliseconds(260))
                                        if !Task.isCancelled { proxy.scrollTo(idx, anchor: .center) }
                                    }
                                }
                            } else {
                                ReaderMotion.perform(ReaderMotion.glide(ReaderMotion.panel, reduceMotion: reduceMotion)) {
                                    proxy.scrollTo(idx, anchor: .center)
                                }
                            }
                        }
                        .onDisappear { cancelDeferredScroll() }
                    }
                    .transition(.opacity)
                } else if documentManager.document != nil, hasOutline {
                    List(documentManager.outlineItems, children: \.childItems) { item in
                        OutlineRowItem(item: item) { if let idx = item.pageIndex { documentManager.navigateToPage(idx) } }
                    }
                    .transition(.opacity)
                } else if documentManager.document != nil {
                    ContentUnavailableView("No Outline", systemImage: "list.bullet.indent").transition(.opacity)
                } else {
                    ContentUnavailableView("No Document", systemImage: "doc", description: Text("Open a PDF to view pages or outline")).transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(ReaderMotion.glide(ReaderMotion.normal, reduceMotion: reduceMotion), value: mode)
            .animation(ReaderMotion.glide(ReaderMotion.normal, reduceMotion: reduceMotion), value: documentManager.document != nil)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .listStyle(.sidebar)
        .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { w in
            if w >= 180, abs(sidebarWidth - w) >= 6 { sidebarWidth = w }
        }
    }
}

private struct OutlineRowItem: View {
    let item: DocumentOutlineItem
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(item.title)
                .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(isHovering && item.pageIndex != nil ? Color.primary.opacity(colorScheme == .dark ? 0.075 : 0.055) : .clear))
                .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(PressSinkButtonStyle(fixedWidth: 200))
        .disabled(item.pageIndex == nil)
        .onAnimatedHover($isHovering, reduceMotion: reduceMotion)
    }
}

private struct PageThumbnailTaskID: Hashable {
    let pageIndex: Int
    let revision: Int
    let scaleBucket: Int
}

private struct PageThumbnailItem: View, Equatable {
    let pageIndex, pendingCount: Int
    let mediaHeight: CGFloat
    let thumbnailRevision: Int
    @Environment(PDFDocumentManager.self) private var documentManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var thumbnail: NSImage?
    @State private var isHovering = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pageIndex == rhs.pageIndex
            && lhs.pendingCount == rhs.pendingCount
            && lhs.mediaHeight == rhs.mediaHeight
            && lhs.thumbnailRevision == rhs.thumbnailRevision
    }

    private var renderScale: CGFloat { mediaHeight > 285 ? 0.44 : (mediaHeight > 210 ? 0.36 : 0.28) }

    var body: some View {
        let scale = renderScale
        let image = thumbnail ?? documentManager.cachedThumbnail(for: pageIndex, scale: scale)
        VStack(spacing: 6) {
            ZStack {
                if let image {
                    Image(nsImage: image)
                        .resizable().scaledToFit()
                        .background(Color.white.shadow(color: .black.opacity(isHovering ? 0.22 : 0.14), radius: isHovering ? 3 : 1, y: isHovering ? 1.5 : 1))
                        .scaleEffect(isHovering && !reduceMotion ? 1.015 : 1)
                        .transition(.opacity)
                } else {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color(nsColor: .separatorColor).opacity(0.15))
                        .aspectRatio(0.77, contentMode: .fit)
                        .overlay { ProgressView().controlSize(.mini) }
                        .transition(.opacity)
                }
            }
            .frame(height: mediaHeight).frame(maxWidth: .infinity)
            .animation(ReaderMotion.glide(ReaderMotion.fadeOut, reduceMotion: reduceMotion), value: image != nil)

            HStack(spacing: 5) {
                Text("Page \(pageIndex + 1)").font(.caption).foregroundStyle(.secondary)
                if pendingCount > 0 {
                    Text("\(pendingCount)")
                        .font(.system(size: 10, weight: .semibold)).monospacedDigit().contentTransition(.numericText())
                        .foregroundStyle(.white).padding(.horizontal, 5).frame(minWidth: 16).frame(height: 15)
                        .background(Color.orange, in: Capsule())
                        .accessibilityLabel("\(pendingCount) pending annotations")
                        .transition(ReaderMotion.transition(reduceMotion: reduceMotion, scale: 0.85))
                }
            }
            .animation(ReaderMotion.glide(ReaderMotion.normal, reduceMotion: reduceMotion), value: pendingCount)
        }
        .padding(.vertical, 6).tag(pageIndex)
        .onAnimatedHover($isHovering, reduceMotion: reduceMotion)
        .task(id: PageThumbnailTaskID(pageIndex: pageIndex, revision: thumbnailRevision, scaleBucket: Int((scale * 100).rounded()))) {
            thumbnail = await documentManager.renderPageAsync(pageIndex: pageIndex, scale: scale)
        }
        .onDisappear { thumbnail = nil }
    }
}

@MainActor
final class ThumbnailSelectionTapTracker {
    private var suppressedPageIndex: Int?
    private var recordedAt: ContinuousClock.Instant?

    func recordSelectionChange(pageIndex: Int) { suppressedPageIndex = pageIndex; recordedAt = .now }
    func consumeSuppressedTap(for pageIndex: Int) -> Bool {
        guard suppressedPageIndex == pageIndex else { return false }
        suppressedPageIndex = nil
        let elapsed = recordedAt.map { ContinuousClock.now - $0 }
        recordedAt = nil
        return elapsed.map { $0 < .seconds(1) } ?? false
    }
}
