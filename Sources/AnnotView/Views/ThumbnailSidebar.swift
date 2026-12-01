import PDFKit
import SwiftUI

struct ThumbnailSidebar: View {
    private enum Mode: String, CaseIterable {
        case thumbnails = "Pages"
        case outline = "Outline"
    }

    @Environment(PDFDocumentManager.self) private var documentManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var mode: Mode = .thumbnails
    @State private var sidebarWidth: CGFloat = 220
    @State private var pageSelectionTapTracker = ThumbnailSelectionTapTracker()

    private var hasOutline: Bool {
        !documentManager.outlineItems.isEmpty
    }

    private func thumbnailMediaHeight(for document: PDFDocument, pageIndex: Int) -> CGFloat {
        // Reserve sidebar list insets + row padding so thumbnails scale smoothly
        // with the left sidebar width (180–360pt) while keeping placeholder and
        // loaded image at the exact same height.
        let availableWidth = max(112, sidebarWidth - 48)
        let aspectRatio: CGFloat
        if let page = document.page(at: pageIndex) {
            let bounds = page.bounds(for: .cropBox)
            let isQuarterTurn = page.rotation % 180 != 0
            let w = isQuarterTurn ? bounds.height : bounds.width
            let h = isQuarterTurn ? bounds.width : bounds.height
            aspectRatio = (w > 0 && h > 0) ? min(max(w / h, 0.55), 1.6) : 0.77
        } else {
            aspectRatio = 0.77
        }
        return min(340, max(108, (availableWidth / aspectRatio).rounded()))
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker(
                "Sidebar",
                selection: $mode.animation(ReaderMotion.glide(ReaderMotion.normal, reduceMotion: reduceMotion))
            ) {
                ForEach(Mode.allCases, id: \.self) { option in
                    Text(option.rawValue)
                        .tag(option)
                        .disabled(option == .outline && !hasOutline)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            // Keep the intrinsic-width control centered as the sidebar resizes.
            .fixedSize(horizontal: true, vertical: false)
            .frame(maxWidth: .infinity)
            .frame(height: 40)
            // Keep both segments in place when the document has no outline.
            .padding(.horizontal, 10)
            .onChange(of: hasOutline) { _, hasOutline in
                if !hasOutline {
                    ReaderMotion.perform(ReaderMotion.glide(ReaderMotion.normal, reduceMotion: reduceMotion)) {
                        mode = .thumbnails
                    }
                }
            }

            Divider()

            ZStack {
                if let document = documentManager.document, mode == .thumbnails {
                    let pendingByPage = documentManager.pendingCountByPage
                    ScrollViewReader { proxy in
                        List(
                            selection: Binding(
                                get: { documentManager.selectedPageIndex },
                                set: { pageIndex in
                                    if pageIndex != documentManager.selectedPageIndex {
                                        pageSelectionTapTracker.recordSelectionChange(pageIndex: pageIndex)
                                    }
                                    documentManager.navigateToPage(pageIndex)
                                }
                            )
                        ) {
                            ForEach(0..<document.pageCount, id: \.self) { pageIndex in
                                PageThumbnailItem(
                                    pageIndex: pageIndex,
                                    pendingCount: pendingByPage[pageIndex] ?? 0,
                                    mediaHeight: thumbnailMediaHeight(for: document, pageIndex: pageIndex)
                                )
                                .id(pageIndex)
                                .onTapGesture {
                                    if documentManager.selectedPageIndex == pageIndex,
                                       !pageSelectionTapTracker.consumeSuppressedTap(for: pageIndex) {
                                        documentManager.navigateToPage(pageIndex)
                                    }
                                }
                            }
                        }
                        .onAppear {
                            proxy.scrollTo(documentManager.selectedPageIndex, anchor: .center)
                        }
                        .onChange(of: documentManager.selectedPageIndex) { _, pageIndex in
                            ReaderMotion.perform(ReaderMotion.glide(ReaderMotion.panel, reduceMotion: reduceMotion)) {
                                proxy.scrollTo(pageIndex, anchor: .center)
                            }
                        }
                    }
                    .transition(.opacity)
                } else if documentManager.document != nil, hasOutline {
                    List(documentManager.outlineItems, children: \.childItems) { item in
                        Button {
                            if let pageIndex = item.pageIndex {
                                documentManager.navigateToPage(pageIndex)
                            }
                        } label: {
                            Text(item.title)
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .disabled(item.pageIndex == nil)
                    }
                    .transition(.opacity)
                } else if documentManager.document != nil {
                    ContentUnavailableView("No Outline", systemImage: "list.bullet.indent")
                        .transition(.opacity)
                } else {
                    ContentUnavailableView("No Document", systemImage: "doc", description: Text("Open a PDF to view pages or outline"))
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(
                ReaderMotion.glide(ReaderMotion.normal, reduceMotion: reduceMotion),
                value: mode
            )
            .animation(
                ReaderMotion.glide(ReaderMotion.normal, reduceMotion: reduceMotion),
                value: documentManager.document != nil
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .listStyle(.sidebar)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width.rounded()
        } action: { newWidth in
            guard newWidth > 0, abs(sidebarWidth - newWidth) >= 2 else { return }
            sidebarWidth = newWidth
        }
    }
}

private struct PageThumbnailItem: View {
    let pageIndex: Int
    let pendingCount: Int
    let mediaHeight: CGFloat
    @Environment(PDFDocumentManager.self) private var documentManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var thumbnail: NSImage?

    private static let renderScale: CGFloat = 0.75

    var body: some View {
        let resolvedImage = thumbnail ?? documentManager.cachedThumbnail(for: pageIndex, scale: Self.renderScale)
        VStack(spacing: 6) {
            ZStack {
                if let image = resolvedImage {
                    Image(nsImage: image)
                        .interpolation(.high)
                        .resizable()
                        .scaledToFit()
                        .shadow(radius: 1, y: 1)
                        .transition(.opacity)
                } else {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color(nsColor: .separatorColor).opacity(0.15))
                        .aspectRatio(0.77, contentMode: .fit)
                        .overlay {
                            ProgressView()
                                .controlSize(.mini)
                        }
                        .transition(.opacity)
                }
            }
            .frame(height: mediaHeight)
            .frame(maxWidth: .infinity)
            .animation(
                ReaderMotion.glide(ReaderMotion.fadeOut, reduceMotion: reduceMotion),
                value: resolvedImage != nil
            )
            HStack(spacing: 5) {
                Text("Page \(pageIndex + 1)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if pendingCount > 0 {
                    Text("\(pendingCount)")
                        .font(.system(size: 10, weight: .semibold))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .frame(minWidth: 16)
                        .frame(height: 15)
                        .background(Color.orange, in: Capsule())
                        .accessibilityLabel("\(pendingCount) pending annotations")
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .scale(scale: 0.85).combined(with: .opacity)
                        )
                }
            }
            .animation(
                ReaderMotion.glide(ReaderMotion.normal, reduceMotion: reduceMotion),
                value: pendingCount
            )
        }
        .padding(.vertical, 6)
        .tag(pageIndex)
        .task(id: "\(pageIndex)-\(documentManager.thumbnailRevision(for: pageIndex))") {
            thumbnail = await documentManager.renderPageAsync(pageIndex: pageIndex, scale: Self.renderScale)
        }
    }
}

/// Prevents the `mouseUp` tap gesture from re-navigating when `List(selection:)`
/// already handled the click on `mouseDown` and triggered navigation.
@MainActor
final class ThumbnailSelectionTapTracker {
    private var suppressedPageIndex: Int?
    private var recordedAt: ContinuousClock.Instant?

    func recordSelectionChange(pageIndex: Int) {
        suppressedPageIndex = pageIndex
        recordedAt = ContinuousClock.now
    }

    func consumeSuppressedTap(for pageIndex: Int) -> Bool {
        guard suppressedPageIndex == pageIndex else { return false }
        suppressedPageIndex = nil
        let elapsed = recordedAt.map { ContinuousClock.now - $0 }
        recordedAt = nil
        return elapsed.map { $0 < .seconds(1) } ?? false
    }
}
