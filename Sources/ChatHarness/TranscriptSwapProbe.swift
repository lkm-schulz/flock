import AgentKit
import AppKit
import ClaudeKit
@testable import HerdrViewUI
import os
import SwiftUI
import TestSupport

/// Main-thread cost of the complete transcript replacing the tail in a `ChatView`: chat blocks, layout, and the
/// frame commit, on `FileTranscriptSource` reading `<projects>/*/<SampleChat.session>.jsonl`.
///
/// Main work is measured as run-loop slices: from entry or wake-up (first observer) to waiting or exit (last
/// observer, after the Core Animation commit). Prints one JSON object per round: the longest slice and the summed
/// slice time after the complete snapshot left the source, and the same for the tail phase before it.
@MainActor
enum TranscriptSwapProbe {
    private static let offscreen = OffscreenWindows()
    private static var slices: [(start: UInt64, end: UInt64)] = []
    private static var sliceStart: UInt64 = 0

    static func run(projects: URL, rounds: Int, size: CGSize = CGSize(width: 900, height: 800)) {
        let observers = observe()
        defer { observers.forEach { CFRunLoopRemoveObserver(CFRunLoopGetMain(), $0, .commonModes) } }
        for _ in 0 ..< rounds {
            autoreleasepool { round(projects: projects, size: size) }
        }
    }

    private static func round(projects: URL, size: CGSize) {
        let marks = Marks()
        let session = FakeAgentSession(id: SampleChat.agentSession, pane: SampleChat.pane)
        session.send(.reset([], isComplete: false))
        let services = SampleChat.services(session: session, theme: .system, snapshot: Fixtures.snapshot)
        let feedTask = Task.detached { await feed(session, from: FileTranscriptSource(projectsDirectory: projects), marks: marks) }
        defer { feedTask.cancel() }
        services.start()
        slices = []
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: ChatView(pane: SampleChat.pane, selection: .constant(nil)).environment(services)
                .frame(width: size.width, height: size.height)
        )
        offscreen.adopt(window)
        window.orderFrontRegardless()
        let deadline = Date().addingTimeInterval(60)
        while marks.value.complete == nil, Date() < deadline { spin(seconds: 0.05) }
        spin(seconds: 1.5)
        window.orderOut(nil)
        window.close()
        let (first, complete) = marks.value
        guard let first, let complete else { return print(#"{"error":"no complete snapshot within 60 s"}"#) }
        let tail = summary(from: first, to: complete)
        let swap = summary(from: complete, to: .max)
        print(#"{"tailMaxMs":\#(tail.max),"tailMainMs":\#(tail.total),"swapMaxMs":\#(swap.max),"swapMainMs":\#(swap.total)}"#)
    }

    /// Sends each snapshot of the transcript to `session`, up to the complete one.
    private nonisolated static func feed(_ session: FakeAgentSession, from source: FileTranscriptSource, marks: Marks) async {
        do {
            for try await update in source.lines(TranscriptID(session: ClaudeSessionID(rawValue: session.id.value))) {
                marks.mark(update)
                guard case let .snapshot(lines, complete) = update else { continue }
                session.send(.reset(ClaudeConversation.items(Transcript(lines: lines).entries), isComplete: complete))
                if complete { return }
            }
        } catch {
            print("transcript-swap: \(error.localizedDescription)")
        }
    }

    /// Longest slice and summed slice time in milliseconds, of slices ending after `from`, clipped to `from ..< to`.
    private static func summary(from: UInt64, to: UInt64) -> (max: Double, total: Double) {
        var longest: UInt64 = 0, total: UInt64 = 0
        for slice in slices where slice.end > from && slice.start < to {
            let duration = min(slice.end, to) - max(slice.start, from)
            longest = max(longest, slice.end - slice.start)
            total += duration
        }
        return (Double(longest) / 1e6, Double(total) / 1e6)
    }

    private static func observe() -> [CFRunLoopObserver] {
        let begin = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.entry.rawValue | CFRunLoopActivity.afterWaiting.rawValue, true, CFIndex.min
        ) { _, _ in
            MainActor.assumeIsolated { sliceStart = DispatchTime.now().uptimeNanoseconds }
        }
        let end = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue, true, CFIndex.max
        ) { _, _ in
            MainActor.assumeIsolated {
                guard sliceStart != 0 else { return }
                slices.append((sliceStart, DispatchTime.now().uptimeNanoseconds))
                sliceStart = 0
            }
        }
        let observers = [begin!, end!]
        observers.forEach { CFRunLoopAddObserver(CFRunLoopGetMain(), $0, .commonModes) }
        return observers
    }

    private static func spin(seconds: Double) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
    }
}

/// Times at which the first and the complete snapshot left the source, in uptime nanoseconds.
private final class Marks: Sendable {
    private let state = OSAllocatedUnfairLock<(first: UInt64?, complete: UInt64?)>(initialState: (nil, nil))

    var value: (first: UInt64?, complete: UInt64?) { state.withLock { $0 } }

    func mark(_ update: TranscriptUpdate) {
        let now = DispatchTime.now().uptimeNanoseconds
        state.withLock { marks in
            if marks.first == nil { marks.first = now }
            if case .snapshot(_, complete: true) = update, marks.complete == nil { marks.complete = now }
        }
    }
}
