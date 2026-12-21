import Foundation
import Synchronization

/// Wakes a polling loop when a file or directory changes, so the loop can poll rarely while nothing happens.
///
/// Contract:
/// - Watches `url` with `FileWatcher` without debounce: writes, appends, replacements, creation and deletion of the
///   file; for a directory also entries added, removed or renamed inside it.
/// - `wait(upTo:)` returns when `url` changed since the previous `wait` returned (or since `init`), after `timeout`,
///   or when the calling task is cancelled, whichever comes first. Changes before a `wait` coalesce into one return.
/// - One waiter at a time: the owning loop calls `wait` sequentially.
/// - Watching stops when the signal is released.
public final class FileChangeSignal: Sendable {
    private struct State {
        var changed = false
        var waiter: (id: UInt64, continuation: CheckedContinuation<Void, Never>)?
        var nextID: UInt64 = 0
        var cancelRequested = false
        /// Latest `wait` call whose timeout passed; a timeout can pass before its waiter is stored.
        var expiredID: UInt64 = 0

        /// Resumes the waiter of `wait` call `id`, if still waiting.
        mutating func resume(_ id: UInt64?) {
            guard let waiter, id == nil || waiter.id == id else { return }
            self.waiter = nil
            waiter.continuation.resume()
        }
    }

    /// Shared with the watcher callback and the timeout task, which run off the waiting task.
    private final class Box: Sendable {
        let state = Mutex(State())
    }

    private let box: Box
    private let watcher: FileWatcher

    public init(url: URL) {
        let box = Box()
        self.box = box
        watcher = FileWatcher(url: url, debounce: .nanoseconds(0)) {
            box.state.withLock { state in
                if state.waiter == nil { state.changed = true } else { state.resume(nil) }
            }
        }
        watcher.start()
    }

    deinit { watcher.cancel() }

    public func wait(upTo timeout: Duration) async {
        let box = box
        let id = box.state.withLock { state in
            state.nextID += 1
            return state.nextID
        }
        let timer = Task {
            try? await Task.sleep(for: timeout)
            box.state.withLock { state in
                state.expiredID = id
                state.resume(id)
            }
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                box.state.withLock { state in
                    // A cancellation before this point found no waiter to resume; `cancelRequested` records it.
                    if state.changed || state.cancelRequested || state.expiredID == id || Task.isCancelled {
                        state.changed = false
                        continuation.resume()
                    } else {
                        state.waiter = (id, continuation)
                    }
                }
            }
        } onCancel: {
            box.state.withLock { state in
                state.cancelRequested = true
                state.resume(id)
            }
        }
        timer.cancel()
        box.state.withLock { $0.cancelRequested = false }
    }
}
