import Foundation
import SwiftUI

extension EnvironmentValues {
    /// False for a view the `ChatViewCache` keeps built while another chat shows in its split. Such a view freezes
    /// what it shows and stops its timers, so hidden views cost no updates.
    @Entry var isShownInWindow = true
}

/// Periodic timeline that stops while `paused`: a paused timeline keeps its last date and asks for no more updates.
struct PausablePeriodicSchedule: TimelineSchedule {
    let interval: TimeInterval
    let paused: Bool

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> AnyIterator<Date> {
        if paused { return AnyIterator([startDate].makeIterator()) }
        var next = startDate
        return AnyIterator {
            defer { next += interval }
            return next
        }
    }
}
