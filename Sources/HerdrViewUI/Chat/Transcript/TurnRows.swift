import AgentKit
import AppKit
import PerfKit
import SwiftUI

private extension ChatTheme {
    @MainActor var assistantInset: CGFloat { bubbles ? ChatBubble.textInset : 0 }
}

extension EnvironmentValues {
    @Entry var hasStreamingReply = false
}

extension Array where Element == ConversationBlock {
    // A turn-end event can precede idle status, leaving an empty Working row after the reply.
    var finishingTurnID: String? {
        var tail = self[...]
        if case let .work(work) = tail.last, work.isRunning && work.steps.isEmpty { tail = tail.dropLast() }
        guard case .reply = tail.last, case let .work(work) = tail.dropLast().last, !work.isRunning, work.hasReply else { return nil }
        return work.expansionID
    }

    // Codex can mark an answer as final before the turn ends. Subagent rows can separate work and reply.
    var runningReplyID: String? {
        guard let last, case .reply = last else { return nil }
        for block in dropLast().reversed() {
            if case let .work(work) = block { return work.isRunning && work.hasReply ? last.id : nil }
            if case .reply = block { break }
        }
        return nil
    }
}

/// One block of `ConversationTurns.blocks`. Equal blocks render equal rows: `renderer` is one per app
/// (`AppServices.markdown`) and takes no part in equality.
struct TranscriptBlockView: View, Equatable {
    let block: ConversationBlock
    @Environment(\.chatTheme) private var theme
    let renderer: any MarkdownRenderer
    /// Message time of a user prompt or reply block (`MessageTimes.times`); nil shows none.
    var time: Date?
    var runningReply = false

    var body: some View {
        let _ = Perf.event("TranscriptBlockView.body", .views)
        switch block {
        case let .item(item):
            if item.tool != nil {
                TranscriptRow(item: item, renderer: renderer, time: time)
                    .padding(.leading, theme.assistantInset)
                    .modifier(ChatArrival(id: item.id))
            } else {
                TranscriptRow(item: item, renderer: renderer, time: time)
            }
        case let .work(work): TurnFoldRow(work: work, renderer: renderer)
        case let .finishedSubagents(items, id):
            FinishedSubagentsRow(id: id, items: items, renderer: renderer)
                .padding(.leading, theme.assistantInset)
        case let .reply(items):
            ReplyView(
                texts: items.compactMap(\.closingText), renderer: renderer, time: time, replyID: items.last?.id, usage: items.last?.usage,
                itemIDs: items.filter { $0.closingText != nil }.map(\.id), runningReply: runningReply
            )
        }
    }

    // An existential renderer never compares equal, so without this (and `.equatable()` at the call site, as SwiftUI
    // compared the fields otherwise) every chat update re-rendered every row.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.block == rhs.block && lhs.time == rhs.time && lhs.runningReply == rhs.runningReply }
}

// Reserve the time under a potential reply so the bottom anchor stays still when the bubble appears.
private struct ReplyTime: ViewModifier {
    let time: Date?
    let streaming: Bool
    @Environment(\.reserveReplyTime) private var reserve
    @Environment(\.chatTheme) private var theme
    @Environment(\.liveChatMotion) private var live
    @Environment(\.messageTimeToday) private var today

    func body(content: Content) -> some View {
        VStack(alignment: .leading, spacing: MessageTimeLabel.spacing + (theme.bubbles ? 0 : 4)) {
            content
            if time != nil || (streaming && reserve) {
                MessageTimeLabel(date: time ?? today)
                    .padding(.leading, theme.bubbles ? MessageTimeLabel.inset : 0)
                    .opacity(time == nil ? 0 : 1)
                    .accessibilityHidden(time == nil)
                    .animation(live ? ChatMotion.bubble : nil, value: streaming)
            }
        }
    }
}

/// Closing message of a turn, or assistant text still streaming: plain full-width text, or a left speech bubble.
struct ReplyView: View {
    static let actionRoom: CGFloat = 60
    let texts: [String]
    let renderer: any MarkdownRenderer
    /// Message time of the closing message; nil shows none.
    var time: Date?
    var replyID: String?
    var usage: TurnUsage?
    var itemIDs: [String] = []
    @Environment(\.chatFind) private var find
    @Environment(\.chatTheme) private var theme
    @Environment(\.agentName) private var agentName

    /// Text still streaming: not final yet, so it offers no copy, and renders with `renderStreaming`.
    var isStreaming = false
    var runningReply = false
    @Environment(\.chatArrivals) private var arrivals

