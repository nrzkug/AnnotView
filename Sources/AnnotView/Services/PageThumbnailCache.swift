import AppKit
import PDFKit

/// Bounded multi-core background rasterizer using CoreGraphics (`CGPDFDocument` + `CGContext`)
/// so sidebar thumbnail generation and annotation compositing run concurrently off the main thread.
actor PDFPageRasterizer {
    struct RenderDescriptor: Sendable {
        let pageIndex: Int
        let cropBox: CGRect
        let rotation: Int
        let cropBoxTransform: CGAffineTransform
        let scale: CGFloat
        let backingScale: CGFloat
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

    private struct WorkerLease: @unchecked Sendable {
        let generation: UInt64
        let canonicalURL: URL
        var documentBox: DocumentBox?
    }

    private let maxConcurrency: Int
    private var activeWorkers = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var idleDocuments: [DocumentBox] = []
    private var cachedURL: (raw: URL, canonical: URL)?
    private var poolGeneration: UInt64 = 0
    private var lastResetGeneration: UInt64 = 0

    init(maxConcurrency: Int = max(2, min(4, ProcessInfo.processInfo.activeProcessorCount))) {
        self.maxConcurrency = max(1, maxConcurrency)
    }

    func reset(generation: UInt64? = nil) {
        if let generation {
            guard generation > lastResetGeneration else { return }
            lastResetGeneration = generation
        }
        poolGeneration &+= 1
        idleDocuments.removeAll()
        cachedURL = nil
    }

    private func syncResetGeneration(_ resetGeneration: UInt64) {
        if resetGeneration > lastResetGeneration {
            lastResetGeneration = resetGeneration
            poolGeneration &+= 1
            idleDocuments.removeAll()
            cachedURL = nil
        }
    }

    func render(
        descriptor: RenderDescriptor,
        annotations: [Annotation],
        documentURL: URL,
        resetGeneration: UInt64 = 0
    ) async -> RenderedBitmap? {
        guard !Task.isCancelled else { return nil }
        if resetGeneration < lastResetGeneration {
            return nil
        }
        syncResetGeneration(resetGeneration)

        guard let lease = await acquireLease(for: documentURL, resetGeneration: resetGeneration) else {
            return nil
        }
        guard !Task.isCancelled else {
            releaseLease(lease)
            return nil
        }

        let (bitmap, updatedBox) = await Task.detached(priority: .userInitiated) {
            Self.rasterize(
                descriptor: descriptor,
                annotations: annotations,
                canonicalURL: lease.canonicalURL,
                existingBox: lease.documentBox
            )
        }.value

        var returnedLease = lease
        returnedLease.documentBox = updatedBox
        releaseLease(returnedLease)
        return bitmap
    }

    private func canonicalURL(for url: URL) -> URL {
        if let cachedURL, cachedURL.raw == url {
            return cachedURL.canonical
        }
        let resolved = url.resolvingSymlinksInPath()
        if let cachedURL, cachedURL.canonical != resolved {
            poolGeneration &+= 1
            idleDocuments.removeAll()
        }
        cachedURL = (raw: url, canonical: resolved)
        return resolved
    }

    private func acquireLease(for url: URL, resetGeneration: UInt64) async -> WorkerLease? {
        while activeWorkers >= maxConcurrency {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }
        if resetGeneration < lastResetGeneration {
            if !waiters.isEmpty {
                let next = waiters.removeFirst()
                next.resume()
            }
            return nil
        }
        syncResetGeneration(resetGeneration)
        activeWorkers += 1
        let canonical = canonicalURL(for: url)
        let box: DocumentBox?
        if let index = idleDocuments.lastIndex(where: { $0.url == canonical }) {
            box = idleDocuments.remove(at: index)
        } else {
            box = nil
        }
        return WorkerLease(generation: poolGeneration, canonicalURL: canonical, documentBox: box)
    }

    private func releaseLease(_ lease: WorkerLease) {
        if lease.generation == poolGeneration,
           let box = lease.documentBox,
           idleDocuments.count < maxConcurrency {
            idleDocuments.append(box)
        }
        activeWorkers = max(0, activeWorkers - 1)
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        }
    }

    nonisolated private static func rasterize(
        descriptor: RenderDescriptor,
        annotations: [Annotation],
        canonicalURL: URL,
        existingBox: DocumentBox?
    ) -> (RenderedBitmap?, DocumentBox?) {
        guard !Task.isCancelled else { return (nil, existingBox) }

        let docBox: DocumentBox
        if let existingBox, existingBox.url == canonicalURL {
            docBox = existingBox
        } else {
            guard let doc = CGPDFDocument(canonicalURL as CFURL) else {
                return (nil, nil)
            }
            if doc.isEncrypted && !doc.isUnlocked {
                _ = doc.unlockWithPassword("")
            }
            guard doc.isUnlocked else {
                return (nil, nil)
            }
            docBox = DocumentBox(url: canonicalURL, document: doc)
        }

        guard let cgPage = docBox.document.page(at: descriptor.pageIndex + 1) else {
            return (nil, docBox)
        }

        let isRotated = descriptor.rotation == 90 || descriptor.rotation == 270
        let boxWidth = isRotated ? descriptor.cropBox.height : descriptor.cropBox.width
        let boxHeight = isRotated ? descriptor.cropBox.width : descriptor.cropBox.height
        guard boxWidth > 0, boxHeight > 0 else { return (nil, docBox) }

        let logicalSize = CGSize(width: boxWidth * descriptor.scale, height: boxHeight * descriptor.scale)
        guard logicalSize.width > 0, logicalSize.height > 0 else { return (nil, docBox) }

        let pixelWidth = max(1, Int(ceil(logicalSize.width * descriptor.backingScale)))
        let pixelHeight = max(1, Int(ceil(logicalSize.height * descriptor.backingScale)))

        guard let context = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return (nil, docBox)
        }

        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))

        context.saveGState()
        context.scaleBy(
            x: CGFloat(pixelWidth) / boxWidth,
            y: CGFloat(pixelHeight) / boxHeight
        )
        context.concatenate(descriptor.cropBoxTransform)

        context.saveGState()
        context.clip(to: descriptor.cropBox)
        context.drawPDFPage(cgPage)
        context.restoreGState()

        if !annotations.isEmpty {
            AnnotationOverlayRenderer.draw(annotations, context: context)
        }
        context.restoreGState()

        guard !Task.isCancelled, let cgImage = context.makeImage() else { return (nil, docBox) }
        return (
            RenderedBitmap(
                cgImage: cgImage,
                logicalSize: logicalSize,
                memoryCost: pixelWidth * pixelHeight * 4
            ),
            docBox
        )
    }
}

