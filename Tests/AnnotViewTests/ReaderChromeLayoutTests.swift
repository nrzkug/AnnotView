import AppKit
import PDFKit
import SwiftUI
import Testing
@testable import AnnotView

struct ReaderChromeLayoutTests {
    @Test @MainActor
    func chromeInsetsDocumentWithoutShorteningPDFViewport() throws {
        let image = NSImage(size: NSSize(width: 612, height: 792))
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(origin: .zero, size: image.size).fill()
        image.unlockFocus()
        let document = PDFDocument()
        document.insert(try #require(PDFPage(image: image)), at: 0)
        document.insert(try #require(PDFPage(image: image)), at: 1)

        let view = AnnotationPDFView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        view.displayMode = .singlePageContinuous
        view.document = document
        view.scaleFactor = 1
        view.topContentInset = 52
        view.layoutDocumentView()
        view.layoutSubtreeIfNeeded()

        let scroll = try #require(view.documentView?.enclosingScrollView)
        let viewport = view.convert(scroll.bounds, from: scroll)
        #expect(abs(viewport.maxY - view.bounds.maxY) < 1)
        #expect(abs(viewport.height - view.bounds.height) < 1)
        #expect(scroll.contentInsets.top == 52)
        #expect(scroll.scrollerInsets.top == -52)
        if let scroller = scroll.verticalScroller {
            let track = view.convert(scroller.bounds, from: scroller)
            #expect(abs(track.maxY - view.bounds.maxY) < 1)
        }

        let dragPoint = NSPoint(x: view.bounds.midX, y: view.isFlipped ? 20 : view.bounds.maxY - 20)
        #expect(view.isWindowDragPoint(dragPoint))
        #expect(view.hitTest(dragPoint) === view)
        #expect(!view.isWindowDragPoint(NSPoint(x: view.bounds.midX, y: view.bounds.midY)))

        // Fullscreen/chrome changes must update the document inset without
        // introducing a second reserved band above the scroll view.
        view.topContentInset = 0
        view.layoutSubtreeIfNeeded()
        #expect(scroll.contentInsets.top == 0)
        #expect(!view.isWindowDragPoint(dragPoint))
        #expect(abs(view.convert(scroll.bounds, from: scroll).height - view.bounds.height) < 1)
    }

    @Test @MainActor
    func toolbarSwatchAndStatusIconsUseDynamicRetinaDrawingHandlers() throws {
        let swatch = ReaderSplitViewController<EmptyView, EmptyView, EmptyView, EmptyView>.swatchImage(
            for: .yellow,
            diameter: 14
        )
        #expect(swatch.size == NSSize(width: 14, height: 14))
        #expect(!swatch.isTemplate)
        // Drawing-handler-backed NSImage uses NSCustomImageRep rather than a 1x cached bitmap.
        #expect(swatch.representations.contains { $0 is NSCustomImageRep })

        let target = AnnotationStatusMenuTarget()
        let menu = AnnotationStatusMenu.make(selection: .accepted, includeAll: true, target: target)
        // "All Statuses" + separator + 5 selectable statuses
        #expect(menu.items.count == 2 + Annotation.Status.selectableCases.count)
        let acceptedItem = try #require(menu.items.first { $0.title == "Accepted" })
        #expect(acceptedItem.state == .on)
        let statusIcon = try #require(acceptedItem.image)
        #expect(statusIcon.size == NSSize(width: 13, height: 13))
        #expect(!statusIcon.isTemplate)
        #expect(statusIcon.representations.contains { $0 is NSCustomImageRep })
    }

    @Test @MainActor
    func splitViewAppliesPersistedInitialWidthsSynchronouslyBeforeFirstDisplay() throws {
        let suiteName = "ReaderChromeLayoutTests.initialWidths.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(220.0, forKey: "readerSidebarWidth")
        defaults.set(410.0, forKey: "readerInspectorWidth")

        let controller = ReaderSplitViewController(
            sidebar: EmptyView(),
            main: EmptyView(),
            inspector: EmptyView(),
            tools: EmptyView(),
            sidebarVisible: true,
            inspectorVisible: true,
            annotationTool: .selection,
            colorRevision: 0,
            defaults: defaults,
            widthPersistDebounceInterval: 0.25,
            onSidebarChange: { _ in },
            onInspectorChange: { _ in },
            onChromeHeightChange: { _ in }
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_200, height: 700),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 1_200, height: 700))
        window.layoutIfNeeded()
        controller.viewWillAppear()
        defer { window.close() }

        // Widths must be applied synchronously with zero async delay (no 1-frame jump).
        #expect(abs(controller.splitView.arrangedSubviews[0].frame.width - 220) < 2)
        #expect(abs(controller.splitView.arrangedSubviews[2].frame.width - 410) < 2)
    }

