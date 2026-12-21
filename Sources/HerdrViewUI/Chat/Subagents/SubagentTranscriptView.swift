import AgentKit
import HerdrKit
import SwiftUI

/// Opens the transcript of the subagent started by a tool, by its tool id (`Subagent.id`), in the chat of `pane`.
struct OpenSubagentAction: Equatable {
    /// Identity of the action: the closures of one chat are interchangeable across updates, so rows that read the
    /// action do not update with every chat update.
    let pane: PaneID
    let perform: (String) -> Void

    func callAsFunction(_ toolUseID: String) { perform(toolUseID) }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.pane == rhs.pane }
}

extension EnvironmentValues {
    /// Nil where no subagent transcript can open (inside a subagent transcript).
    @Entry var openSubagentTranscript: OpenSubagentAction?
}

/// Transcript of one subagent in place of the main conversation: a header linking back to the main transcript on top, the
/// subagent rows (same rows, turn fold and renderer as the chat), and the chat bottom bar below.
/// Follows the subagent transcript live while the subagent runs.
struct SubagentTranscriptView<BottomBar: View>: View {
    let subagent: Subagent
    let session: any AgentSession
    /// Maximum width of the transcript column.
    let readingWidth: CGFloat
    /// Messages sent to the subagent from this chat, oldest first; shown as pending until the transcript records them.
    var sent: [SubagentMessages.Send] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let back: () -> Void
    @ViewBuilder let bottomBar: BottomBar
    @Environment(AppServices.self) private var services
    @State private var conversation = Conversation()
    @State private var expansion = RowExpansion()
    @Environment(\.chatFind) private var find
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var isAtBottom = true
    @State private var follow = ScrollFollow()

    var body: some View {
        let messages = SubagentMessages(sent, in: conversation.items)
        let blocks = ConversationTurns.blocks(conversation.items, isWorking: !subagent.isFinished)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(blocks) { block in
                    TranscriptBlockView(block: block, renderer: services.markdown).equatable()
                        .environment(\.promptSentAt, reduceMotion ? nil : messages.confirmed[block.id])
                }
                ForEach(ConversationTurns.provisionalReplies(conversation.items)) { item in
                    if case let .assistantText(text) = item.content {
                        ReplyView(texts: [text], renderer: services.markdown, itemIDs: [item.id], isStreaming: true)
                    }
                }
                ForEach(messages.pending) { message in
                    PendingPromptRow(text: message.text, fileCount: 0, isQueued: true)
                        .modifier(PromptLaunch())
                        .environment(\.promptSentAt, reduceMotion ? nil : message.sentAt)
                }
            }
            .scrollTargetLayout()
            .padding(.top, find?.topSpacing(for: blocks.first) ?? 0)
            .padding(.horizontal, 24).padding(.vertical, 20)
            .frame(maxWidth: readingWidth)
            .holdsWidthDuringLiveResize()
            .textSelection(.enabled)
        }
        .scrollPosition($position)
        .transcriptScrollAnchor(followsEnd: find?.isOpen != true)
        .onScrollPhaseChange { _, phase in
            follow.isUserScrolling = phase.isUserScrolling
        }
        // Follows appended records while at the bottom, as the main transcript does (`ScrollFollowPolicy`).
        .onScrollGeometryChange(for: ScrollEdge.self, of: ScrollEdge.init) { _, edge in
            let previous = follow.edge
            follow.edge = edge
            guard find?.isOpen != true else { return }
            let step = ScrollFollowPolicy.step(
                isAtBottom: isAtBottom, edge: edge, previous: previous, userScrolling: follow.isUserScrolling
            )
            if isAtBottom != step.isAtBottom { isAtBottom = step.isAtBottom }
            if step.scrollToBottom { follow.scrollToEnd(while: { isAtBottom }) { position.scrollTo(edge: .bottom) } }
        }
        .environment(expansion)
        .environment(\.openSubagentTranscript, nil)
        .bottomBarFade()
        .transcriptScrollEdges()
        .overlay(alignment: .topTrailing) {
            if let find, find.isOpen {
                ChatFindBar(find: find, items: conversation.items)
                    .task(id: find.selected) {
                        guard let hit = find.selected else { return }
                        isAtBottom = false
                        if let block = blocks.first(where: { $0.containsMessage(hit.itemID) }) {
                            position.scrollTo(id: block.id, anchor: .center)
                        } else {
                            position.scrollTo(edge: .bottom)
                        }
                    }
            }
        }
        .safeAreaBar(edge: .top, spacing: 0) {
            SubagentHeader(subagent: subagent, back: back)
                .padding(.horizontal, 24)
                .frame(maxWidth: readingWidth)
                .frame(maxWidth: .infinity)
        }
        .safeAreaBar(edge: .bottom, spacing: 0) { bottomBar }
        .task(id: SubagentKey(session: session.id, subagent: subagent)) { await follow() }
    }

    private func follow() async {
        conversation = Conversation()
        do {
            for try await update in session.subagentConversation(subagent) { conversation.apply(update) }
        } catch {
            services.report(error, from: "Subagent transcript")
        }
    }
}

