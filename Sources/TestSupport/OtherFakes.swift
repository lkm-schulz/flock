import Foundation
import HerdrKit
import KeymapKit
import ShellKit
import StatuslineKit
import Synchronization
import ThemeKit

/// `KeymapSource` serving `keymap` and every value passed to `send`.
public final class FakeKeymapSource: KeymapSource {
    private let current: Mutex<Keymap>
    private let updates = Broadcast<Keymap>()

    public init(keymap: Keymap = .herdrDefaults) {
        current = Mutex(keymap)
    }

    public func send(_ keymap: Keymap) {
        current.withLock { $0 = keymap }
        updates.send(keymap)
    }

    public func fail(_ error: Error) { updates.finish(throwing: error) }

    public func keymaps() -> AsyncThrowingStream<Keymap, Error> {
        updates.stream(initial: current.withLock { $0 })
    }
}

/// `ClaudeKeymapSource` serving `keymap` and every value passed to `send`.
public final class FakeClaudeKeymapSource: ClaudeKeymapSource {
    private let current: Mutex<ClaudeKeymap>
    private let updates = Broadcast<ClaudeKeymap>()

    public init(keymap: ClaudeKeymap = .defaults) {
        current = Mutex(keymap)
    }

    public func send(_ keymap: ClaudeKeymap) {
        current.withLock { $0 = keymap }
        updates.send(keymap)
    }

    public func fail(_ error: Error) { updates.finish(throwing: error) }

    public func keymaps() -> AsyncThrowingStream<ClaudeKeymap, Error> {
        updates.stream(initial: current.withLock { $0 })
    }
}

/// `ThemeStore` in memory; `fail` simulates an unreadable stored theme.
public final class InMemoryThemeStore: ThemeStore {
    private let current: Mutex<ThemeState>
    private let updates = Broadcast<ThemeState>()

    public init(theme: Theme = .default) {
        current = Mutex(ThemeState(theme: theme))
    }

    public func states() -> AsyncStream<ThemeState> {
        updates.nonThrowingStream(initial: current.withLock { $0 })
    }

    public func save(_ theme: Theme) async throws {
        set(ThemeState(theme: theme))
    }

    /// Keeps the current theme and reports `error`, as a file store does for an unreadable file.
    public func fail(_ error: ThemeError) {
        set(ThemeState(theme: current.withLock { $0.theme }, error: error))
    }

    private func set(_ state: ThemeState) {
        current.withLock { $0 = state }
        updates.send(state)
    }
}

/// `InstalledBuildSource` serving `build` and every value passed to `install`.
public final class FakeInstalledBuildSource: InstalledBuildSource {
    private let current: Mutex<BuildVersion?>
    private let updates = Broadcast<BuildVersion?>()

    public init(build: BuildVersion?) {
        current = Mutex(build)
    }

    public func install(_ build: BuildVersion?) {
        current.withLock { $0 = build }
        updates.send(build)
    }

    public func builds() -> AsyncStream<BuildVersion?> {
        updates.nonThrowingStream(initial: .some(current.withLock { $0 }))
    }
}

/// `StatuslineStore` in memory; `fail` simulates an unreadable stored layout.
public final class InMemoryStatuslineStore: StatuslineStore {
    private let current: Mutex<StatuslineState>
    private let updates = Broadcast<StatuslineState>()

    public init(layout: StatuslineLayout = .default) {
        current = Mutex(StatuslineState(layout: layout))
    }

    public func states() -> AsyncStream<StatuslineState> {
        updates.nonThrowingStream(initial: current.withLock { $0 })
    }

    public func save(_ layout: StatuslineLayout) async throws {
        set(StatuslineState(layout: layout))
    }

    /// Keeps the current layout and reports `error`, as a file store does for an unreadable file.
    public func fail(_ error: StatuslineError) {
        set(StatuslineState(layout: current.withLock { $0.layout }, error: error))
    }

    private func set(_ state: StatuslineState) {
        current.withLock { $0 = state }
        updates.send(state)
    }
}

/// `DraftStore` in memory; `saves` lists every saved state, `failure` makes the next calls throw.
public final class InMemoryDraftStore: DraftStore {
    private let state: Mutex<(records: [DraftRecord], saves: [[DraftRecord]], failure: DraftStoreError?)>

    public init(records: [DraftRecord] = []) {
        state = Mutex((records, [], nil))
    }

    public var saves: [[DraftRecord]] { state.withLock { $0.saves } }

    public func fail(with error: DraftStoreError?) { state.withLock { $0.failure = error } }

    public func load() throws(DraftStoreError) -> [DraftRecord] {
        let (records, failure) = state.withLock { ($0.records, $0.failure) }
        if let failure { throw failure }
        return records
    }

    public func save(_ records: [DraftRecord]) throws(DraftStoreError) {
        let failure: DraftStoreError? = state.withLock { state in
            if let failure = state.failure { return failure }
            state.records = records.filter { !$0.isEmpty }
            state.saves.append(state.records)
            return nil
        }
        if let failure { throw failure }
    }
}
