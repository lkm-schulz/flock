import AgentKit
import HerdrKit
import StatuslineKit
import SwiftUI

/// Running subagents of the session as a compact list under the status line, with live progress; finished ones sit
/// in `FinishedSubagentsMenu` on the status line. Empty while nothing runs and the main conversation shows.
/// A click on a row opens the transcript of the subagent in the chat; while one shows, its row is highlighted and a
/// Main row on top returns to the main conversation. Down in an empty prompt selects rows by keyboard (`selected`).
struct SubagentTray: View {
    /// One row of the tray, as the keyboard selects it.
    enum Row: Hashable, Sendable {
        case main
        /// `Subagent.id` of a running subagent.
        case agent(String)
    }

    let list: SubagentList
    let session: (any AgentSession)?
    /// `Subagent.id` of the subagent whose transcript the chat shows; nil for the main conversation.
    let viewing: String?
    /// Row selected by keyboard; Return opens it.
    var selected: Row?
    let open: (String) -> Void
    let showMain: () -> Void
    @Environment(\.chatTheme) private var theme

    /// The rows the tray shows, top to bottom.
    static func rows(_ list: SubagentList, viewing: String?) -> [Row] {
        (viewing == nil ? [] : [.main]) + list.running.map { .agent($0.id) }
    }

    var body: some View {
        if let session, !list.running.isEmpty || viewing != nil {
            VStack(alignment: .leading, spacing: 1) {
                if viewing != nil { SubagentTrayMainRow(showMain: showMain).keySelected(selected == .main) }
                ForEach(list.running) { agent in
                    SubagentTrayRow(agent: agent, session: session, isViewed: agent.id == viewing) { open(agent.id) }
                        .keySelected(selected == .agent(agent.id))
                }
            }
            .font(theme.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            // Same inset as the status line above, so the glyph column lines up with its first item.
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(.snappy(duration: 0.2), value: list)
        }
    }
}

/// Status line item `3 agents` for the finished subagents of the session; its menu lists them, newest first, and
/// choosing one opens its transcript. Highlighted while the transcript of a finished subagent shows. Empty without
/// finished subagents.
struct FinishedSubagentsMenu: View {
    let list: SubagentList
    let viewing: String?
    let open: (String) -> Void
    @Environment(\.chatTheme) private var theme

    var body: some View {
        let finished = list.recent.count + list.earlier.count
        if finished > 0 {
            let isViewed = (list.recent + list.earlier).contains { $0.id == viewing }
            Menu {
                section("This Turn", list.recent)
                section("Earlier", list.earlier)
            } label: {
                Label(finished == 1 ? "1 agent" : "\(finished) agents", systemImage: "checkmark")
                    .labelStyle(CompactLabelStyle())
            }
            .menuStyle(.button)
            .buttonStyle(HoverButtonStyle())
            .menuIndicator(.hidden)
            .background(isViewed ? theme.accent.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 4))
            // Same typography as the status line items beside it.
            .font(.callout.monospacedDigit())
            .foregroundStyle(.secondary)
            .fixedSize()
            .help("Finished subagents; choose one to show its transcript")
        }
    }

    @ViewBuilder private func section(_ title: String, _ agents: [Subagent]) -> some View {
        if !agents.isEmpty {
            Section(title) {
                ForEach(agents.reversed()) { agent in
                    Button { open(agent.id) } label: {
                        Label(Self.title(agent), systemImage: Self.symbol(agent.state))
                    }
                    .disabled(agent.id == viewing)
                }
            }
        }
    }

    /// `reviewer: Review the pairing fix · 2m 31s`.
    private static func title(_ agent: Subagent) -> String {
        var text = "\(agent.agentType ?? "Agent"): \(agent.description)"
        if let duration = agent.durationMilliseconds { text += " · \(StatusFormat.duration(duration))" }
        return text
    }

    private static func symbol(_ state: Subagent.State) -> String {
        switch state {
        case .running: "circle.dotted"
        case .completed: "checkmark"
        case .failed: "xmark.octagon"
        case .stopped: "stop.circle"
        }
    }
}

private extension View {
    /// Outline of the row the keyboard selected, apart from the fill of the viewed row.
    func keySelected(_ isSelected: Bool) -> some View {
        modifier(KeySelectedRow(isSelected: isSelected))
    }
}

private struct KeySelectedRow: ViewModifier {
    let isSelected: Bool
    @Environment(\.chatTheme) private var theme

    func body(content: Content) -> some View {
        content
            .overlay {
                if isSelected { RoundedRectangle(cornerRadius: 4).strokeBorder(theme.accent, lineWidth: 1.5) }
            }
    }
}

/// First row while a subagent transcript shows: returns to the main conversation.
private struct SubagentTrayMainRow: View {
    let showMain: () -> Void
    @Environment(\.agentName) private var agentName