/// Manages cached page thumbnails, in-flight task deduplication, and per-page invalidation.
@MainActor
final class PageThumbnailCache {
    private struct RenderedPageKey {
        let pageIndex: Int
        let scale: Int

        var rawValue: String {
            "\(pageIndex):\(scale)"
        }

        var value: NSString {
            rawValue as NSString
        }

        init(pageIndex: Int, scale: CGFloat) {
            self.pageIndex = pageIndex
            self.scale = Int((scale * 1_000).rounded())
        }
    }

    private let cache = NSCache<NSString, NSImage>()
    private var cachedKeysByPage: [Int: Set<NSString>] = [:]
    private var inFlightTasks: [String: (pageIndex: Int, task: Task<NSImage?, Never>)] = [:]
    private let rasterizer = PDFPageRasterizer()
    private var generation: UInt64 = 0
    private var pageGenerations: [Int: UInt64] = [:]

    init() {
        cache.countLimit = 64
        cache.totalCostLimit = 32 * 1_024 * 1_024
    }

    func cachedThumbnail(for pageIndex: Int, scale: CGFloat) -> NSImage? {
        let key = RenderedPageKey(pageIndex: pageIndex, scale: scale)
        return cache.object(forKey: key.value)
    }

    func renderPageAsync(
        pageIndex: Int,
        scale: CGFloat,
        document: PDFDocument?,
        documentURL: URL?,
        annotations: [Annotation]
    ) async -> NSImage? {
        let cacheKey = RenderedPageKey(pageIndex: pageIndex, scale: scale)
        if let cached = cache.object(forKey: cacheKey.value) {
            return cached
        }
        guard let page = document?.page(at: pageIndex) else { return nil }

        let pageBounds = page.bounds(for: .cropBox)
        let isRotated = page.rotation == 90 || page.rotation == 270
        let boxWidth = isRotated ? pageBounds.height : pageBounds.width
        let boxHeight = isRotated ? pageBounds.width : pageBounds.height
        let logicalSize = CGSize(width: boxWidth * scale, height: boxHeight * scale)
        guard boxWidth > 0, boxHeight > 0, logicalSize.width > 0, logicalSize.height > 0 else {
            return nil
        }

        let currentGeneration = generation
        let currentPageGeneration = pageGenerations[pageIndex] ?? 0
        let taskKey = "\(cacheKey.rawValue):\(currentGeneration):\(currentPageGeneration)"

        if let existing = inFlightTasks[taskKey] {
            return await existing.task.value
        }

        let descriptor = PDFPageRasterizer.RenderDescriptor(
            pageIndex: pageIndex,
            cropBox: pageBounds,
            rotation: page.rotation,
            cropBoxTransform: page.transform(for: .cropBox),
            scale: scale,
            backingScale: max(1.0, NSScreen.main?.backingScaleFactor ?? 2.0)
        )

        let task = Task<NSImage?, Never> { [weak self] in
            defer {
                self?.inFlightTasks.removeValue(forKey: taskKey)
            }
            if let documentURL,
               let bitmap = await self?.rasterizer.render(
                   descriptor: descriptor,
                   annotations: annotations,
                   documentURL: documentURL,
                   resetGeneration: currentGeneration
               ) {
                guard !Task.isCancelled,
                      let self,
                      self.generation == currentGeneration,
                      (self.pageGenerations[pageIndex] ?? 0) == currentPageGeneration else {
                    return nil
                }
                let image = NSImage(cgImage: bitmap.cgImage, size: bitmap.logicalSize)
                self.storeImage(image, key: cacheKey, cost: bitmap.memoryCost)
                return image
            }

            await Task.yield()
            guard !Task.isCancelled,
                  let self,
                  self.generation == currentGeneration,
                  (self.pageGenerations[pageIndex] ?? 0) == currentPageGeneration else {
                return nil
            }
            PDFKitDocumentBuilder.preparePage(page)
            let baseImage = page.thumbnail(of: logicalSize, for: .cropBox)
            let image = annotations.isEmpty
                ? baseImage
                : Self.compositeAnnotations(annotations, on: baseImage, page: page)
            let estimatedCost = max(1, Int(image.size.width * image.size.height * 4))
            self.storeImage(image, key: cacheKey, cost: estimatedCost)
            return image
        }

        inFlightTasks[taskKey] = (pageIndex: pageIndex, task: task)
        return await task.value
    }

