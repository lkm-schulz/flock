/// Sleep and wake of the Mac.
///
/// - `isFullyAwake` is false from the start of system sleep until the next full wake, so also in a dark wake (a short
///   background wake with the display off). It turns false before the `onWillSleep` handler runs, and true before the
///   `onFullWake` handler runs. It is also false while the state of the Mac is unknown.
/// - `onWillSleep` sets the one handler that runs when system sleep begins. The Mac stays awake until the handler
///   returns, for a limited time; then the task of the handler is cancelled.
/// - `onFullWake` sets the one handler that runs at the full wake after that, once the `onWillSleep` handler returned,
///   also when the Mac didn't fall asleep. The handler doesn't run when the next sleep begins first, and never runs
///   together with the `onWillSleep` handler.
package protocol SystemPower: AnyObject, Sendable {
    var isFullyAwake: Bool { get }
    func onWillSleep(_ handler: @escaping @Sendable () async -> Void)
    func onFullWake(_ handler: @escaping @Sendable () async -> Void)
}
