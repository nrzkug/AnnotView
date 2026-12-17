import AppKit
import SwiftUI

private enum SplitViewDefaultsKey {
    static let sidebarWidth = "readerSidebarWidth"
    static let inspectorWidth = "readerInspectorWidth"
}

@MainActor
private final class SplitViewWidthPersister {
    private let defaults: UserDefaults
    private let debounceInterval: TimeInterval
    private var pendingSidebarWidth: Double?
    private var pendingInspectorWidth: Double?
    private var workItem: DispatchWorkItem?

    init(defaults: UserDefaults = .standard, debounceInterval: TimeInterval = 0.25) {
        (self.defaults, self.debounceInterval) = (defaults, debounceInterval)
    }

    isolated deinit { flush() }

    func persistedWidth(forKey key: String, default fallback: CGFloat) -> CGFloat {
        (defaults.object(forKey: key) as? NSNumber).flatMap { $0.doubleValue > 0 ? CGFloat($0.doubleValue) : nil } ?? fallback
    }

    func record(sidebarWidth: Double?, inspectorWidth: Double?) {
        if let w = sidebarWidth, w > 0 { pendingSidebarWidth = w }
        if let w = inspectorWidth, w > 0 { pendingInspectorWidth = w }
        workItem?.cancel(); workItem = nil
        guard pendingSidebarWidth != nil || pendingInspectorWidth != nil else { return }
        let item = DispatchWorkItem { [weak self] in self?.flush() }
        workItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + debounceInterval, execute: item)
    }

    func flush() {
        workItem?.cancel(); workItem = nil
        if let w = pendingSidebarWidth { defaults.set(w, forKey: SplitViewDefaultsKey.sidebarWidth); pendingSidebarWidth = nil }
        if let w = pendingInspectorWidth { defaults.set(w, forKey: SplitViewDefaultsKey.inspectorWidth); pendingInspectorWidth = nil }
    }
}