    @Test @MainActor
    func splitViewDebouncesDividerPersistenceAndFlushesOnCollapseAndDeinit() async throws {
        let suiteName = "ReaderChromeLayoutTests.debounce.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        do {
            let controller = ReaderSplitViewController(
                sidebar: EmptyView(),
                main: EmptyView(),
                inspector: EmptyView(),
                tools: EmptyView(),
                sidebarVisible: true,
                inspectorVisible: true,
                annotationTool: .selection,
                colorRevision: 0,
                defaults: defaults,
                widthPersistDebounceInterval: 0.15,
                onSidebarChange: { _ in },
                onInspectorChange: { _ in },
                onChromeHeightChange: { _ in }
            )

            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1_200, height: 700),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentViewController = controller
            window.setContentSize(NSSize(width: 1_200, height: 700))
            window.layoutIfNeeded()
            controller.viewWillAppear()
            defer { window.close() }

            // Rapid divider drags must not write synchronously to UserDefaults.
            controller.splitView.setPosition(230, ofDividerAt: 0)
            controller.splitView.setPosition(250, ofDividerAt: 0)
            controller.splitView.setPosition(280, ofDividerAt: 0)
            #expect(defaults.object(forKey: "readerSidebarWidth") == nil)

            // Collapsing flushes the pre-collapse width immediately.
            controller.update(
                sidebar: EmptyView(),
                main: EmptyView(),
                inspector: EmptyView(),
                tools: EmptyView(),
                sidebarVisible: false,
                inspectorVisible: true,
                annotationTool: .selection,
                colorRevision: 0
            )
            let flushedSidebar = try #require(defaults.object(forKey: "readerSidebarWidth") as? Double)
            #expect(abs(flushedSidebar - 280) < 2)

