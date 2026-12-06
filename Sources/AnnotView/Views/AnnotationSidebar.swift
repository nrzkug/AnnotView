import AppKit
import SwiftUI

struct AnnotationSidebar: View {
    @Environment(PDFDocumentManager.self) private var documentManager
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var statusFilter: Annotation.Status?
    var topChromeHeight: CGFloat = 52
    @FocusState private var annotationListIsFocused: Bool
    @Namespace private var selectionNamespace
    @State private var hoveringClearChip = false
    @State private var hoveringNextPending = false
    @State private var filterMenuTarget = AnnotationStatusMenuTarget()
    @State private var filterAnchorView: NSView?
    @State private var snapshotCache = SidebarSnapshotCache()
    @State private var selectionAnchorID: UUID?
    @State private var lastSidebarClickedID: UUID?
    @State private var selectionGlideEpoch = 0
    @State private var collapsedPages: Set<Int> = []

    private var snapshot: SidebarSnapshot {
        snapshotCache.snapshot(annotations: documentManager.annotations, annotationsRevision: documentManager.annotationsRevision, statusFilter: statusFilter)
    }

    var body: some View {
        let current = snapshot
        let singleSelectedID: UUID? = (documentManager.selectedAnnotationIDs.count == 1)
            ? documentManager.selectedAnnotationIDs.first.flatMap { current.visibleAnnotationIDs.contains($0) ? $0 : nil }
            : nil
        Group {
            if documentManager.document == nil {
                ContentUnavailableView("Annotations", systemImage: "text.bubble").padding(.top, topChromeHeight)
            } else if documentManager.isLoadingAnnotations {
                VStack(spacing: 12) { ProgressView(); Text("Reading Acrobat annotations…").foregroundStyle(.secondary) }.padding(.top, topChromeHeight)
            } else if documentManager.annotations.isEmpty {
                ContentUnavailableView { Label("No Annotations Loaded", systemImage: "text.bubble") } description: {
                    Text("This document has no supported annotations.")
                }
                .padding(.top, topChromeHeight)
            } else {
                VStack(spacing: 0) {
                    statusFilterHeader(snapshot: current)
                    Divider()
                    ZStack {
                        if current.threads.isEmpty {
                            emptyFilterState
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .transition(ReaderMotion.transition(reduceMotion: reduceMotion, scale: 0.96))
                        } else {
                            ScrollViewReader { proxy in
                                ScrollView(.vertical) {
                                    LazyVStack(alignment: .leading, spacing: 0) {
                                        ForEach(Array(current.pageGroups.enumerated()), id: \.element.id) { idx, group in
                                            pageSection(for: group, isFirst: idx == 0, activeSingleSelectedID: singleSelectedID, snapshot: current)
                                        }
                                    }
                                    .padding(.bottom, 14)
                                    .animation(ReaderMotion.glide(0.16, reduceMotion: reduceMotion), value: documentManager.selectedAnnotationIDs)
                                    .animation(ReaderMotion.glide(ReaderMotion.normal, reduceMotion: reduceMotion), value: documentManager.annotationsRevision)
                                    .animation(ReaderMotion.glide(ReaderMotion.normal, reduceMotion: reduceMotion), value: statusFilter)
                                }
                                .scrollIndicators(.automatic)
                                .readerEdgeFade(top: 8, bottom: 8)
                                .focusable().focusEffectDisabled().focused($annotationListIsFocused)
                                .onKeyPress(.upArrow) { stepSelection(delta: -1, in: current) }
                                .onKeyPress(.downArrow) { stepSelection(delta: 1, in: current) }
                                .onDeleteCommand {
                                    guard !documentManager.isSavingAnnotation else { return }
                                    let targets = documentManager.annotations.filter { documentManager.selectedAnnotationIDs.contains($0.id) && $0.sourceID != nil }
                                    AnnotationDeleteConfirmation.confirmAndDelete(targets, in: documentManager, from: NSApp.keyWindow ?? NSApp.mainWindow)
                                }
                                .onChange(of: documentManager.selectedAnnotationID) { oldID, selectedID in
                                    scrollSelectedIntoView(oldID: oldID, selectedID: selectedID, snapshot: current, proxy: proxy)
                                }
                            }
                            .transition(.opacity)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .animation(ReaderMotion.glide(ReaderMotion.normal, reduceMotion: reduceMotion), value: current.threads.isEmpty)
                    Divider()
                    reviewStatusFooter(snapshot: current)
                }
            }
        }
        .onChange(of: documentManager.documentURL) {
            collapsedPages.removeAll(); selectionAnchorID = nil; lastSidebarClickedID = nil
            selectionGlideEpoch = 0; filterAnchorView = nil; statusFilter = nil
        }
        .onChange(of: statusFilter) { _, next in if next == nil { filterAnchorView = nil } }
        .onChange(of: current.visibleAnnotationIDs) { _, ids in documentManager.retainSelectedAnnotations(ids) }
    }

    private func scrollSelectedIntoView(oldID: UUID?, selectedID: UUID?, snapshot current: SidebarSnapshot, proxy: ScrollViewProxy) {
        guard let selectedID, current.visibleAnnotationIDs.contains(selectedID) else { return }
        let span = current.rowDistance(from: oldID, to: selectedID)
        if let span, span > 6 { selectionGlideEpoch &+= 1 }
        if lastSidebarClickedID == selectedID { lastSidebarClickedID = nil; return }
        lastSidebarClickedID = nil
        let anim = (!reduceMotion && (span ?? 0) <= 10) ? ReaderMotion.glide(ReaderMotion.panel, reduceMotion: false) : nil
        let scroll = { ReaderMotion.perform(anim) { proxy.scrollTo(selectedID, anchor: .center) } }
        if let pageIdx = current.pageIndex(of: selectedID), collapsedPages.contains(pageIdx) {
            ReaderMotion.perform(ReaderMotion.glide(ReaderMotion.panel, reduceMotion: reduceMotion)) { _ = collapsedPages.remove(pageIdx) }
            DispatchQueue.main.async {
                if documentManager.selectedAnnotationID == selectedID, snapshot.visibleAnnotationIDs.contains(selectedID) { scroll() }
            }
        } else {
            scroll()
        }
    }

    @ViewBuilder
    private func pageSection(for group: AnnotationPageGroup, isFirst: Bool, activeSingleSelectedID: UUID?, snapshot: SidebarSnapshot) -> some View {
        let isExpanded = !collapsedPages.contains(group.pageIndex)
        let rowsTransition: AnyTransition = reduceMotion ? .opacity : .asymmetric(
            insertion: .opacity.combined(with: .offset(y: -6)), removal: .opacity.combined(with: .offset(y: -4))
        )
        PageSectionHeader(pageIndex: group.pageIndex, count: group.totalRowCount, pendingCount: group.pendingCount, isFirst: isFirst, isExpanded: isExpanded) {
            ReaderMotion.perform(ReaderMotion.glide(ReaderMotion.panel, reduceMotion: reduceMotion)) {
                if collapsedPages.contains(group.pageIndex) { collapsedPages.remove(group.pageIndex) } else { collapsedPages.insert(group.pageIndex) }
            }
        }
        if isExpanded {
            VStack(spacing: 3) {
                ForEach(group.rows) { row in
                    AnnotationListItem(
                        annotation: row.annotation, isReply: row.isReply, isListFocused: annotationListIsFocused,
                        activeSingleSelectedID: activeSingleSelectedID, selectionNamespace: selectionNamespace, selectionGlideEpoch: selectionGlideEpoch,
                        onSelect: { handleRowClick(row.annotation, in: snapshot) },
                        onDoubleClick: { annotationListIsFocused = true; documentManager.edit(annotation: row.annotation) }
                    )
                    .id(row.annotation.id)
                    .transition(ReaderMotion.transition(reduceMotion: reduceMotion, scale: 0.985, anchor: .top))
                }
            }
            .padding(.horizontal, 6).clipped().transition(rowsTransition)
        }
    }

    private func orderedExpandedRowIDs(in snapshot: SidebarSnapshot) -> [UUID] {
        snapshot.pageGroups.filter { !collapsedPages.contains($0.pageIndex) }.flatMap { $0.rows.map(\.id) }
    }

    private func handleRowClick(_ annotation: Annotation, in snapshot: SidebarSnapshot) {
        annotationListIsFocused = true
        let mods = NSEvent.modifierFlags.intersection([.command, .shift])
        lastSidebarClickedID = annotation.id

        if mods.contains(.shift), let anchor = selectionAnchorID ?? documentManager.selectedAnnotationID {
            let ordered = orderedExpandedRowIDs(in: snapshot)
            if let aIdx = ordered.firstIndex(of: anchor), let tIdx = ordered.firstIndex(of: annotation.id) {
                documentManager.selectAnnotations(Set(ordered[min(aIdx, tIdx)...max(aIdx, tIdx)]))
                return
            }
        }
        if mods.contains(.command) {
            var next = documentManager.selectedAnnotationIDs
            if next.remove(annotation.id) == nil { next.insert(annotation.id); selectionAnchorID = annotation.id }
            documentManager.selectAnnotations(next)
            return
        }
        if let span = snapshot.rowDistance(from: documentManager.selectedAnnotationID, to: annotation.id), span > 6 { selectionGlideEpoch &+= 1 }
        selectionAnchorID = annotation.id
        if documentManager.selectedAnnotationIDs == [annotation.id] { documentManager.goTo(annotation: annotation) }
        else { documentManager.selectAnnotations([annotation.id]) }
    }

    private func stepSelection(delta: Int, in snapshot: SidebarSnapshot) -> KeyPress.Result {
        let ordered = orderedExpandedRowIDs(in: snapshot)
        guard !ordered.isEmpty else { return .ignored }
        let idx = documentManager.selectedAnnotationID.flatMap(ordered.firstIndex(of:))
            .map { min(max(0, $0 + delta), ordered.count - 1) } ?? (delta > 0 ? 0 : ordered.count - 1)
        selectionAnchorID = ordered[idx]
        documentManager.selectAnnotations([ordered[idx]])
        return .handled
    }

    private var emptyFilterState: some View {
        VStack(spacing: 10) {
            if let statusFilter {
                Image(statusFilter.iconName, bundle: .module).resizable().scaledToFit().frame(width: 20, height: 20).foregroundStyle(.tertiary)
                Text("No \(statusFilter.displayName.lowercased()) annotations").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
            }
            Button("Show All Annotations") { setFilter(nil) }.buttonStyle(.link).font(.system(size: 12))
        }
        .padding(.horizontal, 20)
    }

    private func setFilter(_ next: Annotation.Status?) {
        ReaderMotion.perform(ReaderMotion.glide(ReaderMotion.normal, reduceMotion: reduceMotion)) { statusFilter = next }
    }

    private func statusFilterHeader(snapshot: SidebarSnapshot) -> some View {
        let swap = ReaderMotion.transition(reduceMotion: reduceMotion, scale: 0.96, anchor: .leading)
        return HStack(spacing: 8) {
            if let statusFilter {
                let chipColor = statusFilter == .none ? Color.accentColor : statusFilter.tint
                HStack(spacing: 0) {
                    Button {
                        AnnotationStatusMenu.present(selection: statusFilter, includeAll: true, anchor: filterAnchorView,
                                                     alignment: .trailing, target: filterMenuTarget) { setFilter($0) }
                    } label: {
                        HStack(spacing: 5) {
                            Circle().fill(chipColor).frame(width: 5.5, height: 5.5).accessibilityHidden(true)
                            Text(statusFilter.displayName).font(.system(size: 12, weight: .medium)).foregroundStyle(.primary)
                            Text("\(snapshot.filteredCount)").font(.system(size: 11, weight: .medium)).monospacedDigit()
                                .contentTransition(.numericText()).foregroundStyle(.secondary)
                        }
                        .padding(.leading, 10).padding(.trailing, 4).frame(height: 28).contentShape(Rectangle())
                        .background(MenuAnchorView(view: $filterAnchorView))
                    }
                    .buttonStyle(.plain)

                    Button { setFilter(nil) } label: {
                        Image(systemName: "xmark").font(.system(size: 8.5, weight: .bold)).foregroundStyle(.secondary)
                            .frame(width: 22, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityLabel("Clear status filter").help("Show all notes")
                }
                .background(Capsule().fill(chipColor.opacity(hoveringClearChip ? 0.16 : 0.11)))
                .onAnimatedHover($hoveringClearChip, reduceMotion: reduceMotion)
                .fixedSize().transition(swap)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("Notes").font(.system(size: 13, weight: .semibold)).tracking(-0.1)
                    Text(snapshot.pendingCount > 0 ? "\(snapshot.pendingCount) left" : "All done")
                        .font(.system(size: 11)).monospacedDigit().contentTransition(.numericText()).foregroundStyle(.tertiary)
                }
                .padding(.leading, 4).transition(swap)
            }
            Spacer(minLength: 4)
        }
        .padding(.leading, 12).padding(.trailing, 96).padding(.top, 7).frame(height: max(48, topChromeHeight + 2))
        .animation(ReaderMotion.glide(ReaderMotion.normal, reduceMotion: reduceMotion), value: statusFilter)
    }

    private func reviewStatusFooter(snapshot: SidebarSnapshot) -> some View {
        let reviewed = max(0, snapshot.totalCount - snapshot.pendingCount)
        let allReviewed = snapshot.totalCount > 0 && snapshot.pendingCount == 0
        let label = statusFilter.map { "\(snapshot.filteredCount) of \(snapshot.totalCount) \($0.displayName.lowercased())" }
            ?? (allReviewed ? "All \(snapshot.totalCount) resolved" : "\(reviewed) of \(snapshot.totalCount) resolved")
        let helpText = statusFilter.map { "Showing \(snapshot.filteredCount) of \(snapshot.totalCount) \($0.displayName.lowercased()) annotations" }
            ?? "\(reviewed) of \(snapshot.totalCount) resolved · \(snapshot.pendingCount) pending"

        return HStack(spacing: 6) {
            if statusFilter == nil && allReviewed {
                Image(systemName: "checkmark").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.secondary)
                    .accessibilityHidden(true).transition(.opacity)
            }
            Text(label).font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                .contentTransition(.numericText())
                .animation(ReaderMotion.glide(ReaderMotion.panel, reduceMotion: reduceMotion), value: label)
                .help(helpText)
            Spacer(minLength: 4)
            if snapshot.pendingCount > 0 {
                Button { documentManager.goToNextPendingAnnotation() } label: {
                    HStack(spacing: 2.5) {
                        Text("Next").font(.system(size: 11, weight: .medium))
                        Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .semibold))
                    }
                    .foregroundStyle(hoveringNextPending ? Color.primary : Color.primary.opacity(0.72))
                    .padding(.horizontal, 6).frame(height: 20)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(hoveringNextPending ? Color.primary.opacity(0.07) : .clear))
                    .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(PressSinkButtonStyle()).fixedSize().transition(.opacity)
                .onAnimatedHover($hoveringNextPending, reduceMotion: reduceMotion)
                .accessibilityLabel("Next Pending Annotation").help("Next Pending Annotation (⌘])")
            }
        }
        .padding(.horizontal, 14).frame(height: 28)
        .animation(ReaderMotion.glide(ReaderMotion.normal, reduceMotion: reduceMotion), value: snapshot.pendingCount > 0)
    }
}

