import AppKit
import SwiftUI

extension Annotation.Status {
    var tint: Color {
        switch self {
        case .none, .unmarked: .secondary
        case .accepted: .green
        case .rejected: .red
        case .cancelled: .orange
        case .completed: .blue
        case .marked: .purple
        }
    }

    var nsTint: NSColor {
        switch self {
        case .none, .unmarked: .secondaryLabelColor
        case .accepted: .systemGreen
        case .rejected: .systemRed
        case .cancelled: .systemOrange
        case .completed: .systemBlue
        case .marked: .systemPurple
        }
    }
}

final class AnnotationStatusMenuTarget: NSObject {
    var onSelect: ((Annotation.Status?) -> Void)?

    @objc func select(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        onSelect?(raw == "all" ? nil : Annotation.Status(rawValue: raw))
    }
}

struct MenuAnchorView: NSViewRepresentable {
    @Binding var view: NSView?

    func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        bind(v)
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if view !== nsView { bind(nsView) }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        _ = nsView
    }

    private func bind(_ nsView: NSView) {
        DispatchQueue.main.async { [weak nsView] in
            guard let nsView, nsView.superview != nil, view !== nsView else { return }
            view = nsView
        }
    }
}

@MainActor
enum AnnotationStatusMenu {
    enum HorizontalAlignment { case leading, trailing }

    static func make(selection: Annotation.Status?, includeAll: Bool, target: AnnotationStatusMenuTarget) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if includeAll {
            menu.addItem(item(title: "All Statuses", icon: nil, tint: .secondaryLabelColor, checked: selection == nil, represented: "all", target: target))
            menu.addItem(.separator())
        }
        for status in Annotation.Status.selectableCases {
            let mi = item(title: status.displayName, icon: status.iconName, tint: status.nsTint, checked: selection == status, represented: status.rawValue, target: target)
            mi.toolTip = status.help
            menu.addItem(mi)
        }
        return menu
    }

    static func present(
        selection: Annotation.Status?, includeAll: Bool, anchor: NSView?,
        alignment: HorizontalAlignment, target: AnnotationStatusMenuTarget,
        onSelect: @escaping (Annotation.Status?) -> Void
    ) {
        guard let anchor else { return }
        target.onSelect = onSelect
        popUp(make(selection: selection, includeAll: includeAll, target: target), anchoredTo: anchor, alignment: alignment)
    }

    static func popUp(_ menu: NSMenu, anchoredTo anchor: NSView, alignment: HorizontalAlignment) {
        DispatchQueue.main.async { [weak anchor] in
            guard let anchor, let window = anchor.window, window.isVisible, !anchor.isHiddenOrHasHiddenAncestor else { return }
            let screenRect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
            let menuW = menu.size.width
            guard screenRect.maxX.isFinite, menuW.isFinite else { return }
            let y: CGFloat = anchor.isFlipped ? anchor.bounds.maxY + 6 : anchor.bounds.minY - 6
            let x: CGFloat = alignment == .leading
                ? anchor.bounds.minX
                : (anchor.bounds.maxX - menuW) + max(0, 8 - (screenRect.maxX - menuW))
            if x.isFinite && y.isFinite { menu.popUp(positioning: nil, at: NSPoint(x: x, y: y), in: anchor) }
        }
    }

    private static func item(title: String, icon: String?, tint: NSColor, checked: Bool, represented: String, target: AnnotationStatusMenuTarget) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: #selector(AnnotationStatusMenuTarget.select(_:)), keyEquivalent: "")
        mi.target = target; mi.representedObject = represented; mi.state = checked ? .on : .off
        if let icon, let img = tintedIcon(icon, tint: tint) { mi.image = img }
        return mi
    }

    static func tintedIcon(_ name: String, tint: NSColor) -> NSImage? {
        guard let base = Bundle.module.image(forResource: name) else { return nil }
        let img = NSImage(size: NSSize(width: 13, height: 13), flipped: false) { rect in
            base.draw(in: rect); tint.set(); rect.fill(using: .sourceAtop); return true
        }
        img.isTemplate = false
        return img
    }
}
