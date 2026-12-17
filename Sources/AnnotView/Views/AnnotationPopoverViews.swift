import AppKit
import SwiftUI

struct AnnotationPreviewConfiguration {
    var annotation: Annotation
    var presentationID = UUID()
    var startEditing: Bool
    var deleteOnCancel = false
    var editRequestID: Int = 0
    let onSave: @MainActor (String) async -> Bool
    let onUpdateStatus: @MainActor (Annotation.Status) async -> Bool
    let onHeightChange: @MainActor (CGFloat) -> Void
    let onPin: @MainActor () -> Void
    let onStatusMenuTracking: @MainActor (Bool) -> Void
    var onEditingChanged: @MainActor (Bool) -> Void = { _ in }
    var onDiscardCreated: (@MainActor () -> Void)? = nil
    let onDismiss: @MainActor () -> Void
}

@MainActor
@Observable
final class AnnotationPreviewModel {
    struct PendingEdit {
        let annotation: Annotation
        let contents: String
        let onSave: @MainActor (String) async -> Bool
    }

    var cancelRequestID = 0
    var configuration: AnnotationPreviewConfiguration
    @ObservationIgnored private(set) var pendingEdit: PendingEdit?

    init(configuration: AnnotationPreviewConfiguration) { self.configuration = configuration }
    func updatePendingEdit(_ edit: PendingEdit?) { pendingEdit = edit }
    func consumePendingEdit() -> PendingEdit? { defer { pendingEdit = nil }; return pendingEdit }
}

struct AnnotationPreviewSwapView: View {
    var model: AnnotationPreviewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .topLeading) {
            AnnotationPopoverView(model: model, initialConfig: model.configuration)
                .id(model.configuration.presentationID)
                .transition(reduceMotion ? .identity : .opacity)
        }
        .animation(ReaderMotion.glide(ReaderMotion.quick, reduceMotion: reduceMotion), value: model.configuration.annotation.id)
    }
}

struct AnnotationPopoverView: View {
    let model: AnnotationPreviewModel
    @State private var commentText: String
    @State private var status: Annotation.Status
    @State private var isEditing: Bool
    @State private var draft: String
    @State private var isSaving = false
    @State private var isUpdatingStatus = false
    @State private var copied = false
    @State private var fullTextHeight: CGFloat?
    @State private var formattedDateText: String
    @State private var hoveringStatus = false
    @State private var menuTarget = AnnotationStatusMenuTarget()
    @State private var statusAnchorView: NSView?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let width: CGFloat = 368
    private static let textWidth: CGFloat = 340
    private static let textFontSize: CGFloat = 13
    private static let textLineSpacing: CGFloat = 4
    private static let maxCommentHeight: CGFloat = 480

    private var config: AnnotationPreviewConfiguration { model.configuration }
    private var annotation: Annotation { config.annotation }

    init(model: AnnotationPreviewModel, initialConfig: AnnotationPreviewConfiguration) {
        self.model = model
        let contents = initialConfig.annotation.contents?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        _commentText = State(initialValue: contents)
        _status = State(initialValue: initialConfig.annotation.status)
        _isEditing = State(initialValue: initialConfig.startEditing)
        _draft = State(initialValue: contents)
        _formattedDateText = State(initialValue: Self.formatDate(initialConfig.annotation.createdDate))
    }