    private var unframed: Bool { isStreaming || runningReply }
    private var continuing: Bool { arrivals?.continuesReply(itemIDs) == true }

    var body: some View {
        message.modifier(ReplyTime(time: time, streaming: unframed))
    }

    private var message: some View {
        messageContent
            .modifier(ChatArrival(id: continuing ? nil : itemIDs.first, lift: 0))
            .onChange(of: unframed, initial: true) {
                if unframed { arrivals?.unframedReply = itemIDs.first }
                else if continuing { arrivals?.unframedReply = nil }
            }
    }

    @ViewBuilder private var messageContent: some View {
        let source = isStreaming ? nil : texts.joined(separator: "\n\n")
        let name = "Message from \(agentName)"
        if theme.bubbles {
            HStack(spacing: 0) {
                if isStreaming || itemIDs.contains(where: { $0 == find?.selected?.itemID }) {
                    // A selected occurrence can lie below the glass height limit.
                    text.chatBubble(.assistant, surface: unframed ? .none : .fill)
                } else {
                    GlassHeightCap(text: source, name: name, fileExtension: "md") { text }
                        .chatBubble(.assistant, surface: unframed ? .none : .glass(fade: continuing))
                        .background { RewindBubbleBounds() }
                        .messageActionsOnHover(source, name: name, fileExtension: "md", edge: .trailing, replyID: replyID, usage: usage)
                }
                Spacer(minLength: Self.actionRoom)
            }
        } else {
            // Room for the hover buttons beside text of full width, beyond the horizontal padding of the transcript.
            HStack(spacing: 0) {
                text.frame(maxWidth: .infinity, alignment: .leading)
                    .background { RewindBubbleBounds() }
                    .messageActionsOnHover(source, name: name, fileExtension: "md", edge: .trailing, replyID: replyID, usage: usage)
                Spacer(minLength: MessageActionsOnHover.plainTextRoom)
            }
        }
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(texts.enumerated()), id: \.offset) { index, text in
                let mark = itemIDs.indices.contains(index) ? find?.highlight(itemIDs[index]) : nil
                // Count occurrences across the entire message, including earlier streaming chunks.
                (isStreaming && mark == nil ? renderer.renderStreaming(text, style: theme.style) : renderer.render(text, style: theme.style))
                    .environment(\.findHighlight, mark)
            }
        }
    }
}

/// Bubble content taller than a bubble can be, cut with a fade above a button that opens the whole `text` as
/// `<name> <time>.<fileExtension>`; a nil `text` (still streaming) shows the button as a plain label.
/// Below the limit the content shows unchanged. The cut sits well below the limit, so the button never offers only a
/// few lines that would have fit.
struct GlassHeightCap<Content: View>: View {
    let text: String?
    let name: String
    let fileExtension: String
    @ViewBuilder let content: Content
    @Environment(\.displayScale) private var displayScale
    @Environment(\.chatTheme) private var theme
    /// Height of the content laid out whole, for the fade and the button; the rows are lazy, so it is measured again
    /// when a row returns.
    @State private var naturalHeight: CGFloat = 0

    /// Bubble padding above and below the content (`ChatBubble`, also with an image inset), the spacing, and room for
    /// the button line at a large caption font.
    private static var chrome: CGFloat { 20 + 8 + 40 }
    private static var fade: CGFloat { 32 }
    /// Share of the limit shown above the cut; at 2x about 2000 pt of cut content stay hidden at least.
    private static var cutShare: CGFloat { 0.75 }

    var body: some View {
        let limit = BubbleShape.maxGlassHeight(scale: displayScale) - Self.chrome
        let overflows = naturalHeight > limit
        let fits = naturalHeight > 0 && !overflows
        VStack(alignment: .leading, spacing: 8) {
            content
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { naturalHeight = $0 }
                // Capped at the cut also before the measurement arrives: a row that first lays out whole and then
                // shrinks leaves the chat scrolled past its end, while a row that grows to its whole height does not.
                .frame(maxHeight: fits ? limit : limit * Self.cutShare, alignment: .top)
                .clipped()
                .mask {
                    VStack(spacing: 0) {
                        Rectangle()
                        LinearGradient(colors: [.black, .black.opacity(overflows ? 0 : 1)], startPoint: .top, endPoint: .bottom)
                            .frame(height: Self.fade)
                    }
                }
            if overflows {
                let hidden = TextFold.estimatedHiddenLines(hiddenHeight: naturalHeight - limit * Self.cutShare, lineHeight: lineHeight)
                WholeMessageButton(
                    label: "About \(hidden.formatted()) More \(hidden == 1 ? "Line" : "Lines")", text: text, name: name,
                    fileExtension: fileExtension
                )
            }
        }
    }

