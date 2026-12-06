import AppKit
import QuartzCore
import SwiftUI
import Testing
@testable import AnnotView

struct ReaderMotionTests {
    @Test
    func durationScaleMatchesSpecification() {
        #expect(ReaderMotion.quick == 0.09)
        #expect(ReaderMotion.normal == 0.20)
        #expect(ReaderMotion.panel == 0.28)
        #expect(ReaderMotion.scene == 0.42)
        #expect(ReaderMotion.fadeIn == 0.065)
        #expect(ReaderMotion.fadeOut == 0.14)
        #expect(ReaderMotion.hoverIn == 0.09)
        #expect(ReaderMotion.hoverOut == 0.20)

        #expect(ReaderMotion.Duration.quick == ReaderMotion.quick)
        #expect(ReaderMotion.Duration.normal == ReaderMotion.normal)
        #expect(ReaderMotion.Duration.panel == ReaderMotion.panel)
        #expect(ReaderMotion.Duration.scene == ReaderMotion.scene)
        #expect(ReaderMotion.Duration.fadeIn == ReaderMotion.fadeIn)
        #expect(ReaderMotion.Duration.fadeOut == ReaderMotion.fadeOut)
        #expect(ReaderMotion.Duration.hoverIn == ReaderMotion.hoverIn)
        #expect(ReaderMotion.Duration.hoverOut == ReaderMotion.hoverOut)
        #expect(ReaderMotion.edgeFadeStops == [0.0, 0.156, 0.5, 0.844, 1.0])
    }

    @Test
    func reduceMotionReturnsNilForSpringAnimations() {
        #expect(ReaderMotion.settle(reduceMotion: true) == nil)
        #expect(ReaderMotion.settle(ReaderMotion.quick, reduceMotion: true) == nil)
        #expect(ReaderMotion.glide(reduceMotion: true) == nil)
        #expect(ReaderMotion.glide(ReaderMotion.scene, reduceMotion: true) == nil)
        #expect(ReaderMotion.hover(true, reduceMotion: true) == nil)
        #expect(ReaderMotion.hover(false, reduceMotion: true) == nil)

        let settle = ReaderMotion.settle(ReaderMotion.panel, reduceMotion: false)
        let glide = ReaderMotion.glide(ReaderMotion.panel, reduceMotion: false)
        let hoverIn = ReaderMotion.hover(true, reduceMotion: false)
        let hoverOut = ReaderMotion.hover(false, reduceMotion: false)

        #expect(settle != nil)
        #expect(glide != nil)
        #expect(hoverIn != nil)
        #expect(hoverOut != nil)
        #expect(settle != glide)
        #expect(hoverIn != hoverOut)
    }

    @Test @MainActor
    func performExecutesBodyWithAndWithoutAnimation() {
        var count = 0
        ReaderMotion.perform(nil) {
            count += 1
        }
        ReaderMotion.perform(ReaderMotion.glide(ReaderMotion.quick)) {
            count += 2
        }
        let value = ReaderMotion.perform(nil) { 42 }
        #expect(count == 3)
        #expect(value == 42)
    }