// MARK: - Snapshot Cache & Tap Tracker

@MainActor
final class SidebarSnapshotCache {
    private var cached: SidebarSnapshot?
    private(set) var buildCount = 0

    func snapshot(annotations: [Annotation], annotationsRevision: Int, statusFilter: Annotation.Status?) -> SidebarSnapshot {
        if let cached, cached.annotationsRevision == annotationsRevision, cached.statusFilter == statusFilter { return cached }
        buildCount += 1
        let next = SidebarSnapshot.build(annotations: annotations, annotationsRevision: annotationsRevision, statusFilter: statusFilter)
        cached = next
        return next
    }
}

@MainActor
final class SidebarSelectionTapTracker {
    private var suppressedID: UUID?
    private var recordedAt: ContinuousClock.Instant?

    func recordSelectionChange(ids: Set<UUID>) {
        if ids.count == 1, let id = ids.first { suppressedID = id; recordedAt = .now }
        else { suppressedID = nil; recordedAt = nil }
    }

    func consumeSuppressedTap(for id: UUID) -> Bool {
        guard suppressedID == id else { return false }
        suppressedID = nil
        let elapsed = recordedAt.map { ContinuousClock.now - $0 }
        recordedAt = nil
        return elapsed.map { $0 < .seconds(1) } ?? false
    }
}

