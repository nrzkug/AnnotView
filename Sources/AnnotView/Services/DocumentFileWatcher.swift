import Darwin
import Foundation

/// Lightweight file-system watcher that detects external modifications to an open PDF.
/// Tracks POSIX `stat` metadata so self-writes can update the known signature without triggering alerts.
@MainActor
final class DocumentFileWatcher {
    struct Signature: Equatable, Sendable {
        let size: Int64
        let inode: UInt64
        let mtimeSec: Int
        let mtimeNsec: Int

        static func current(for url: URL) -> Signature? {
            let path = url.resolvingSymlinksInPath().path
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

    private var watchedURL: URL?
    private var knownSignature: Signature?
    private var fileDescriptor: Int32 = -1
    private var source: DispatchSourceFileSystemObject?
    private var debounceTask: Task<Void, Never>?
    private var isSuppressed = false
    private var onExternalChange: (@MainActor () -> Void)?

    deinit {
        source?.cancel()
    }

    func watch(url: URL, onExternalChange: @escaping @MainActor () -> Void) {
        stop()
        let canonical = url.resolvingSymlinksInPath()
        watchedURL = canonical
        knownSignature = Signature.current(for: canonical)
        self.onExternalChange = onExternalChange
        attachDispatchSource(to: canonical)
    }

    /// Suppresses external change notifications while AnnotView itself is writing to disk.
    func setSuppressed(_ suppressed: Bool) {
        isSuppressed = suppressed
        if !suppressed, let url = watchedURL {
            knownSignature = Signature.current(for: url)
            // Atomic replacement swaps the inode; re-attach the vnode watcher to the new file.
            reattachIfInodeChanged(for: url)
        }
    }

    func acknowledgeCurrentVersion() {
        guard let url = watchedURL else { return }
        knownSignature = Signature.current(for: url)
        reattachIfInodeChanged(for: url)
    }

    func stop() {
        debounceTask?.cancel()
        debounceTask = nil
        source?.cancel()
        source = nil
        fileDescriptor = -1
        watchedURL = nil
        knownSignature = nil
        onExternalChange = nil
        isSuppressed = false
    }

    private func attachDispatchSource(to url: URL) {
        source?.cancel()
        source = nil
        fileDescriptor = -1

        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        fileDescriptor = fd

        let dispatchSource = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename, .attrib, .extend],
            queue: .main
        )
        dispatchSource.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleFileSystemEvent()
            }
        }
        dispatchSource.setCancelHandler {
            close(fd)
        }
        source = dispatchSource
        dispatchSource.resume()
    }

    private func reattachIfInodeChanged(for url: URL) {
        guard fileDescriptor >= 0 else {
            attachDispatchSource(to: url)
            return
        }
        var fdStat = Darwin.stat()
        var pathStat = Darwin.stat()
        if fstat(fileDescriptor, &fdStat) != 0
            || stat(url.path, &pathStat) != 0
            || fdStat.st_ino != pathStat.st_ino {
            attachDispatchSource(to: url)
        }
    }

    private func handleFileSystemEvent() {
        guard !isSuppressed, let url = watchedURL else { return }
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self, !self.isSuppressed else { return }
            self.reattachIfInodeChanged(for: url)
            guard let current = Signature.current(for: url) else { return }
            if current != self.knownSignature {
                self.onExternalChange?()
            }
        }
    }
}