    private var headerActionsTransition: AnyTransition {
        reduceMotion ? .identity : .opacity.combined(with: .scale(scale: 0.94, anchor: .trailing))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if isEditing { editorSection } else { commentSection }
        }
        .frame(width: Self.width, alignment: .leading)
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { config.onHeightChange($0) }
        .onChange(of: annotation.status) { _, next in if !isUpdatingStatus { status = next } }
        .onChange(of: annotation.contents) { _, next in
            let normalized = next?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let prev = commentText
            commentText = normalized
            if !isEditing || draft.trimmingCharacters(in: .whitespacesAndNewlines) == prev { draft = normalized }
        }
        .onChange(of: model.cancelRequestID) { _, _ in if isEditing { cancelEditing() } }
        .onChange(of: config.editRequestID) { _, _ in beginEditing() }
        .onChange(of: annotation.createdDate) { _, next in formattedDateText = Self.formatDate(next) }
    }

    private var header: some View {
        HStack(spacing: 10) {
            kindIcon
            VStack(alignment: .leading, spacing: 1) {
                Text(annotation.author?.trimmedNilIfEmpty ?? "Unknown author")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(.primary).lineLimit(1).truncationMode(.tail)
                Text(formattedDateText)
                    .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading).layoutPriority(1)

            if isEditing {
                HStack(spacing: 6) {
                    GhostIconButton(icon: "x", help: "Cancel editing (Esc)", enabled: !isSaving) { cancelEditing() }
                    if isSaving {
                        ProgressView().controlSize(.mini).frame(width: 28, height: 28)
                            .accessibilityLabel("Saving comment").transition(reduceMotion ? .identity : .opacity)
                    } else {
                        GhostIconButton(icon: "check", help: "Save comment (⌘↩)", tint: .accentColor, enabled: !isSaving) { commitEditing() }
                            .transition(reduceMotion ? .identity : .opacity)
                    }
                }
                .animation(ReaderMotion.glide(ReaderMotion.quick, reduceMotion: reduceMotion), value: isSaving)
                .transition(headerActionsTransition)
            } else {
                HStack(spacing: 6) {
                    GhostIconButton(icon: copied ? "check" : "copy", help: copied ? "Copied" : "Copy comment",
                                    tint: copied ? .green : .secondary, background: copied ? Color.green.opacity(0.12) : nil) { copyComment() }
                    GhostIconButton(icon: "pencil", help: "Edit comment") { beginEditing() }
                }
                .transition(headerActionsTransition)
            }
            statusPill
        }
        .animation(ReaderMotion.glide(ReaderMotion.quick, reduceMotion: reduceMotion), value: isEditing)
        .padding(.init(top: 12, leading: 14, bottom: 0, trailing: 12))
    }

    private var kindIcon: some View {
        let tint = annotation.color.swiftUIColor
        let ink = tint.mix(with: colorScheme == .dark ? .white : .black, by: colorScheme == .dark ? 0.35 : 0.34)
        return RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(tint.opacity(0.17))
            .overlay { RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(ink.opacity(0.30), lineWidth: 1) }
            .overlay { Image(annotation.kind.iconName, bundle: .module).resizable().scaledToFit().foregroundStyle(ink).frame(width: 15, height: 15) }
            .frame(width: 27, height: 27)
            .accessibilityLabel(annotation.kind.displayName).help(annotation.kind.displayName)
    }

    private var statusPill: some View {
        let tint: Color = (status == .none || status == .unmarked) ? .primary.opacity(0.72) : status.tint
        return Button { config.onPin(); showStatusMenu() } label: {
            HStack(spacing: 4) {
                Image(status.iconName, bundle: .module).resizable().scaledToFit().frame(width: 11, height: 11)
                Text(status.displayName).font(.system(size: 11, weight: .medium))
                Image("chevron-down", bundle: .module).resizable().scaledToFit().frame(width: 9, height: 9).opacity(0.68)
            }
            .foregroundStyle(tint).padding(.horizontal, 8).frame(height: 26)
            .background(tint.opacity(hoveringStatus ? 0.17 : 0.11))
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(tint.opacity(hoveringStatus ? 0.36 : 0.26), lineWidth: 1) }
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .background(MenuAnchorView(view: $statusAnchorView))
        }
        .buttonStyle(PressSinkButtonStyle(fixedWidth: 84)).fixedSize()
        .disabled(isSaving || isUpdatingStatus).opacity((isSaving || isUpdatingStatus) ? 0.55 : 1)
        .animation(ReaderMotion.hover(hoveringStatus, reduceMotion: reduceMotion), value: hoveringStatus)
        .animation(ReaderMotion.glide(ReaderMotion.quick, reduceMotion: reduceMotion), value: isSaving || isUpdatingStatus)
        .animation(ReaderMotion.glide(ReaderMotion.normal, reduceMotion: reduceMotion), value: status)
        .onHover { hoveringStatus = $0 }
        .accessibilityLabel("Review status: \(status.displayName)").help("\(status.displayName): \(status.help)")
    }

    private func showStatusMenu() {
        guard let anchor = statusAnchorView, let window = anchor.window else { return }
        let rect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        menuTarget.onSelect = { if let next = $0 { applyStatus(next) } }
        config.onStatusMenuTracking(true); defer { config.onStatusMenuTracking(false) }
        let menu = AnnotationStatusMenu.make(selection: status, includeAll: false, target: menuTarget)
        menu.popUp(positioning: nil, at: NSPoint(x: max(rect.maxX - menu.size.width, 8), y: rect.minY - 6), in: nil)
    }

    private var displayText: String { commentText.isEmpty ? "No comment text" : commentText }

    private var commentSection: some View {
        let effectiveH = fullTextHeight ?? Self.measuredTextHeight(displayText)
        return Group {
            if effectiveH > Self.maxCommentHeight + 0.5 {
                ScrollView(.vertical) { commentTextView.textSelection(.enabled) }.frame(height: Self.maxCommentHeight)
            } else {
                commentTextView.textSelection(.enabled)
            }
        }
        .padding(.init(top: 10, leading: 14, bottom: 14, trailing: 14))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .topLeading) {
            commentTextView.padding(.horizontal, 14).hidden().accessibilityHidden(true)
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { measured in
                    let needsScroll = measured > Self.maxCommentHeight + 0.5
                    let wasScrolling = (fullTextHeight ?? Self.measuredTextHeight(displayText)) > Self.maxCommentHeight + 0.5
                    if needsScroll != wasScrolling || fullTextHeight != nil { fullTextHeight = measured }
                }
        }
    }

    private var commentTextView: some View {
        Text(displayText)
            .font(.system(size: Self.textFontSize))
            .foregroundStyle(commentText.isEmpty ? .secondary : .primary)
            .lineSpacing(Self.textLineSpacing)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var editorSection: some View {
        let binding = Binding(get: { draft }, set: { draft = $0; syncPendingEdit($0) })
        let height = min(Self.maxCommentHeight, max(21, ceil(Self.measuredTextHeight(draft.isEmpty ? " " : draft))))
        return InlineCommentEditor(text: binding, onCancel: cancelEditing, onSubmit: commitEditing)
            .frame(height: height)
            .padding(.init(top: 10, leading: 14, bottom: 14, trailing: 14))
            .disabled(isSaving)
    }

    private static func formatDate(_ date: Date?) -> String {
        guard let date, Calendar.current.component(.year, from: date) >= 1980 else { return "No date" }
        return date.formatted(date: .abbreviated, time: .shortened).replacingOccurrences(of: " at ", with: " · ")
    }

    private func beginEditing() {
        guard !isEditing else { return }
        draft = commentText; isEditing = true; config.onEditingChanged(true); model.updatePendingEdit(nil)
    }

    private func cancelEditing() {
        guard !isSaving else { return }
        model.updatePendingEdit(nil)
        if commentText.isEmpty {
            let discard = config.deleteOnCancel ? config.onDiscardCreated : nil
            config.onEditingChanged(false)
            config.onDismiss()
            discard?()
            return
        }
        draft = commentText; isEditing = false; config.onEditingChanged(false)
    }

    private func commitEditing() {
        guard !isSaving else { return }
        let next = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        model.updatePendingEdit(nil); isSaving = true
        Task {
            let saved = await config.onSave(next)
            isSaving = false
            if saved {
                commentText = next
                config.onEditingChanged(false)
                config.onDismiss()
            } else {
                syncPendingEdit(draft)
            }
        }
    }

    private func syncPendingEdit(_ text: String) {
        guard isEditing, !isSaving else { model.updatePendingEdit(nil); return }
        let norm = text.trimmingCharacters(in: .whitespacesAndNewlines)
        model.updatePendingEdit(norm == commentText ? nil : .init(annotation: annotation, contents: norm, onSave: config.onSave))
    }

    private func applyStatus(_ next: Annotation.Status) {
        guard next != status, !isUpdatingStatus else { return }
        let prev = status; status = next; isUpdatingStatus = true
        Task { let ok = await config.onUpdateStatus(next); isUpdatingStatus = false; if !ok { status = prev } }
    }

    private func copyComment() {
        NSPasteboard.copyString(commentText)
        ReaderMotion.perform(ReaderMotion.settle(ReaderMotion.quick, reduceMotion: reduceMotion)) { copied = true }
        Task {
            try? await Task.sleep(for: .seconds(1.4))
            ReaderMotion.perform(ReaderMotion.settle(ReaderMotion.quick, reduceMotion: reduceMotion)) { copied = false }
        }
    }

    static func preferredHeight(for comment: String) -> CGFloat {
        let t = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        return max(84, 63 + ceil(min(measuredTextHeight(t.isEmpty ? " " : t), maxCommentHeight)))
    }

    private static let textMeasurementAttributes: [NSAttributedString.Key: Any] = {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = textLineSpacing
        return [.font: NSFont.systemFont(ofSize: textFontSize), .paragraphStyle: style]
    }()

    static func measuredTextHeight(_ text: String) -> CGFloat {
        (text as NSString).boundingRect(
            with: NSSize(width: textWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: textMeasurementAttributes
        ).height
    }
}

private struct GhostIconButton: View {
    let icon, help: String
    var tint: Color = .secondary
    var background: Color? = nil
    var enabled = true
    let action: () -> Void

    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            Image(icon, bundle: .module)
                .resizable().scaledToFit().foregroundStyle(tint)
                .contentTransition(.symbolEffect(.replace))
                .animation(ReaderMotion.settle(ReaderMotion.quick, reduceMotion: reduceMotion), value: icon)
                .frame(width: 14, height: 14).frame(width: 28, height: 28)
                .background(background ?? (hovering ? Color.primary.opacity(0.06) : .clear))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
                .animation(ReaderMotion.hover(hovering, reduceMotion: reduceMotion), value: hovering)
        }
        .buttonStyle(PressSinkButtonStyle(fixedWidth: 28))
        .disabled(!enabled).opacity(enabled ? 1 : 0.4)
        .animation(ReaderMotion.glide(ReaderMotion.quick, reduceMotion: reduceMotion), value: enabled)
        .onHover { hovering = $0 }
        .help(help).accessibilityLabel(Text(help))
    }
}

