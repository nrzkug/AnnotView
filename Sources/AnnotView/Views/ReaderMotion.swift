import AppKit
import QuartzCore
import SwiftUI

/// Unified motion system and shared UI helpers across SwiftUI and AppKit.
enum ReaderMotion {
    enum Duration {
        static let quick: TimeInterval = 0.09
        static let normal: TimeInterval = 0.20
        static let panel: TimeInterval = 0.28
        static let scene: TimeInterval = 0.42
        static let fadeIn: TimeInterval = 0.065
        static let fadeOut: TimeInterval = 0.14
        static let hoverIn: TimeInterval = 0.09
        static let hoverOut: TimeInterval = 0.20
    }

    static let quick = Duration.quick
    static let normal = Duration.normal
    static let panel = Duration.panel
    static let scene = Duration.scene
    static let fadeIn = Duration.fadeIn
    static let fadeOut = Duration.fadeOut
    static let hoverIn = Duration.hoverIn
    static let hoverOut = Duration.hoverOut
    static let edgeFadeStops: [Double] = [0.0, 0.156, 0.5, 0.844, 1.0]

    static func settle(_ duration: TimeInterval = panel, reduceMotion: Bool = false) -> Animation? {
        reduceMotion ? nil : .spring(duration: duration, bounce: 0.25)
    }

    static func glide(_ duration: TimeInterval = panel, reduceMotion: Bool = false) -> Animation? {
        reduceMotion ? nil : .spring(duration: duration, bounce: 0)
    }

    static func hover(_ isHovering: Bool, reduceMotion: Bool = false) -> Animation? {
        glide(isHovering ? hoverIn : hoverOut, reduceMotion: reduceMotion)
    }

    @discardableResult
    static func perform<Result>(_ animation: Animation?, _ body: () throws -> Result) rethrows -> Result {
        if let animation { return try withAnimation(animation, body) }
        return try body()
    }

    static func transition(reduceMotion: Bool, scale: CGFloat? = nil, offsetY: CGFloat = 0, anchor: UnitPoint = .center) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        var t: AnyTransition = .opacity
        if let scale { t = t.combined(with: .scale(scale: scale, anchor: anchor)) }
        if offsetY != 0 { t = t.combined(with: .offset(y: offsetY)) }
        return t
    }

    @MainActor static var systemReduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    static func easeOutTimingFunction() -> CAMediaTimingFunction { CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0) }
    static func easeInOutTimingFunction() -> CAMediaTimingFunction { CAMediaTimingFunction(name: .easeInEaseOut) }
    static func settleFrequency(for duration: TimeInterval) -> Double { 2.0 * .pi / max(duration, 1e-4) }

    static func smoothstep(_ t: Double) -> Double {
        let c = min(max(t, 0), 1)
        return c * c * (3 - 2 * c)
    }

    static func glideEase(_ t: Double) -> Double {
        let r = 1 - min(max(t, 0), 1)
        return 1 - r * r * r
    }

    static func settleEase(_ t: Double) -> Double {
        if t <= 0 { return 0 }
        if t >= 1 { return 1 }
        let u = t - 1
        return 1 + 1.9 * u * u * u + 0.9 * u * u
    }

    private static func springAnimation(keyPath: String, duration: TimeInterval, dampingRatio: Double) -> CASpringAnimation {
        let omega = settleFrequency(for: duration)
        let anim = CASpringAnimation(keyPath: keyPath)
        anim.mass = 1; anim.stiffness = CGFloat(omega * omega); anim.damping = CGFloat(2 * dampingRatio * omega)
        anim.initialVelocity = 0; anim.duration = anim.settlingDuration; anim.isRemovedOnCompletion = true
        anim.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        return anim
    }

    static func criticallyDampedSpringAnimation(keyPath: String, duration: TimeInterval = normal) -> CASpringAnimation {
        springAnimation(keyPath: keyPath, duration: duration, dampingRatio: 1.0)
    }

    static func settleSpringAnimation(keyPath: String, duration: TimeInterval = normal) -> CASpringAnimation {
        springAnimation(keyPath: keyPath, duration: duration, dampingRatio: 0.75)
    }

    static func pressScale(forWidth width: CGFloat) -> CGFloat { 1 - min(0.012, 3 / max(width, 1)) }
}

// MARK: - Viewport Glide Math & Critically Damped Glide

struct ViewportGlideMath: Sendable {
    static let focusSharpness: Double = 7.0
    static let defaultDuration: TimeInterval = ReaderMotion.scene
    static let positionTolerance: Double = 0.25
    static let velocityTolerance: Double = 8.0

