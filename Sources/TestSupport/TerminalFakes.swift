import Foundation
import HerdrKit
import Synchronization
import TerminalKit

/// `TerminalFeed` whose frames come from `push`; records input and resizes.
public final class FakeTerminalFeed: TerminalFeed {
    public let pane: PaneID
    public let capabilities: TerminalCapabilities
    public let originalSize: TerminalSize?
    public let frames: AsyncThrowingStream<TerminalFrame, Error>
    private let continuation: AsyncThrowingStream<TerminalFrame, Error>.Continuation
    private let state = Mutex<(inputs: [TerminalInput], sizes: [TerminalSize], closed: Bool)>(([], [], false))

    public init(
        pane: PaneID, capabilities: TerminalCapabilities = [.input, .resize],
        originalSize: TerminalSize? = TerminalSize(columns: 80, rows: 24)
    ) {
        self.pane = pane
        self.capabilities = capabilities
        self.originalSize = originalSize
        (frames, continuation) = AsyncThrowingStream.makeStream()
    }

    public var inputs: [TerminalInput] { state.withLock { $0.inputs } }
    /// Each resize and size restore, in order.
    public var sizes: [TerminalSize] { state.withLock { $0.sizes } }
    public var isClosed: Bool { state.withLock { $0.closed } }

    public func push(_ frame: TerminalFrame) { continuation.yield(frame) }

    public func end(_ error: TerminalError) {
        state.withLock { $0.closed = true }
        continuation.finish(throwing: error)
    }

    public func send(_ input: TerminalInput) async throws {
        try state.withLock { state in
            guard !state.closed else { throw TerminalError.closed(reason: "fake closed") }
            guard capabilities.contains(.input) else { throw TerminalError.unsupported("input") }
            state.inputs.append(input)
        }
    }

    public func resize(columns: Int, rows: Int) async throws {
        try record(TerminalSize(columns: columns, rows: rows))
    }

    public func restoreSize() async throws {
        guard let originalSize else { throw TerminalError.unsupported("pane size unknown") }
        try record(originalSize)
    }

    public func close() async {
        state.withLock { $0.closed = true }
        continuation.finish()
    }

    private func record(_ size: TerminalSize) throws {
        try state.withLock { state in
            guard !state.closed else { throw TerminalError.closed(reason: "fake closed") }
            guard capabilities.contains(.resize) else { throw TerminalError.unsupported("resize") }
            state.sizes.append(size)
        }
    }
}

/// `TerminalFeedFactory` handing out `FakeTerminalFeed`s that start with `initialFrame` and, with `ending`, end with
/// that error right after it.
public final class FakeTerminalFeedFactory: TerminalFeedFactory {
    private let state = Mutex<[FakeTerminalFeed]>([])
    private let initialFrame: TerminalFrame?
    private let ending: TerminalError?

    public init(initialFrame: TerminalFrame? = Fixtures.terminalFrame, ending: TerminalError? = nil) {
        self.initialFrame = initialFrame
        self.ending = ending
    }

    public var opened: [FakeTerminalFeed] { state.withLock { $0 } }

    public func open(
        pane: PaneID, control: Bool, size: TerminalSize?, allowsUnrestorableResize: Bool
    ) async throws -> any TerminalFeed {
        let feed = FakeTerminalFeed(pane: pane, capabilities: control ? [.input, .resize] : [])
        if let initialFrame { feed.push(initialFrame) }
        if let ending { feed.end(ending) }
        state.withLock { $0.append(feed) }
        return feed
    }
}

public extension Fixtures {
    /// Full 40x6 frame of a shell prompt with a colored path, shaped like Herdr `terminal.frame` bytes.
    static let terminalFrame = TerminalFrame(
        sequence: 1, columns: 40, rows: 6, isFull: true,
        bytes: Data("\u{1B}[?2026h\u{1B}[2J\u{1B}[1;1H\u{1B}[0;38;5;5;49m~/demo \u{1B}[0;38;5;4;49mmain\u{1B}[2;1H\u{1B}[0;38;5;8;49m> \u{1B}[0mls\u{1B}[3;1Hsrc  tests  Package.swift\u{1B}[4;1H\u{1B}[0;38;5;8;49m> \u{1B}[0m\u{1B}[4;3H\u{1B}[?25h\u{1B}[?2026l".utf8)
    )
}
