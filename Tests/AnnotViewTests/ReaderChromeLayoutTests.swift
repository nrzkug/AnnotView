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
        #expect(scroll.contentInsets.top == 0)
        #expect(scroll.scrollerInsets.top == 0)
        #expect(scroll.contentView.contentInsets.top == 52)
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
        #expect(scroll.contentView.contentInsets.top == 0)
        #expect(!view.isWindowDragPoint(dragPoint))
        #expect(abs(view.convert(scroll.bounds, from: scroll).height - view.bounds.height) < 1)
    }

    @Test @MainActor
    func overlayScrollerExtendsToTopWhenInspectorIsCollapsedInWindow() throws {
        let image = NSImage(size: NSSize(width: 612, height: 792))
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(origin: .zero, size: image.size).fill()
        image.unlockFocus()
        let document = PDFDocument()
        for index in 0..<3 {
            document.insert(try #require(PDFPage(image: image)), at: index)
        }

        let pdfView = AnnotationPDFView(frame: NSRect(x: 0, y: 0, width: 800, height: 700))
        pdfView.autoresizingMask = [.width, .height]
        pdfView.displayMode = .singlePageContinuous
        pdfView.document = document
        pdfView.scaleFactor = 1

        let splitVC = NSSplitViewController()
        let sidebarVC = NSViewController()
        sidebarVC.view = NSView()
        let mainVC = NSViewController()
        mainVC.view = pdfView
        let inspectorVC = NSViewController()
        inspectorVC.view = NSView()

        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebarVC)
        let mainItem = NSSplitViewItem(viewController: mainVC)
        let inspectorItem = NSSplitViewItem(inspectorWithViewController: inspectorVC)
        inspectorItem.isCollapsed = true
        for item in [sidebarItem, mainItem, inspectorItem] {
            item.allowsFullHeightLayout = true
            item.automaticallyAdjustsSafeAreaInsets = false
            splitVC.addSplitViewItem(item)
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_200, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.toolbarStyle = .unified
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.contentViewController = splitVC
        window.toolbar = NSToolbar(identifier: "ReaderChromeLayoutTests.scroller")
        defer { window.close() }

        window.layoutIfNeeded()
        let topInset = max(window.contentView?.safeAreaInsets.top ?? 52, 52)
        pdfView.topContentInset = topInset
        let scroll = try #require(pdfView.documentView?.enclosingScrollView)
        scroll.tile()
        window.layoutIfNeeded()

        let scroller = try #require(scroll.verticalScroller)
        // With the inspector collapsed, the scroller must reach the top of the window
        // (clearing only the window corner radius, never pushed down by `topInset`).
        #expect(scroller.frame.minY < topInset * 0.5)
        #expect(scroll.contentView.contentInsets.top == topInset)
        let topOrigin = scroll.contentView.constrainBoundsRect(
            NSRect(x: 0, y: -9_999, width: scroll.contentView.bounds.width, height: scroll.contentView.bounds.height)
        ).origin
        #expect(abs(topOrigin.y - (-topInset)) < 1)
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
    func toolbarColorItemUsesNativeMenuItemAndTogglesHiddenState() throws {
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

        let toolbar = try #require(window.toolbar)
        let identifiers = toolbar.items.map(\.itemIdentifier)
        #expect(identifiers == [
            NSToolbarItem.Identifier("annotview.sidebar"),
            .sidebarTrackingSeparator,
            .flexibleSpace,
            NSToolbarItem.Identifier("annotview.annotationColor"),
            NSToolbarItem.Identifier("annotview.annotationTools"),
            .inspectorTrackingSeparator,
            .flexibleSpace,
            NSToolbarItem.Identifier("annotview.annotationFilter"),
            NSToolbarItem.Identifier("annotview.inspector"),
        ])

        let filterItem = try #require(controller.filterToolbarItem)
        #expect(!filterItem.isHidden)
        #expect(filterItem.isBordered)
        #expect(!filterItem.showsIndicator)
        #expect(filterItem.image != nil)
        #expect(filterItem.menu.items.count == 2 + Annotation.Status.selectableCases.count)

        // Collapsing the inspector removes inspector-scoped toolbar items so the
        // toggle stays flush against the window's trailing edge without a phantom gap.
        controller.update(
            sidebar: EmptyView(),
            main: EmptyView(),
            inspector: EmptyView(),
            tools: EmptyView(),
            sidebarVisible: true,
            inspectorVisible: false,
            annotationTool: .selection,
            colorRevision: 0
        )
        #expect(toolbar.items.map(\.itemIdentifier) == [
            NSToolbarItem.Identifier("annotview.sidebar"),
            .sidebarTrackingSeparator,
            .flexibleSpace,
            NSToolbarItem.Identifier("annotview.annotationColor"),
            NSToolbarItem.Identifier("annotview.annotationTools"),
            NSToolbarItem.Identifier("annotview.inspector"),
        ])

        // Re-expanding the inspector restores the tracking separator and filter item.
        controller.update(
            sidebar: EmptyView(),
            main: EmptyView(),
            inspector: EmptyView(),
            tools: EmptyView(),
            sidebarVisible: true,
            inspectorVisible: true,
            annotationTool: .selection,
            colorRevision: 0
        )
        #expect(toolbar.items.map(\.itemIdentifier) == identifiers)

        let item = try #require(controller.colorToolbarItem)

        // Selection tool hides the native NSMenuToolbarItem cleanly.
        #expect(item.isHidden)
        #expect(item.isBordered)
        #expect(!item.showsIndicator)

        // Switching to highlight unhides the item and populates swatch image + native menu.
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
        #expect(item.image != nil)
        #expect(item.menu.items.count == 5)

        // Switching back to selection hides the item again.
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
        #expect(item.isHidden)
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

    @Test @MainActor
    func documentWindowHostsSplitViewControllerDirectlyWithoutOuterHostingView() throws {
        let doc = AnnotPDFDocument()
        let windowController = AnnotDocumentWindowController(document: doc)
        let window = try #require(windowController.window)
        defer { window.close() }

        #expect(window.contentViewController is NSSplitViewController)
        let contentViewClassName = window.contentView.map { NSStringFromClass(type(of: $0)) } ?? ""
        #expect(!contentViewClassName.contains("NSHostingView"))
    }

    @Test @MainActor
    func rapidInspectorCollapseExpandAndFilterTogglingNeverCrashesOrDesyncsToolbar() async throws {
        var sidebarVisible = true
        var inspectorVisible = false
        var hasAnnotations = false
        var statusFilter: Annotation.Status? = nil

        let collapsedIDs: [NSToolbarItem.Identifier] = [
            NSToolbarItem.Identifier("annotview.sidebar"),
            .sidebarTrackingSeparator,
            .flexibleSpace,
            NSToolbarItem.Identifier("annotview.annotationColor"),
            NSToolbarItem.Identifier("annotview.annotationTools"),
            NSToolbarItem.Identifier("annotview.inspector"),
        ]
        let expandedNoAnnotationsIDs: [NSToolbarItem.Identifier] = [
            NSToolbarItem.Identifier("annotview.sidebar"),
            .sidebarTrackingSeparator,
            .flexibleSpace,
            NSToolbarItem.Identifier("annotview.annotationColor"),
            NSToolbarItem.Identifier("annotview.annotationTools"),
            .inspectorTrackingSeparator,
            .flexibleSpace,
            NSToolbarItem.Identifier("annotview.inspector"),
        ]
        let expandedWithAnnotationsIDs: [NSToolbarItem.Identifier] = [
            NSToolbarItem.Identifier("annotview.sidebar"),
            .sidebarTrackingSeparator,
            .flexibleSpace,
            NSToolbarItem.Identifier("annotview.annotationColor"),
            NSToolbarItem.Identifier("annotview.annotationTools"),
            .inspectorTrackingSeparator,
            .flexibleSpace,
            NSToolbarItem.Identifier("annotview.annotationFilter"),
            NSToolbarItem.Identifier("annotview.inspector"),
        ]

        weak var weakController: ReaderSplitViewController<EmptyView, EmptyView, EmptyView, EmptyView>?
        try autoreleasepool {
            let controller = ReaderSplitViewController(
                sidebar: EmptyView(),
                main: EmptyView(),
                inspector: EmptyView(),
                tools: EmptyView(),
                sidebarVisible: sidebarVisible,
                inspectorVisible: inspectorVisible,
                annotationTool: .selection,
                colorRevision: 0,
                statusFilter: statusFilter,
                hasAnnotations: hasAnnotations,
                onSidebarChange: { sidebarVisible = $0 },
                onInspectorChange: { inspectorVisible = $0 },
                onChromeHeightChange: { _ in },
                onStatusFilterChange: { statusFilter = $0 }
            )
            weakController = controller

            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1_200, height: 700),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentViewController = controller
            controller.viewDidAppear()

            let toolbar = try #require(window.toolbar)
            #expect(toolbar.items.map(\.itemIdentifier) == collapsedIDs)
            #expect(controller.filterToolbarItem == nil)

            let filters: [Annotation.Status?] = [nil, Annotation.Status.none, .completed, .rejected, .accepted]
            let tools: [AnnotationTool] = [.selection, .highlight, .underline, .strikeout, .note, .insertText]

            // Rapidly toggle inspector, sidebar, annotations presence, filter, and tool
            // without waiting for collapse animations to settle.
            for step in 0..<24 {
                inspectorVisible = (step % 2 == 0)
                sidebarVisible = (step % 3 != 0)
                hasAnnotations = (step % 4 >= 2)
                statusFilter = filters[step % filters.count]
                let tool = tools[step % tools.count]

                controller.updateState(
                    sidebarVisible: sidebarVisible,
                    inspectorVisible: inspectorVisible,
                    annotationTool: tool,
                    colorRevision: step,
                    statusFilter: statusFilter,
                    hasAnnotations: hasAnnotations
                )

                if !inspectorVisible {
                    #expect(toolbar.items.map(\.itemIdentifier) == collapsedIDs)
                    #expect(controller.filterToolbarItem == nil)
                } else if !hasAnnotations {
                    #expect(toolbar.items.map(\.itemIdentifier) == expandedNoAnnotationsIDs)
                    #expect(controller.filterToolbarItem == nil)
                } else {
                    #expect(toolbar.items.map(\.itemIdentifier) == expandedWithAnnotationsIDs)
                    #expect(controller.filterToolbarItem != nil)
                    #expect(controller.filterToolbarItem?.isHidden == false)
                }
            }

            // Trigger the toolbar toggle button rapidly mid-animation.
            let inspectorButton = try #require(
                toolbar.items.first { $0.itemIdentifier == NSToolbarItem.Identifier("annotview.inspector") }
            )
            let beforeClick = inspectorVisible
            if let target = inspectorButton.target, let action = inspectorButton.action {
                _ = target.perform(action)
                #expect(inspectorVisible == !beforeClick)
                controller.updateState(
                    sidebarVisible: sidebarVisible,
                    inspectorVisible: inspectorVisible,
                    annotationTool: .selection,
                    colorRevision: 100,
                    statusFilter: statusFilter,
                    hasAnnotations: true
                )
                _ = target.perform(action)
                #expect(inspectorVisible == beforeClick)
            }

            window.contentViewController = nil
            window.close()
        }

        let deinitDeadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deinitDeadline, weakController != nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(weakController == nil)
    }

    @Test @MainActor
    func documentWindowControllerReleasesWindowWithoutRetainCycleOnClose() async throws {
        weak var weakWindow: NSWindow?
        weak var weakWindowController: AnnotDocumentWindowController?

        autoreleasepool {
            let doc = AnnotPDFDocument()
            let controller = AnnotDocumentWindowController(document: doc)
            weakWindowController = controller
            weakWindow = controller.window
            controller.window?.layoutIfNeeded()
            controller.window?.close()
            doc.close()
        }

        // Let any queued main-actor layout/observer tasks drain.
        let deinitDeadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deinitDeadline,
              weakWindowController != nil || weakWindow != nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(weakWindowController == nil)
        #expect(weakWindow == nil)
    }

    @Test @MainActor
    func multipleReaderWindowsKeepIndependentToolbarsWhenAddingFirstAnnotationOrTogglingInspector() async throws {
        let collapsedIDs: [NSToolbarItem.Identifier] = [
            NSToolbarItem.Identifier("annotview.sidebar"),
            .sidebarTrackingSeparator,
            .flexibleSpace,
            NSToolbarItem.Identifier("annotview.annotationColor"),
            NSToolbarItem.Identifier("annotview.annotationTools"),
            NSToolbarItem.Identifier("annotview.inspector"),
        ]
        let expandedNoAnnotationsIDs: [NSToolbarItem.Identifier] = [
            NSToolbarItem.Identifier("annotview.sidebar"),
            .sidebarTrackingSeparator,
            .flexibleSpace,
            NSToolbarItem.Identifier("annotview.annotationColor"),
            NSToolbarItem.Identifier("annotview.annotationTools"),
            .inspectorTrackingSeparator,
            .flexibleSpace,
            NSToolbarItem.Identifier("annotview.inspector"),
        ]
        let expandedWithAnnotationsIDs: [NSToolbarItem.Identifier] = [
            NSToolbarItem.Identifier("annotview.sidebar"),
            .sidebarTrackingSeparator,
            .flexibleSpace,
            NSToolbarItem.Identifier("annotview.annotationColor"),
            NSToolbarItem.Identifier("annotview.annotationTools"),
            .inspectorTrackingSeparator,
            .flexibleSpace,
            NSToolbarItem.Identifier("annotview.annotationFilter"),
            NSToolbarItem.Identifier("annotview.inspector"),
        ]

        func makeWindow(
            width: CGFloat,
            sidebarVisible: Bool,
            inspectorVisible: Bool,
            hasAnnotations: Bool
        ) -> (NSWindow, ReaderSplitViewController<EmptyView, EmptyView, EmptyView, EmptyView>) {
            let controller = ReaderSplitViewController(
                sidebar: EmptyView(),
                main: EmptyView(),
                inspector: EmptyView(),
                tools: EmptyView(),
                sidebarVisible: sidebarVisible,
                inspectorVisible: inspectorVisible,
                annotationTool: .selection,
                colorRevision: 0,
                statusFilter: nil,
                hasAnnotations: hasAnnotations,
                onSidebarChange: { _ in },
                onInspectorChange: { _ in },
                onChromeHeightChange: { _ in }
            )
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: width, height: 700),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentViewController = controller
            controller.viewDidAppear()
            return (window, controller)
        }

        weak var weakController1: ReaderSplitViewController<EmptyView, EmptyView, EmptyView, EmptyView>?
        weak var weakController2: ReaderSplitViewController<EmptyView, EmptyView, EmptyView, EmptyView>?
        weak var weakController3: ReaderSplitViewController<EmptyView, EmptyView, EmptyView, EmptyView>?

        try autoreleasepool {
            // Window 1: already has annotations and expanded inspector.
            // Window 2: half-screen window with 0 annotations and expanded inspector.
            // Window 3: collapsed inspector (fewer toolbar items).
            let (window1, controller1) = makeWindow(width: 1_200, sidebarVisible: true, inspectorVisible: true, hasAnnotations: true)
            let (window2, controller2) = makeWindow(width: 760, sidebarVisible: false, inspectorVisible: true, hasAnnotations: false)
            let (window3, controller3) = makeWindow(width: 760, sidebarVisible: false, inspectorVisible: false, hasAnnotations: false)
            weakController1 = controller1
            weakController2 = controller2
            weakController3 = controller3
            defer {
                for window in [window1, window2, window3] {
                    window.contentViewController = nil
                    window.close()
                }
            }

            let toolbar1 = try #require(window1.toolbar)
            let toolbar2 = try #require(window2.toolbar)
            let toolbar3 = try #require(window3.toolbar)
            #expect(Set([toolbar1.identifier, toolbar2.identifier, toolbar3.identifier]).count == 3)
            #expect(toolbar1.items.map(\.itemIdentifier) == expandedWithAnnotationsIDs)
            #expect(toolbar2.items.map(\.itemIdentifier) == expandedNoAnnotationsIDs)
            #expect(toolbar3.items.map(\.itemIdentifier) == collapsedIDs)

            // Adding the first annotation in Window 2 inserts the filter item into Window 2's
            // toolbar only; it must never broadcast to Window 1 (duplicate item assertion) or
            // Window 3 (out-of-bounds / unwanted item).
            controller2.updateState(
                sidebarVisible: false,
                inspectorVisible: true,
                annotationTool: .selection,
                colorRevision: 0,
                statusFilter: nil,
                hasAnnotations: true
            )
            #expect(toolbar1.items.map(\.itemIdentifier) == expandedWithAnnotationsIDs)
            #expect(toolbar2.items.map(\.itemIdentifier) == expandedWithAnnotationsIDs)
            #expect(toolbar3.items.map(\.itemIdentifier) == collapsedIDs)
            #expect(controller2.filterToolbarItem != nil)
            #expect(controller3.filterToolbarItem == nil)

            // Collapsing Window 1's inspector must not strip items from Window 2.
            controller1.updateState(
                sidebarVisible: true,
                inspectorVisible: false,
                annotationTool: .selection,
                colorRevision: 0,
                statusFilter: nil,
                hasAnnotations: true
            )
            #expect(toolbar1.items.map(\.itemIdentifier) == collapsedIDs)
            #expect(toolbar2.items.map(\.itemIdentifier) == expandedWithAnnotationsIDs)
            #expect(toolbar3.items.map(\.itemIdentifier) == collapsedIDs)

            // Expanding Window 3's inspector with annotations must not affect Window 1 or 2.
            controller3.updateState(
                sidebarVisible: false,
                inspectorVisible: true,
                annotationTool: .selection,
                colorRevision: 0,
                statusFilter: nil,
                hasAnnotations: true
            )
            #expect(toolbar1.items.map(\.itemIdentifier) == collapsedIDs)
            #expect(toolbar2.items.map(\.itemIdentifier) == expandedWithAnnotationsIDs)
            #expect(toolbar3.items.map(\.itemIdentifier) == expandedWithAnnotationsIDs)
        }

        let deinitDeadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deinitDeadline,
              weakController1 != nil || weakController2 != nil || weakController3 != nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(weakController1 == nil)
        #expect(weakController2 == nil)
        #expect(weakController3 == nil)
    }

    @Test @MainActor
    func syncInspectorToolbarItemsRecoversFromUnexpectedItemOrderWithoutDuplicateCrash() throws {
        let controller = ReaderSplitViewController(
            sidebar: EmptyView(),
            main: EmptyView(),
            inspector: EmptyView(),
            tools: EmptyView(),
            sidebarVisible: true,
            inspectorVisible: true,
            annotationTool: .highlight,
            colorRevision: 0,
            statusFilter: nil,
            hasAnnotations: false,
            onSidebarChange: { _ in },
            onInspectorChange: { _ in },
            onChromeHeightChange: { _ in }
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_000, height: 700),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        controller.viewDidAppear()
        defer {
            window.contentViewController = nil
            window.close()
        }

        let toolbar = try #require(window.toolbar)
        let originalColorItem = try #require(controller.colorToolbarItem)

        // Inject a stray flexible space before the trailing inspector toggle to simulate
        // an unexpected toolbar item layout; syncing must reconcile cleanly without
        // attempting to insert duplicate non-space identifiers.
        toolbar.insertItem(withItemIdentifier: .flexibleSpace, at: 5)
        controller.updateState(
            sidebarVisible: true,
            inspectorVisible: false,
            annotationTool: .highlight,
            colorRevision: 0,
            statusFilter: nil,
            hasAnnotations: false
        )
        #expect(toolbar.items.map(\.itemIdentifier) == [
            NSToolbarItem.Identifier("annotview.sidebar"),
            .sidebarTrackingSeparator,
            .flexibleSpace,
            NSToolbarItem.Identifier("annotview.annotationColor"),
            NSToolbarItem.Identifier("annotview.annotationTools"),
            NSToolbarItem.Identifier("annotview.inspector"),
        ])
        #expect(controller.colorToolbarItem === originalColorItem)

        // Expanding with annotations reconciles back to the full toolbar and preserves stable items.
        controller.updateState(
            sidebarVisible: true,
            inspectorVisible: true,
            annotationTool: .highlight,
            colorRevision: 0,
            statusFilter: nil,
            hasAnnotations: true
        )
        #expect(toolbar.items.map(\.itemIdentifier) == [
            NSToolbarItem.Identifier("annotview.sidebar"),
            .sidebarTrackingSeparator,
            .flexibleSpace,
            NSToolbarItem.Identifier("annotview.annotationColor"),
            NSToolbarItem.Identifier("annotview.annotationTools"),
            .inspectorTrackingSeparator,
            .flexibleSpace,
            NSToolbarItem.Identifier("annotview.annotationFilter"),
            NSToolbarItem.Identifier("annotview.inspector"),
        ])
        #expect(controller.colorToolbarItem === originalColorItem)
    }
}
