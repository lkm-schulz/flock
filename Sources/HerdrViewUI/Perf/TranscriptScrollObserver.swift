import HerdrKit
import SwiftUI

/// Receives the scroll geometry of every transcript (`ChatView`) with the pane and whether the chat is a read-only
/// copy, for harness checks of where a transcript rests.
/// Any two observers compare equal, so the closure never invalidates the views that read it.
struct TranscriptScrollObserver: Equatable {
    let observe: @MainActor (PaneID, _ readOnly: Bool, ScrollEdge) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { true }
}

extension EnvironmentValues {
    /// Nil in the app; set by the harness around the window content.
    @Entry var transcriptScrollObserver: TranscriptScrollObserver?
}
