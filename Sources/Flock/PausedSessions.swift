import FlockKit
import StatuslineKit
import SwiftUI

/// Sessions paused by system sleep, whose prompt cache may have expired.
struct PausedSessions: View {
    let sessionStore: SessionCatalogStore

    var body: some View {
        CutOffSessionsDialog(decision: sessionStore.pausedDecision, wording: Self.wording(slept: sessionStore.catalog.sleptBeforeDecision ?? 0)) { resumed in
            sessionStore.pausedDecision.decide(resuming: resumed, perform: { try await sessionStore.execute($0) })
        }
    }

    static func wording(slept: TimeInterval) -> CutOffSessionsDialog.Wording {
        .init(
            title: "Paused Sessions",
            message: "Your Mac slept for \(StatuslineFormat.duration(Int(slept * 1000))). Sessions with an expired cache reread their full context when resumed.",
            resume: "Resume", resuming: "Resuming…", endAll: "Stop All", ending: "Stopping…"
        )
    }
}