    /// Distance between two lines of body text.
    private var lineHeight: CGFloat {
        let style = theme.style
        let font = style.fontFamily.flatMap { NSFont(name: $0, size: style.fontSize) } ?? .systemFont(ofSize: style.fontSize)
        return font.ascender - font.descender + font.leading + style.lineSpacing
    }
}

/// Finished subagents of one turn folded to one secondary row, `👥 3 agents done ›`; expanded, their cards.
private struct FinishedSubagentsRow: View {
    let id: String
    let items: [ConversationItem]
    let renderer: any MarkdownRenderer
    @Environment(\.chatTheme) private var theme
    @Environment(RowExpansion.self) private var expansion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            FoldLine(id: id) {
                Image(systemName: "person.2").frame(width: theme.fold.iconWidth)
                Text(items.count == 1 ? "1 agent done" : "\(items.count) agents done").foregroundStyle(.secondary).fixedSize()
                Text(types).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.tail)
            }
            .font(theme.caption)
            if expansion.isExpanded(id) {
                ForEach(items) { item in
                    if let tool = item.tool { SubagentRow(tool: tool, renderer: renderer) }
                }
            }
        }
        .clipFold(theme.fold)
    }

    /// Agent types in call order, each once.
    private var types: String {
        var seen: Set<String> = []
        return items.compactMap { item -> String? in
            guard let tool = item.tool else { return nil }
            let type = tool.kind.subagent?.agentType ?? "Subagent"
            return seen.insert(type).inserted ? type : nil
        }.joined(separator: ", ")
    }
}

/// A turn folded to one secondary row: `✓ Worked for 33s  7 commands · thought 9s ›`, or while running
/// `◌ Working · 3 commands  git push ›` with the latest working note below. Expanded, the row lists the turn activity.
/// With `PreferenceKey.expandRunningTurn`, steps stay expanded until the turn ends unless the user toggles the row.
private struct TurnFoldRow: View {
    @Environment(AppServices.self) private var services: AppServices?
    @Environment(\.finishingTurnID) private var finishingTurnID
    @State private var heldTurn: String?
    @State private var stepHeight: CGFloat = 0
    @State private var wasContinued = false
    @State private var showingSummary = false
    @State private var hoveringSummary = false
    @Environment(\.chatFind) private var find
    @Environment(\.liveChatMotion) private var live
    @Environment(\.chatArrivals) private var arrivals
    @Environment(\.hasStreamingReply) private var hasStreamingReply
    @Environment(\.fadeWorkingRow) private var fadeWorkingRow
    let work: TurnWork
    let renderer: any MarkdownRenderer
    @Environment(\.chatTheme) private var theme
    @Environment(RowExpansion.self) private var expansion
    @AppStorage(PreferenceKey.expandRunningTurn) private var expandRunningTurn = false
    @AppStorage(PreferenceKey.showStepGuide) private var showStepGuide = true