struct SidebarSnapshot: Equatable {
    let annotationsRevision: Int
    let statusFilter: Annotation.Status?
    let threads: [AnnotationThread]
    let pageGroups: [AnnotationPageGroup]
    let visibleAnnotationIDs: Set<UUID>
    let pageIndexByAnnotationID: [UUID: Int]
    let rowIndexByAnnotationID: [UUID: Int]
    let totalCount, pendingCount, filteredCount: Int

    func pageIndex(of id: UUID) -> Int? { pageIndexByAnnotationID[id] }
    func rowDistance(from lhs: UUID?, to rhs: UUID?) -> Int? {
        guard let lhs, let rhs, let a = rowIndexByAnnotationID[lhs], let b = rowIndexByAnnotationID[rhs] else { return nil }
        return abs(a - b)
    }

    static func build(annotations: [Annotation], annotationsRevision: Int, statusFilter: Annotation.Status?) -> SidebarSnapshot {
        let allThreads = AnnotationThreading.group(annotations)
        let pending = allThreads.reduce(0) { $0 + ($1.root.status == .none ? 1 : 0) }
        let threads: [AnnotationThread] = statusFilter.map { filter in
            allThreads.compactMap { t in
                if t.root.status == filter { return t }
                guard filter != .none else { return nil }
                let replies = t.replies.filter { $0.status == filter }
                return replies.isEmpty ? nil : AnnotationThread(root: t.root, replies: replies)
            }
        } ?? allThreads

        let pageGroups = Dictionary(grouping: threads, by: \.root.pageIndex)
            .map { AnnotationPageGroup(pageIndex: $0.key, threads: $0.value) }
            .sorted { $0.pageIndex < $1.pageIndex }

        var visibleIDs = Set<UUID>(), pageMap: [UUID: Int] = [:], rowMap: [UUID: Int] = [:]
        var flatIdx = 0
        for g in pageGroups {
            for r in g.rows {
                visibleIDs.insert(r.id); pageMap[r.id] = g.pageIndex; rowMap[r.id] = flatIdx; flatIdx += 1
            }
        }
        return SidebarSnapshot(
            annotationsRevision: annotationsRevision, statusFilter: statusFilter, threads: threads, pageGroups: pageGroups,
            visibleAnnotationIDs: visibleIDs, pageIndexByAnnotationID: pageMap, rowIndexByAnnotationID: rowMap,
            totalCount: allThreads.count, pendingCount: pending, filteredCount: threads.count
        )
    }
}