    @Test @MainActor
    func appKitHelpersProvideExpectedTimingFunctionsAndReduceMotion() {
        let easeOut = ReaderMotion.easeOutTimingFunction()
        var p1: [Float] = [0, 0]
        var p2: [Float] = [0, 0]
        easeOut.getControlPoint(at: 1, values: &p1)
        easeOut.getControlPoint(at: 2, values: &p2)
        #expect(abs(p1[0] - 0.22) < 1e-4)
        #expect(abs(p1[1] - 1.0) < 1e-4)
        #expect(abs(p2[0] - 0.36) < 1e-4)
        #expect(abs(p2[1] - 1.0) < 1e-4)

        let easeInOut = ReaderMotion.easeInOutTimingFunction()
        var io1: [Float] = [0, 0]
        easeInOut.getControlPoint(at: 1, values: &io1)
        #expect(io1[0] > 0 && io1[0] < 1)

        #expect(ReaderMotion.systemReduceMotion == NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    @Test
    func pressScaleClampsProperlyForSmallAndLargeWidths() {
        let minScale: CGFloat = 1.0 - 0.012
        #expect(abs(ReaderMotion.pressScale(forWidth: -10) - minScale) < 1e-9)
        #expect(abs(ReaderMotion.pressScale(forWidth: 0) - minScale) < 1e-9)
        #expect(abs(ReaderMotion.pressScale(forWidth: 1) - minScale) < 1e-9)
        #expect(abs(ReaderMotion.pressScale(forWidth: 28) - minScale) < 1e-9)
        #expect(abs(ReaderMotion.pressScale(forWidth: 250) - minScale) < 1e-9)

        let scale600 = ReaderMotion.pressScale(forWidth: 600)
        #expect(abs(scale600 - 0.995) < 1e-9)

        let scale1000 = ReaderMotion.pressScale(forWidth: 1000)
        #expect(abs(scale1000 - 0.997) < 1e-9)
        #expect(scale1000 > scale600)
        #expect(scale1000 < 1.0)
    }

    @Test
    func criticallyDampedGlideConvergesMonotonicallyWithoutOvershoot() {
        let start = CGPoint(x: 10, y: 20)
        let target = CGPoint(x: 210, y: 1220)
        var glide = CriticallyDampedGlide()
        glide.start(from: start, to: target, duration: 0.42)

        let t0 = glide.sample(at: 0)
        #expect(abs(t0.point.x - start.x) < 1e-6)
        #expect(abs(t0.point.y - start.y) < 1e-6)
        #expect(abs(t0.velocity.x) < 1e-6)
        #expect(abs(t0.velocity.y) < 1e-6)
        #expect(!t0.isFinished)

        var previous = t0.point
        var finishedAt: TimeInterval?

        for step in 1...300 {
            let t = Double(step) * (1.0 / 120.0)
            let sample = glide.sample(at: t)
            #expect(sample.point.x >= previous.x - 1e-9)
            #expect(sample.point.y >= previous.y - 1e-9)
            #expect(sample.point.x <= target.x + 1e-9)
            #expect(sample.point.y <= target.y + 1e-9)
            previous = sample.point
            if sample.isFinished {
                finishedAt = t
                #expect(sample.point == target)
                #expect(sample.velocity == .zero)
                break
            }
        }

        #expect(finishedAt != nil)
        let afterDone = glide.sample(at: 2.5)
        #expect(afterDone.isFinished)
        #expect(afterDone.point == target)
        #expect(afterDone.velocity == .zero)
    }

    @Test
    func criticallyDampedGlideZeroDurationFinishesImmediately() {
        var glide = CriticallyDampedGlide()
        let target = CGPoint(x: 50, y: 400)
        glide.start(from: .zero, to: target, duration: 0)

        let sample = glide.sample(at: 0)
        #expect(sample.isFinished)
        #expect(sample.point == target)
        #expect(sample.velocity == .zero)
    }

    @Test
    func criticallyDampedGlideRetargetPreservesPositionAndVelocity() {
        var glide = CriticallyDampedGlide()
        glide.start(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 100, y: 1000), duration: 0.42)

        let retargetTime: TimeInterval = 0.12
        let before = glide.sample(at: retargetTime)
        #expect(!before.isFinished)
        #expect(before.velocity.y > 500)

        // Retarget further ahead and verify zero discontinuity in position and velocity.
        let secondTarget = CGPoint(x: 200, y: 2400)
        glide.retarget(to: secondTarget, at: retargetTime)
        let after = glide.sample(at: 0)

        #expect(abs(after.point.x - before.point.x) < 1e-6)
        #expect(abs(after.point.y - before.point.y) < 1e-6)
        #expect(abs(after.velocity.x - before.velocity.x) < 1e-6)
        #expect(abs(after.velocity.y - before.velocity.y) < 1e-6)
        #expect(!after.isFinished)

        // Verify smooth continuation immediately after retarget (1ms step matches velocity).
        let dt = 0.001
        let next = glide.sample(at: dt)
        let empiricalVelY = (next.point.y - after.point.y) / dt
        #expect(abs(empiricalVelY - before.velocity.y) / abs(before.velocity.y) < 0.05)

        // Retarget in the reverse direction mid-flight and confirm smooth velocity preservation
        // followed by clean convergence to the reversed target.
        let reverseTime: TimeInterval = 0.10
        let beforeReverse = glide.sample(at: reverseTime)
        let reverseTarget = CGPoint(x: 0, y: 100)
        glide.retarget(to: reverseTarget, at: reverseTime, duration: 0.36)

        let afterReverse = glide.sample(at: 0)
        #expect(abs(afterReverse.point.x - beforeReverse.point.x) < 1e-6)
        #expect(abs(afterReverse.point.y - beforeReverse.point.y) < 1e-6)
        #expect(abs(afterReverse.velocity.x - beforeReverse.velocity.x) < 1e-6)
        #expect(abs(afterReverse.velocity.y - beforeReverse.velocity.y) < 1e-6)

        let settled = glide.sample(at: 2.0)
        #expect(settled.isFinished)
        #expect(settled.point == reverseTarget)
        #expect(settled.velocity == .zero)
    }

