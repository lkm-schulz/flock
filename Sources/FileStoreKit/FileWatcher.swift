import Foundation

/// Calls `onChange` (debounced) after the file at `url` is written, replaced, created or deleted.
/// A directory at `url` also reports entries added, removed or renamed inside it.
///
/// Watches two vnodes with `DispatchSource`:
/// - the nearest existing ancestor directory of the file, for entries added, removed or renamed (atomic-replace saves,
///   creation, deletion, and creation of missing parent directories);
/// - the file itself while it exists, for in-place writes.
/// After every event both watches are re-armed, so a replaced file or a newly created directory is followed.
/// A directory event calls `onChange` only when the file appeared, disappeared or was replaced, or the watched
/// directory moved, so changes of other entries in that directory stay silent.
///
/// Thread safety: every mutable property is read and written on `queue` only; `onChange` runs on `queue`.
public final class FileWatcher: @unchecked Sendable {
    private let url: URL
    private let debounce: DispatchTimeInterval
    private let onChange: @Sendable () -> Void
    private let queue = DispatchQueue(label: "HerdrView.FileWatcher")

    private var directorySource: (path: String, source: DispatchSourceFileSystemObject)?
    private var fileSource: (inode: UInt64, source: DispatchSourceFileSystemObject)?
    private var pending: DispatchWorkItem?
    private var cancelled = false

    public init(url: URL, debounce: DispatchTimeInterval = .milliseconds(100), onChange: @escaping @Sendable () -> Void) {
        self.url = url.standardizedFileURL
        self.debounce = debounce
        self.onChange = onChange
    }

    /// Arms the watches; call once. Events after `start` returns are reported.
    public func start() {
        queue.sync { rearm() }
    }

    /// Stops watching. Asynchronous, so callable from `onChange`; a callback already queued may still run.
    public func cancel() {
        queue.async { [self] in
            cancelled = true
            pending?.cancel()
            directorySource?.source.cancel()
            fileSource?.source.cancel()
            directorySource = nil
            fileSource = nil
        }
    }

    private func handleEvent(fromFile: Bool) {
        guard !cancelled else { return }
        let before = (directorySource?.path, fileSource?.inode)
        rearm()
        if fromFile || before != (directorySource?.path, fileSource?.inode) { scheduleCallback() }
    }

    private func scheduleCallback() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.cancelled else { return }
            self.onChange()
        }
        pending = work
        queue.asyncAfter(deadline: .now() + debounce, execute: work)
    }

    /// Points both watches at the current directory and file. A directory or file can appear between choosing a
    /// path and arming its watch, which no event reports; so the loop re-checks after arming and, when the state
    /// moved, arms again and schedules a callback.
    private func rearm() {
        var moved = false
        while true {
            let directory = nearestExistingDirectory(url.deletingLastPathComponent())
            if directorySource?.path != directory {
                directorySource?.source.cancel()
                directorySource = watch(directory, mask: [.write, .delete, .rename, .link], isFile: false).map { (directory, $0) }
            }
            let inode = currentInode()
            if fileSource?.inode != inode || fileSource?.source.isCancelled == true {
                fileSource?.source.cancel()
                fileSource = inode.flatMap { inode in
                    watch(url.path, mask: [.write, .extend, .delete, .rename, .revoke], isFile: true).map { (inode, $0) }
                }
            }
            guard directory != nearestExistingDirectory(url.deletingLastPathComponent()) || inode != currentInode()
            else { break }
            moved = true
        }
        if moved { scheduleCallback() }
    }

    private func currentInode() -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.systemFileNumber] as? UInt64
    }

    private func watch(_ path: String, mask: DispatchSource.FileSystemEvent, isFile: Bool) -> DispatchSourceFileSystemObject? {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: mask, queue: queue)
        source.setEventHandler { [weak self] in self?.handleEvent(fromFile: isFile) }
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    private func nearestExistingDirectory(_ start: URL) -> String {
        var directory = start
        var isDirectory: ObjCBool = false
        while !(FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory) && isDirectory.boolValue),
              directory.path != "/" {
            directory = directory.deletingLastPathComponent()
        }
        return directory.path
    }
}