struct SidebarRow: Identifiable, Equatable {
    var id: UUID { annotation.id }
    let annotation: Annotation
    let isReply: Bool
}

struct AnnotationPageGroup: Identifiable, Equatable {
    var id: Int { pageIndex }
    let pageIndex: Int
    let threads: [AnnotationThread]
    let rows: [SidebarRow]
    let totalRowCount, pendingCount: Int

    init(pageIndex: Int, threads: [AnnotationThread]) {
        self.pageIndex = pageIndex; self.threads = threads
        var rows: [SidebarRow] = [], pending = 0
        for t in threads {
            if t.root.status == .none { pending += 1 }
            rows.append(SidebarRow(annotation: t.root, isReply: false))
            rows.append(contentsOf: t.replies.map { SidebarRow(annotation: $0, isReply: true) })
        }
        (self.rows, self.totalRowCount, self.pendingCount) = (rows, rows.count, pending)
    }
}

// MARK: - Page Section Header & Annotation Row

private struct PageSectionHeader: View {
    let pageIndex, count, pendingCount: Int
    let isFirst, isExpanded: Bool
    let onToggle: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Text("PAGE \(pageIndex + 1)").font(.system(size: 10, weight: .semibold)).tracking(0.8)
                        .foregroundStyle(isHovering ? .secondary : .tertiary)
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .opacity(isHovering || !isExpanded ? 1 : 0).frame(width: isHovering || !isExpanded ? 8 : 0).clipped()
                        .animation(ReaderMotion.glide(ReaderMotion.panel, reduceMotion: reduceMotion), value: isExpanded)
                        .animation(ReaderMotion.hover(isHovering, reduceMotion: reduceMotion), value: isHovering)
                        .accessibilityHidden(true)
                }
                .fixedSize()
                Rectangle().fill(Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.075)).frame(height: 0.5)
                if !isExpanded && pendingCount > 0 {
                    Circle().fill(Color.primary.opacity(0.45)).frame(width: 4.5, height: 4.5)
                        .transition(.opacity.combined(with: .scale(scale: 0.6))).accessibilityHidden(true)
                }
                Text("\(count)").font(.system(size: 10, weight: .medium)).monospacedDigit().contentTransition(.numericText())
                    .foregroundStyle(.tertiary).animation(ReaderMotion.glide(ReaderMotion.panel, reduceMotion: reduceMotion), value: count)
            }
            .padding(.horizontal, 14).padding(.top, isFirst ? 10 : 18).padding(.bottom, 6).contentShape(Rectangle())
        }
        .buttonStyle(PressSinkButtonStyle())
        .onAnimatedHover($isHovering, reduceMotion: reduceMotion)
        .accessibilityLabel("Page \(pageIndex + 1), \(count) annotations")
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
        .accessibilityHint(isExpanded ? "Collapse this page" : "Expand this page")
        .help(isExpanded ? "Collapse page" : "Expand page")
    }
}