private final class InlineCommentTextView: NSTextView {
    var onCancel, onSubmit: (() -> Void)?
    private var didFocus = false

    override func becomeFirstResponder() -> Bool { notify(super.becomeFirstResponder()) }
    override func resignFirstResponder() -> Bool { notify(super.resignFirstResponder()) }
    private func notify(_ ok: Bool) -> Bool {
        if ok {
            DispatchQueue.main.async { [weak self] in
                NotificationCenter.default.post(name: .annotViewFirstResponderDidChange, object: self)
            }
        }
        return ok
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .annotViewFirstResponderDidChange, object: nil)
            }
            return
        }
        guard !didFocus else { return }
        didFocus = true
        DispatchQueue.main.async { [weak self] in
            guard let self, let w = self.window else { return }
            w.makeKey()
            w.makeFirstResponder(self)
            self.setSelectedRange(NSRange(location: (self.string as NSString).length, length: 0))
        }
    }

    override func cancelOperation(_ sender: Any?) { onCancel?() }

    override func keyDown(with event: NSEvent) {
        if !hasMarkedText(), event.keyCode == 36 || event.keyCode == 76 {
            if event.modifierFlags.contains(.command) { onSubmit?(); return }
            if event.modifierFlags.contains(.shift) { insertNewlineIgnoringFieldEditor(nil); return }
        }
        super.keyDown(with: event)
    }
}