            // Wait for the 0.28s collapse animation to finish before dragging the inspector divider.
            let collapseDeadline = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < collapseDeadline {
                let sidebarView = controller.splitView.arrangedSubviews[0]
                if controller.splitViewItems[0].isCollapsed,
                   controller.splitView.isSubviewCollapsed(sidebarView),
                   sidebarView.isHidden || sidebarView.frame.width < 1 {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            let inspectorBeforeDrag = defaults.object(forKey: "readerInspectorWidth") as? Double ?? 360

            // Dragging inspector divider debounces and writes after the interval settles.
            controller.splitView.setPosition(820, ofDividerAt: 1)
            controller.splitView.layoutSubtreeIfNeeded()
            let inspectorDuringDrag = defaults.object(forKey: "readerInspectorWidth") as? Double ?? 360
            #expect(abs(inspectorDuringDrag - inspectorBeforeDrag) < 0.5)

            let debounceDeadline = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < debounceDeadline {
                if let value = defaults.object(forKey: "readerInspectorWidth") as? Double,
                   abs(value - 380) < 4 {
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            let debouncedInspector = try #require(defaults.object(forKey: "readerInspectorWidth") as? Double)
            #expect(abs(debouncedInspector - 380) < 4)
        }

        // Verify deinit flushes pending debounced widths without waiting for the timer.
        autoreleasepool {
            let controller = ReaderSplitViewController(
                sidebar: EmptyView(),
                main: EmptyView(),
                inspector: EmptyView(),
                tools: EmptyView(),
                sidebarVisible: true,
                inspectorVisible: true,
                annotationTool: .selection,
                colorRevision: 0,
                defaults: defaults,
                widthPersistDebounceInterval: 10.0,
                onSidebarChange: { _ in },
                onInspectorChange: { _ in },
                onChromeHeightChange: { _ in }
            )
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1_200, height: 700),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentViewController = controller
            window.setContentSize(NSSize(width: 1_200, height: 700))
            window.layoutIfNeeded()
            controller.viewWillAppear()

            controller.splitView.setPosition(760, ofDividerAt: 1)
            controller.splitView.layoutSubtreeIfNeeded()
            let beforeDeinit = defaults.object(forKey: "readerInspectorWidth") as? Double
            #expect(abs((beforeDeinit ?? 0) - 380) < 4)

            window.contentViewController = nil
            window.close()
        }

        let afterDeinit = try #require(defaults.object(forKey: "readerInspectorWidth") as? Double)
        #expect(abs(afterDeinit - 440) < 4)
    }

    @Test @MainActor
    func toolbarColorItemFadesWithoutTogglingToolbarHiddenState() async throws {
        let controller = ReaderSplitViewController(
            sidebar: EmptyView(),
            main: EmptyView(),
            inspector: EmptyView(),
            tools: EmptyView(),
            sidebarVisible: true,
            inspectorVisible: true,
            annotationTool: .selection,
            colorRevision: 0,
            onSidebarChange: { _ in },
            onInspectorChange: { _ in },
            onChromeHeightChange: { _ in }
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_200, height: 700),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        controller.viewDidAppear()
        defer { window.close() }

        let item = try #require(controller.colorToolbarItem)
        let button = try #require(controller.colorSwatchButtonForTesting)

        // Selection tool: slot remains unhidden (no toolbar pop), button is invisible & disabled.
        #expect(!item.isHidden)
        #expect(!button.isEnabled)
        #expect(button.alphaValue == 0)

        // Switching to highlight keeps item.isHidden == false and smoothly reveals the button.
        controller.update(
            sidebar: EmptyView(),
            main: EmptyView(),
            inspector: EmptyView(),
            tools: EmptyView(),
            sidebarVisible: true,
            inspectorVisible: true,
            annotationTool: .highlight,
            colorRevision: 1
        )
        #expect(!item.isHidden)
        #expect(button.isEnabled)
        #expect(button.image != nil)
        try await Task.sleep(for: .milliseconds(260))
        #expect(button.alphaValue > 0.95)

        // Switching back to selection keeps item.isHidden == false and fades the button out.
        controller.update(
            sidebar: EmptyView(),
            main: EmptyView(),
            inspector: EmptyView(),
            tools: EmptyView(),
            sidebarVisible: true,
            inspectorVisible: true,
            annotationTool: .selection,
            colorRevision: 1
        )
        #expect(!item.isHidden)
        #expect(!button.isEnabled)
        try await Task.sleep(for: .milliseconds(220))
        #expect(button.alphaValue < 0.05)
    }

    @Test @MainActor
    func readerCommandsToggleSidebarAndInspectorConsistently() throws {
        let suiteName = "ReaderChromeLayoutTests.commands.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let chrome = ReaderChromeState(defaults: defaults)
        #expect(chrome.thumbnailSidebarIsPresented)
        #expect(chrome.inspectorIsPresented)

        ReaderCommands.toggleSidebar(in: chrome, reduceMotion: false)
        ReaderCommands.toggleInspector(in: chrome, reduceMotion: false)
        #expect(!chrome.thumbnailSidebarIsPresented)
        #expect(!chrome.inspectorIsPresented)

        ReaderCommands.toggleSidebar(in: chrome, reduceMotion: true)
        ReaderCommands.toggleInspector(in: chrome, reduceMotion: true)
        #expect(chrome.thumbnailSidebarIsPresented)
        #expect(chrome.inspectorIsPresented)
    }
}