    var body: some View {
        let automatic = expandRunningTurn && !work.steps.isEmpty && expansion.followsDefault(work.expansionID)
        let active = work.isRunning || work.continued
        let running = live && automatic && active
        let finishing = live && automatic && !active && heldTurn == work.expansionID
            && (finishingTurnID == work.expansionID || wasContinued)
        let activeLayout = active || finishing
        let byDefault = expandRunningTurn && activeLayout
        let expanded = expansion.isExpanded(work.expansionID, byDefault: byDefault)
        let stepSpacing: CGFloat = activeLayout ? ChatView.rowSpacing : 10
        VStack(alignment: .leading, spacing: activeLayout ? ChatView.rowSpacing : 8) {
            FoldLine(id: work.expansionID, expandedByDefault: byDefault) {
                Group {
                    if work.isRunning {
                        ChatSpinner()
                    } else {
                        Image(systemName: work.isInterrupted ? "stop.circle" : "checkmark")
                    }
                }
                .frame(width: theme.fold.iconWidth)
                Text(work.title).foregroundStyle(.secondary).lineLimit(1).layoutPriority(1)
                if work.isRunning {
                    if let tool = work.currentTool {
                        Text(Self.short(tool)).font(theme.captionCode).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                            // The title takes the width first; keep the command readable beside long counts.
                            .frame(minWidth: 64, alignment: .leading)
                            .id(tool.id).transition(ChatMotion.transition)
                    }
                } else if !work.summary.isEmpty {
                    Text(work.summary).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.tail)
                }
            } accessory: {
                if !work.isRunning, let summarizeNotes = services?.summarizeNotes, !work.notes.isEmpty {
                    Button("Summarize Notes", systemImage: "sparkles") { showingSummary = true }
                        .inlineIconButton()
                        .buttonStyle(.plain)
                        .foregroundStyle(hoveringSummary || showingSummary ? .secondary : .tertiary)
                        .onHover { hoveringSummary = $0 }
                        .help("Summarize notes")
                        .popover(isPresented: $showingSummary) {
                            ChatAssist(title: "Note Summary", loading: "Summarizing notes…",
                                       failure: "Couldn’t summarize notes") { _ in
                                try await summarizeNotes(work.notes)
                            }
                        }
                }
            }
            .font(theme.caption)
            .padding(.leading, theme.assistantInset)
            .animation(live ? ChatMotion.animation : nil, value: work.currentTool?.id)
            .modifier(ChatArrival(
                id: work.isRunning ? String(work.id.dropFirst("turn-".count)) : nil,
                fadeOnly: work.isRunning && fadeWorkingRow
            ))
            if !work.steps.isEmpty, expanded || work.steps.contains(where: { $0.id == find?.selected?.itemID }) {
                VStack(alignment: .leading, spacing: stepSpacing) {
                    ForEach(work.steps) { step in
                        switch step {
                        case let .subagent(item):
                            TranscriptBlockView(block: .item(item), renderer: renderer)
                        case let .tools(batch):
                            ToolBatchRow(batch: batch)
                                .padding(.leading, theme.assistantInset + theme.fold.hang)
                                .transition(ChatMotion.transition)
                        case let .note(id, text):
                            let note = renderer.render(text, style: theme.style)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.leading, theme.assistantInset)
                                .environment(\.findHighlight, find?.highlight(id))
                            if activeLayout {
                                let candidate = work.isRunning && !work.hasReply && !hasStreamingReply && work.steps.last?.id == id
                                note.padding(.trailing, theme.bubbles ? ReplyView.actionRoom + ChatBubble.textInset : MessageActionsOnHover.plainTextRoom)
                                    .padding(.vertical, theme.bubbles ? ChatBubble.verticalInset : 0)
                                    .modifier(CommentaryDimming(id: id, dimmed: work.steps.last?.id != id))
                                    .modifier(ChatArrival(id: arrivals?.unframedReply == id ? nil : id, lift: 0))
                                    .modifier(ReplyTime(time: nil, streaming: candidate))
                                    .onChange(of: candidate, initial: true) {
                                        if candidate { arrivals?.unframedReply = id }
                                    }
                                    // The step animation would fade in a streamed note again; `ChatArrival` fades new ones.
                                    .transition(.identity)
                            } else {
                                note.markdownSecondary().modifier(ChatArrival(id: id))
                            }
                        }
                    }
                }
                .animation(live && work.isRunning ? ChatMotion.animation : nil, value: work.steps.last?.id)
                .overlay(alignment: .leading) {
                    if showStepGuide {
                        Rectangle().fill(.separator)
                            .frame(width: 1)
                            .frame(width: theme.fold.iconWidth)
                            .offset(x: theme.foldInset)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { stepHeight = $0 }
                // Fade in place before the fold moves a potentially screen-tall stack past the reply.
                .animation(finishing ? ChatMotion.bubble : nil) { steps in
                    steps.opacity(finishing ? 0 : 1)
                }
            } else if work.isRunning {
                ForEach(work.subagentCalls) { item in
                    TranscriptBlockView(block: .item(item), renderer: renderer)
                }
                if !work.hasReply, !hasStreamingReply, case let .note(id, text) = work.latestNoteAfterSpawn {
                    ReplyView(texts: [text], renderer: renderer, itemIDs: [id], isStreaming: true)
                        .modifier(CommentaryDimming(id: id, dimmed: work.steps.last?.id != id))
                        .id(id)
                }
            } else {
                ForEach(work.collapsedSubagents) { block in
                    TranscriptBlockView(block: block, renderer: renderer)
                }
            }
        }
        .clipFold(theme.fold)
        // Only a previously visible, automatically expanded row can fold. Losing live follow cancels the hold.
        .onChange(of: running || finishing ? work.expansionID : nil, initial: true) { _, id in
            heldTurn = id
        }
        .onChange(of: work.continued, initial: true) {
            if !finishing { wasContinued = work.continued }
        }
        .task(id: finishing) {
            guard finishing else { return }
            try? await Task.sleep(for: .seconds(ChatMotion.bubbleDuration))
            guard !Task.isCancelled else { return }
            withAnimation(ChatMotion.fold(distance: stepHeight + stepSpacing)) { heldTurn = nil }
        }
    }