private struct AnnotationListItem: View {
    @Environment(PDFDocumentManager.self) private var documentManager
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHoveringRow = false
    @State private var hoveringStatus = false
    @State private var menuTarget = AnnotationStatusMenuTarget()
    @State private var statusAnchorView: NSView?
    let annotation: Annotation
    var isReply = false, isListFocused = false
    let activeSingleSelectedID: UUID?
    let selectionNamespace: Namespace.ID
    let selectionGlideEpoch: Int
    let onSelect, onDoubleClick: () -> Void

    private var isSelected: Bool { documentManager.selectedAnnotationIDs.contains(annotation.id) }
    private var isEmphasized: Bool { isSelected && isListFocused && controlActiveState == .key }
    private var isResolved: Bool { annotation.status == .completed || annotation.status == .rejected || annotation.status == .cancelled }
    private var isCompact: Bool { isResolved && !isSelected }
    private var isExpanded: Bool { isSelected && documentManager.selectedAnnotationID == annotation.id }
    private var commentText: String? { annotation.contents?.trimmedNilIfEmpty }
    private var markedText: String? { annotation.markedText?.trimmedNilIfEmpty }
    private var kindTint: Color { annotation.color.swiftUIColor }
    private var bodyInk: Color { isEmphasized ? .white : (isResolved ? Color.primary.opacity(colorScheme == .dark ? 0.54 : 0.52) : .primary) }
    private var metaInk: Color { isEmphasized ? Color.white.opacity(0.68) : Color.secondary.opacity(0.72) }

