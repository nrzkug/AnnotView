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

    @Test @MainActor
    func escapeCancelsAnnotationNavigationBeforePresentation() throws {
        let (view, document) = try Self.makePDFView()
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        view.reduceMotionOverride = false
        let page = try #require(document.page(at: 8))
        let note = Annotation(kind: .note, pageIndex: 8, bounds: CGRect(x: 150, y: 500, width: 20, height: 20))
        var presented = false
        view.center(annotation: note, on: page) { presented = true }
        #expect(view.isViewportGlideActive)
        #expect(view.handleAnnotationEscape(in: window))
        view.stepViewportGlide(at: CACurrentMediaTime() + 5)
        #expect(!view.isViewportGlideActive)
        #expect(!presented)
        #expect(!view.handleAnnotationEscape(in: window))
    }

    // MARK: - Viewport Glide Math & Long-Distance Sanity

    @Test @MainActor
    func longDistanceSanityPrepositionsBeyondDirectGlideThreshold() {
        let viewportHeight: CGFloat = 500
        let start = CGPoint(x: 0, y: 0)

        // Nearby jump (<= 1.6x viewportHeight): keep exact start.
        let nearTarget = CGPoint(x: 0, y: 700)
        #expect(
            AnnotationPDFView.adjustedGlideStart(
                from: start,
                to: nearTarget,
                viewportHeight: viewportHeight
            ) == start
        )

        // Far jump (> 1.6x viewportHeight): pre-position to 0.85x viewportHeight from target
        // so PDFKit only traverses at most one adjacent page during the glide.
        let farTarget = CGPoint(x: 0, y: 50_000)
        let adjusted = AnnotationPDFView.adjustedGlideStart(
            from: start,
            to: farTarget,
            viewportHeight: viewportHeight
        )
        let remainingDistance = hypot(farTarget.x - adjusted.x, farTarget.y - adjusted.y)
        #expect(abs(remainingDistance - viewportHeight * AnnotationPDFView.farJumpApproachMultiplier) < 0.5)
        #expect(adjusted.y < farTarget.y)
    }

    @Test @MainActor
    func farJumpPreparesDestinationPageBeforeGliding() throws {
        let pageCount = PDFKitDocumentBuilder.eagerPreparePageLimit + 6
        let (view, doc) = try Self.makePDFView(pageCount: pageCount)
        view.reduceMotionOverride = false
        let farIndex = PDFKitDocumentBuilder.eagerPreparePageLimit + 4
        let farPage = try #require(doc.page(at: farIndex))
        #expect(farPage.displaysAnnotations == true)

        let annotation = Annotation(
            kind: .note,
            pageIndex: farIndex,
            bounds: CGRect(x: 120, y: 400, width: 20, height: 20),
            contents: "Far page note"
        )
        view.center(annotation: annotation, on: farPage)

        #expect(farPage.displaysAnnotations == false)
        view.cancelViewportGlide()
    }

    @Test @MainActor
    func farJumpPastEagerLimitWithStickyNotesNeverCrashesInBackgroundExtraction() async throws {
        let pageCount = PDFKitDocumentBuilder.eagerPreparePageLimit + 6
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sticky-far-jump-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }

        let rawData = Self.makeSyntheticPDFData(pageCount: pageCount) { idx in
            "Page \(idx + 1) body text for background sticky note extraction safety."
        }
        try rawData.write(to: url)

        let writer = SwiftPDFAnnotationWriter()
        let farIndex = PDFKitDocumentBuilder.eagerPreparePageLimit + 4
        try await writer.perform([
            .createNote(
                location: PDFPagePoint(pageIndex: farIndex, point: CGPoint(x: 120, y: 640)),
                contents: "Sticky note on far page \(farIndex + 1)",
                author: "Reviewer",
                color: .yellow,
                createdAt: Date()
            )
        ], in: url)

        let doc = AnnotPDFDocument()
        doc.fileURL = url
        await doc.documentManager.open(url: url)
        let wc = AnnotDocumentWindowController(document: doc)
        let win = try #require(wc.window)
        win.setFrame(NSRect(x: 0, y: 0, width: 1200, height: 800), display: true)
        win.makeKeyAndOrderFront(nil)
        defer { doc.close(); win.close() }

        // Jumping past eagerPreparePageLimit triggers PDFKit's background textExtractionQueue
        // to lazily load Sticky Note annotations and read PDFView.document off the main thread.
        doc.documentManager.navigateToPage(farIndex)
        try await Task.sleep(for: .milliseconds(350))
        #expect(doc.documentManager.selectedPageIndex == farIndex)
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
    func cancelViewportGlideFiresCancellationCallback() throws {
        let (view, doc) = try Self.makePDFView(pageCount: 6)
        view.reduceMotionOverride = false
        let targetPage = try #require(doc.page(at: 3))

        var cancelledCount = 0
        view.onViewportGlideCancelled = {
            cancelledCount += 1
        }

        view.glideToPageTop(targetPage)
        #expect(view.isViewportGlideActive == true)

        view.cancelViewportGlide()
        #expect(view.isViewportGlideActive == false)
        #expect(cancelledCount == 1)

        // Calling cancel again when no glide is active should not re-fire.
        view.cancelViewportGlide()
        #expect(cancelledCount == 1)
    }

    @Test @MainActor
    func cancelZoomAnimationRemovesGPUZoomAnimationUnconditionally() throws {
        let (view, _) = try Self.makePDFView(pageCount: 4)
        view.reduceMotionOverride = false
        view.scaleFactor = 1.0

        view.animatedZoomIn()
        #expect(view.isZoomAnimationActive == false)

        let clipLayer = view.documentView?.enclosingScrollView?.contentView.layer
        #expect(clipLayer?.animation(forKey: "annotview.gpuZoom") != nil)

        view.cancelZoomAnimation()
        #expect(clipLayer?.animation(forKey: "annotview.gpuZoom") == nil)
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
    func animatedZoomCommitsTargetScaleOnceAndCompoundsRapidTaps() throws {
        let (view, _) = try Self.makePDFView(pageCount: 2)
        view.reduceMotionOverride = false
        view.scaleFactor = 1.0

        view.animatedZoomIn()
        #expect(abs(view.scaleFactor - 1.25) < 0.01)

        // Rapid second zoom-in compounds cleanly on the committed scale.
        view.animatedZoomIn()
        #expect(abs(view.scaleFactor - 1.25 * 1.25) < 0.01)

        // GPU zoom never leaves a CPU per-frame zoom timer running.
        #expect(view.isZoomAnimationActive == false)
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

    // MARK: - Transient Highlight Choreography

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

        let deadline = ContinuousClock.now + .seconds(5)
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

    // MARK: - Incipit Mouse-Wheel Gliding, Continuous GPU Zoom & Asymmetric Overlay Fades

    @Test @MainActor
    func discreteMouseWheelScrollGlidesSmoothlyAndSnapsUnderReduceMotion() throws {
        let (view, _) = try Self.makePDFView(pageCount: 6)
        view.reduceMotionOverride = false
        let clipView = try #require(view.documentView?.enclosingScrollView?.contentView)

        // Start from a mid-document origin so positive and negative deltas both have room.
        let baseOrigin = clipView.constrainBoundsRect(
            NSRect(origin: CGPoint(x: 0, y: 800), size: clipView.bounds.size)
        ).origin
        clipView.setBoundsOrigin(baseOrigin)

        let t0 = CACurrentMediaTime()
        view.enqueueDiscreteWheelDelta(dx: 0, dy: 160, at: t0)
        #expect(view.isWheelScrollActive == true)

        // Mid-flight step moves part of the way.
        view.stepWheelScroll(at: t0 + 0.025)
        let midY = clipView.bounds.origin.y
        #expect(midY > baseOrigin.y + 5)
        #expect(midY < baseOrigin.y + 158)
        #expect(view.isWheelScrollActive == true)

        // Advance until settled.
        var t = t0 + 0.025
        for _ in 0..<80 where view.isWheelScrollActive {
            t += 1.0 / 120.0
            view.stepWheelScroll(at: t)
        }
        #expect(view.isWheelScrollActive == false)
        #expect(abs(clipView.bounds.origin.y - (baseOrigin.y + 160)) < 2.0)

        // Reduce Motion snaps immediately without starting a wheel glide.
        view.reduceMotionOverride = true
        let beforeSnap = clipView.bounds.origin.y
        view.enqueueDiscreteWheelDelta(dx: 0, dy: -80, at: t + 0.1)
        #expect(view.isWheelScrollActive == false)
        #expect(abs(clipView.bounds.origin.y - (beforeSnap - 80)) < 1.0)
    }

    @Test @MainActor
    func gpuZoomUsesCriticallyDampedSpringAnimation() throws {
        let (view, _) = try Self.makePDFView(pageCount: 4)
        view.reduceMotionOverride = false
        view.scaleFactor = 1.0

        view.animatedZoomIn()
        let clipLayer = view.documentView?.enclosingScrollView?.contentView.layer
        let anim = try #require(clipLayer?.animation(forKey: "annotview.gpuZoom") as? CASpringAnimation)
        let criticalDamping = 2.0 * sqrt(Double(anim.stiffness))
        #expect(abs(Double(anim.damping) - criticalDamping) < 1e-3)
    }

    @Test @MainActor
    func pageOverlayHoverAndSelectionFadeAsymmetricallyAndRespectReduceMotion() throws {
        let (view, doc) = try Self.makePDFView(pageCount: 2)
        view.reduceMotionOverride = false
        let page0 = try #require(doc.page(at: 0))

        let annotA = Annotation(kind: .highlight, pageIndex: 0, bounds: CGRect(x: 20, y: 20, width: 80, height: 16), color: .yellow)
        let annotB = Annotation(kind: .highlight, pageIndex: 0, bounds: CGRect(x: 20, y: 60, width: 80, height: 16), color: .yellow)

        let overlay = AnnotationPageOverlayView(
            pdfView: view,
            page: page0,
            pageIndex: 0,
            annotations: [annotA, annotB],
            hoveredAnnotationID: nil,
            transientAnnotationID: nil,
            selectedAnnotationID: annotA.id,
            transientHighlightAlpha: 0
        )

        // Initial selection is seeded at 1.0 with no opening flash animation.
        #expect(overlay.selectionFadeOpacity(for: annotA.id) == 1.0)
        #expect(overlay.isFadeAnimationActive == false)

        // Hovering annotB starts a crisp fade-in from 0 -> 1 over 65ms.
        let t0 = CACurrentMediaTime()
        overlay.hoveredAnnotationID = annotB.id
        #expect(overlay.isFadeAnimationActive == true)
        overlay.stepInteractionFades(at: t0 + ReaderMotion.fadeIn * 0.5)
        let midIn = overlay.hoverFadeOpacity(for: annotB.id)
        #expect(midIn > 0.2 && midIn < 0.99)

        overlay.stepInteractionFades(at: t0 + ReaderMotion.fadeIn + 0.02)
        #expect(overlay.hoverFadeOpacity(for: annotB.id) == 1.0)
        #expect(overlay.isFadeAnimationActive == false)

        // Clearing hover starts a softer 140ms fade-out.
        let t1 = CACurrentMediaTime()
        overlay.hoveredAnnotationID = nil
        #expect(overlay.isFadeAnimationActive == true)
        overlay.stepInteractionFades(at: t1 + ReaderMotion.fadeIn)
        #expect(overlay.hoverFadeOpacity(for: annotB.id) > 0.01) // still fading out past 65ms

        overlay.stepInteractionFades(at: t1 + ReaderMotion.fadeOut + 0.05)
        #expect(overlay.hoverFadeOpacity(for: annotB.id) == 0.0)
        #expect(overlay.isFadeAnimationActive == false)

        // Under Reduce Motion, hover snaps immediately with zero fade animation.
        view.reduceMotionOverride = true
        overlay.hoveredAnnotationID = annotA.id
        #expect(overlay.hoverFadeOpacity(for: annotA.id) == 1.0)
        #expect(overlay.isFadeAnimationActive == false)
    }
}
