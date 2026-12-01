import AppKit
import QuartzCore
import SwiftUI

/// Unified motion system for AnnotView across SwiftUI and AppKit.
///
/// Mirrors NyaEdit's 4-tier duration scale, dual spring personalities (`settle` for spatial
/// motion and `glide` for critically damped non-spatial motion), asymmetric hover/fade timing,
/// and critically damped lens-pull viewport glide math.
enum ReaderMotion {
    // MARK: - 4-Tier Duration Scale

    enum Duration {
        /// 90ms — press feedback, tint shifts, hover-in, fast exit.
        static let quick: TimeInterval = 0.09
        /// 200ms — controls, hover-out, chrome visibility, toasts.
        static let normal: TimeInterval = 0.20
        /// 280ms — sidebars, popovers, folds, rolling numbers, layout settle.
        static let panel: TimeInterval = 0.28
        /// 420ms — larger transitions and viewport glides.
        static let scene: TimeInterval = 0.42

        /// 65ms — subtle overlay / decoration fade-in.
        static let fadeIn: TimeInterval = 0.065
        /// 140ms — subtle overlay / decoration fade-out.
        static let fadeOut: TimeInterval = 0.14

        /// 90ms — crisp hover-in.
        static let hoverIn: TimeInterval = 0.09
        /// 200ms — soft asymmetric hover-out trail.
        static let hoverOut: TimeInterval = 0.20
    }

    static let quick: TimeInterval = Duration.quick
    static let normal: TimeInterval = Duration.normal
    static let panel: TimeInterval = Duration.panel
    static let scene: TimeInterval = Duration.scene
    static let fadeIn: TimeInterval = Duration.fadeIn
    static let fadeOut: TimeInterval = Duration.fadeOut
    static let hoverIn: TimeInterval = Duration.hoverIn
    static let hoverOut: TimeInterval = Duration.hoverOut

    /// 5-stop eased opacity ramp used by `.readerEdgeFade(top:bottom:)`.
    static let edgeFadeStops: [Double] = [0.0, 0.156, 0.5, 0.844, 1.0]

    // MARK: - Dual Spring Personalities (SwiftUI)

    /// Magnetic spring (`bounce: 0.25`) for spatial motion: position, size, scale,
    /// popovers, and rolling numbers. Returns `nil` when Reduce Motion is enabled.
    static func settle(_ duration: TimeInterval = panel, reduceMotion: Bool = false) -> Animation? {
        guard !reduceMotion else { return nil }
        return .spring(duration: duration, bounce: 0.25)
    }

    /// Critically damped spring (`bounce: 0`, zero overshoot) for opacity, color, tint,
    /// panel reveal, and in-place growth. Returns `nil` when Reduce Motion is enabled.
    static func glide(_ duration: TimeInterval = panel, reduceMotion: Bool = false) -> Animation? {
        guard !reduceMotion else { return nil }
        return .spring(duration: duration, bounce: 0)
    }

    /// Asymmetric hover spring: crisp `hoverIn` (90ms), soft `hoverOut` (200ms).
    /// Returns `nil` when Reduce Motion is enabled.
    static func hover(_ isHovering: Bool, reduceMotion: Bool = false) -> Animation? {
        glide(isHovering ? hoverIn : hoverOut, reduceMotion: reduceMotion)
    }

    /// Runs `body` inside `withAnimation` when `animation` is non-nil, or directly otherwise.
    @discardableResult
    static func perform<Result>(_ animation: Animation?, _ body: () throws -> Result) rethrows -> Result {
        if let animation {
            return try withAnimation(animation, body)
        }
        return try body()
    }

    // MARK: - AppKit / CoreAnimation Helpers

    /// Current system Reduce Motion preference for AppKit views and controllers.
    @MainActor
    static var systemReduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Crisp cubic ease-out timing function (`0.22, 1.0, 0.36, 1.0`).
    static func easeOutTimingFunction() -> CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
    }

    /// Standard ease-in-out timing function.
    static func easeInOutTimingFunction() -> CAMediaTimingFunction {
        CAMediaTimingFunction(name: .easeInEaseOut)
    }

    // MARK: - Micro-Interaction Helpers

    /// Width-clamped press scale (`PressSink`): `1 - min(0.012, 3 / max(width, 1))`.
    /// Produces a consistent ~3pt tactile sink without over-shrinking wide rows or buttons.
    static func pressScale(forWidth width: CGFloat) -> CGFloat {
        1.0 - min(0.012, 3.0 / max(width, 1.0))
    }
}

