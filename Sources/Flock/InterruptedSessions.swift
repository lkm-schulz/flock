import FlockKit
import HerdrViewUI
import SwiftUI

/// Sessions whose turn was cut off when the background service stopped. The presenter hosts the sign-in window.
struct InterruptedSessions: View {
    let sessionStore: SessionCatalogStore
    let signIn: SignInCenter

    static let wording = CutOffSessionsDialog.Wording(
        title: "Interrupted Sessions",
        message: "Flock’s background service restarted while these sessions were active. Sessions with an expired cache reread their full context when continued.",
        resume: "Continue", resuming: "Continuing…", endAll: "Dismiss All", ending: "Dismissing…"
    )

    var body: some View {
        CutOffSessionsDialog(decision: sessionStore.interruptedDecision, wording: Self.wording) { resumed in
            sessionStore.interruptedDecision.decide(resuming: resumed, perform: { try await sessionStore.execute($0) },
                                                    signIn: { signIn.open($0, then: $1) })
        }
    }
}
