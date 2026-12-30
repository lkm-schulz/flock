import FlockKit
import Foundation
import IOKit
import IOKit.pwr_mgt
import Synchronization

/// `SystemPower` over the IOKit root power domain. Lives as long as the process: the registration is never removed.
final class RootDomainPower: SystemPower {
    // IOMessage.h defines the messages with a macro Swift doesn't import.
    private enum Message {
        static let canSleep: UInt32 = 0xE000_0270
        static let willSleep: UInt32 = 0xE000_0280
        static let hasPoweredOn: UInt32 = 0xE000_0300
    }

    private struct State {
        var connection: io_connect_t = 0
        var reportedCapabilities = false
    }

    // kIOPMSystemCapabilityGraphics (XNU, IOPM.h). A dark wake has only the CPU and network capabilities.
    private static let graphics = 0x2

    private let state = Mutex(State())
    // The kernel stops waiting 30 seconds after the notice. Awake time beyond that means that the sleep was cancelled.
    private let cycle = SleepCycle(limit: .seconds(20), cancelledSleep: .seconds(60), isFullWake: { RootDomainPower.isFullWake }) {
        // Only the first clock counts sleep.
        .nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) - Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)))
    }

    init() {
        var port: IONotificationPortRef?
        var notifier: io_object_t = 0
        let connection = IORegisterForSystemPower(Unmanaged.passRetained(self).toOpaque(), &port, { context, _, type, argument in
            guard let context else { return }
            Unmanaged<RootDomainPower>.fromOpaque(context).takeUnretainedValue().receive(type, id: Int(bitPattern: argument))
        }, &notifier)
        guard connection != 0, let port else {
            FileHandle.standardError.write(Data("flockd: sleep notifications unavailable, idle compaction and pausing are off\n".utf8))
            return
        }
        state.withLock { $0.connection = connection }
        IONotificationPortSetDispatchQueue(port, DispatchQueue(label: "flockd.power"))
    }

    var isFullyAwake: Bool {
        // Without notifications a sleep would go unnoticed.
        guard state.withLock({ $0.connection != 0 }), !cycle.isSleeping else { return false }
        if let isFullWake = Self.isFullWake { return isFullWake }
        let isFirst = state.withLock { state in
            defer { state.reportedCapabilities = true }
            return !state.reportedCapabilities
        }
        if isFirst {
            FileHandle.standardError.write(Data(
                "flockd: System Capabilities of IOPMrootDomain missing or not a number, idle compaction is off\n".utf8
            ))
        }
        return false
    }

    func onWillSleep(_ handler: @escaping @Sendable () async -> Void) { cycle.onWillSleep(handler) }

    func onFullWake(_ handler: @escaping @Sendable () async -> Void) { cycle.onFullWake(handler) }

    // `pmset -g systemstate` shows the same value. The service can start in a dark wake, before any notification.
    private static var isFullWake: Bool? {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        let value = IORegistryEntryCreateCFProperty(root, "System Capabilities" as CFString, kCFAllocatorDefault, 0)
        return (value?.takeRetainedValue() as? Int).map { $0 & graphics != 0 }
    }

    private func receive(_ type: UInt32, id: Int) {
        let connection = state.withLock(\.connection)
        switch type {
        case Message.canSleep: IOAllowPowerChange(connection, id)
        case Message.willSleep: cycle.willSleep { IOAllowPowerChange(connection, id) }
        case Message.hasPoweredOn: cycle.didWake()
        default: break
        }
    }
}