private struct InlineCommentEditor: NSViewRepresentable {
    @Binding var text: String
    let onCancel, onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false; scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true; scroll.contentView.drawsBackground = false

        let tv = InlineCommentTextView()
        tv.drawsBackground = false; tv.isRichText = false; tv.isEditable = true; tv.isSelectable = true; tv.allowsUndo = true
        tv.font = .systemFont(ofSize: 13); tv.textColor = .labelColor
        tv.textContainerInset = .zero; tv.textContainer?.lineFragmentPadding = 0
        tv.isVerticallyResizable = true; tv.isHorizontallyResizable = false; tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true; tv.textContainer?.heightTracksTextView = false
        tv.minSize = .zero; tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        let style = NSMutableParagraphStyle(); style.lineSpacing = 4
        tv.defaultParagraphStyle = style
        tv.typingAttributes = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor, .paragraphStyle: style]
        tv.delegate = context.coordinator; tv.string = text
        configure(tv, in: scroll)
        scroll.documentView = tv
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let tv = scroll.documentView as? InlineCommentTextView else { return }
        context.coordinator.parent = self
        if tv.string != text { tv.string = text }
        configure(tv, in: scroll)
    }

    private func configure(_ tv: InlineCommentTextView, in scroll: NSScrollView) {
        tv.onCancel = onCancel; tv.onSubmit = onSubmit
        let w = scroll.contentSize.width > 0 ? scroll.contentSize.width : AnnotationPopoverView.width - 28
        tv.textContainer?.containerSize = NSSize(width: w, height: .greatestFiniteMagnitude)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: InlineCommentEditor
        private let textUndoManager = UndoManager()
        init(_ parent: InlineCommentEditor) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            if let tv = notification.object as? NSTextView { parent.text = tv.string }
        }
        func undoManager(for view: NSTextView) -> UndoManager? { textUndoManager }
    }
}
