import AppKit
import QuartzCore

/// An in-canvas toolbar keeps the PDF selection and keyboard focus in the reader.
@MainActor
final class TextSelectionToolbar: NSView {
    enum Action: CaseIterable {
        case copy, highlight, underline, strikeout, comment

        var label: String {
            switch self {
            case .copy: "Copy (⌘C)"
            case .highlight: AnnotationTool.highlight.shortcutLabel
            case .underline: AnnotationTool.underline.shortcutLabel
            case .strikeout: AnnotationTool.strikeout.shortcutLabel
            case .comment: "Highlight and Comment (⇧⌘M)"
            }
        }

        var icon: NSImage? {
            let name: String
            let size: CGFloat
            switch self {
            case .copy: (name, size) = ("copy", 14)
            case .highlight: (name, size) = (AnnotationTool.highlight.iconName, 16)
            case .underline: (name, size) = (AnnotationTool.underline.iconName, 16)
            case .strikeout: (name, size) = (AnnotationTool.strikeout.iconName, 16)
            case .comment: (name, size) = ("message-square-text", 15)
            }
            return NSImage.bundleTemplateIcon(name, size: NSSize(width: size, height: size))
        }

        var markup: Annotation.Kind? {
            switch self {
            case .highlight: .highlight
            case .underline: .underline
            case .strikeout: .strikeout
            case .copy, .comment: nil
            }
        }
    }

    private var offsetTowardSelection: CGFloat = 0
    private var dismissing = false
    private let performAction: (Action) -> Void

    init(performAction: @escaping (Action) -> Void) {
        self.performAction = performAction
        super.init(frame: NSRect(x: 0, y: 0, width: 156, height: 32))
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        layer?.masksToBounds = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.19
        layer?.shadowRadius = 5
        layer?.shadowOffset = CGSize(width: 0, height: -2)

        var x: CGFloat = 4
        for (index, action) in Action.allCases.enumerated() {
            if action == .highlight {
                let divider = NSBox(frame: NSRect(x: x + 3.5, y: 9, width: 1, height: 14))
                divider.boxType = .separator
                addSubview(divider)
                x += 8
            }
            let button = SelectionActionButton(frame: NSRect(x: x, y: 2, width: 28, height: 28))
            button.isBordered = false
            (button.cell as? NSButtonCell)?.highlightsBy = []
            button.wantsLayer = true
            button.imagePosition = .imageOnly
            button.image = action.icon
            button.contentTintColor = .labelColor
            button.markup = action.markup
            button.toolTip = action.label
            button.setAccessibilityLabel(action.label)
            button.refusesFirstResponder = true
            button.tag = index
            button.target = self
            button.action = #selector(activate(_:))
            addSubview(button)
            x += 28
        }
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        layer?.backgroundColor = NSColor(white: dark ? 0.18 : 1, alpha: 0.99).cgColor
        layer?.borderColor = NSColor.labelColor.withAlphaComponent(dark ? 0.22 : 0.15).cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    @objc private func activate(_ sender: NSButton) {
        guard !dismissing else { return }
        performAction(Action.allCases[sender.tag])
    }

    func position(near selection: CGRect, in viewport: CGRect, flipped: Bool) -> Bool {
        let safe = viewport.insetBy(dx: 6, dy: 6)
        let visible = selection.intersection(safe)
        guard !visible.isEmpty, safe.width >= frame.width else { return false }
        let x = min(max(safe.minX, (visible.midX - frame.width / 2).rounded()), safe.maxX - frame.width)
        let high = ceil(visible.maxY + 8), low = floor(visible.minY - 8 - frame.height)
        let candidates = flipped ? [low, high] : [high, low]
        guard let y = candidates.first(where: { $0 >= safe.minY && $0 + frame.height <= safe.maxY }) else { return false }
        offsetTowardSelection = y == high ? -4 : 4
        setFrameOrigin(NSPoint(x: x, y: y))
        return true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        dismissing ? nil : super.hitTest(point)
    }

    func animateIn() {
        guard let layer else { return }
        let motion = ReaderMotion.settleSpringAnimation(keyPath: "transform")
        motion.fromValue = NSValue(caTransform3D: layer.toolbarTransform(scale: 0.975, dy: offsetTowardSelection))
        motion.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        layer.add(motion, forKey: "toolbar.motion")
        layer.fadeToolbar(from: 0, to: 1, duration: ReaderMotion.fadeIn)
    }

    func dismiss(animated: Bool) {
        dismissing = true
        guard animated, window != nil, let layer, let visible = layer.presentation(),
              visible.opacity > 0 else { removeFromSuperview(); return }

        // Start at the current frame even if the user pressed Esc during the entrance.
        let motion = CABasicAnimation(keyPath: "transform")
        motion.fromValue = NSValue(caTransform3D: visible.transform)
        motion.toValue = NSValue(caTransform3D: layer.toolbarTransform(scale: 0.985, dy: offsetTowardSelection * 0.5))
        motion.duration = ReaderMotion.quick
        motion.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        motion.timingFunction = ReaderMotion.easeOutTimingFunction()
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            DispatchQueue.main.async { self?.removeFromSuperview() }
        }
        layer.add(motion, forKey: "toolbar.motion")
        layer.fadeToolbar(from: visible.opacity, to: 0, duration: ReaderMotion.quick)
        CATransaction.commit()
    }
}