    static func deadline(for duration: TimeInterval) -> TimeInterval { max(0, duration) * 1.5 }
    static func decayRate(duration: TimeInterval, focusSharpness: Double = focusSharpness) -> Double {
        focusSharpness * log(2.0) / max(duration, 1e-4)
    }
    static func coefficients(from: Double, to target: Double, velocity: Double, k: Double) -> (lead: Double, carry: Double) {
        let lead = from - target
        return (lead, velocity + k * lead)
    }
    static func step(target: Double, lead: Double, carry: Double, k: Double, elapsed: TimeInterval) -> (position: Double, velocity: Double) {
        let t = max(0, elapsed), decay = exp(-k * t), poly = lead + carry * t
        return (target + poly * decay, (carry - k * poly) * decay)
    }
}

struct CriticallyDampedGlide: Sendable, Equatable {
    private(set) var target: CGPoint = .zero
    private(set) var duration: TimeInterval = ViewportGlideMath.defaultDuration
    private var leadX = 0.0, carryX = 0.0, leadY = 0.0, carryY = 0.0
    private var decayRate = ViewportGlideMath.decayRate(duration: ViewportGlideMath.defaultDuration)
    private var isInstant = true

    init() {}
    init(from: CGPoint, to: CGPoint, velocity: CGPoint = .zero, duration: TimeInterval = ViewportGlideMath.defaultDuration) {
        start(from: from, to: to, velocity: velocity, duration: duration)
    }

    mutating func start(from: CGPoint, to: CGPoint, velocity: CGPoint = .zero, duration: TimeInterval = ViewportGlideMath.defaultDuration) {
        self.target = to; self.duration = max(0, duration)
        guard self.duration > 0 else { (leadX, carryX, leadY, carryY, decayRate, isInstant) = (0, 0, 0, 0, 0, true); return }
        let k = ViewportGlideMath.decayRate(duration: self.duration)
        let x = ViewportGlideMath.coefficients(from: Double(from.x), to: Double(to.x), velocity: Double(velocity.x), k: k)
        let y = ViewportGlideMath.coefficients(from: Double(from.y), to: Double(to.y), velocity: Double(velocity.y), k: k)
        (decayRate, leadX, carryX, leadY, carryY, isInstant) = (k, x.lead, x.carry, y.lead, y.carry, false)
    }

    mutating func retarget(to: CGPoint, at elapsed: TimeInterval, duration: TimeInterval? = nil) {
        let cur = sample(at: elapsed)
        start(from: cur.point, to: to, velocity: cur.velocity, duration: duration ?? self.duration)
    }

    func sample(at elapsed: TimeInterval) -> (point: CGPoint, velocity: CGPoint, isFinished: Bool) {
        if isInstant { return (target, .zero, true) }
        let x = ViewportGlideMath.step(target: Double(target.x), lead: leadX, carry: carryX, k: decayRate, elapsed: elapsed)
        let y = ViewportGlideMath.step(target: Double(target.y), lead: leadY, carry: carryY, k: decayRate, elapsed: elapsed)
        let dist = hypot(x.position - Double(target.x), y.position - Double(target.y))
        let speed = hypot(x.velocity, y.velocity)
        if elapsed >= ViewportGlideMath.deadline(for: duration)
            || (elapsed > 0 && dist <= ViewportGlideMath.positionTolerance && speed <= ViewportGlideMath.velocityTolerance) {
            return (target, .zero, true)
        }
        return (CGPoint(x: x.position, y: y.position), CGPoint(x: x.velocity, y: y.velocity), false)
    }
}

// MARK: - Critically Damped Spring, Asymmetric Fade & Wheel Spring

struct SpringValue: Sendable, Equatable {
    static let positionEpsilon = 0.25, velocityEpsilon = 8.0
    private(set) var value: Double
    private(set) var velocity = 0.0
    private(set) var target: Double
    private(set) var lastTimestamp: TimeInterval
    let isUnit: Bool

    init(value: Double, now: TimeInterval = 0, isUnit: Bool = false) {
        (self.value, self.target, self.lastTimestamp, self.isUnit) = (value, value, now, isUnit)
    }

    var isMoving: Bool { isMoving(toward: target) }
    func isMoving(toward candidate: Double) -> Bool {
        let scale = isUnit ? 0.01 : 1.0
        return abs(value - candidate) > Self.positionEpsilon * scale || abs(velocity) > Self.velocityEpsilon * scale
    }

    @discardableResult
    mutating func step(target nextTarget: Double, now: TimeInterval, frequency: Double) -> Double {
        let dt = max(0, now - lastTimestamp)
        if dt > 0 {
            let disp = value - target, travel = (frequency * disp + velocity) * dt, decay = exp(-frequency * dt)
            value = (disp + travel) * decay + target
            velocity = (-frequency * travel + velocity) * decay
            lastTimestamp = now
            if !isMoving { value = target; velocity = 0 }
        }
        target = nextTarget
        return value
    }

