import AppKit
import PDFKit
import QuartzCore
import Testing
@testable import AnnotView

@Suite("Canvas Smooth Motion Tests")
struct CanvasSmoothMotionTests {
    // MARK: - Helpers

    private static func makeSyntheticPDFData(pageCount: Int, textPerPage: (Int) -> String) -> Data {
        let data = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            return Data()
        }
        let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
        for idx in 0..<pageCount {
            ctx.beginPDFPage(nil)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: CGColor(gray: 0, alpha: 1),
            ]
            let attrStr = NSAttributedString(string: textPerPage(idx), attributes: attrs)
            let line = CTLineCreateWithAttributedString(attrStr)
            ctx.textPosition = CGPoint(x: 72, y: 700)
            CTLineDraw(line, ctx)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return data as Data
    }

    @MainActor
    private static func makePDFView(pageCount: Int = 12) throws -> (AnnotationPDFView, PDFDocument) {
        let data = makeSyntheticPDFData(pageCount: pageCount) { idx in
            "Page\(idx + 1)Target Smooth motion test text on page \(idx + 1)"
        }
        let doc = try #require(PDFDocument(data: data))
        let view = AnnotationPDFView(frame: CGRect(x: 0, y: 0, width: 640, height: 480))
        view.autoScales = false
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displaysPageBreaks = true
        view.document = doc
        view.scaleFactor = 1.0
        view.layoutDocumentView()
        view.layoutSubtreeIfNeeded()
        return (view, doc)
    }

    // MARK: - Viewport Glide Math & Long-Distance Sanity

    @Test @MainActor
    func longDistanceSanityPrepositionsBeyondFourViewportHeights() {
        let viewportHeight: CGFloat = 500
        let start = CGPoint(x: 0, y: 0)

        // Nearby jump (<= 4x viewportHeight): keep exact start.
        let nearTarget = CGPoint(x: 0, y: 1_500)
        #expect(
            AnnotationPDFView.adjustedGlideStart(
                from: start,
                to: nearTarget,
                viewportHeight: viewportHeight
            ) == start
        )

        // Very far jump (> 4x viewportHeight): pre-position to 2.5x viewportHeight from target.
        let farTarget = CGPoint(x: 0, y: 50_000)
        let adjusted = AnnotationPDFView.adjustedGlideStart(
            from: start,
            to: farTarget,
            viewportHeight: viewportHeight
        )
        let remainingDistance = hypot(farTarget.x - adjusted.x, farTarget.y - adjusted.y)
        #expect(abs(remainingDistance - viewportHeight * 2.5) < 0.5)
        #expect(adjusted.y < farTarget.y)
    }

    // MARK: - Interruptible Lens-Pull Viewport Glide

    @Test @MainActor
    func centerAnnotationGlidesSmoothlyAndFiresCompletionWhenSettled() throws {
        let (view, doc) = try Self.makePDFView(pageCount: 6)
        view.reduceMotionOverride = false
        let targetPage = try #require(doc.page(at: 3))
        let annotation = Annotation(
            kind: .note,
            pageIndex: 3,
            bounds: CGRect(x: 120, y: 400, width: 20, height: 20),
            contents: "Glide target"
        )

        var completionCount = 0
        let startTime = CACurrentMediaTime()
        view.center(annotation: annotation, on: targetPage) {
            completionCount += 1
        }

        #expect(view.isViewportGlideActive == true)
        #expect(completionCount == 0)

        // Step mid-flight: still active, completion not yet fired.
        view.stepViewportGlide(at: startTime + 0.08)
        #expect(view.isViewportGlideActive == true)
        #expect(completionCount == 0)

        // Step past settle time: glide finishes and fires completion exactly once.
        view.stepViewportGlide(at: startTime + 2.0)
        #expect(view.isViewportGlideActive == false)
        #expect(completionCount == 1)
    }

    @Test @MainActor
    func centerAnnotationSnapsImmediatelyUnderReduceMotion() throws {
        let (view, doc) = try Self.makePDFView(pageCount: 6)
        view.reduceMotionOverride = true
        let targetPage = try #require(doc.page(at: 4))
        let annotation = Annotation(
            kind: .note,
            pageIndex: 4,
            bounds: CGRect(x: 120, y: 400, width: 20, height: 20),
            contents: "Reduce motion target"
        )

        var completionCount = 0
        view.center(annotation: annotation, on: targetPage) {
            completionCount += 1
        }

        #expect(view.isViewportGlideActive == false)
        #expect(completionCount == 1)
    }

    @Test @MainActor
    func rapidRetargetSupersedesPreviousCompletionAndReachesNewTarget() throws {
        let (view, doc) = try Self.makePDFView(pageCount: 8)
        view.reduceMotionOverride = false
        let page2 = try #require(doc.page(at: 2))
        let page4 = try #require(doc.page(at: 4))

        let first = Annotation(kind: .note, pageIndex: 2, bounds: CGRect(x: 100, y: 500, width: 20, height: 20))
        let second = Annotation(kind: .note, pageIndex: 4, bounds: CGRect(x: 100, y: 300, width: 20, height: 20))

        var firstCompleted = 0
        var secondCompleted = 0

        let t0 = CACurrentMediaTime()
        view.center(annotation: first, on: page2) { firstCompleted += 1 }
        let firstTarget = try #require(view.viewportGlideTarget)

        view.stepViewportGlide(at: t0 + 0.05)
        #expect(view.isViewportGlideActive == true)

        // Retarget mid-glide to a second annotation.
        view.center(annotation: second, on: page4) { secondCompleted += 1 }
        let secondTarget = try #require(view.viewportGlideTarget)
        #expect(secondTarget != firstTarget)
        #expect(view.isViewportGlideActive == true)

        // Settle the retargeted glide.
        view.stepViewportGlide(at: CACurrentMediaTime() + 2.0)
        #expect(view.isViewportGlideActive == false)
        #expect(firstCompleted == 0)
        #expect(secondCompleted == 1)
    }

    @Test @MainActor
    func userInputCancelsActiveViewportGlideWithoutFiringStaleCompletion() throws {
        let (view, doc) = try Self.makePDFView(pageCount: 6)
        view.reduceMotionOverride = false
        let targetPage = try #require(doc.page(at: 3))

        var completed = false
        view.glideToPageTop(targetPage) {
            completed = true
        }
        #expect(view.isViewportGlideActive == true)

        let dragEvent = try #require(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: CGPoint(x: 100, y: 100),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        view.mouseDragged(with: dragEvent)

        #expect(view.isViewportGlideActive == false)
        #expect(completed == false)
    }

    @Test @MainActor
    func focusSearchSelectionGlidesAndSetsCurrentSelection() throws {
        let (view, doc) = try Self.makePDFView(pageCount: 6)
        view.reduceMotionOverride = false
        let match = try #require(doc.findString("Page5Target", withOptions: []).first)

        view.focus(searchSelection: match)
        #expect(view.currentSelection?.string == match.string)
        #expect(view.isViewportGlideActive == true)

        view.stepViewportGlide(at: CACurrentMediaTime() + 2.0)
        #expect(view.isViewportGlideActive == false)
    }

    // MARK: - Smooth Animated Zoom

    @Test @MainActor
    func animatedZoomInterpolatesAndCompoundsRapidTaps() throws {
        let (view, _) = try Self.makePDFView(pageCount: 2)
        view.reduceMotionOverride = false
        view.scaleFactor = 1.0

        let t0 = CACurrentMediaTime()
        view.animatedZoomIn()
        #expect(view.isZoomAnimationActive == true)
        let firstTarget = try #require(view.targetZoomScaleFactor)
        #expect(abs(firstTarget - 1.25) < 0.01)

        // Rapid second zoom-in mid-flight compounds on the target scale.
        view.stepZoomAnimation(at: t0 + 0.05)
        let midScale = view.scaleFactor
        #expect(midScale > 1.0 && midScale < firstTarget)

        view.animatedZoomIn()
        let secondTarget = try #require(view.targetZoomScaleFactor)
        #expect(abs(secondTarget - 1.25 * 1.25) < 0.01)

        // Settle zoom animation.
        view.stepZoomAnimation(at: CACurrentMediaTime() + 1.0)
        #expect(view.isZoomAnimationActive == false)
        #expect(abs(view.scaleFactor - secondTarget) < 0.01)
    }

    @Test @MainActor
    func animatedZoomSnapsImmediatelyUnderReduceMotion() throws {
        let (view, _) = try Self.makePDFView(pageCount: 2)
        view.reduceMotionOverride = true
        view.scaleFactor = 1.0

        view.animatedZoomIn()
        #expect(view.isZoomAnimationActive == false)
        #expect(abs(view.scaleFactor - 1.25) < 0.01)

        view.animatedZoomActualSize()
        #expect(view.isZoomAnimationActive == false)
        #expect(abs(view.scaleFactor - 1.0) < 0.01)

        view.animatedZoomFitWidth()
        #expect(view.isZoomAnimationActive == false)
        #expect(view.scaleFactor > 0)
    }

    // MARK: - Focus Halo & Transient Highlight Choreography

    @Test @MainActor
    func focusHaloUsesAnchorBoundsAndTwoPhaseKeyframeAnimation() throws {
        let (view, doc) = try Self.makePDFView(pageCount: 1)
        let page = try #require(doc.page(at: 0))

        // Highlight whose quadPoints occupy a different region than raw bounds.
        let quadRect = CGRect(x: 200, y: 500, width: 120, height: 20)
        let annotation = Annotation(
            kind: .highlight,
            pageIndex: 0,
            bounds: CGRect(x: 10, y: 10, width: 40, height: 40),
            quadPoints: [
                CGPoint(x: quadRect.minX, y: quadRect.maxY),
                CGPoint(x: quadRect.maxX, y: quadRect.maxY),
                CGPoint(x: quadRect.minX, y: quadRect.minY),
                CGPoint(x: quadRect.maxX, y: quadRect.minY),
            ],
            color: .yellow
        )

        let haloRect = try #require(view.focusHaloRect(for: annotation, on: page))
        let anchorViewRect = view.convert(AnnotationOverlayRenderer.anchorBounds(for: annotation), from: page)
        let docView = try #require(view.documentView)
        let expectedCenter = docView.convert(anchorViewRect, from: view)
        #expect(abs(haloRect.midX - expectedCenter.midX) < 1.0)
        #expect(abs(haloRect.midY - expectedCenter.midY) < 1.0)

        let group = AnnotationPDFView.makeFocusHaloAnimationGroup()
        #expect(abs(group.duration - (ReaderMotion.fadeIn + ReaderMotion.scene)) < 0.001)
        let animations = try #require(group.animations)
        let opacityAnim = try #require(animations.compactMap { $0 as? CAKeyframeAnimation }.first { $0.keyPath == "opacity" })
        let scaleAnim = try #require(animations.compactMap { $0 as? CAKeyframeAnimation }.first { $0.keyPath == "transform.scale" })

        let opacityValues = try #require(opacityAnim.values as? [Double])
        #expect(opacityValues == [0.0, 0.95, 0.0])

        let scaleValues = try #require(scaleAnim.values as? [Double])
        #expect(scaleValues.first == 0.96)
        #expect(scaleValues.last == 1.05)

        let keyTimes = try #require(opacityAnim.keyTimes?.map(\.doubleValue))
        #expect(keyTimes.count == 3)
        let expectedAttackKeyTime = ReaderMotion.fadeIn / (ReaderMotion.fadeIn + ReaderMotion.scene)
        #expect(abs(keyTimes[1] - expectedAttackKeyTime) < 0.001)
    }

    @Test @MainActor
    func transientHighlightFadesOutSmoothlyOverFadeOutDuration() async throws {
        var recordedOpacities: [CGFloat] = []
        let controller = AnnotationInteractionController(
            onHoveredAnnotationChanged: { _ in },
            onTransientAnnotationChanged: { _ in },
            onTransientOpacityChanged: { opacity in
                recordedOpacities.append(opacity)
            }
        )
        #expect(controller.transientFadeOutDuration == ReaderMotion.fadeOut)
        controller.reduceMotionOverride = false
        controller.transientHoldDuration = .milliseconds(10)
        controller.transientFadeFrameInterval = .milliseconds(1)

        // Deterministic monotonic clock: advances by 35ms per sample (4 steps across 140ms)
        // so parallel MainActor contention can never collapse the fade into a single tick.
        var syntheticNow: TimeInterval = 100.0
        var hasCapturedStart = false
        controller.currentTime = {
            if !hasCapturedStart {
                hasCapturedStart = true
                return syntheticNow
            }
            syntheticNow += ReaderMotion.fadeOut / 4.0
            return syntheticNow
        }

        let highlight = Annotation(
            kind: .highlight,
            pageIndex: 0,
            bounds: CGRect(x: 50, y: 50, width: 100, height: 18),
            quadPoints: [
                CGPoint(x: 50, y: 68),
                CGPoint(x: 150, y: 68),
                CGPoint(x: 50, y: 50),
                CGPoint(x: 150, y: 50),
            ],
            color: .yellow
        )

        controller.flash(highlight)
        #expect(controller.transientAnnotationID == highlight.id)
        #expect(controller.transientOpacity == 1.0)

        let deadline = ContinuousClock.now + .seconds(2)
        while controller.transientAnnotationID != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(controller.transientAnnotationID == nil)
        #expect(controller.transientOpacity == 0)
        // Must emit monotonically decreasing intermediate opacity steps rather than a hard 1 -> 0 blink.
        let intermediateSteps = recordedOpacities.filter { $0 > 0.01 && $0 < 0.99 }
        #expect(intermediateSteps.count == 3)
        #expect(intermediateSteps == intermediateSteps.sorted(by: >))
    }

    @Test @MainActor
    func transientHighlightAlphaInvalidationIsPageScoped() throws {
        let (view, doc) = try Self.makePDFView(pageCount: 2)
        let page0 = try #require(doc.page(at: 0))
        let page1 = try #require(doc.page(at: 1))

        let annot0 = Annotation(kind: .highlight, pageIndex: 0, bounds: CGRect(x: 20, y: 20, width: 80, height: 16), color: .yellow)
        let annot1 = Annotation(kind: .highlight, pageIndex: 1, bounds: CGRect(x: 20, y: 20, width: 80, height: 16), color: .yellow)

        let overlay0 = AnnotationPageOverlayView(
            pdfView: view,
            page: page0,
            pageIndex: 0,
            annotations: [annot0],
            hoveredAnnotationID: nil,
            transientAnnotationID: annot0.id,
            selectedAnnotationID: nil,
            transientHighlightAlpha: 1.0
        )
        let overlay1 = AnnotationPageOverlayView(
            pdfView: view,
            page: page1,
            pageIndex: 1,
            annotations: [annot1],
            hoveredAnnotationID: nil,
            transientAnnotationID: annot0.id,
            selectedAnnotationID: nil,
            transientHighlightAlpha: 1.0
        )

        #expect(overlay0.displayInvalidationCount == 0)
        #expect(overlay1.displayInvalidationCount == 0)

        overlay0.transientHighlightAlpha = 0.5
        overlay1.transientHighlightAlpha = 0.5

        #expect(overlay0.displayInvalidationCount == 1)
        #expect(overlay1.displayInvalidationCount == 0)
    }
}