// MARK: - Critically Damped Lens-Pull Viewport Glide Math

/// Pure, unit-testable analytical math for critically damped lens-pull viewport glides.
///
/// Uses `k = focusSharpness * log(2) / duration` with analytical step:
/// - `x(t) = target + (lead + carry * t) * exp(-k * t)`
/// - `v(t) = (carry - k * (lead + carry * t)) * exp(-k * t)`
/// where `lead = from - target` and `carry = velocity + k * lead`.
struct ViewportGlideMath: Sendable {
    static let focusSharpness: Double = 7.0
    static let defaultDuration: TimeInterval = ReaderMotion.scene
    static let positionTolerance: Double = 0.25
    static let velocityTolerance: Double = 1.0

    /// Decay rate `k = focusSharpness * ln(2) / duration`.
    static func decayRate(
        duration: TimeInterval,
        focusSharpness: Double = focusSharpness
    ) -> Double {
        let safeDuration = max(duration, 1e-4)
        return focusSharpness * log(2.0) / safeDuration
    }

    /// Computes initial `(lead, carry)` coefficients for a 1D critically damped glide.
    static func coefficients(
        from: Double,
        to target: Double,
        velocity: Double,
        k: Double
    ) -> (lead: Double, carry: Double) {
        let lead = from - target
        let carry = velocity + k * lead
        return (lead, carry)
    }

    /// Evaluates analytical position and instantaneous velocity at `elapsed` seconds.
    static func step(
        target: Double,
        lead: Double,
        carry: Double,
        k: Double,
        elapsed: TimeInterval
    ) -> (position: Double, velocity: Double) {
        let t = max(0.0, elapsed)
        let decay = exp(-k * t)
        let poly = lead + carry * t
        let position = target + poly * decay
        let velocity = (carry - k * poly) * decay
        return (position, velocity)
    }
}

/// Interruptible, velocity-preserving 2D critically damped viewport glide.
///
/// Designed for smooth, zero-lurch jumps (outline, search, annotation click) that can be
/// retargeted mid-flight without velocity or position discontinuities.
struct CriticallyDampedGlide: Sendable, Equatable {
    private(set) var target: CGPoint = .zero
    private(set) var duration: TimeInterval = ViewportGlideMath.defaultDuration

    private var leadX: Double = 0
    private var carryX: Double = 0
    private var leadY: Double = 0
    private var carryY: Double = 0
    private var decayRate: Double = ViewportGlideMath.decayRate(duration: ViewportGlideMath.defaultDuration)
    private var isInstant: Bool = true

    init() {}

    init(
        from: CGPoint,
        to: CGPoint,
        velocity: CGPoint = .zero,
        duration: TimeInterval = ViewportGlideMath.defaultDuration
    ) {
        start(from: from, to: to, velocity: velocity, duration: duration)
    }

    /// Starts a critically damped glide from `from` to `to` with optional initial `velocity`.
    mutating func start(
        from: CGPoint,
        to: CGPoint,
        velocity: CGPoint = .zero,
        duration: TimeInterval = ViewportGlideMath.defaultDuration
    ) {
        self.target = to
        self.duration = max(0, duration)

        guard self.duration > 0 else {
            self.leadX = 0
            self.carryX = 0
            self.leadY = 0
            self.carryY = 0
            self.decayRate = 0
            self.isInstant = true
            return
        }

        let k = ViewportGlideMath.decayRate(duration: self.duration)
        let x = ViewportGlideMath.coefficients(from: Double(from.x), to: Double(to.x), velocity: Double(velocity.x), k: k)
        let y = ViewportGlideMath.coefficients(from: Double(from.y), to: Double(to.y), velocity: Double(velocity.y), k: k)

        self.decayRate = k
        self.leadX = x.lead
        self.carryX = x.carry
        self.leadY = y.lead
        self.carryY = y.carry
        self.isInstant = false
    }