    mutating func snap(to newValue: Double, now: TimeInterval) {
        (value, velocity, target, lastTimestamp) = (newValue, 0, newValue, now)
    }
}

struct AsymmetricFade: Sendable, Equatable {
    private(set) var value, target: Double
    private var from: Double
    private var startTime: TimeInterval
    let fadeInDuration, fadeOutDuration: TimeInterval

    init(initial: Double = 0, now: TimeInterval = 0, fadeInDuration: TimeInterval = ReaderMotion.fadeIn, fadeOutDuration: TimeInterval = ReaderMotion.fadeOut) {
        let c = min(max(initial, 0), 1)
        (value, from, target, startTime, self.fadeInDuration, self.fadeOutDuration) = (c, c, c, now, fadeInDuration, fadeOutDuration)
    }

    var isMoving: Bool { abs(value - target) > 1e-4 }
    var isGone: Bool { target <= 0 && value <= 1e-4 }

    @discardableResult
    mutating func step(visible: Bool, now: TimeInterval, animate: Bool) -> Double {
        let next = visible ? 1.0 : 0.0
        if next != target { from = value; target = next; startTime = now }
        let dur = target > 0.5 ? fadeInDuration : fadeOutDuration
        guard animate, dur > 0 else { value = target; from = target; startTime = now; return value }
        let p = min(max(0, now - startTime) / dur, 1)
        value = p >= 1 ? target : from + (target - from) * ReaderMotion.glideEase(p)
        return value
    }

    mutating func set(_ newValue: Double, now: TimeInterval = 0) {
        let c = min(max(newValue, 0), 1)
        (value, from, target, startTime) = (c, c, c, now)
    }
}

struct WheelScrollSpring: Sendable, Equatable {
    static let defaultFrequency = ReaderMotion.settleFrequency(for: 0.16)
    private static let maxFrameStep: TimeInterval = 1.0 / 20.0

    private struct Axis: Sendable, Equatable {
        var remaining = 0.0, velocity = 0.0
        var isMoving: Bool { abs(remaining) > SpringValue.positionEpsilon || abs(velocity) > SpringValue.velocityEpsilon }
        mutating func add(_ d: Double) {
            if d != 0, remaining * d < 0 { remaining = 0; velocity = 0 }
            remaining += d
        }
        mutating func advance(dt: TimeInterval, freq: Double) -> Double {
            guard isMoving else { let t = remaining; remaining = 0; velocity = 0; return t }
            let prev = remaining, travel = (freq * prev + velocity) * dt, decay = exp(-freq * dt)
            remaining = (prev + travel) * decay
            velocity = (-freq * travel + velocity) * decay
            return prev - remaining
        }
    }

    private var x = Axis(), y = Axis()
    private var lastTimestamp: TimeInterval = 0
    private var hasTimestamp = false
    let frequency: Double

    init(frequency: Double = WheelScrollSpring.defaultFrequency) { self.frequency = frequency }
    var isMoving: Bool { x.isMoving || y.isMoving }

    mutating func turn(dx: Double, dy: Double, at now: TimeInterval) {
        guard dx != 0 || dy != 0 else { return }
        if !hasTimestamp { lastTimestamp = now; hasTimestamp = true }
        x.add(dx); y.add(dy)
    }

    mutating func step(at now: TimeInterval, animate: Bool) -> (delta: CGPoint, isMoving: Bool) {
        guard isMoving else { cancel(); return (.zero, false) }
        if !animate { let d = CGPoint(x: x.remaining, y: y.remaining); cancel(); return (d, false) }
        if !hasTimestamp { lastTimestamp = now; hasTimestamp = true; return (.zero, true) }
        let dt = min(max(0, now - lastTimestamp), Self.maxFrameStep)
        lastTimestamp = now
        guard dt > 0 else { return (.zero, true) }
        let dx = x.advance(dt: dt, freq: frequency), dy = y.advance(dt: dt, freq: frequency)
        if !isMoving { let flush = CGPoint(x: dx + x.remaining, y: dy + y.remaining); cancel(); return (flush, false) }
        return (CGPoint(x: dx, y: dy), true)
    }

    mutating func cancel() { x = Axis(); y = Axis(); hasTimestamp = false }
}

// MARK: - Shared UI Styles, Modifiers & Utilities

struct PressSinkButtonStyle: ButtonStyle {
    var fixedWidth: CGFloat?
    init(fixedWidth: CGFloat? = nil) { self.fixedWidth = fixedWidth }
    func makeBody(configuration: Configuration) -> some View {
        PressSinkBody(configuration: configuration, fixedWidth: fixedWidth)
    }
}

private struct PressSinkBody: View {
    let configuration: ButtonStyle.Configuration
    let fixedWidth: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var measuredWidth: CGFloat = 0