    private static func short(_ tool: ToolUse) -> String {
        if let command = tool.kind.command?.command, !command.isEmpty { return ShellCommandText.short(command) }
        return [ToolPresentation.displayName(tool.name), tool.summary].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// Consecutive tools as one line (`• Ran swift build, git status, +2 ›`); expanded, one `ToolRow` per tool.
private struct ToolBatchRow: View {
    @Environment(\.liveChatMotion) private var live
    let batch: ToolBatch
    @Environment(\.chatTheme) private var theme
    @Environment(RowExpansion.self) private var expansion

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            FoldLine(id: batch.id) {
                Group {
                    if batch.isRunning {
                        ChatSpinner()
                    } else {
                        Circle().fill(batch.hasFailure ? AnyShapeStyle(.red) : AnyShapeStyle(.tertiary)).frame(width: 6, height: 6)
                    }
                }
                .frame(width: theme.fold.iconWidth)
                Text(batch.verb).fontWeight(.medium).foregroundStyle(.secondary).fixedSize()
                Text(batch.detail).font(theme.captionCode).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.tail)
            }
            .font(theme.caption)
            .contentTransition(.opacity)
            .animation(live ? ChatMotion.animation : nil, value: batch.tools.last?.id)
            if expansion.isExpanded(batch.id) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(batch.tools, id: \.id) { ToolRow(tool: $0).transition(ChatMotion.transition) }
                    .animation(live ? ChatMotion.animation : nil, value: batch.tools.last?.id)
                }
                .padding(.leading, theme.fold.titleInset)
            }
        }
        .clipFold(theme.fold)
    }
}

/// Icon column of fold rows, sized for the row font. The column hangs into the transcript margin; the part that does not
/// fit there moves the title to the right.
struct FoldLayout {
    static let spacing: CGFloat = 6
    let iconWidth: CGFloat
    /// Distance the column extends to the left of the row.
    let hang: CGFloat
    /// Leading edge of the row title; rows nested under the title start there.
    var titleInset: CGFloat { iconWidth + Self.spacing - hang }

    @MainActor init(_ theme: ChatTheme) {
        // `person.2`, the widest symbol of the rows, is about 1.65 times as wide as the font size.
        iconWidth = max(16, (theme.style.fontSize * ChatTheme.captionScale * 1.7).rounded(.up))
        hang = min(iconWidth + Self.spacing, ChatView.transcriptMargin + theme.assistantInset)
    }
}

extension ChatTheme {
    @MainActor var fold: FoldLayout { FoldLayout(self) }
    /// Leading edge of the icon column of a turn.
    @MainActor var foldInset: CGFloat { assistantInset - fold.hang }
}

private extension View {
    // Keep the status icon visible while clipping content during expansion and collapse.
    func clipFold(_ layout: FoldLayout) -> some View {
        padding(.leading, layout.hang)
            .clipped()
            .padding(.leading, -layout.hang)
    }
}

private struct FoldLine<Content: View, Accessory: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let id: String
    let expandedByDefault: Bool
    let content: Content
    let accessory: Accessory
    @Environment(\.chatTheme) private var theme
    @Environment(RowExpansion.self) private var expansion

    init(id: String, expandedByDefault: Bool = false, @ViewBuilder content: () -> Content,
         @ViewBuilder accessory: () -> Accessory = { EmptyView() }) {
        self.id = id
        self.expandedByDefault = expandedByDefault
        self.content = content()
        self.accessory = accessory()
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: toggle) {
                HStack(spacing: FoldLayout.spacing) {
                    content
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(expansion.isExpanded(id, byDefault: expandedByDefault) ? 90 : 0))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            accessory
            Spacer(minLength: 0)
        }
        .background {
            Color.clear.contentShape(.rect).onTapGesture(perform: toggle)
        }
        .padding(.leading, -theme.fold.hang)
    }

    private func toggle() {
        withAnimation(reduceMotion ? nil : ChatMotion.animation) { expansion.toggle(id, byDefault: expandedByDefault) }
    }
}

