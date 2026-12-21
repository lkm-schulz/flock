import AgentKit
import AppKit
import PerfKit
import SwiftUI

/// One block of `ConversationTurns.blocks`. Equal blocks render equal rows: `renderer` is one per app
/// (`AppServices.markdown`) and takes no part in equality.
struct TranscriptBlockView: View, Equatable {
    let block: ConversationBlock
    let renderer: any MarkdownRenderer
    /// Message time of a user prompt or reply block (`MessageTimes.times`); nil shows none.
    var time: Date?

    var body: some View {
        let _ = Perf.event("TranscriptBlockView.body", .views)
        switch block {
        case let .item(item): TranscriptRow(item: item, renderer: renderer, time: time)
        case let .work(work): TurnFoldRow(work: work, renderer: renderer)
        case let .finishedSubagents(items, id): FinishedSubagentsRow(id: id, items: items, renderer: renderer)
        case let .reply(items):
            ReplyView(texts: items.compactMap(\.closingText), renderer: renderer, time: time, replyID: items.last?.id, itemIDs: items.filter { $0.closingText != nil }.map(\.id))
        }
    }

    // An existential renderer never compares equal, so without this (and `.equatable()` at the call site, as SwiftUI
    // compared the fields otherwise) every chat update re-rendered every row.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.block == rhs.block && lhs.time == rhs.time }
}

/// Closing message of a turn, or assistant text still streaming: plain full-width text, or a left speech bubble.
struct ReplyView: View {
    let texts: [String]
    let renderer: any MarkdownRenderer
    /// Message time of the closing message; nil shows none.
    var time: Date?
    var replyID: String?
    var itemIDs: [String] = []
    @Environment(\.chatFind) private var find
    @Environment(\.chatTheme) private var theme
    @Environment(\.agentName) private var agentName

    /// Text still streaming: not final yet, so it offers no copy, and renders with `renderStreaming`.
    var isStreaming = false

    var body: some View {
        if let time {
            // Plain text has no bubble edge to sit close to, so the time keeps more distance.
            VStack(alignment: .leading, spacing: theme.bubbles ? MessageTimeLabel.spacing : MessageTimeLabel.spacing + 4) {
                message
                MessageTimeLabel(date: time).padding(.leading, theme.bubbles ? MessageTimeLabel.inset : 0)
            }
        } else {
            message
        }
    }