    private var statusTargets: [Annotation] {
        guard documentManager.selectedAnnotationIDs.contains(annotation.id) else { return [annotation] }
        let matched = documentManager.annotations.filter { documentManager.selectedAnnotationIDs.contains($0.id) }
        return matched.isEmpty ? [annotation] : matched
    }

    private var statusUpdateInProgress: Bool { statusTargets.contains { documentManager.updatingAnnotationIDs.contains($0.id) } }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if isCompact {
                compactRowBody.transition(.opacity)
            } else {
                expandedRowBody.transition(ReaderMotion.transition(reduceMotion: reduceMotion, scale: 0.99, anchor: .topLeading))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { rowBackgroundLayer }
        .clipShape(RoundedRectangle(cornerRadius: 7.5, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 7.5, style: .continuous))
        .animation(ReaderMotion.glide(0.16, reduceMotion: reduceMotion), value: isCompact)
        .animation(ReaderMotion.glide(ReaderMotion.quick, reduceMotion: reduceMotion), value: isEmphasized)
        .onAnimatedHover($isHoveringRow, reduceMotion: reduceMotion)
        .onTapGesture { if (NSApp.currentEvent?.clickCount ?? 1) == 1 { onSelect() } }
        .simultaneousGesture(TapGesture(count: 2).onEnded(onDoubleClick))
        .contextMenu {
            if statusTargets.count == 1 {
                Button("Copy", systemImage: "doc.on.doc") { if let commentText { NSPasteboard.copyString(commentText) } }.disabled(commentText == nil)
                Button("Edit…", systemImage: "pencil") { documentManager.edit(annotation: annotation) }
                Divider()
            }
            Button(statusTargets.count == 1 ? "Delete" : "Delete \(statusTargets.count) Annotations", systemImage: "trash", role: .destructive) {
                AnnotationDeleteConfirmation.confirmAndDelete(statusTargets, in: documentManager, from: NSApp.keyWindow ?? NSApp.mainWindow)
            }
            .disabled(documentManager.isSavingAnnotation || statusTargets.allSatisfy { $0.sourceID == nil })
            Divider()
            Menu("Set Status") {
                Picker("Status", selection: Binding(
                    get: { let s = Set(statusTargets.map(\.status)); return s.count == 1 ? (s.first ?? annotation.status) : annotation.status },
                    set: { setStatus($0) }
                )) {
                    ForEach(Annotation.Status.selectableCases, id: \.self) { Text($0.displayName).help($0.help).tag($0) }
                }
                .pickerStyle(.inline).labelsHidden()
            }
            .disabled(statusUpdateInProgress)
        }
    }