private final class ReaderChromeHostingView<Content: View>: NSHostingView<Content> {
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class ReaderPaneController<Content: View>: NSViewController {
    let host: NSHostingView<Content>
    init(rootView: Content) {
        host = ReaderChromeHostingView(rootView: rootView)
        host.safeAreaRegions = []
        host.sizingOptions = []
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override func loadView() { view = host }
}

private final class ClosureActionTarget: NSObject {
    var handler: ((Any?) -> Void)?
    init(_ handler: ((Any?) -> Void)? = nil) { self.handler = handler }
    @objc func trigger() { handler?(nil) }
    @objc func fire(_ sender: Any?) { handler?(sender) }
}

private enum ReaderToolbarID {
    static let toolColor = NSToolbarItem.Identifier("annotview.annotationColor")
    static let tools = NSToolbarItem.Identifier("annotview.annotationTools")
    static let filter = NSToolbarItem.Identifier("annotview.annotationFilter")
    static let sidebar = NSToolbarItem.Identifier("annotview.sidebar")
    static let inspector = NSToolbarItem.Identifier("annotview.inspector")
}

private let readerColorPresets: [(name: String, color: Annotation.Color)] = [
    ("Yellow", .init(red: 1, green: 0.819611, blue: 0, alpha: 1)),
    ("Green", .init(red: 0.243, green: 0.725, blue: 0.353, alpha: 1)),
    ("Red", .init(red: 0.972549, green: 0.392151, blue: 0.392151, alpha: 1)),
    ("Purple", .init(red: 0.588242, green: 0.262741, blue: 0.988235, alpha: 1)),
    ("Blue", .init(red: 0, green: 0.478, blue: 1, alpha: 1)),
]

@MainActor
private enum ReaderToolbarImageCache {
    static let filterIcon: NSImage? = NSImage.bundleTemplateIcon("list-filter", size: NSSize(width: 18, height: 18))
    static var presetSwatches: [NSImage] = []
    static var buttonSwatches: [Annotation.Color: NSImage] = [:]
}

final class ReaderSplitViewController<Sidebar: View, Main: View, Inspector: View, Tools: View>:
    NSSplitViewController, NSToolbarDelegate {
    private typealias ToolbarID = ReaderToolbarID

    private let sidebarHost: ReaderPaneController<Sidebar>
    private let mainHost: ReaderPaneController<Main>
    private let inspectorHost: ReaderPaneController<Inspector>
    private var toolsRoot: Tools
    private let sidebarItem, inspectorItem: NSSplitViewItem
    private let onSidebarChange, onInspectorChange: (Bool) -> Void
    private let onChromeHeightChange: (CGFloat) -> Void
    private let onStatusFilterChange: (Annotation.Status?) -> Void
    private var observations: [NSKeyValueObservation] = []
    private var actions: [ClosureActionTarget] = []
    private var annotationTool: AnnotationTool
    private var colorRevision: Int
    private var statusFilter: Annotation.Status?
    private var hasAnnotations: Bool
    private(set) weak var colorToolbarItem: NSMenuToolbarItem?
    private(set) weak var filterToolbarItem: NSMenuToolbarItem?
    private let colorMenuTarget = ClosureActionTarget()
    private let filterMenuTarget = AnnotationStatusMenuTarget()
    private let widthPersister: SplitViewWidthPersister
    private var collapsingItemIDs: Set<ObjectIdentifier> = []
    private var animatingTargetCollapsed: [ObjectIdentifier: Bool] = [:]
    private var collapseTokens: [ObjectIdentifier: Int] = [:]
    private var desiredSidebarCollapsed, desiredInspectorCollapsed: Bool
    private var colorMenuBuilt = false
    private var lastColorToolbarColor: Annotation.Color?
    private var filterMenuBuilt = false
    private var isSyncing = false, isSyncingToolbar = false, isApplyingInitialWidths = false
    private var didInstallChrome = false, didSetInitialWidths = false, didAutoCollapseNarrow = false
    private var reportedChromeHeight: CGFloat?

    init(
        sidebar: Sidebar, main: Main, inspector: Inspector, tools: Tools,
        sidebarVisible: Bool, inspectorVisible: Bool, annotationTool: AnnotationTool, colorRevision: Int,
        statusFilter: Annotation.Status? = nil, hasAnnotations: Bool = true,
        defaults: UserDefaults = .standard, widthPersistDebounceInterval: TimeInterval = 0.25,
        onSidebarChange: @escaping (Bool) -> Void, onInspectorChange: @escaping (Bool) -> Void,
        onChromeHeightChange: @escaping (CGFloat) -> Void,
        onStatusFilterChange: @escaping (Annotation.Status?) -> Void = { _ in }
    ) {
        sidebarHost = ReaderPaneController(rootView: sidebar)
        mainHost = ReaderPaneController(rootView: main)
        inspectorHost = ReaderPaneController(rootView: inspector)
        toolsRoot = tools
        sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebarHost)
        inspectorItem = NSSplitViewItem(inspectorWithViewController: inspectorHost)
        self.annotationTool = annotationTool; self.colorRevision = colorRevision
        self.statusFilter = statusFilter; self.hasAnnotations = hasAnnotations
        self.desiredSidebarCollapsed = !sidebarVisible; self.desiredInspectorCollapsed = !inspectorVisible
        self.widthPersister = SplitViewWidthPersister(defaults: defaults, debounceInterval: widthPersistDebounceInterval)
        self.onSidebarChange = onSidebarChange; self.onInspectorChange = onInspectorChange
        self.onChromeHeightChange = onChromeHeightChange; self.onStatusFilterChange = onStatusFilterChange
        super.init(nibName: nil, bundle: nil)

        sidebarItem.canCollapse = true; sidebarItem.minimumThickness = 180; sidebarItem.maximumThickness = 360
        sidebarItem.holdingPriority = .init(260); sidebarItem.isCollapsed = !sidebarVisible
        let mainItem = NSSplitViewItem(viewController: mainHost)
        mainItem.minimumThickness = 360
        inspectorItem.canCollapse = true; inspectorItem.minimumThickness = 260; inspectorItem.maximumThickness = 720
        inspectorItem.holdingPriority = .init(260); inspectorItem.isCollapsed = !inspectorVisible

        for item in [sidebarItem, mainItem, inspectorItem] {
            item.allowsFullHeightLayout = true
            item.automaticallyAdjustsSafeAreaInsets = false
            addSplitViewItem(item)
        }
        splitView.autoresizingMask = [.width, .height]

        observations = [sidebarItem, inspectorItem].map { item in
            let itemID = ObjectIdentifier(item), isSidebar = item === sidebarItem
            return item.observe(\.isCollapsed, options: [.new]) { [weak self] _, change in
                let collapsed = change.newValue ?? false
                runOnMainActor {
                    guard let self, !self.isSyncing, self.animatingTargetCollapsed[itemID] == nil else { return }
                    if collapsed { self.flushPendingWidthPersistence() }
                    self.notifyCollapseChange(isSidebar: isSidebar, collapsed: collapsed)
                }
            }
        }
    }

    isolated deinit {
        observations.forEach { $0.invalidate() }
        observations.removeAll(); actions.removeAll()
        colorMenuTarget.handler = nil; filterMenuTarget.onSelect = nil
        flushPendingWidthPersistence()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func update(
        sidebar: Sidebar, main: Main, inspector: Inspector, tools: Tools,
        sidebarVisible: Bool, inspectorVisible: Bool, annotationTool: AnnotationTool, colorRevision: Int,
        statusFilter: Annotation.Status? = nil, hasAnnotations: Bool = true
    ) {
        updateState(sidebarVisible: sidebarVisible, inspectorVisible: inspectorVisible, annotationTool: annotationTool,
                    colorRevision: colorRevision, statusFilter: statusFilter, hasAnnotations: hasAnnotations)
    }

    func updateState(
        sidebarVisible: Bool, inspectorVisible: Bool, annotationTool: AnnotationTool, colorRevision: Int,
        statusFilter: Annotation.Status? = nil, hasAnnotations: Bool = true
    ) {
        if self.annotationTool != annotationTool || self.colorRevision != colorRevision {
            self.annotationTool = annotationTool; self.colorRevision = colorRevision
            refreshColorToolbarItem()
        }
        let nextSide = !sidebarVisible, nextInsp = !inspectorVisible
        let inspectorToolbarChanged = self.hasAnnotations != hasAnnotations
            || desiredInspectorCollapsed != nextInsp || inspectorItem.isCollapsed != nextInsp
        let filterSelectionChanged = self.statusFilter != statusFilter
        (self.statusFilter, self.hasAnnotations, desiredSidebarCollapsed, desiredInspectorCollapsed) = (statusFilter, hasAnnotations, nextSide, nextInsp)
        isSyncing = true
        setCollapsed(nextSide, for: sidebarItem)
        setCollapsed(nextInsp, for: inspectorItem)
        isSyncing = false
        if inspectorToolbarChanged {
            refreshFilterToolbarItem(syncToolbar: true)
        } else if filterSelectionChanged {
            refreshFilterToolbarItem(syncToolbar: filterToolbarItem == nil && !desiredInspectorCollapsed && hasAnnotations)
        }
    }

    func flushPendingWidthPersistence() { widthPersister.flush() }

    private func notifyCollapseChange(isSidebar: Bool, collapsed: Bool) {
        if isSidebar {
            desiredSidebarCollapsed = collapsed; onSidebarChange(!collapsed)
        } else {
            desiredInspectorCollapsed = collapsed; onInspectorChange(!collapsed); refreshFilterToolbarItem()
        }
    }

    private func setCollapsed(_ collapsed: Bool, for item: NSSplitViewItem) {
        let itemID = ObjectIdentifier(item)
        guard (animatingTargetCollapsed[itemID] ?? item.isCollapsed) != collapsed else { return }
        if collapsed { flushPendingWidthPersistence() }
        guard view.window?.isVisible == true, !ReaderMotion.systemReduceMotion else {
            collapseTokens[itemID, default: 0] &+= 1
            animatingTargetCollapsed.removeValue(forKey: itemID)
            collapsingItemIDs.remove(itemID)
            item.isCollapsed = collapsed
            return
        }
        let token = collapseTokens[itemID, default: 0] &+ 1
        collapseTokens[itemID] = token
        animatingTargetCollapsed[itemID] = collapsed
        if collapsed { collapsingItemIDs.insert(itemID) } else { collapsingItemIDs.remove(itemID) }
        let isSidebar = item === sidebarItem
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = ReaderMotion.panel
            ctx.timingFunction = ReaderMotion.easeOutTimingFunction()
            item.animator().isCollapsed = collapsed
        } completionHandler: { [weak self] in
            runOnMainActor {
                guard let self, self.collapseTokens[itemID] == token else { return }
                self.animatingTargetCollapsed.removeValue(forKey: itemID)
                self.collapsingItemIDs.remove(itemID)
                let actual = isSidebar ? self.sidebarItem.isCollapsed : self.inspectorItem.isCollapsed
                let desired = isSidebar ? self.desiredSidebarCollapsed : self.desiredInspectorCollapsed
                if actual != desired { self.notifyCollapseChange(isSidebar: isSidebar, collapsed: actual) }
            }
        }
    }

    @discardableResult
    private func applyInitialWidthsIfNeeded(layoutIfNeeded: Bool = false) -> Bool {
        let totalWidth = splitView.bounds.width
        guard !didSetInitialWidths, view.window != nil, totalWidth.isFinite, totalWidth > 0, splitView.arrangedSubviews.count >= 3 else { return false }
        didSetInitialWidths = true; isApplyingInitialWidths = true
        defer { isApplyingInitialWidths = false }
        if !sidebarItem.isCollapsed {
            splitView.setPosition(min(widthPersister.persistedWidth(forKey: SplitViewDefaultsKey.sidebarWidth, default: 260), totalWidth * 0.5), ofDividerAt: 0)
        }
        if !inspectorItem.isCollapsed {
            splitView.setPosition(max(totalWidth - widthPersister.persistedWidth(forKey: SplitViewDefaultsKey.inspectorWidth, default: 360), totalWidth * 0.5), ofDividerAt: 1)
        }
        if layoutIfNeeded { splitView.layoutSubtreeIfNeeded() }
        return true
    }

    override func viewWillAppear() { super.viewWillAppear(); applyInitialWidthsIfNeeded(layoutIfNeeded: true) }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard let window = view.window else { return }
        if !didInstallChrome {
            didInstallChrome = true
            let toolbar = NSToolbar(identifier: "annotview.reader.\(UUID().uuidString)")
            toolbar.delegate = self; toolbar.displayMode = .iconOnly; toolbar.allowsUserCustomization = false
            window.toolbarStyle = .unified; window.toolbar = toolbar
            syncInspectorToolbarItems()
            window.titlebarAppearsTransparent = true; window.titlebarSeparatorStyle = .none
        }
        applyInitialWidthsIfNeeded(layoutIfNeeded: true)
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        if !animatingTargetCollapsed.isEmpty {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0
                for item in [sidebarItem, inspectorItem] {
                    if let target = animatingTargetCollapsed.removeValue(forKey: ObjectIdentifier(item)) {
                        item.animator().isCollapsed = target
                    }
                }
            }
            collapsingItemIDs.removeAll()
        }
        flushPendingWidthPersistence()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        if let host = view.superview, let cv = view.window?.contentView, host !== cv, host.frame != cv.bounds {
            host.translatesAutoresizingMaskIntoConstraints = true
            host.autoresizingMask = [.width, .height]
            host.frame = cv.bounds
        }
        applyInitialWidthsIfNeeded()
        if let height = view.window?.contentView?.safeAreaInsets.top, reportedChromeHeight != height {
            reportedChromeHeight = height
            DispatchQueue.main.async { [weak self] in if self?.view.window != nil { self?.onChromeHeightChange(height) } }
        }
        let width = splitView.bounds.width
        if animatingTargetCollapsed.isEmpty {
            if width > 0 && width < 860, !desiredSidebarCollapsed, !desiredInspectorCollapsed, !didAutoCollapseNarrow {
                didAutoCollapseNarrow = true
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.view.window != nil, self.splitView.bounds.width < 860,
                          !self.desiredSidebarCollapsed, !self.desiredInspectorCollapsed else { return }
                    self.onSidebarChange(false)
                }
            } else if width >= 900 {
                didAutoCollapseNarrow = false
            }
        }
    }

    override func splitViewDidResizeSubviews(_ notification: Notification) {
        guard view.window != nil, !isApplyingInitialWidths, animatingTargetCollapsed.isEmpty, splitView.arrangedSubviews.count == 3 else { return }
        let sideW = (!sidebarItem.isCollapsed && !collapsingItemIDs.contains(ObjectIdentifier(sidebarItem))) ? Double(sidebarHost.view.frame.width) : nil
        let inspW = (!inspectorItem.isCollapsed && !collapsingItemIDs.contains(ObjectIdentifier(inspectorItem))) ? Double(inspectorHost.view.frame.width) : nil
        widthPersister.record(sidebarWidth: sideW, inspectorWidth: inspW)
    }

    // MARK: - NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        var items: [NSToolbarItem.Identifier] = [ToolbarID.sidebar, .sidebarTrackingSeparator, .flexibleSpace, ToolbarID.toolColor, ToolbarID.tools]
        if !desiredInspectorCollapsed {
            items += [.inspectorTrackingSeparator, .flexibleSpace]
            if hasAnnotations { items.append(ToolbarID.filter) }
        }
        items.append(ToolbarID.inspector)
        return items
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [ToolbarID.sidebar, .sidebarTrackingSeparator, .flexibleSpace, ToolbarID.toolColor, ToolbarID.tools, .inspectorTrackingSeparator, ToolbarID.filter, ToolbarID.inspector]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if id == .sidebarTrackingSeparator || id == .inspectorTrackingSeparator {
            let div = id == .sidebarTrackingSeparator ? 0 : 1
            return div < splitView.arrangedSubviews.count - 1 ? NSTrackingSeparatorToolbarItem(identifier: id, splitView: splitView, dividerIndex: div) : nil
        }
        if id == ToolbarID.toolColor || id == ToolbarID.filter {
            let item = NSMenuToolbarItem(itemIdentifier: id)
            item.isBordered = true; item.showsIndicator = false
            item.label = id == ToolbarID.toolColor ? "Annotation Color" : "Filter Annotations"
            if id == ToolbarID.toolColor { colorToolbarItem = item; colorMenuBuilt = false; lastColorToolbarColor = nil; refreshColorToolbarItem() }
            else { filterToolbarItem = item; filterMenuBuilt = false; configureFilterToolbarItem(item) }
            return item
        }
        let item = NSToolbarItem(itemIdentifier: id)
        if id == ToolbarID.tools {
            item.isBordered = false; item.view = NSHostingView(rootView: toolsRoot); item.label = "Annotation Tool"
            return item
        }
        let isSidebar = id == ToolbarID.sidebar
        guard isSidebar || id == ToolbarID.inspector else { return nil }
        let target = ClosureActionTarget { [weak self] _ in
            guard let self else { return }
            if isSidebar { self.onSidebarChange(self.desiredSidebarCollapsed) } else { self.onInspectorChange(self.desiredInspectorCollapsed) }
        }
        actions.append(target)
        item.image = NSImage.bundleTemplateIcon(isSidebar ? "panel-left" : "panel-right", size: NSSize(width: 18, height: 18))
        item.label = isSidebar ? "Pages and Outline" : "Annotations"
        item.toolTip = isSidebar ? "Show or hide pages and outline" : "Show or hide annotations inspector"
        item.target = target; item.action = #selector(ClosureActionTarget.trigger); item.isBordered = true
        return item
    }

    private func refreshColorToolbarItem() {
        guard let item = colorToolbarItem else { return }
        guard let kind = annotationTool.annotationKind else {
            if !item.isHidden { item.isHidden = true }
            return
        }
        if item.isHidden { item.isHidden = false }
        let current = AnnotationColorMemory.shared.color(for: kind)
        let opaqueKey = Annotation.Color(red: current.red, green: current.green, blue: current.blue, alpha: 1)
        if lastColorToolbarColor != opaqueKey || item.image == nil {
            lastColorToolbarColor = opaqueKey
            if let cached = ReaderToolbarImageCache.buttonSwatches[opaqueKey] {
                item.image = cached
            } else {
                let img = Self.swatchImage(for: opaqueKey, diameter: 14)
                ReaderToolbarImageCache.buttonSwatches[opaqueKey] = img
                item.image = img
            }
        }
        let nextToolTip = "Choose \(annotationTool.label.lowercased()) color"
        if item.toolTip != nextToolTip { item.toolTip = nextToolTip }
        colorMenuTarget.handler = { sender in
            guard let c = (sender as? NSMenuItem)?.representedObject as? Annotation.Color else { return }
            AnnotationColorMemory.shared.set(.init(red: c.red, green: c.green, blue: c.blue, alpha: kind == .highlight ? 0.4 : 1), for: kind)
        }
        if !colorMenuBuilt || item.menu.items.count != readerColorPresets.count {
            if ReaderToolbarImageCache.presetSwatches.count != readerColorPresets.count {
                ReaderToolbarImageCache.presetSwatches = readerColorPresets.map { Self.swatchImage(for: $0.color, diameter: 12) }
            }
            let menu = NSMenu(); menu.autoenablesItems = false
            for (idx, preset) in readerColorPresets.enumerated() {
                let mi = NSMenuItem(title: preset.name, action: #selector(ClosureActionTarget.fire(_:)), keyEquivalent: "")
                mi.target = colorMenuTarget; mi.representedObject = preset.color
                mi.image = ReaderToolbarImageCache.presetSwatches[idx]
                let matches = abs(current.red - preset.color.red) < 0.02 && abs(current.green - preset.color.green) < 0.02 && abs(current.blue - preset.color.blue) < 0.02
                mi.state = matches ? .on : .off
                menu.addItem(mi)
            }
            item.menu = menu
            colorMenuBuilt = true
        } else {
            for (mi, preset) in zip(item.menu.items, readerColorPresets) {
                let matches = abs(current.red - preset.color.red) < 0.02 && abs(current.green - preset.color.green) < 0.02 && abs(current.blue - preset.color.blue) < 0.02
                let desired: NSControl.StateValue = matches ? .on : .off
                if mi.state != desired { mi.state = desired }
            }
        }
    }

    private func refreshFilterToolbarItem(syncToolbar: Bool = true) {
        if syncToolbar { syncInspectorToolbarItems() }
        if let item = filterToolbarItem { configureFilterToolbarItem(item) }
    }

    private func configureFilterToolbarItem(_ item: NSMenuToolbarItem) {
        let hide = desiredInspectorCollapsed || !hasAnnotations
        if item.isHidden != hide { item.isHidden = hide }
        guard !hide else { return }
        if item.image == nil { item.image = ReaderToolbarImageCache.filterIcon }
        let nextToolTip = "Filter annotations by status (\(statusFilter?.displayName ?? "All Statuses"))"
        if item.toolTip != nextToolTip { item.toolTip = nextToolTip }
        filterMenuTarget.onSelect = { [weak self] in self?.onStatusFilterChange($0) }
        let expectedCount = 2 + Annotation.Status.selectableCases.count
        if filterMenuBuilt, item.menu.items.count == expectedCount {
            AnnotationStatusMenu.updateSelection(statusFilter, in: item.menu)
        } else {
            item.menu = AnnotationStatusMenu.make(selection: statusFilter, includeAll: true, target: filterMenuTarget)
            filterMenuBuilt = true
        }
    }

    private func syncInspectorToolbarItems() {
        guard !isSyncingToolbar, let toolbar = view.window?.toolbar else { return }
        isSyncingToolbar = true; defer { isSyncingToolbar = false }
        let desired = toolbarDefaultItemIdentifiers(toolbar)
        if toolbar.items.map(\.itemIdentifier) == desired { return }

        // Keep existing items already matching `desired` in order so stable toolbar controls
        // are never torn down, and remove every extraneous or out-of-order item first so
        // `insertItem` can never collide with an existing non-repeatable identifier.
        var keptIndices = Set<Int>()
        var searchStart = 0
        for id in desired {
            if let match = toolbar.items[searchStart...].firstIndex(where: { $0.itemIdentifier == id }) {
                keptIndices.insert(match)
                searchStart = match + 1
            }
        }
        for idx in toolbar.items.indices.reversed() where !keptIndices.contains(idx) {
            let id = toolbar.items[idx].itemIdentifier
            toolbar.removeItem(at: idx)
            if id == ToolbarID.filter { filterToolbarItem = nil; filterMenuBuilt = false; filterMenuTarget.onSelect = nil }
            else if id == ToolbarID.toolColor { colorToolbarItem = nil; colorMenuBuilt = false; lastColorToolbarColor = nil }
        }
        var currentIdx = 0
        for id in desired {
            if currentIdx < toolbar.items.count, toolbar.items[currentIdx].itemIdentifier == id {
                currentIdx += 1
                continue
            }
            let isRepeatable = id == .flexibleSpace || id == .space
            if !isRepeatable, toolbar.items.contains(where: { $0.itemIdentifier == id }) { continue }
            let beforeCount = toolbar.items.count
            toolbar.insertItem(withItemIdentifier: id, at: min(currentIdx, beforeCount))
            if toolbar.items.count > beforeCount { currentIdx += 1 }
        }
    }

    static func swatchImage(for color: Annotation.Color, diameter: CGFloat) -> NSImage {
        let img = NSImage(size: NSSize(width: diameter, height: diameter), flipped: false) { bounds in
            let path = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5))
            NSColor(red: color.red, green: color.green, blue: color.blue, alpha: 1).setFill(); path.fill()
            NSColor.labelColor.withAlphaComponent(0.22).setStroke(); path.lineWidth = 1; path.stroke()
            return true
        }
        img.isTemplate = false
        return img
    }
}
