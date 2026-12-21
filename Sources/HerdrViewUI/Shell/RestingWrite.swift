/// Debounced write of a value that changes at high rate (a divider drag) into slow storage (scene storage).
enum RestingWrite {
    static let delay = Duration.milliseconds(300)

    /// Waits `delay`, then calls `store(value)` when the task still runs and `current()` still equals `value`.
    /// A value that changed meanwhile belongs to a later call, so this call writes nothing; a cancelled task writes nothing.
    @MainActor
    static func store<Value: Equatable>(
        _ value: Value, after delay: Duration = delay, current: @MainActor () -> Value, store: @MainActor (Value) -> Void
    ) async {
        guard (try? await Task.sleep(for: delay)) != nil, !Task.isCancelled, current() == value else { return }
        store(value)
    }
}