    @Test
    func viewportGlideMathDecayRateMatchesFormula() {
        let duration: TimeInterval = 0.42
        let expectedK = 7.0 * log(2.0) / duration
        #expect(abs(ViewportGlideMath.decayRate(duration: duration) - expectedK) < 1e-12)
        #expect(abs(ViewportGlideMath.deadline(for: duration) - duration * 1.5) < 1e-12)
    }

    @Test
    func criticallyDampedGlideFinishesByHardDeadlineEvenForLargeJump() {
        var glide = CriticallyDampedGlide()
        let target = CGPoint(x: 0, y: 10_000)
        glide.start(from: .zero, to: target, duration: ReaderMotion.panel)

        let beforeDeadline = glide.sample(at: ReaderMotion.panel * 0.5)
        #expect(!beforeDeadline.isFinished)

        let atDeadline = glide.sample(at: ViewportGlideMath.deadline(for: ReaderMotion.panel))
        #expect(atDeadline.isFinished)
        #expect(atDeadline.point == target)
        #expect(atDeadline.velocity == .zero)
    }

    @Test
    func springValueConvergesWithoutOvershootAndPreservesVelocityOnRetarget() {
        let freq = ReaderMotion.settleFrequency(for: ReaderMotion.normal)
        var spring = SpringValue(value: 0, now: 0)
        spring.step(target: 100, now: 0, frequency: freq)

        var previous = 0.0
        for step in 1...8 {
            let t = Double(step) * (1.0 / 120.0)
            let value = spring.step(target: 100, now: t, frequency: freq)
            #expect(value >= previous - 1e-9)
            #expect(value <= 100.0 + 1e-6)
            previous = value
        }
        let velocityBeforeRetarget = spring.velocity
        #expect(velocityBeforeRetarget > 0)

        // Retarget mid-flight: velocity must carry over without resetting to zero.
        let retargetTime = 8.0 / 120.0
        _ = spring.step(target: 220, now: retargetTime, frequency: freq)
        #expect(abs(spring.velocity - velocityBeforeRetarget) < 1e-9)

        // Settle well past duration.
        let settled = spring.step(target: 220, now: retargetTime + 2.0, frequency: freq)
        #expect(settled == 220)
        #expect(!spring.isMoving)

        // Unit spring uses 100x finer stopping thresholds.
        var unit = SpringValue(value: 0, now: 0, isUnit: true)
        unit.step(target: 1.0, now: 0, frequency: freq)
        let midUnit = unit.step(target: 1.0, now: 0.05, frequency: freq)
        #expect(midUnit > 0.1 && midUnit < 0.99)
        #expect(unit.isMoving)
    }