    @ViewBuilder private var message: some View {
        let source = isStreaming ? nil : texts.joined(separator: "\n\n")
        let name = "Message from \(agentName)"
        if theme.bubbles {
            HStack(spacing: 0) {
                if isStreaming || itemIDs.contains(where: { $0 == find?.selected?.itemID }) {
                    // A selected occurrence can lie below the glass height limit.
                    text.chatBubble(.assistant, isGrowing: true)
                } else {
                    GlassHeightCap(text: source, name: name, fileExtension: "md") { text }
                        .chatBubble(.assistant)
                        .background { RewindBubbleBounds() }
                        .messageActionsOnHover(source, name: name, fileExtension: "md", edge: .trailing, replyID: replyID)
                }
                Spacer(minLength: 60)
            }
        } else {
            // Room for the hover buttons beside text of full width, beyond the horizontal padding of the transcript.
            HStack(spacing: 0) {
                text.background { RewindBubbleBounds() }
                    .messageActionsOnHover(source, name: name, fileExtension: "md", edge: .trailing, replyID: replyID)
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
                Image(systemName: "person.2").frame(width: 16)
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
        .clipped()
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
/// With `PreferenceKey.expandRunningTurn`, the row of a running turn without reply starts expanded and folds once the
/// reply shows or the turn ends, unless the user toggled it.
private struct TurnFoldRow: View {
    @Environment(\.chatFind) private var find
    let work: TurnWork
    let renderer: any MarkdownRenderer
    @Environment(\.chatTheme) private var theme
    @Environment(RowExpansion.self) private var expansion
    @AppStorage(PreferenceKey.expandRunningTurn) private var expandRunningTurn = false

    var body: some View {
        let byDefault = expandRunningTurn && work.isRunning && !work.hasReply
        let expanded = expansion.isExpanded(work.id, byDefault: byDefault)
        VStack(alignment: .leading, spacing: 8) {
            FoldLine(id: work.id, expandedByDefault: byDefault) {
                Group {
                    if work.isRunning {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "checkmark")
                    }
                }
                .frame(width: 16)
                Text(work.title).foregroundStyle(.secondary).fixedSize()
                if work.isRunning {
                    if let tool = work.currentTool {
                        Text(Self.short(tool)).font(theme.captionCode).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                } else if !work.summary.isEmpty {
                    Text(work.summary).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.tail)
                }
            }
            .font(theme.caption)
            if expanded || work.steps.contains(where: { $0.id == find?.selected?.itemID }) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(work.steps) { step in
                        switch step {
                        case let .tools(batch): ToolBatchRow(batch: batch)
                        case let .note(id, text):
                            renderer.render(text, style: theme.style).markdownSecondary()
                                .environment(\.findHighlight, find?.highlight(id))
                        }
                    }
                }
                .padding(.leading, 22)
            } else if work.isRunning, let note = work.notes.last {
                renderer.render(note, style: theme.style).markdownSecondary()
            }
        }
        .clipped()
    }

    private static func short(_ tool: ToolUse) -> String {
        if let command = tool.kind.command?.command, !command.isEmpty { return ShellCommandText.short(command) }
        return [ToolPresentation.displayName(tool.name), tool.summary].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// Consecutive tools as one line (`• Ran swift build, git status, +2 ›`); expanded, one `ToolRow` per tool.
private struct ToolBatchRow: View {
    let batch: ToolBatch
    @Environment(\.chatTheme) private var theme
    @Environment(RowExpansion.self) private var expansion

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            FoldLine(id: batch.id) {
                Group {
                    if batch.isRunning {
                        ProgressView().controlSize(.mini)
                    } else {
                        Circle().fill(batch.hasFailure ? AnyShapeStyle(.red) : AnyShapeStyle(.tertiary)).frame(width: 6, height: 6)
                    }
                }
                .frame(width: 16)
                Text(batch.verb).fontWeight(.medium).foregroundStyle(.secondary).fixedSize()
                Text(batch.detail).font(theme.captionCode).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.tail)
            }
            .font(theme.caption)
            if expansion.isExpanded(batch.id) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(batch.tools, id: \.id) { ToolRow(tool: $0) }
                }
                .padding(.leading, 22)
            }
        }
        .clipped()
    }
}

/// Row header with the disclosure chevron after the text; the whole line toggles.
private struct FoldLine<Content: View>: View {
    let id: String
    var expandedByDefault = false
    @ViewBuilder let content: Content
    @Environment(RowExpansion.self) private var expansion

