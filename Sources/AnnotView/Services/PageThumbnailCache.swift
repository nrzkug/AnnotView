import AppKit
import PDFKit

private func rotatedBoxSize(_ box: CGRect, rotation: Int) -> CGSize {
    (rotation == 90 || rotation == 270) ? CGSize(width: box.height, height: box.width) : box.size
}

/// Bounded multi-core background rasterizer using CoreGraphics (`CGPDFDocument` + `CGContext`).
actor PDFPageRasterizer {
    struct RenderDescriptor: Sendable {
        let pageIndex: Int
        let cropBox: CGRect
        let rotation: Int
        let cropBoxTransform: CGAffineTransform
        let scale, backingScale: CGFloat
    }

    struct RenderedBitmap: @unchecked Sendable {
        let cgImage: CGImage
        let logicalSize: CGSize
        let memoryCost: Int
    }

    private struct DocumentBox: @unchecked Sendable {
        let url: URL
        let document: CGPDFDocument
    }

    private let maxConcurrency: Int
    private var activeWorkers = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var idleDocuments: [DocumentBox] = []
    private var idleReapTask: Task<Void, Never>?
    private var cachedURL: (raw: URL, canonical: URL)?
    private var poolGeneration: UInt64 = 0
    private var lastResetGeneration: UInt64 = 0

    private static let rgbSpace = CGColorSpaceCreateDeviceRGB()
    private static let opaqueBitmapInfo: UInt32 = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue

    init(maxConcurrency: Int = max(2, min(4, ProcessInfo.processInfo.activeProcessorCount))) {
        self.maxConcurrency = max(1, maxConcurrency)
    }

    func reset(generation: UInt64? = nil) {
        if let generation {
            guard generation > lastResetGeneration else { return }
            lastResetGeneration = generation
        }
        idleReapTask?.cancel(); idleReapTask = nil
        poolGeneration &+= 1
        idleDocuments.removeAll()
        cachedURL = nil
    }

    func render(descriptor: RenderDescriptor, annotations: [Annotation], documentURL: URL, resetGeneration: UInt64 = 0) async -> RenderedBitmap? {
        guard !Task.isCancelled, resetGeneration >= lastResetGeneration else { return nil }
        if resetGeneration > lastResetGeneration { reset(generation: resetGeneration) }

        while activeWorkers >= maxConcurrency {
            await withCheckedContinuation { waiters.append($0) }
        }
        if resetGeneration < lastResetGeneration {
            if !waiters.isEmpty { waiters.removeFirst().resume() }
            return nil
        }
        if resetGeneration > lastResetGeneration { reset(generation: resetGeneration) }
        idleReapTask?.cancel(); idleReapTask = nil
        activeWorkers += 1

        let canonical = canonicalURL(for: documentURL)
        let leaseGen = poolGeneration
        let existingBox = idleDocuments.lastIndex(where: { $0.url == canonical }).map { idleDocuments.remove(at: $0) }

        let (bitmap, updatedBox): (RenderedBitmap?, DocumentBox?)
        if Task.isCancelled {
            (bitmap, updatedBox) = (nil, existingBox)
        } else {
            (bitmap, updatedBox) = await Task.detached(priority: .userInitiated) {
                Self.rasterize(descriptor: descriptor, annotations: annotations, canonicalURL: canonical, existingBox: existingBox)
            }.value
        }

        if leaseGen == poolGeneration, let box = updatedBox, idleDocuments.count < maxConcurrency {
            idleDocuments.append(box)
        }
        activeWorkers = max(0, activeWorkers - 1)
        if !waiters.isEmpty {
            waiters.removeFirst().resume()
        } else if activeWorkers == 0, !idleDocuments.isEmpty {
            let targetGen = poolGeneration
            idleReapTask = Task {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                if activeWorkers == 0, poolGeneration == targetGen { idleDocuments.removeAll() }
                idleReapTask = nil
            }
        }
        return bitmap
    }

    private func canonicalURL(for url: URL) -> URL {
        if let cachedURL, cachedURL.raw == url { return cachedURL.canonical }
        let resolved = url.resolvingSymlinksInPath()
        if let cachedURL, cachedURL.canonical != resolved { poolGeneration &+= 1; idleDocuments.removeAll() }
        cachedURL = (url, resolved)
        return resolved
    }

    nonisolated private static func rasterize(
        descriptor d: RenderDescriptor, annotations: [Annotation], canonicalURL: URL, existingBox: DocumentBox?
    ) -> (RenderedBitmap?, DocumentBox?) {
        guard !Task.isCancelled else { return (nil, existingBox) }
        let docBox: DocumentBox
        if let existingBox, existingBox.url == canonicalURL {
            docBox = existingBox
        } else {
            guard let doc = CGPDFDocument(canonicalURL as CFURL) else { return (nil, nil) }
            if doc.isEncrypted && !doc.isUnlocked { _ = doc.unlockWithPassword("") }
            guard doc.isUnlocked else { return (nil, nil) }
            docBox = DocumentBox(url: canonicalURL, document: doc)
        }
        guard let cgPage = docBox.document.page(at: d.pageIndex + 1) else { return (nil, docBox) }

        let box = rotatedBoxSize(d.cropBox, rotation: d.rotation)
        guard box.width > 0, box.height > 0 else { return (nil, docBox) }
        let logical = CGSize(width: box.width * d.scale, height: box.height * d.scale)
        guard logical.width > 0, logical.height > 0 else { return (nil, docBox) }

        let pxW = max(1, Int(ceil(logical.width * d.backingScale))), pxH = max(1, Int(ceil(logical.height * d.backingScale)))
        guard let ctx = CGContext(data: nil, width: pxW, height: pxH, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: rgbSpace, bitmapInfo: opaqueBitmapInfo) else { return (nil, docBox) }

        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: pxW, height: pxH))
        ctx.saveGState()
        ctx.scaleBy(x: CGFloat(pxW) / box.width, y: CGFloat(pxH) / box.height)
        ctx.concatenate(d.cropBoxTransform)
        ctx.saveGState()
        ctx.clip(to: d.cropBox)
        ctx.drawPDFPage(cgPage)
        ctx.restoreGState()
        if !annotations.isEmpty { AnnotationOverlayRenderer.draw(annotations, context: ctx) }
        ctx.restoreGState()

        guard !Task.isCancelled, let cgImage = ctx.makeImage() else { return (nil, docBox) }
        return (RenderedBitmap(cgImage: cgImage, logicalSize: logical, memoryCost: pxW * pxH * 4), docBox)
    }
}