private struct SubagentHeader: View {
    let subagent: Subagent
    let back: () -> Void
    @Environment(\.chatTheme) private var theme

    var body: some View {
        HStack(spacing: 6) {
            Button(action: back) {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left").font(.system(size: 10, weight: .semibold))
                    Text("Main")
                }
            }
            .buttonStyle(HoverButtonStyle())
            .help("Back to the main conversation (Esc)")
            .fixedSize()
            Divider()
            Text(subagent.description.isEmpty ? (subagent.agentType ?? "Agent") : subagent.description)
                .font(theme.style.bodyFont.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .help(subagent.description)
            if let type = subagent.agentType, !subagent.description.isEmpty, type != subagent.description {
                ViewThatFits(in: .horizontal) {
                    Text(type).fixedSize()
                    Color.clear.frame(width: 0, height: 0)
                }
                .layoutPriority(-1)
            }
            Spacer(minLength: 8)
            state
        }
        .fixedSize(horizontal: false, vertical: true)
        .font(theme.caption)
        .foregroundStyle(.secondary)
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) { Divider() }
    }

    @ViewBuilder private var state: some View {
        HStack(spacing: 5) {
            switch subagent.state {
            case .running:
                Image(systemName: "circle.fill")
                    .imageScale(.small)
                    .foregroundStyle(.blue)
                    .symbolEffect(.pulse, options: .repeating)
                Text("Running")
            case .completed:
                Image(systemName: "checkmark").foregroundStyle(.green)
                Text(done("Done"))
            case .failed:
                Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                Text(done("Failed"))
            case .stopped:
                Image(systemName: "stop.circle")
                Text(done("Stopped"))
            }
        }
        .monospacedDigit()
        .fixedSize()
    }

    /// `Done in 2m 31s` when the agent reported the run length.
    private func done(_ word: String) -> String {
        subagent.durationMilliseconds.map { "\(word) in \(StatusFormat.duration($0))" } ?? word
    }
}

struct SubagentMessages {
    struct Send: Identifiable {
        let id = UUID()
        let text: String
        let sentAt = ContinuousClock.now
    }

    private(set) var pending: [Send] = []
    private(set) var confirmed: [String: ContinuousClock.Instant] = [:]

    init(_ sent: [Send], in items: [ConversationItem]) {
        guard !sent.isEmpty else { return }
        var recorded = items.compactMap { item -> (id: String, text: String)? in
            guard case let .userPrompt(prompt) = item.content else { return nil }
            return (item.id, prompt.text)
        }
        for message in sent {
            // Pasted file paths precede the message in the transcript.
            if let index = recorded.firstIndex(where: { $0.text == message.text || $0.text.hasSuffix(" " + message.text) }) {
                confirmed[recorded.remove(at: index).id] = message.sentAt
            } else {
                pending.append(message)
            }
        }
    }
}

/// Stands in for the prompt bar while the transcript of a subagent that takes no messages shows: a finished one (Claude
/// Code lists only running subagents in its agent panel, so only those take messages), or any subagent of an agent
/// without subagent messages (Codex). `stop` offers to stop a running subagent.
struct SubagentInputNotice: View {
    let isFinished: Bool
    /// Nil when the subagent cannot be stopped from the chat.
    var stop: (() -> Void)?
    let back: () -> Void
    @Environment(\.chatTheme) private var theme

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "eye").foregroundStyle(.tertiary)
            Text(message)
                .foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 8)
            if let stop, !isFinished {
                Button("Stop", action: stop)
                    .buttonStyle(.borderless)
                    .help("Stop this subagent")
            }
            Button("Back to Main", action: back)
                .buttonStyle(.borderless)
                .help("Back to the main conversation (Esc)")
        }
        .font(theme.caption)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
    }

    private var message: String {
        isFinished
            ? "This subagent has finished and takes no messages. Return to the main conversation to send a prompt."
            : "This subagent takes no messages from the chat. Return to the main conversation to send a prompt."
    }
}

/// Identity of a subagent conversation to follow: its session, tool and agent id, which arrives after the start.
struct SubagentKey: Hashable {
    var session: AgentSessionID
    var tool: String
    var agentID: String?

    init(session: AgentSessionID, subagent: Subagent) {
        self.session = session
        tool = subagent.id
        agentID = subagent.agentID
    }
}

/// Opens the transcript of a subagent from its card in the main transcript; absent where no transcript can open.
struct OpenSubagentButton: View {
    let toolUseID: String
    @Environment(\.openSubagentTranscript) private var open

    var body: some View {
        if let open {
            Button("Open Transcript", systemImage: "arrow.right.circle") { open(toolUseID) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Open the transcript of this subagent")
        }
    }
}