/// Prompt sent from the app that the transcript has not recorded yet, or a prompt in the agent queue: dimmed, "Queued"
/// while the agent works or lists it in its queue, with the send-now key when the chat has one (as Claude Code shows
/// `Queued · ctrl+enter to send now`).
struct PendingPromptRow: View {
    let text: String
    let fileCount: Int
    let isQueued: Bool
    var sendingTimeStyle: MessageTimeStyle?
    /// Key label of send now (`⌃↩`).
    var sendNowKey: String?
    var edit: (@MainActor () -> Void)?
    var dismiss: (@MainActor () -> Void)?
    @Environment(\.chatTheme) private var theme

    var body: some View {
        VStack(alignment: .trailing, spacing: sendingTimeStyle == nil ? 4 : MessageTimeLabel.spacing) {
            HStack {
                Spacer(minLength: MessageActionsOnHover.userMessageRoom)
                Group {
                    if theme.bubbles {
                        GlassHeightCap(text: text, name: "Message from You", fileExtension: "txt") { content }.chatBubble(.user)
                    } else {
                        content
                            .padding(.horizontal, 14).padding(.vertical, 9)
                            .background(theme.accent.opacity(0.14), in: .rect(cornerRadius: 16))
                    }
                }
                .opacity(0.55)
                .messageActionsOnHover(
                    text.isEmpty ? nil : text, name: "Message from You", fileExtension: "txt", edge: .leading,
                    editQueued: edit, dismiss: dismiss
                )
            }
            if sendingTimeStyle != .off {
                Text(caption)
                    .font(sendingTimeStyle == nil ? theme.caption : theme.style.body(scaledBy: MessageTimeLabel.scale))
                    .foregroundStyle(.tertiary)
                    .padding(.trailing, sendingTimeStyle == nil ? 4 : MessageTimeLabel.inset)
            }
        }
    }

    private var caption: String {
        guard isQueued else { return "Sending" }
        return sendNowKey.map { "Queued · \($0) send now" } ?? "Queued"
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            if fileCount > 0 {
                Label(fileCount == 1 ? "1 attachment" : "\(fileCount) attachments", systemImage: "paperclip")
                    .font(theme.caption)
            }
            if !text.isEmpty {
                FoldedPromptText(text: text)
            }
        }
    }
}

// MARK: - Bubbles

/// Speech bubble with the tail at the bottom corner on the side of the speaker, as Messages draws it.
/// One shape for the glass and the clip, so the glass covers the tail.
struct BubbleShape: Shape {
    enum Tail { case leading, trailing }

    var tail: Tail
    var radius: CGFloat = Self.radius
    static let radius: CGFloat = 18
    /// Tallest bubble Liquid Glass draws at `scale`: 16384 px (the Metal texture size limit) less the glass edge that
    /// extends past the shape. At 2x in the key window of the app a 7990 pt bubble draws and an 8143 pt one does not;
    /// the inactive offscreen windows of ChatHarness draw up to 8169 pt, so harness renders do not check this limit.
    static func maxGlassHeight(scale: CGFloat) -> CGFloat { 16384 / max(scale, 1) - 200 }
    /// Horizontal room the tail takes beside the body.
    static let tailWidth: CGFloat = 6

    func path(in rect: CGRect) -> Path {
        let t = Self.tailWidth
        let body = CGRect(x: rect.minX, y: rect.minY, width: max(0, rect.width - t), height: rect.height)
        let r = min(radius, body.height / 2, body.width / 2)
        let bubble = Path(roundedRect: body, cornerRadius: r, style: .continuous)
        // Trailing tail: leaves the right edge above the corner, ends in a point at the bottom right, and curls back
        // into the bottom edge.
        let x = body.maxX, y = body.maxY
        var hook = Path()
        hook.move(to: CGPoint(x: x, y: y - min(17, r)))
        hook.addCurve(to: CGPoint(x: x + t, y: y), control1: CGPoint(x: x, y: y - 5), control2: CGPoint(x: x + t * 0.6, y: y - 0.8))
        hook.addCurve(
            to: CGPoint(x: x - min(11, r * 0.6), y: y - 2.2),
            control1: CGPoint(x: x + t * 0.1, y: y + 0.6), control2: CGPoint(x: x - 4, y: y - 0.4)
        )
        hook.closeSubpath()
        let trailing = bubble.union(hook)
        guard tail == .leading else { return trailing }
        return trailing.applying(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 2 * rect.midX, ty: 0))
    }
}