/// Manages cached page thumbnails, in-flight task deduplication, and per-page invalidation.
@MainActor
final class PageThumbnailCache {
    private let cache = NSCache<NSString, NSImage>()
    private var cachedKeysByPage: [Int: Set<NSString>] = [:]
    private var inFlightTasks: [String: (pageIndex: Int, task: Task<NSImage?, Never>)] = [:]
    private let rasterizer = PDFPageRasterizer()
    private var generation: UInt64 = 0
    private var pageGenerations: [Int: UInt64] = [:]

    init() {
        cache.countLimit = 48
        cache.totalCostLimit = 12 * 1_024 * 1_024
    }

    private func cacheKey(pageIndex: Int, scale: CGFloat) -> String {
        "\(pageIndex):\(Int((scale * 1_000).rounded()))"
    }

    func cachedThumbnail(for pageIndex: Int, scale: CGFloat) -> NSImage? {
        cache.object(forKey: cacheKey(pageIndex: pageIndex, scale: scale) as NSString)
    }

    func renderPageAsync(
        pageIndex: Int, scale: CGFloat, document: PDFDocument?, documentURL: URL?, annotations: [Annotation]
    ) async -> NSImage? {
        let key = cacheKey(pageIndex: pageIndex, scale: scale)
        if let cached = cache.object(forKey: key as NSString) { return cached }
        guard let page = document?.page(at: pageIndex) else { return nil }

        let bounds = page.bounds(for: .cropBox)
        let box = rotatedBoxSize(bounds, rotation: page.rotation)
        let logical = CGSize(width: box.width * scale, height: box.height * scale)
        guard box.width > 0, box.height > 0, logical.width > 0, logical.height > 0 else { return nil }

        let gen = generation, pageGen = pageGenerations[pageIndex] ?? 0
        let taskKey = "\(key):\(gen):\(pageGen)"
        if let existing = inFlightTasks[taskKey] { return await existing.task.value }

        let descriptor = PDFPageRasterizer.RenderDescriptor(
            pageIndex: pageIndex, cropBox: bounds, rotation: page.rotation,
            cropBoxTransform: page.transform(for: .cropBox), scale: scale,
            backingScale: max(1.0, NSScreen.main?.backingScaleFactor ?? 2.0)
        )
        let task = Task<NSImage?, Never> { [weak self] in
            defer { self?.inFlightTasks.removeValue(forKey: taskKey) }
            if let documentURL,
               let bitmap = await self?.rasterizer.render(descriptor: descriptor, annotations: annotations, documentURL: documentURL, resetGeneration: gen) {
                guard !Task.isCancelled, let self, self.generation == gen, (self.pageGenerations[pageIndex] ?? 0) == pageGen else { return nil }
                let image = NSImage(cgImage: bitmap.cgImage, size: bitmap.logicalSize)
                self.storeImage(image, key: key, pageIndex: pageIndex, cost: bitmap.memoryCost)
                return image
            }
            await Task.yield()
            guard !Task.isCancelled, let self, self.generation == gen, (self.pageGenerations[pageIndex] ?? 0) == pageGen else { return nil }
            return self.renderFallback(page: page, size: logical, annotations: annotations, key: key, pageIndex: pageIndex)
        }
        inFlightTasks[taskKey] = (pageIndex, task)
        return await task.value
    }