    var body: some View {
        let scale = (!reduceMotion && configuration.isPressed) ? ReaderMotion.pressScale(forWidth: fixedWidth ?? measuredWidth) : 1
        let base = configuration.label
            .scaleEffect(scale)
            .animation(ReaderMotion.glide(ReaderMotion.quick, reduceMotion: reduceMotion), value: configuration.isPressed)
        if fixedWidth != nil {
            base
        } else {
            base.onGeometryChange(for: CGFloat.self, of: \.size.width) { measuredWidth = $0 }
        }
    }
}

struct ReaderIconButton: View {
    let systemName: String
    let help: String
    var accessibilityLabel: String? = nil
    var isDisabled = false
    var size: CGFloat = 24
    var iconSize: CGFloat = 11.5
    var iconWeight: Font.Weight = .medium
    var foreground: Color = .primary
    var cornerRadius: CGFloat = 5
    var hoverOpacity: Double = 0.08
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: iconWeight))
                .foregroundStyle(isDisabled ? AnyShapeStyle(.tertiary) : AnyShapeStyle(foreground))
                .frame(width: size, height: size)
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Color.primary.opacity(isHovered && !isDisabled ? hoverOpacity : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(PressSinkButtonStyle(fixedWidth: size))
        .disabled(isDisabled)
        .onAnimatedHover($isHovered, reduceMotion: reduceMotion)
        .help(help)
        .accessibilityLabel(accessibilityLabel ?? help)
    }
}

private struct ReaderEdgeFadeModifier: ViewModifier {
    let top, bottom: CGFloat

    private static func stops(_ values: [Double]) -> [Gradient.Stop] {
        let denom = Double(max(values.count - 1, 1))
        return values.enumerated().map { Gradient.Stop(color: Color.black.opacity($1), location: Double($0) / denom) }
    }
    private static let topStops = stops(ReaderMotion.edgeFadeStops)
    private static let bottomStops = stops(Array(ReaderMotion.edgeFadeStops.reversed()))

    func body(content: Content) -> some View {
        if top <= 0 && bottom <= 0 { content }
        else {
            content.mask {
                VStack(spacing: 0) {
                    if top > 0 { LinearGradient(stops: Self.topStops, startPoint: .top, endPoint: .bottom).frame(height: top) }
                    Color.black
                    if bottom > 0 { LinearGradient(stops: Self.bottomStops, startPoint: .top, endPoint: .bottom).frame(height: bottom) }
                }
            }
        }
    }
}

extension View {
    func readerEdgeFade(top: CGFloat = 0, bottom: CGFloat = 0) -> some View {
        modifier(ReaderEdgeFadeModifier(top: top, bottom: bottom))
    }

    func onAnimatedHover(_ binding: Binding<Bool>, reduceMotion: Bool) -> some View {
        onHover { hovering in
            ReaderMotion.perform(ReaderMotion.hover(hovering, reduceMotion: reduceMotion)) { binding.wrappedValue = hovering }
        }
    }

    @ViewBuilder
    func matchedGeometry<ID: Hashable>(if condition: Bool, id: ID, in namespace: Namespace.ID) -> some View {
        if condition { matchedGeometryEffect(id: id, in: namespace) } else { self }
    }
}

/// Suppresses the tap-up that immediately follows a fresh row selection so clicking a row doesn't double-trigger.
struct SelectionTapTracker<ID: Equatable> {
    private var suppressedID: ID?
    mutating func selectionChanged(from previous: ID?, to current: ID?) { suppressedID = current != previous ? current : nil }
    mutating func shouldHandleTap(on id: ID) -> Bool {
        if suppressedID == id { suppressedID = nil; return false }
        return true
    }
}

extension CATransform3D {
    static func centeredScale(in bounds: CGRect, tx: CGFloat = 0, ty: CGFloat = 0, scale: CGFloat) -> CATransform3D {
        let cx = bounds.midX, cy = bounds.midY
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, cx + tx, cy + ty, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        return CATransform3DTranslate(t, -cx, -cy, 0)
    }
}

extension String {
    var trimmedNilIfEmpty: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}

extension Annotation.Color {
    var swiftUIColor: Color { Color(red: red, green: green, blue: blue, opacity: 1) }
}

extension NSPasteboard {
    static func copyString(_ text: String) {
        general.clearContents()
        general.setString(text, forType: .string)
    }
}

extension NSImage {
    static func bundleTemplateIcon(_ name: String, size: NSSize = NSSize(width: 15, height: 15)) -> NSImage? {
        guard let base = Bundle.module.image(forResource: name), let copy = base.copy() as? NSImage else { return nil }
        copy.size = size; copy.isTemplate = true
        return copy
    }
}

func runOnMainActor(_ body: @escaping @MainActor () -> Void) {
    if Thread.isMainThread { MainActor.assumeIsolated(body) } else { Task { @MainActor in body() } }
}