    func renderPageSync(
        pageIndex: Int,
        scale: CGFloat,
        page: PDFPage,
        annotations: [Annotation]
    ) -> NSImage {
        let cacheKey = RenderedPageKey(pageIndex: pageIndex, scale: scale)
        if let cached = cache.object(forKey: cacheKey.value) { return cached }

        let pageBounds = page.bounds(for: .cropBox)
        let isRotated = page.rotation == 90 || page.rotation == 270
        let boxWidth = isRotated ? pageBounds.height : pageBounds.width
        let boxHeight = isRotated ? pageBounds.width : pageBounds.height
        let size = CGSize(width: boxWidth * scale, height: boxHeight * scale)
        PDFKitDocumentBuilder.preparePage(page)
        let baseImage = page.thumbnail(of: size, for: .cropBox)
        let image = annotations.isEmpty
            ? baseImage
            : Self.compositeAnnotations(annotations, on: baseImage, page: page)

        let estimatedCost = max(1, Int(image.size.width * image.size.height * 4))
        storeImage(image, key: cacheKey, cost: estimatedCost)
        return image
    }

    func invalidateAll() {
        generation &+= 1
        pageGenerations.removeAll()
        for entry in inFlightTasks.values {
            entry.task.cancel()
        }
        inFlightTasks.removeAll()
        cache.removeAllObjects()
        cachedKeysByPage.removeAll()
    }

    func invalidate(pages: Set<Int>) {
        guard !pages.isEmpty else { return }
        for pageIndex in pages {
            pageGenerations[pageIndex, default: 0] &+= 1
            if let keys = cachedKeysByPage.removeValue(forKey: pageIndex) {
                for key in keys {
                    cache.removeObject(forKey: key)
                }
            }
        }
        for (taskKey, entry) in inFlightTasks where pages.contains(entry.pageIndex) {
            entry.task.cancel()
            inFlightTasks.removeValue(forKey: taskKey)
        }
    }

    func reset() {
        invalidateAll()
        let currentGeneration = generation
        Task {
            await rasterizer.reset(generation: currentGeneration)
        }
    }

    private func storeImage(_ image: NSImage, key: RenderedPageKey, cost: Int) {
        let nsKey = key.value
        cache.setObject(image, forKey: nsKey, cost: cost)
        cachedKeysByPage[key.pageIndex, default: []].insert(nsKey)
    }

    private static func compositeAnnotations(
        _ pageAnnotations: [Annotation],
        on baseImage: NSImage,
        page: PDFPage
    ) -> NSImage {
        let size = baseImage.size
        guard size.width > 0, size.height > 0 else { return baseImage }
        let backingScale = max(1.0, NSScreen.main?.backingScaleFactor ?? 2.0)
        let pixelWidth = max(1, Int(ceil(size.width * backingScale)))
        let pixelHeight = max(1, Int(ceil(size.height * backingScale)))
        guard let context = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return baseImage
        }

        var rect = CGRect(origin: .zero, size: size)
        if let baseCG = baseImage.cgImage(forProposedRect: &rect, context: nil, hints: nil) {
            context.draw(baseCG, in: CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        } else {
            let nsContext = NSGraphicsContext(cgContext: context, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsContext
            context.saveGState()
            context.scaleBy(x: CGFloat(pixelWidth) / size.width, y: CGFloat(pixelHeight) / size.height)
            baseImage.draw(in: CGRect(origin: .zero, size: size))
            context.restoreGState()
            NSGraphicsContext.restoreGraphicsState()
        }

        let pageBounds = page.bounds(for: .cropBox)
        let isRotated = page.rotation == 90 || page.rotation == 270
        let boxWidth = isRotated ? pageBounds.height : pageBounds.width
        let boxHeight = isRotated ? pageBounds.width : pageBounds.height
        if boxWidth > 0, boxHeight > 0 {
            context.saveGState()
            context.scaleBy(
                x: CGFloat(pixelWidth) / boxWidth,
                y: CGFloat(pixelHeight) / boxHeight
            )
            context.concatenate(page.transform(for: .cropBox))
            AnnotationOverlayRenderer.draw(pageAnnotations, context: context)
            context.restoreGState()
        }

        guard let cgImage = context.makeImage() else { return baseImage }
        return NSImage(cgImage: cgImage, size: size)
    }
}
