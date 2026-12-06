import Darwin
import Foundation

/// Lightweight file-system watcher that detects external modifications to an open PDF.
@MainActor
final class DocumentFileWatcher {
    typealias Signature = PDFFileSignature

    private var watchedPath: String?
    private var knownSignature: PDFFileSignature?
    private var fileDescriptor: Int32 = -1
    private var source: DispatchSourceFileSystemObject?
    private var debounceTask: Task<Void, Never>?
    private var ioTask: Task<Void, Never>?
    private var watchGeneration: UInt64 = 0
    private var isSuppressed = false
    private var desiredSuppressed = false
    private var onExternalChange: (@MainActor () -> Void)?

    deinit { source?.cancel() }

    func watch(url: URL, onExternalChange: @escaping @MainActor () -> Void) {
        stop()
        watchGeneration &+= 1
        let gen = watchGeneration
        watchedPath = url.path
        self.onExternalChange = onExternalChange
        ioTask = Task.detached(priority: .utility) { [weak self] in
            let path = url.resolvingSymlinksInPath().path
            let (sig, fd) = Self.probe(path: path, currentFD: -1)
            await MainActor.run {
                guard let self, self.watchGeneration == gen else { if let fd, fd >= 0 { close(fd) }; return }
                self.watchedPath = path
                self.knownSignature = sig
                if let fd, fd >= 0 { self.attachDispatchSource(fileDescriptor: fd) }
            }
        }
    }

    func setSuppressed(_ suppressed: Bool) {
        desiredSuppressed = suppressed
        if suppressed {
            isSuppressed = true; debounceTask?.cancel(); debounceTask = nil
        } else if watchedPath != nil {
            refreshSignatureAndReattachIfNeeded()
        } else {
            isSuppressed = false
        }
    }

    func acknowledgeCurrentVersion() { refreshSignatureAndReattachIfNeeded() }

    func stop() {
        watchGeneration &+= 1
        debounceTask?.cancel(); debounceTask = nil
        ioTask?.cancel(); ioTask = nil
        source?.cancel(); source = nil
        fileDescriptor = -1; watchedPath = nil; knownSignature = nil; onExternalChange = nil
        isSuppressed = false; desiredSuppressed = false
    }

    private func refreshSignatureAndReattachIfNeeded() {
        guard let path = watchedPath else { return }
        let gen = watchGeneration, currentFD = fileDescriptor
        ioTask?.cancel()
        ioTask = Task.detached(priority: .utility) { [weak self] in
            let (sig, newFD) = Self.probe(path: path, currentFD: currentFD)
            await MainActor.run {
                guard let self, self.watchGeneration == gen else { if let newFD, newFD >= 0 { close(newFD) }; return }
                self.knownSignature = sig
                if let newFD, newFD >= 0 { self.attachDispatchSource(fileDescriptor: newFD) }
                if !self.desiredSuppressed { self.isSuppressed = false }
            }
        }
    }

    private func attachDispatchSource(fileDescriptor fd: Int32) {
        source?.cancel(); source = nil
        fileDescriptor = fd
        let ds = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .delete, .rename, .attrib, .extend], queue: .main)
        ds.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.handleFileSystemEvent() } }
        ds.setCancelHandler { close(fd) }
        source = ds
        ds.resume()
    }

    nonisolated private static func probe(path: String, currentFD: Int32) -> (PDFFileSignature?, Int32?) {
        let sig = PDFFileSignature.current(atPath: path)
        var needReopen = currentFD < 0
        if !needReopen {
            var fdStat = Darwin.stat(), pathStat = Darwin.stat()
            needReopen = fstat(currentFD, &fdStat) != 0 || stat(path, &pathStat) != 0 || fdStat.st_ino != pathStat.st_ino
        }
        let newFD: Int32? = needReopen ? { let fd = open(path, O_EVTONLY); return fd >= 0 ? fd : nil }() : nil
        return (sig, newFD)
    }

    private func handleFileSystemEvent() {
        guard !isSuppressed, let path = watchedPath else { return }
        let gen = watchGeneration
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self, self.watchGeneration == gen, !self.isSuppressed else { return }
            let fd = self.fileDescriptor
            let (current, newFD) = await Task.detached(priority: .utility) { Self.probe(path: path, currentFD: fd) }.value
            guard !Task.isCancelled, self.watchGeneration == gen, !self.isSuppressed else {
                if let newFD, newFD >= 0 { close(newFD) }
                return
            }
            if let newFD, newFD >= 0 { self.attachDispatchSource(fileDescriptor: newFD) }
            if let current, current != self.knownSignature { self.onExternalChange?() }
        }
    }
}
