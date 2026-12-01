import AppKit
import SwiftUI

/// Shared native status menu with Lucide icons and standard leading state checkmarks.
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
        let view = NSView(frame: .zero)
        DispatchQueue.main.async { self.view = view }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if view !== nsView {
            DispatchQueue.main.async { self.view = nsView }
        }
    }
}


@MainActor
enum AnnotationStatusMenu {
    enum HorizontalAlignment {
        case leading
        case trailing
    }

    static func make(
        selection: Annotation.Status?,
        includeAll: Bool,
        target: AnnotationStatusMenuTarget
    ) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        if includeAll {
            menu.addItem(item(
                title: "All Statuses",
                icon: nil,
                tint: .secondaryLabelColor,
                checked: selection == nil,
                represented: "all",
                target: target
            ))
            menu.addItem(.separator())
        }

        for status in Annotation.Status.selectableCases {
            let statusItem = item(
                title: status.displayName,
                icon: status.iconName,
                tint: status.nsTint,
                checked: selection == status,
                represented: status.rawValue,
                target: target
            )
            statusItem.toolTip = status.help
            menu.addItem(statusItem)
        }
        return menu
    }

    /// Presents `menu` asynchronously anchored to `anchor` so Accessibility
    /// (`AXPress`) callers return immediately instead of timing out with
    /// `kAXErrorCannotComplete` (-25204), and AppKit binds the menu lifecycle
    /// to `anchor.window` so it never leaves an orphaned/occluded popup.
    static func popUp(
        _ menu: NSMenu,
        anchoredTo anchor: NSView,
        alignment: HorizontalAlignment
    ) {
        DispatchQueue.main.async { [weak anchor] in
            guard let anchor, let window = anchor.window else { return }
            let rectOnScreen = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
            let y: CGFloat = anchor.isFlipped ? anchor.bounds.maxY + 6 : anchor.bounds.minY - 6
            let x: CGFloat
            switch alignment {
            case .leading:
                x = anchor.bounds.minX
            case .trailing:
                let idealX = anchor.bounds.maxX - menu.size.width
                let overflowLeft = max(0, 8 - (rectOnScreen.maxX - menu.size.width))
                x = idealX + overflowLeft
            }
            menu.popUp(positioning: nil, at: NSPoint(x: x, y: y), in: anchor)
        }
    }

    private static func item(
        title: String,
        icon: String?,
        tint: NSColor,
        checked: Bool,
        represented: String,
        target: AnnotationStatusMenuTarget
    ) -> NSMenuItem {
        let item = NSMenuItem(
            title: title,
            action: #selector(AnnotationStatusMenuTarget.select(_:)),
            keyEquivalent: ""
        )
        item.target = target
        item.representedObject = represented
        item.state = checked ? .on : .off
        if let icon, let image = tintedIcon(icon, tint: tint) {
            item.image = image
        }
        return item
    }

    static func tintedIcon(_ name: String, tint: NSColor) -> NSImage? {
        guard let base = Bundle.module.image(forResource: name) else { return nil }
        let size = NSSize(width: 13, height: 13)
        let image = NSImage(size: size, flipped: false) { rect in
            base.draw(in: rect)
            tint.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        image.isTemplate = false
        return image
    }
}