enum BubbleRole {
    /// The user: right side, accent glass.
    case user
    /// Claude: left side, neutral glass.
    case assistant
}

extension View {
    /// Liquid Glass speech bubble around the view, with its tail on the side of `role`.
    /// `inset` replaces the text padding with an even one on every side, for content with rounded corners of its own.
    func chatBubble(_ role: BubbleRole, inset: CGFloat? = nil, surface: BubbleSurface = .glass(fade: false)) -> some View {
        modifier(ChatBubble(role: role, inset: inset, surface: surface))
    }
}

enum BubbleSurface {
    case none
    case fill
    case glass(fade: Bool)
}

private struct ChatBubble: ViewModifier {
    static let textInset: CGFloat = 13
    static let verticalInset: CGFloat = 8
    let role: BubbleRole
    let inset: CGFloat?
    let surface: BubbleSurface
    @Environment(\.chatTheme) private var theme
    @Environment(\.self) private var environment
    @Environment(\.appearsActive) private var appearsActive

    func body(content: Content) -> some View {
        let shape = BubbleShape(tail: role == .user ? .trailing : .leading)
        let tail = BubbleShape.tailWidth
        content
            .padding(.vertical, inset ?? Self.verticalInset)
            .padding(.leading, (inset ?? Self.textInset) + (role == .assistant ? tail : 0))
            .padding(.trailing, (inset ?? Self.textInset) + (role == .user ? tail : 0))
            .markdownForeground(role == .user ? userText : theme.foreground)
            // The inline code color is chosen against the chat background, not the accent glass.
            .environment(\.markdownPlainInlineCode, role == .user)
            .clipShape(shape)
            .bubbleSurface(surface, in: shape, tint: role == .user ? theme.accent : nil)
            .contentShape(shape)
            // The tail hangs outside the column, so the bubble body lines up with cards and fold rows.
            .padding(role == .assistant ? .leading : .trailing, -tail)
    }

    /// Text on the accent glass: white on a dark accent, black on a light one.
    /// An inactive window draws tinted glass without its tint, so the text takes the plain foreground there.
    private var userText: Color {
        guard appearsActive else { return theme.foreground }
        let accent = theme.accent.resolve(in: environment)
        let luminance = 0.2126 * accent.linearRed + 0.7152 * accent.linearGreen + 0.0722 * accent.linearBlue
        return luminance > 0.45 ? .black : .white
    }
}

private extension View {
    @ViewBuilder func bubbleSurface(_ surface: BubbleSurface, in shape: BubbleShape, tint: Color?) -> some View {
        if let tint {
            glassEffect(.regular.tint(tint), in: shape)
        } else {
            background {
                switch surface {
                case .none: EmptyView()
                case .fill: shape.fill(.fill.tertiary)
                case let .glass(fade):
                    Color.clear.glassEffect(.regular, in: shape)
                        .modifier(ChatArrival(id: nil, fadeOnly: fade, animation: ChatMotion.bubble))
                }
            }
        }
    }
}

// MARK: - Message Actions

extension View {
    /// Overlay the actions outside the layout so hovering never moves the message.
    func messageActionsOnHover(
        _ source: String?, name: String, fileExtension: String, edge: HorizontalEdge,
        promptID: String? = nil, isQuestionReply: Bool = false, replyID: String? = nil, usage: TurnUsage? = nil,
        editQueued: (@MainActor () -> Void)? = nil, dismiss: (@MainActor () -> Void)? = nil
    ) -> some View {
        modifier(MessageActionsOnHover(
            source: source, name: name, fileExtension: fileExtension, edge: edge,
            promptID: promptID, isQuestionReply: isQuestionReply, replyID: replyID, usage: usage,
            editQueued: editQueued, dismiss: dismiss
        ))
    }
}

struct MessageActionsOnHover: ViewModifier {
    let source: String?
    let name: String
    let fileExtension: String
    let edge: HorizontalEdge
    let promptID: String?
    let isQuestionReply: Bool
    let replyID: String?
    let usage: TurnUsage?
    @State private var showingUsage = false
    let editQueued: (@MainActor () -> Void)?
    let dismiss: (@MainActor () -> Void)?
    @Environment(\.forkAtPrompt) private var forkAtPrompt
    @Environment(\.forkAfterReply) private var forkAfterReply
    @Environment(\.rewindToPrompt) private var rewindToPrompt
    @State private var hovering = false
    @State private var copied = false
    @Environment(\.openMessage) private var openMessage

