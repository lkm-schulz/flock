import SwiftUI

/// The main turn ended while background agents run (`AgentPhase.waitingForBackgroundAgents`): a calm marker
/// without progress indicator, since Claude Code takes a prompt at once; the subagent tray below lists the agents.
struct BackgroundWaitRow: View {
    let count: Int
    @Environment(\.chatTheme) private var theme

    var body: some View {
        Label(count == 1 ? "Waiting for 1 background agent" : "Waiting for \(count) background agents", systemImage: "hourglass")
            .font(theme.caption)
            .foregroundStyle(.secondary)
            .labelStyle(CompactLabelStyle())
    }
}