    func renderPageSync(pageIndex: Int, scale: CGFloat, page: PDFPage, annotations: [Annotation]) -> NSImage {
        let key = cacheKey(pageIndex: pageIndex, scale: scale)
        if let cached = cache.object(forKey: key as NSString) { return cached }
        let box = rotatedBoxSize(page.bounds(for: .cropBox), rotation: page.rotation)
        let size = CGSize(width: box.width * scale, height: box.height * scale)
        return renderFallback(page: page, size: size, annotations: annotations, key: key, pageIndex: pageIndex)
    }

    func invalidateAll() {
        generation &+= 1
        pageGenerations.removeAll()
        inFlightTasks.values.forEach { $0.task.cancel() }
        inFlightTasks.removeAll()
        cache.removeAllObjects()
        cachedKeysByPage.removeAll()
    }

    func invalidate(pages: Set<Int>) {
        guard !pages.isEmpty else { return }
        for idx in pages {
            pageGenerations[idx, default: 0] &+= 1
            cachedKeysByPage.removeValue(forKey: idx)?.forEach { cache.removeObject(forKey: $0) }
        }
        for (k, entry) in inFlightTasks where pages.contains(entry.pageIndex) {
            entry.task.cancel()
            inFlightTasks.removeValue(forKey: k)
        }
    }

    func reset() {
        invalidateAll()
        let gen = generation
        Task { await rasterizer.reset(generation: gen) }
    }

    private func renderFallback(page: PDFPage, size: CGSize, annotations: [Annotation], key: String, pageIndex: Int) -> NSImage {
        PDFKitDocumentBuilder.preparePage(page)
        let base = page.thumbnail(of: size, for: .cropBox)
        let image = annotations.isEmpty ? base : Self.compositeAnnotations(annotations, on: base, page: page)
        storeImage(image, key: key, pageIndex: pageIndex, cost: max(1, Int(image.size.width * image.size.height * 4)))
        return image
    }

    private func storeImage(_ image: NSImage, key: String, pageIndex: Int, cost: Int) {
        let nsKey = key as NSString
        cache.setObject(image, forKey: nsKey, cost: cost)
        cachedKeysByPage[pageIndex, default: []].insert(nsKey)
    }

    private static func compositeAnnotations(_ annotations: [Annotation], on baseImage: NSImage, page: PDFPage) -> NSImage {
        let size = baseImage.size
        guard size.width > 0, size.height > 0 else { return baseImage }
        let scale = max(1.0, NSScreen.main?.backingScaleFactor ?? 2.0)
        let pxW = max(1, Int(ceil(size.width * scale))), pxH = max(1, Int(ceil(size.height * scale)))
        guard let ctx = CGContext(data: nil, width: pxW, height: pxH, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return baseImage
        }
        var rect = CGRect(origin: .zero, size: size)
        if let cg = baseImage.cgImage(forProposedRect: &rect, context: nil, hints: nil) {
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: pxW, height: pxH))
        } else {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            ctx.saveGState()
            ctx.scaleBy(x: CGFloat(pxW) / size.width, y: CGFloat(pxH) / size.height)
            baseImage.draw(in: rect)
            ctx.restoreGState()
            NSGraphicsContext.restoreGraphicsState()
        }
        let box = rotatedBoxSize(page.bounds(for: .cropBox), rotation: page.rotation)
        if box.width > 0, box.height > 0 {
            ctx.saveGState()
            ctx.scaleBy(x: CGFloat(pxW) / box.width, y: CGFloat(pxH) / box.height)
            ctx.concatenate(page.transform(for: .cropBox))
            AnnotationOverlayRenderer.draw(annotations, context: ctx)
            ctx.restoreGState()
        }
        return ctx.makeImage().map { NSImage(cgImage: $0, size: size) } ?? baseImage
    }
}