    /// Retargets the glide mid-flight by sampling the current position and velocity at `elapsed`,
    /// then starting a new glide from `t = 0` toward `to` with that preserved velocity.
    ///
    /// Callers should reset their elapsed timer to `0` after calling `retarget`.
    mutating func retarget(
        to: CGPoint,
        at elapsed: TimeInterval,
        duration: TimeInterval? = nil
    ) {
        let current = sample(at: elapsed)
        start(
            from: current.point,
            to: to,
            velocity: current.velocity,
            duration: duration ?? self.duration
        )
    }

    /// Samples position, instantaneous velocity, and completion state at `elapsed` seconds.
    func sample(at elapsed: TimeInterval) -> (point: CGPoint, velocity: CGPoint, isFinished: Bool) {
        if isInstant {
            return (target, .zero, true)
        }

        let x = ViewportGlideMath.step(
            target: Double(target.x),
            lead: leadX,
            carry: carryX,
            k: decayRate,
            elapsed: elapsed
        )
        let y = ViewportGlideMath.step(
            target: Double(target.y),
            lead: leadY,
            carry: carryY,
            k: decayRate,
            elapsed: elapsed
        )

        let distance = hypot(x.position - Double(target.x), y.position - Double(target.y))
        let speed = hypot(x.velocity, y.velocity)

        if distance <= ViewportGlideMath.positionTolerance && speed <= ViewportGlideMath.velocityTolerance {
            return (target, .zero, true)
        }

        return (
            point: CGPoint(x: x.position, y: y.position),
            velocity: CGPoint(x: x.velocity, y: y.velocity),
            isFinished: false
        )
    }
}

// MARK: - SwiftUI Button Style & Edge Fade

/// Subtle width-clamped press sink over `ReaderMotion.quick` (90ms), respecting Reduce Motion.
struct PressSinkButtonStyle: ButtonStyle {
    var fixedWidth: CGFloat?

    init(fixedWidth: CGFloat? = nil) {
        self.fixedWidth = fixedWidth
    }

    func makeBody(configuration: Configuration) -> some View {
        PressSinkButtonBody(configuration: configuration, fixedWidth: fixedWidth)
    }
}

private struct PressSinkButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let fixedWidth: CGFloat?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var measuredWidth: CGFloat = 0

    private var effectiveWidth: CGFloat {
        fixedWidth ?? measuredWidth
    }

    private var scale: CGFloat {
        guard !reduceMotion, configuration.isPressed else { return 1.0 }
        return ReaderMotion.pressScale(forWidth: effectiveWidth)
    }

    var body: some View {
        configuration.label
            .scaleEffect(scale)
            .animation(
                ReaderMotion.glide(ReaderMotion.quick, reduceMotion: reduceMotion),
                value: configuration.isPressed
            )
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newWidth in
                if fixedWidth == nil {
                    measuredWidth = newWidth
                }
            }
    }
}

private struct ReaderEdgeFadeModifier: ViewModifier {
    let top: CGFloat
    let bottom: CGFloat

    private static let topGradientStops: [Gradient.Stop] = {
        let stops = ReaderMotion.edgeFadeStops
        let denom = Double(max(stops.count - 1, 1))
        return stops.enumerated().map { index, alpha in
            Gradient.Stop(color: Color.black.opacity(alpha), location: Double(index) / denom)
        }
    }()

    private static let bottomGradientStops: [Gradient.Stop] = {
        let stops = Array(ReaderMotion.edgeFadeStops.reversed())
        let denom = Double(max(stops.count - 1, 1))
        return stops.enumerated().map { index, alpha in
            Gradient.Stop(color: Color.black.opacity(alpha), location: Double(index) / denom)
        }
    }()

    func body(content: Content) -> some View {
        if top <= 0 && bottom <= 0 {
            content
        } else {
            content.mask {
                VStack(spacing: 0) {
                    if top > 0 {
                        LinearGradient(
                            stops: Self.topGradientStops,
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: top)
                    }
                    Color.black
                    if bottom > 0 {
                        LinearGradient(
                            stops: Self.bottomGradientStops,
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: bottom)
                    }
                }
            }
        }
    }
}

extension View {
    /// Applies NyaEdit's 5-stop eased edge fade (`{0, 0.156, 0.5, 0.844, 1}`) to the top
    /// and/or bottom edges of a scrollable view so content softens cleanly under floating chrome.
    func readerEdgeFade(top: CGFloat = 0, bottom: CGFloat = 0) -> some View {
        modifier(ReaderEdgeFadeModifier(top: top, bottom: bottom))
    }
}
