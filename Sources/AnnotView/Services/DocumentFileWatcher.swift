import Darwin
import Foundation

/// Lightweight file-system watcher that detects external modifications to an open PDF.
/// Tracks POSIX `stat` metadata off the main thread so self-writes can update the known
/// signature without blocking `@MainActor` or triggering spurious external-change alerts.
@MainActor
final class DocumentFileWatcher {
    struct Signature: Equatable, Sendable {
        let size: Int64
        let inode: UInt64
        let mtimeSec: Int
        let mtimeNsec: Int

        nonisolated static func current(for url: URL) -> Signature? {
            current(forPath: url.resolvingSymlinksInPath().path)
        }

        nonisolated static func current(forPath path: String) -> Signature? {
            var st = Darwin.stat()
            guard stat(path, &st) == 0 else { return nil }
            return Signature(
                size: Int64(st.st_size),
                inode: UInt64(st.st_ino),
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec
            )
        }
    }

    private var watchedPath: String?
    private var knownSignature: Signature?
    private var fileDescriptor: Int32 = -1
    private var source: DispatchSourceFileSystemObject?
    private var debounceTask: Task<Void, Never>?
    private var ioTask: Task<Void, Never>?
    private var watchGeneration: UInt64 = 0
    private var isSuppressed = false
    private var desiredSuppressed = false
    private var onExternalChange: (@MainActor () -> Void)?

    deinit {
        source?.cancel()
    }

    func watch(url: URL, onExternalChange: @escaping @MainActor () -> Void) {
        stop()
        watchGeneration &+= 1
        let generation = watchGeneration
        self.watchedPath = url.path
        self.onExternalChange = onExternalChange

        ioTask = Task.detached(priority: .utility) { [weak self] in
            let canonicalPath = url.resolvingSymlinksInPath().path
            let signature = Signature.current(forPath: canonicalPath)
            let fd = open(canonicalPath, O_EVTONLY)
            await MainActor.run {
                guard let self, self.watchGeneration == generation else {
                    if fd >= 0 { close(fd) }
                    return
                }
                self.watchedPath = canonicalPath
                self.knownSignature = signature
                if fd >= 0 {
                    self.attachDispatchSource(fileDescriptor: fd)
                }
            }
        }
    }

    /// Suppresses external change notifications while AnnotView itself is writing to disk.
    func setSuppressed(_ suppressed: Bool) {
        desiredSuppressed = suppressed
        if suppressed {
            isSuppressed = true
            debounceTask?.cancel()
            debounceTask = nil
        } else {
            guard watchedPath != nil else {
                isSuppressed = false
                return
            }
            refreshSignatureAndReattachIfNeeded()
        }
    }

    func acknowledgeCurrentVersion() {
        refreshSignatureAndReattachIfNeeded()
    }

    func stop() {
        watchGeneration &+= 1
        debounceTask?.cancel()
        debounceTask = nil
        ioTask?.cancel()
        ioTask = nil
        source?.cancel()
        source = nil
        fileDescriptor = -1
        watchedPath = nil
        knownSignature = nil
        onExternalChange = nil
        isSuppressed = false
        desiredSuppressed = false
    }

    private func refreshSignatureAndReattachIfNeeded() {
        guard let path = watchedPath else { return }
        let generation = watchGeneration
        let currentFD = fileDescriptor
        ioTask?.cancel()
        ioTask = Task.detached(priority: .utility) { [weak self] in
            let signature = Signature.current(forPath: path)
            let newFD = Self.reopenIfInodeChanged(path: path, currentFD: currentFD)
            await MainActor.run {
                guard let self, self.watchGeneration == generation else {
                    if let newFD, newFD >= 0 { close(newFD) }
                    return
                }
                self.knownSignature = signature
                if let newFD, newFD >= 0 {
                    self.attachDispatchSource(fileDescriptor: newFD)
                }
                if !self.desiredSuppressed {
                    self.isSuppressed = false
                }
            }
        }
    }

    private func attachDispatchSource(fileDescriptor fd: Int32) {
        source?.cancel()
        source = nil
        fileDescriptor = fd

        let dispatchSource = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename, .attrib, .extend],
            queue: .main
        )
        dispatchSource.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.handleFileSystemEvent()
            }
        }
        dispatchSource.setCancelHandler {
            close(fd)
        }
        source = dispatchSource
        dispatchSource.resume()
    }

    nonisolated private static func reopenIfInodeChanged(path: String, currentFD: Int32) -> Int32? {
        if currentFD < 0 {
            let fd = open(path, O_EVTONLY)
            return fd >= 0 ? fd : nil
        }
        var fdStat = Darwin.stat()
        var pathStat = Darwin.stat()
        if fstat(currentFD, &fdStat) != 0
            || stat(path, &pathStat) != 0
            || fdStat.st_ino != pathStat.st_ino {
            let fd = open(path, O_EVTONLY)
            return fd >= 0 ? fd : nil
        }
        return nil
    }

    private func handleFileSystemEvent() {
        guard !isSuppressed, let path = watchedPath else { return }
        let generation = watchGeneration
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled,
                  let self,
                  self.watchGeneration == generation,
                  !self.isSuppressed else { return }
            let currentFD = self.fileDescriptor
            let (current, newFD) = await Task.detached(priority: .utility) {
                let sig = Signature.current(forPath: path)
                let reopened = Self.reopenIfInodeChanged(path: path, currentFD: currentFD)
                return (sig, reopened)
            }.value
            guard !Task.isCancelled,
                  self.watchGeneration == generation,
                  !self.isSuppressed else {
                if let newFD, newFD >= 0 { close(newFD) }
                return
            }
            if let newFD, newFD >= 0 {
                self.attachDispatchSource(fileDescriptor: newFD)
            }
            guard let current else { return }
            if current != self.knownSignature {
                self.onExternalChange?()
            }
        }
    }
}