private extension CALayer {
    // AppKit can place the layer anchor at a corner. Scale around the visual center.
    func toolbarTransform(scale: CGFloat, dy: CGFloat = 0) -> CATransform3D {
        let rect = CGRect(x: -anchorPoint.x * bounds.width, y: -anchorPoint.y * bounds.height,
                          width: bounds.width, height: bounds.height)
        return .centeredScale(in: rect, ty: dy, scale: scale)
    }

    func fadeToolbar(from: Float, to: Float, duration: TimeInterval) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = from
        fade.toValue = to
        fade.duration = duration
        fade.timingFunction = ReaderMotion.easeOutTimingFunction()
        fade.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        if to == 0 {
            fade.fillMode = .forwards
            fade.isRemovedOnCompletion = false
        }
        add(fade, forKey: "toolbar.fade")
    }
}

private final class SelectionActionButton: NSButton {
    var markup: Annotation.Kind?
    private var hoverArea: NSTrackingArea?
    private var hovering = false
    private var pressed = false
    private let feedback = CALayer()

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        guard superview != nil else { return }
        feedback.frame = bounds.insetBy(dx: 1, dy: 1)
        feedback.cornerRadius = 7
        feedback.opacity = 0
        feedback.backgroundColor = NSColor.labelColor.cgColor
        layer?.addSublayer(feedback)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        feedback.backgroundColor = NSColor.labelColor.cgColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard hoverArea == nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; updateFeedback() }
    override func mouseExited(with event: NSEvent) { hovering = false; updateFeedback() }

    override func mouseDown(with event: NSEvent) {
        setPressed(true)
        super.mouseDown(with: event)
        setPressed(false)
    }

    private var reduceMotion: Bool {
        (superview?.superview as? AnnotationPDFView)?.isReduceMotionEnabled ?? ReaderMotion.systemReduceMotion
    }

    private func setPressed(_ value: Bool) {
        pressed = value
        updateFeedback()
        guard let layer, !reduceMotion else { return }
        let scale = pressed ? ReaderMotion.pressScale(forWidth: bounds.width) : 1
        let press = ReaderMotion.criticallyDampedSpringAnimation(keyPath: "transform", duration: ReaderMotion.quick)
        press.fromValue = NSValue(caTransform3D: layer.presentation()?.transform ?? CATransform3DIdentity)
        press.toValue = NSValue(caTransform3D: layer.toolbarTransform(scale: scale))
        press.isRemovedOnCompletion = !pressed
        press.fillMode = .forwards
        layer.add(press, forKey: "toolbar.press")
    }

    private func updateFeedback() {
        let start = feedback.presentation()?.opacity ?? feedback.opacity
        let target: Float = pressed ? 0.14 : (hovering ? 0.075 : 0)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        feedback.opacity = target
        CATransaction.commit()
        guard !reduceMotion else {
            feedback.removeAnimation(forKey: "toolbar.hover")
            return
        }
        let duration = pressed ? ReaderMotion.quick : (hovering ? ReaderMotion.hoverIn : ReaderMotion.hoverOut)
        let fade = ReaderMotion.criticallyDampedSpringAnimation(keyPath: "opacity", duration: duration)
        fade.fromValue = start
        fade.toValue = target
        feedback.add(fade, forKey: "toolbar.hover")
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let markup else { return }
        let color = AnnotationColorMemory.shared.color(for: markup)
        NSColor(red: color.red, green: color.green, blue: color.blue, alpha: 1).setFill()
        let y: CGFloat = switch markup {
        case .strikeout: bounds.midY
        case .underline: bounds.midY + 5.5
        default: bounds.midY + 7
        }
        let line = CGRect(x: bounds.midX - 6, y: y - 1, width: 12, height: 2)
        NSBezierPath(roundedRect: line, xRadius: 1, yRadius: 1).fill()
    }
}