    var body: some View {
        Button(action: showMain) {
            HStack(spacing: 6) {
                Image(systemName: "bubble.left").frame(width: 16)
                Text("Main").fontWeight(.medium).foregroundStyle(.primary)
                Text("Conversation with \(agentName)")
                Spacer(minLength: 8)
            }
            .contentShape(.rect)
        }
        .buttonStyle(HoverButtonStyle())
        .help("Back to the main conversation (Esc)")
    }
}

/// One subagent: state glyph, agent type, description, progress or totals, elapsed time.
private struct SubagentTrayRow: View {
    let agent: Subagent
    let session: any AgentSession
    /// The chat shows the transcript of this subagent.
    let isViewed: Bool
    let open: () -> Void
    @State private var activity: SubagentProgress?
    @Environment(\.isShownInWindow) private var isShown
    @Environment(AppServices.self) private var services
    @Environment(\.chatTheme) private var theme

    var body: some View {
        Button(action: open) {
            HStack(spacing: 6) {
                glyph.frame(width: 16)
                Text(agent.agentType ?? "Agent").fontWeight(.medium).foregroundStyle(.primary)
                Text(agent.description).lineLimit(1)
                if let progress, !progress.isEmpty {
                    progressText(progress).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                        .layoutPriority(-1)
                }
                Spacer(minLength: 8)
                elapsed.foregroundStyle(.tertiary)
            }
            .contentShape(.rect)
        }
        .buttonStyle(HoverButtonStyle())
        .background(isViewed ? theme.accent.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 4))
        .accessibilityAddTraits(isViewed ? .isSelected : [])
        .help(help)
        .task(id: agent.isFinished ? nil : SubagentKey(session: session.id, subagent: agent)) {
            await followActivity()
        }
    }

    @ViewBuilder private var glyph: some View {
        switch agent.state {
        case .running: ProgressView().controlSize(.mini)
        case .completed: Image(systemName: "checkmark")
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        case .stopped: Image(systemName: "stop.circle")
        }
    }

    /// Running: elapsed time of the run, ticking; finished: length of the run.
    @ViewBuilder private var elapsed: some View {
        if agent.isFinished {
            if let duration = agent.durationMilliseconds { Text(StatusFormat.duration(duration)) }
        } else {
            TimelineView(PausablePeriodicSchedule(interval: 1, paused: !isShown)) { context in
                if let duration = agent.elapsedMilliseconds(at: context.date) { Text(StatusFormat.duration(duration)) }
            }
        }
    }

    /// `12 tools · 45.7k tokens · Bash swift test` (`Ran swift test` for a tool of a known kind) while running; totals, or the failure reason, once finished.
    /// Tokens: context size of the subagent, live from its transcript while running, as reported at its end.
    private var progress: String? {
        switch agent.state {
        case .running:
            guard let activity else { return agent.isBackground ? "background" : nil }
            var parts = [Self.tools(activity.toolCount)]
            if let tokens = activity.contextTokens { parts.append(Self.tokens(tokens)) }
            if let tool = activity.lastTool { parts.append(ToolPresentation.activity(tool)) }
            return parts.joined(separator: " · ")
        case .completed:
            var parts: [String] = []
            if let tools = agent.usage?.toolUses { parts.append(Self.tools(tools)) }
            if let tokens = agent.usage?.tokens ?? activity?.contextTokens { parts.append(Self.tokens(tokens)) }
            return parts.joined(separator: " · ")
        case .failed, .stopped:
            return agent.detail
        }
    }

    /// `progress`, with the symbol of the latest tool before its line while running, as tool rows show it.
    private func progressText(_ progress: String) -> Text {
        guard agent.state == .running, let tool = activity?.lastTool, let kind = tool.kind else { return Text(progress) }
        let line = ToolPresentation.activity(tool)
        guard progress.hasSuffix(line) else { return Text(progress) }
        return Text("\(String(progress.dropLast(line.count)))\(Image(systemName: ToolPresentation.symbol(for: kind))) \(line)")
    }

    private var help: String {
        let kind = agent.isBackground ? "Background agent" : "Agent"
        let state = switch agent.state {
        case .running: "running"
        case .completed: "done"
        case .failed: "failed"
        case .stopped: "stopped"
        }
        return isViewed ? "\(kind) \(state). Its transcript is shown." : "\(kind) \(state). Click to show its transcript."
    }

    private static func tools(_ count: Int) -> String { count == 1 ? "1 tool" : "\(count) tools" }

    private static func tokens(_ count: Int) -> String { "\(StatuslineFormat.tokens(count)) tokens" }

    private func followActivity() async {
        guard !agent.isFinished else { return }
        do {
            for try await activity in session.subagentProgress(agent) { self.activity = activity }
        } catch {
            services.report(error, from: "Subagent transcript")
        }
    }
}