    var body: some View {
        Button {
            withAnimation(.snappy(duration: 0.2)) { expansion.toggle(id, byDefault: expandedByDefault) }
        } label: {
            HStack(spacing: 6) {
                content
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .rotationEffect(.degrees(expansion.isExpanded(id, byDefault: expandedByDefault) ? 90 : 0))
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

/// Prompt sent from the app that the transcript has not recorded yet, or a prompt in the agent queue: dimmed, "Queued"
/// while the agent works or lists it in its queue, with the send-now key when the chat has one (as Claude Code shows
/// `Queued · ctrl+enter to send now`).
struct PendingPromptRow: View {
    let text: String
    let fileCount: Int
    let isQueued: Bool
    /// Key label of send now (`⌃↩`).
    var sendNowKey: String?
    var edit: (@MainActor () -> Void)?
    var dismiss: (@MainActor () -> Void)?
    @Environment(\.chatTheme) private var theme

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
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
            Text(caption).font(theme.caption).foregroundStyle(.tertiary)
                .padding(.trailing, 4)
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
    /// `isGrowing` draws a plain fill instead of glass, for content that changes size with every update (text still
    /// streaming): glass renders again with each new size, and a tall bubble took up to 200 ms per update.
    func chatBubble(_ role: BubbleRole, inset: CGFloat? = nil, isGrowing: Bool = false) -> some View {
        modifier(ChatBubble(role: role, inset: inset, isGrowing: isGrowing))
    }
}

private struct ChatBubble: ViewModifier {
    let role: BubbleRole
    let inset: CGFloat?
    let isGrowing: Bool
    @Environment(\.chatTheme) private var theme
    @Environment(\.self) private var environment
    @Environment(\.appearsActive) private var appearsActive

    func body(content: Content) -> some View {
        let shape = BubbleShape(tail: role == .user ? .trailing : .leading)
        let tail = BubbleShape.tailWidth
        content
            .padding(.vertical, inset ?? 8)
            .padding(.leading, (inset ?? 13) + (role == .assistant ? tail : 0))
            .padding(.trailing, (inset ?? 13) + (role == .user ? tail : 0))
            .markdownForeground(role == .user ? userText : theme.foreground)
            // The inline code color is chosen against the chat background, not the accent glass.
            .environment(\.markdownPlainInlineCode, role == .user)
            .clipShape(shape)
            .bubbleSurface(isGrowing ? nil : role == .user ? .regular.tint(theme.accent) : .regular, in: shape)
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
    /// `glass` in `shape`; nil: a plain system fill in `shape`.
    @ViewBuilder func bubbleSurface(_ glass: Glass?, in shape: BubbleShape) -> some View {
        if let glass {
            glassEffect(glass, in: shape)
        } else {
            background(.fill.tertiary, in: shape)
        }
    }
}

// MARK: - Message Actions

extension View {
    /// Overlay the actions outside the layout so hovering never moves the message.
    func messageActionsOnHover(
        _ source: String?, name: String, fileExtension: String, edge: HorizontalEdge,
        promptID: String? = nil, isQuestionReply: Bool = false, replyID: String? = nil,
        editQueued: (@MainActor () -> Void)? = nil, dismiss: (@MainActor () -> Void)? = nil
    ) -> some View {
        modifier(MessageActionsOnHover(
            source: source, name: name, fileExtension: fileExtension, edge: edge,
            promptID: promptID, isQuestionReply: isQuestionReply, replyID: replyID, editQueued: editQueued, dismiss: dismiss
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
    let editQueued: (@MainActor () -> Void)?
    let dismiss: (@MainActor () -> Void)?
    @Environment(\.forkAtPrompt) private var forkAtPrompt
    @Environment(\.forkAfterReply) private var forkAfterReply
    @Environment(\.rewindToPrompt) private var rewindToPrompt
    @State private var hovering = false
    @State private var copied = false
    @Environment(\.openMessage) private var openMessage

    /// Diameter of a button; the gap to the view is part of the hover area.
    private static let size: CGFloat = 24
    private static let gap: CGFloat = 4
    static var userMessageRoom: CGFloat { 3 * size + gap }

    private var edit: (@MainActor () -> Void)? {
        if let promptID, let rewindToPrompt, !isQuestionReply { return { rewindToPrompt(promptID) } }
        return editQueued
    }

    private var hasMenu: Bool {
        (source != nil && openMessage != nil) || dismiss != nil ||
        (promptID != nil && (rewindToPrompt != nil || (!isQuestionReply && forkAtPrompt != nil))) ||
        (replyID != nil && forkAfterReply != nil)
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
                                .modifier(MessageActionButton(size: Self.size, enabled: hovering))
                                .help(editQueued == nil ? "Rewind and edit message" : "Edit queued message")
                        }
                        if let source {
                            copyButton(source)
                                .modifier(MessageActionButton(size: Self.size, enabled: hovering))
                                .help("Copy as Markdown")
                        }
                        if edge == .trailing { moreButton }
                    }
                    .opacity(hovering || copied ? 1 : 0)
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
            .modifier(MessageActionButton(size: Self.size, enabled: hovering))
            .help("More actions")
        }
    }

    @ViewBuilder private var menuActions: some View {
        if let promptID, !isQuestionReply, let forkAtPrompt {
            Button("Fork from here", systemImage: "arrow.triangle.branch") { forkAtPrompt(promptID) }
        }
        if let replyID, let forkAfterReply {
            Button("Fork after reply", systemImage: "arrow.triangle.branch") { forkAfterReply(replyID) }
        }
        if let source, let openMessage {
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
    let size: CGFloat
    let enabled: Bool

    func body(content: Content) -> some View {
        content
            .labelStyle(.iconOnly)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .frame(width: size, height: size)
            .contentShape(Circle())
            .buttonStyle(.plain)
            .allowsHitTesting(enabled)
    }
}