    @ViewBuilder
    private var rowBackgroundLayer: some View {
        if isSelected {
            let fill = isEmphasized ? Color.accentColor : Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.09)
            let isSingle = !reduceMotion && activeSingleSelectedID == annotation.id
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 7.5, style: .continuous).fill(fill)
                    .matchedGeometry(if: isSingle, id: "sidebarSelectionPill-\(selectionGlideEpoch)", in: selectionNamespace)
                if !isEmphasized {
                    Capsule(style: .continuous).fill(Color.accentColor).frame(width: 2.5)
                        .padding(.vertical, isCompact ? 6 : 8).padding(.leading, 1.5)
                        .matchedGeometry(if: isSingle, id: "sidebarSelectionMarker-\(selectionGlideEpoch)", in: selectionNamespace)
                }
            }
        } else if isHoveringRow {
            RoundedRectangle(cornerRadius: 7.5, style: .continuous).fill(Color.primary.opacity(colorScheme == .dark ? 0.055 : 0.04))
        }
    }

    private var compactRowBody: some View {
        HStack(spacing: 7) {
            if isReply { Spacer().frame(width: 10) }
            statusButton(compact: true)
            Text(commentText ?? markedText ?? annotation.kind.displayName)
                .font(.system(size: 11.5)).foregroundStyle(bodyInk)
                .strikethrough(commentText == nil && annotation.kind == .strikeout, color: Color.primary.opacity(0.35))
                .underline(commentText == nil && annotation.kind == .underline, color: Color.primary.opacity(0.38))
                .lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
    }

    private var expandedRowBody: some View {
        HStack(alignment: .top, spacing: 0) {
            if isReply {
                RoundedRectangle(cornerRadius: 0.75, style: .continuous)
                    .fill(isEmphasized ? Color.white.opacity(0.3) : Color.primary.opacity(0.12))
                    .frame(width: 1.5).padding(.leading, 4).padding(.trailing, 8).padding(.vertical, 2)
            }
            VStack(alignment: .leading, spacing: 4) {
                if let markedText {
                    let quoteOnly = commentText == nil
                    HStack(alignment: .top, spacing: 7) {
                        RoundedRectangle(cornerRadius: 1.25, style: .continuous)
                            .fill(isEmphasized ? Color.white.opacity(0.68) : kindTint.opacity(0.78))
                            .frame(width: 2.5).padding(.vertical, 1.5).accessibilityHidden(true)
                        Text(markedText)
                            .font(.system(size: quoteOnly ? 12 : 11.5)).italic(!quoteOnly).lineSpacing(quoteOnly ? 2 : 1.2)
                            .foregroundStyle(quoteOnly ? bodyInk : (isEmphasized ? Color.white.opacity(0.80) : .secondary))
                            .strikethrough(annotation.kind == .strikeout, color: isEmphasized ? Color.white.opacity(0.72) : (quoteOnly ? Color.primary.opacity(0.45) : Color.secondary.opacity(0.75)))
                            .underline(annotation.kind == .underline, color: isEmphasized ? Color.white.opacity(0.78) : (quoteOnly ? Color.primary.opacity(0.55) : Color.secondary.opacity(0.75)))
                            .lineLimit(quoteOnly ? (isExpanded ? 6 : 2) : (isExpanded ? 5 : 1)).truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .fixedSize(horizontal: false, vertical: true).help(markedText)
                }
                if let commentText {
                    Text(commentText).font(.system(size: 12.5)).lineSpacing(2.4).foregroundStyle(bodyInk)
                        .lineLimit(isExpanded ? nil : 3).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                } else if markedText == nil {
                    Text(annotation.kind.displayName).font(.system(size: 12)).italic()
                        .foregroundStyle(isEmphasized ? Color.white.opacity(0.78) : Color.secondary).frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: 6) {
                    Circle().fill(isEmphasized ? Color.white.opacity(0.78) : kindTint.opacity(0.78)).frame(width: 5.5, height: 5.5).accessibilityHidden(true)
                    Text(authorDateText).font(.system(size: 10.5)).foregroundStyle(metaInk).lineLimit(1).truncationMode(.tail)
                    if isReply {
                        Image(systemName: "arrow.turn.down.right").font(.system(size: 8.5)).foregroundStyle(metaInk).accessibilityLabel("Reply")
                    }
                    Spacer(minLength: 4)
                    statusButton(compact: false)
                }
                .padding(.top, 1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 8).padding(.vertical, 8)
    }

    private func statusButton(compact: Bool) -> some View {
        let isUpdating = documentManager.updatingAnnotationIDs.contains(annotation.id)
        let compactSymbol: String = switch annotation.status {
        case .completed, .accepted: "checkmark"
        case .rejected: "xmark"
        case .cancelled: "minus"
        case .marked: "flag"
        case .none, .unmarked: "circle"
        }
        let editorialLabel: String = switch annotation.status {
        case .none, .unmarked: "Done"
        case .completed: "Resolved"
        case .accepted, .rejected, .cancelled, .marked: annotation.status.displayName
        }
        let editorialInk: Color = isEmphasized ? Color.white.opacity(hoveringStatus ? 1 : 0.80) : (hoveringStatus ? .primary : .secondary)
        let editorialHover = isEmphasized ? Color.white.opacity(0.18) : Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.065)

        return Button {
            AnnotationStatusMenu.present(selection: annotation.status, includeAll: false, anchor: statusAnchorView,
                                         alignment: compact ? .leading : .trailing, target: menuTarget) { if let next = $0 { setStatus(next) } }
        } label: {
            Group {
                if compact {
                    ZStack {
                        if isUpdating { ProgressView().controlSize(.mini).scaleEffect(0.65) }
                        else {
                            Image(systemName: compactSymbol).font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(hoveringStatus ? Color.primary : Color.secondary.opacity(0.62))
                                .contentTransition(.symbolEffect(.replace))
                        }
                    }
                    .frame(width: 18, height: 18)
                    .background(RoundedRectangle(cornerRadius: 4.5, style: .continuous).fill(hoveringStatus ? Color.primary.opacity(0.07) : .clear))
                    .contentShape(Rectangle())
                } else if isUpdating {
                    ProgressView().controlSize(.mini).scaleEffect(0.65).frame(width: 28, height: 18)
                } else {
                    Text(editorialLabel).font(.system(size: 10.5, weight: .medium)).foregroundStyle(editorialInk)
                        .contentTransition(.opacity).padding(.horizontal, 6).frame(height: 18)
                        .background(RoundedRectangle(cornerRadius: 4.5, style: .continuous).fill(hoveringStatus ? editorialHover : .clear))
                        .contentShape(Rectangle())
                }
            }
            .background(MenuAnchorView(view: $statusAnchorView))
        }
        .buttonStyle(PressSinkButtonStyle(fixedWidth: compact ? 18 : nil))
        .fixedSize()
        .opacity(!compact && !(isHoveringRow || hoveringStatus || isSelected || annotation.status != .none) ? 0.56 : 1)
        .onAnimatedHover($hoveringStatus, reduceMotion: reduceMotion)
        .disabled(statusUpdateInProgress)
        .accessibilityLabel("Status: \(annotation.status.displayName)")
        .help("\(annotation.status.displayName): \(annotation.status.help)")
    }

    private var authorDateText: String {
        let author = annotation.author?.trimmedNilIfEmpty ?? "Unknown author"
        if let date = annotation.createdDate, Calendar.current.component(.year, from: date) >= 1980 {
            return "\(author) · \(date.formatted(.dateTime.month(.abbreviated).day()))"
        }
        return author
    }

    private func setStatus(_ status: Annotation.Status) {
        let targets = statusTargets
        guard !targets.isEmpty else { return }
        Task { await documentManager.updateStatus(of: targets, to: status) }
    }
}
