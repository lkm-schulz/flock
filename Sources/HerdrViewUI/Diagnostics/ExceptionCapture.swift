import AppKit
import os
import Synchronization

/// Records every Objective-C exception the process throws, so a crash from an exception leaves its reason behind.
///
/// AppKit ends the process on an exception during view layout (`+[NSApplication _crashOnException:]`) without calling
/// `reportException(_:)` or the uncaught exception handler, and the crash report then holds no reason. The Objective-C
/// exception preprocessor runs at every throw, before any handler (docs/decisions.md, exception capture).
///
/// Contract:
/// - `install(file:subsystem:)` takes effect once per process; later calls do nothing.
/// - Per throw, caught or not: a fault log entry (name, reason) and a record appended to `file` with time, thread,
///   name, reason, user info, call stack and, on the main thread, every SwiftUI hosting view of every window (its
///   `identifier` or class, frame, pending layout and constraint update flags).
/// - `file` is renamed to `<file>.1` (replacing an older one) once it exceeds 1 MB; write errors are dropped.
/// - The exception passes on unchanged to the previously installed preprocessor.
public enum ExceptionCapture {
    private struct Sink: Sendable {
        let file: URL
        let log: Logger
        let previous: objc_exception_preprocessor?
    }

    private static let sink = Mutex<Sink?>(nil)
    private static let maxFileSize = 1_000_000
    private static let reentryKey = "ExceptionCapture.recording"

    public static func install(file: URL, subsystem: String) {
        sink.withLock { sink in
            guard sink == nil else { return }
            let log = Logger(subsystem: subsystem, category: "exception")
            // Installed under the lock, so a throw on another thread waits until `previous` is stored.
            let previous = objc_setExceptionPreprocessor { object in
                ExceptionCapture.record(object)
                return ExceptionCapture.sink.withLock { $0?.previous }.map { $0(object) } ?? object
            }
            sink = Sink(file: file, log: log, previous: previous)
        }
    }

    private static func record(_ object: Any) {
        guard let exception = object as? NSException, let sink = sink.withLock({ $0 }) else { return }
        // An exception thrown while recording (in AppKit view access) is recorded by nobody.
        let thread = Thread.current
        guard thread.threadDictionary[reentryKey] == nil else { return }
        thread.threadDictionary[reentryKey] = true
        defer { thread.threadDictionary[reentryKey] = nil }

        let reason = exception.reason ?? ""
        sink.log.fault(
            "Exception \(exception.name.rawValue, privacy: .public): \(reason, privacy: .public) (details in \(sink.file.path, privacy: .public))"
        )
        var text = """
        === \(Date().ISO8601Format()) \(thread.isMainThread ? "main thread" : "thread \(thread)")
        \(exception.name.rawValue): \(reason)
        userInfo: \(exception.userInfo.map { String(describing: $0) } ?? "none")
        stack:
        \(Thread.callStackSymbols.dropFirst(2).joined(separator: "\n"))

        """
        if thread.isMainThread {
            text += "hosting views:\n" + MainActor.assumeIsolated { hostingViews() } + "\n"
        }
        append(text + "\n", to: sink.file)
    }

    @MainActor
    private static func hostingViews() -> String {
        var lines: [String] = []
        func visit(_ view: NSView, depth: Int) {
            let type = String(describing: Swift.type(of: view))
            if type.hasPrefix("NSHostingView") || type.hasPrefix("_NSHostingView") {
                let name = view.identifier?.rawValue ?? String(type.prefix(160))
                lines.append(
                    "\(String(repeating: "  ", count: depth))\(name) frame \(view.frame) needsLayout \(view.needsLayout) needsUpdateConstraints \(view.needsUpdateConstraints)"
                )
            }
            for subview in view.subviews { visit(subview, depth: depth + 1) }
        }
        for window in NSApp?.windows ?? [] {
            lines.append("window \(window.windowNumber) \"\(window.title)\" visible \(window.isVisible)")
            if let frameView = window.contentView?.superview ?? window.contentView { visit(frameView, depth: 1) }
        }
        return lines.joined(separator: "\n")
    }

    private static func append(_ text: String, to file: URL) {
        let manager = FileManager.default
        try? manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size = try? manager.attributesOfItem(atPath: file.path)[.size] as? Int, size > maxFileSize {
            let old = file.appendingPathExtension("1")
            try? manager.removeItem(at: old)
            try? manager.moveItem(at: file, to: old)
        }
        if !manager.fileExists(atPath: file.path) { manager.createFile(atPath: file.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: file) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(text.utf8))
    }
}