    /// Diameter of a button; the gap to the view is part of the hover area.
    private static let size = IconButtonLabelStyle.size
    private static let gap: CGFloat = 4
    static var userMessageRoom: CGFloat { 3 * size + gap }

    private var edit: (@MainActor () -> Void)? {
        if let promptID, let rewindToPrompt, !isQuestionReply { return { rewindToPrompt(promptID) } }
        return editQueued
    }

    private var hasMenu: Bool {
        (source != nil && openMessage != nil) || dismiss != nil ||
        (promptID != nil && (rewindToPrompt != nil || (!isQuestionReply && forkAtPrompt != nil))) ||
        (replyID != nil && forkAfterReply != nil) || usage != nil
    }

    private var reach: CGFloat {
        let count = (source == nil ? 0 : 1) + (edit == nil ? 0 : 1) + (hasMenu ? 1 : 0)
        return CGFloat(count) * Self.size + Self.gap
    }

    /// Room plain text keeps free on its button side: the reach of both buttons beyond the 24 pt horizontal padding of
    /// the transcript (`ChatView`), which the scroll view clips at.
    static var plainTextRoom: CGFloat { 2 * size + gap - 24 }

    func body(content: Content) -> some View {
        if source != nil || edit != nil || hasMenu {
            content
                .overlay(alignment: edge == .trailing ? .bottomTrailing : .bottomLeading) {
                    HStack(spacing: 0) {
                        if edge == .leading { moreButton }
                        if let edit {
                            editButton(edit)
                                .modifier(MessageActionButton(enabled: hovering))
                                .help(editQueued == nil ? "Rewind and edit message" : "Edit queued message")
                        }
                        if let source {
                            copyButton(source)
                                .modifier(MessageActionButton(enabled: hovering))
                                .help("Copy as Markdown")
                        }
                        if edge == .trailing { moreButton }
                    }
                    .opacity(hovering || copied || showingUsage ? 1 : 0)
                    .offset(x: reach * (edge == .trailing ? 1 : -1))
                }
                // The hover area covers the buttons, so the pointer can reach them.
                .padding(edge == .trailing ? .trailing : .leading, reach)
                .contentShape(.rect)
                .contextMenu {
                    if let edit { editButton(edit) }
                    if let source { copyButton(source) }
                    if hasMenu && (edit != nil || source != nil) { Divider() }
                    menuActions
                }
                .onHover { hovering = $0 }
                .padding(edge == .trailing ? .trailing : .leading, -reach)
                .animation(.easeOut(duration: 0.12), value: hovering)
        } else {
            content
        }
    }

    @ViewBuilder private var moreButton: some View {
        if hasMenu {
            Menu {
                menuActions
            } label: {
                Label("More actions", systemImage: "ellipsis")
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .modifier(MessageActionButton(enabled: hovering))
            .help("More actions")
            .popover(isPresented: $showingUsage) {
                if let usage { ReplyUsageCard(usage: usage) }
            }
        }
    }

    @ViewBuilder private var menuActions: some View {
        if let promptID, !isQuestionReply, let forkAtPrompt {
            Button("Fork from here", systemImage: "arrow.triangle.branch") { forkAtPrompt(promptID) }
        }
        if let replyID, let forkAfterReply {
            Button("Fork after reply", systemImage: "arrow.triangle.branch") { forkAfterReply(replyID) }
        }
        if usage != nil {
            Button("Usage", systemImage: "chart.bar") { showingUsage = true }
        }
        if let source, let openMessage {
            Button("Open in window", systemImage: "macwindow") { openMessage.showWindow(source, name, fileExtension) }
            Button("Open in text editor", systemImage: "doc.text") {
                openMessage(source, name: name, fileExtension: fileExtension)
            }
        }
        if let promptID, let rewindToPrompt {
            Button("Rewind to here…", systemImage: "arrow.uturn.backward") { rewindToPrompt(promptID) }
        }
        if let dismiss {
            Button("Dismiss queued message", systemImage: "xmark", action: dismiss)
        }
    }

    private func editButton(_ action: @escaping @MainActor () -> Void) -> some View {
        Button(editQueued == nil ? "Edit…" : "Edit queued message", systemImage: "pencil", action: action)
    }

    private func copyButton(_ source: String) -> some View {
        Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(source, forType: .string)
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        }
    }
}

private struct MessageActionButton: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        content
            .labelStyle(.iconButton)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .buttonStyle(.plain)
            .allowsHitTesting(enabled)
    }
}