    @Test
    func asymmetricFadeArrivesFastReleasesSoftlyAndReversesMidFlight() {
        var fade = AsymmetricFade(initial: 0, now: 0)
        // Start fade-in at t = 0 (65ms duration).
        #expect(fade.step(visible: true, now: 0, animate: true) == 0)
        let midIn = fade.step(visible: true, now: ReaderMotion.fadeIn / 2.0, animate: true)
        // Cubic ease-out at t=0.5 is 1 - 0.5^3 = 0.875.
        #expect(abs(midIn - 0.875) < 1e-6)
        let doneIn = fade.step(visible: true, now: ReaderMotion.fadeIn, animate: true)
        #expect(doneIn == 1.0)
        #expect(!fade.isMoving)

        // Start fade-out at t = 1.0 (140ms duration).
        #expect(fade.step(visible: false, now: 1.0, animate: true) == 1.0)
        let midOut = fade.step(visible: false, now: 1.0 + ReaderMotion.fadeOut / 2.0, animate: true)
        #expect(abs(midOut - 0.125) < 1e-6)

        // Reverse back to visible mid-fade without snapping to 0 or 1.
        let reversedStart = fade.step(visible: true, now: 1.0 + ReaderMotion.fadeOut / 2.0, animate: true)
        #expect(abs(reversedStart - midOut) < 1e-6)
        let reversedDone = fade.step(visible: true, now: 1.0 + ReaderMotion.fadeOut / 2.0 + ReaderMotion.fadeIn, animate: true)
        #expect(reversedDone == 1.0)

        // Unanimated snap.
        let snapped = fade.step(visible: false, now: 2.0, animate: false)
        #expect(snapped == 0.0)
        #expect(fade.isGone)
    }

    @Test
    func wheelScrollSpringGlidesNotchesAndSumsToExactDelta() {
        var wheel = WheelScrollSpring()
        wheel.turn(dx: 0, dy: 120, at: 0)
        #expect(wheel.isMoving)

        var totalY: CGFloat = 0
        var steps = 0
        var t = 0.0
        while wheel.isMoving && steps < 300 {
            t += 1.0 / 120.0
            let res = wheel.step(at: t, animate: true)
            #expect(res.delta.y >= -1e-6)
            totalY += res.delta.y
            steps += 1
        }
        #expect(!wheel.isMoving)
        #expect(steps > 3)
        #expect(abs(totalY - 120.0) < 0.5)

        // Instant flush when animate == false (Reduce Motion).
        wheel.turn(dx: -40, dy: 80, at: 5.0)
        let instant = wheel.step(at: 5.0, animate: false)
        #expect(!instant.isMoving)
        #expect(abs(instant.delta.x + 40) < 1e-6)
        #expect(abs(instant.delta.y - 80) < 1e-6)
    }

    @Test
    func easingCurvesAndCASpringFactoriesMatchIncipitSpec() {
        #expect(ReaderMotion.smoothstep(0) == 0)
        #expect(ReaderMotion.smoothstep(0.5) == 0.5)
        #expect(ReaderMotion.smoothstep(1) == 1)

        #expect(ReaderMotion.glideEase(0) == 0)
        #expect(abs(ReaderMotion.glideEase(0.5) - 0.875) < 1e-9)
        #expect(ReaderMotion.glideEase(1) == 1)

        #expect(ReaderMotion.settleEase(0) == 0)
        #expect(ReaderMotion.settleEase(0.7) > 1.0) // subtle overshoot before landing at 1
        #expect(ReaderMotion.settleEase(1) == 1)

        let glideSpring = ReaderMotion.criticallyDampedSpringAnimation(keyPath: "opacity", duration: ReaderMotion.normal)
        let expectedCriticalDamping = 2.0 * sqrt(Double(glideSpring.stiffness))
        #expect(abs(Double(glideSpring.damping) - expectedCriticalDamping) < 1e-4)

        let settleSpring = ReaderMotion.settleSpringAnimation(keyPath: "transform", duration: ReaderMotion.normal)
        let expectedSettleDamping = 2.0 * 0.75 * sqrt(Double(settleSpring.stiffness))
        #expect(abs(Double(settleSpring.damping) - expectedSettleDamping) < 1e-4)
    }
}
