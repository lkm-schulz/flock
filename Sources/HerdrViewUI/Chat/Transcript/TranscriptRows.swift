import AgentKit
import AppKit
import SwiftUI

/// Expanded rows of one chat, kept outside the rows because lazy rows lose `@State` when they scroll away.
@MainActor @Observable
final class RowExpansion {
    /// Rows start expanded; offscreen renders show the details of every row.
    private let expandsByDefault: Bool
    /// State the user chose by toggling a row; it outlasts a change of the default of the row.
    private var chosen: [String: Bool] = [:]

    init(expandsByDefault: Bool = false) { self.expandsByDefault = expandsByDefault }

    /// `byDefault`: the row expands until the user toggles it, such as the running turn with
    /// `PreferenceKey.expandRunningTurn`.
    func isExpanded(_ id: String, byDefault: Bool = false) -> Bool { chosen[id] ?? (expandsByDefault || byDefault) }

    func followsDefault(_ id: String) -> Bool { !expandsByDefault && chosen[id] == nil }

    func toggle(_ id: String, byDefault: Bool = false) { chosen[id] = !isExpanded(id, byDefault: byDefault) }
}

struct PromptAction {
    let action: @MainActor (_ promptID: String) -> Void

    @MainActor func callAsFunction(_ promptID: String) { action(promptID) }
}

extension EnvironmentValues {
    @Entry var promptSentAt: ContinuousClock.Instant?
    @Entry var forkAfterReply: PromptAction?
    @Entry var forkAtPrompt: PromptAction?
    @Entry var rewindToPrompt: PromptAction?
}

/// One conversation item.
struct TranscriptRow: View {
    let item: ConversationItem
    @Environment(\.chatFind) private var find
    let renderer: any MarkdownRenderer
    /// Message time under a user prompt; nil shows none.
    var time: Date?
    @Environment(\.chatTheme) private var theme

    var body: some View {
        switch item.content {
        case let .userPrompt(prompt):
            UserBubble(id: item.id, prompt: prompt, time: time)
        case let .slashCommand(command) where command.name == "clear":
            // The first item of the conversation Claude Code starts on `/clear`; the chat follows the new session.
            DividerRow { Label("Conversation cleared", systemImage: "eraser") }
        case let .slashCommand(command):
            HStack {
                Spacer(minLength: 60)
                Text(command.text)
                    .font(theme.style.codeFont)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(theme.accent.opacity(0.14), in: .rect(cornerRadius: 14))
            }
        case let .commandOutput(output):
            OutputBlock(styled: output)
        case let .assistantText(text), let .plan(text):
            renderer.render(text, style: theme.style)
                .frame(maxWidth: .infinity, alignment: .leading)
                .environment(\.findHighlight, find?.highlight(item.id))
        case let .reasoning(reasoning):
            MarkerRow(
                symbol: "brain",
                text: reasoning.durationMilliseconds.map { "Thought for \(StatusFormat.duration(max(1000, $0)))" } ?? "Thought"
            )
        case let .tool(tool):
            if tool.kind.subagent != nil {
                SubagentRow(tool: tool, renderer: renderer)
            } else {
                ToolRow(tool: tool)
            }
        case let .compaction(summary, whileIdle):
            CompactBoundaryRow(id: item.id, summary: summary, whileIdle: whileIdle == true, renderer: renderer)
        case let .turnEnded(end) where end.outcome == .interrupted:
            MarkerRow(symbol: "stop.circle", text: "Interrupted")
        case let .turnEnded(end):
            MarkerRow(symbol: "checkmark", text: end.durationMilliseconds.map { "Worked for \(StatusFormat.duration($0))" } ?? "Worked")
        case let .notice(notice):
            NoticeRow(id: item.id, notice: notice)
        }
    }
}

/// Interruption, API error or harness message between conversation items.
private struct NoticeRow: View {
    let id: String
    let notice: Notice
    @Environment(\.chatTheme) private var theme
    @Environment(RowExpansion.self) private var expansion

    @ViewBuilder private func message(@ViewBuilder label: () -> some View) -> some View {
        if let command = notice.command, !command.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                DisclosureLine(id: id) { label() }
                if expansion.isExpanded(id) {
                    Text(verbatim: command)
                        .font(theme.captionCode)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .padding(.leading, 16)
                }
            }
        } else {
            label()
        }
    }

    var body: some View {
        switch notice.kind {
        case .interrupted:
            MarkerRow(symbol: "stop.circle", text: notice.text.isEmpty ? "Interrupted" : notice.text)
        case .info:
            // Below a disclosure line the chevron takes the icon column.
            message { MarkerRow(symbol: "info.circle", text: notice.text, alignsWithTurns: notice.command?.isEmpty ?? true) }
        case .disconnected:
            MarkerRow(symbol: "bolt.horizontal.circle", text: notice.text)
        case .review:
            DividerRow { Label(notice.text, systemImage: "checklist").lineLimit(1) }
        case .apiError, .warning:
            let color: Color = notice.kind == .apiError ? .red : .orange
            message {
                Label(notice.text, systemImage: notice.kind == .apiError ? "exclamationmark.octagon" : "exclamationmark.triangle")
                    .labelStyle(CompactLabelStyle())
            }
            .font(theme.caption)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(color.opacity(0.1), in: .rect(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(color.opacity(0.35)) }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct PromptLaunch: ViewModifier {
    @Environment(\.promptSentAt) private var sentAt
    @State private var settled = false

    func body(content: Content) -> some View {
        let remaining = settled ? nil : sentAt.flatMap { PromptMotion.remainder(after: $0.duration(to: .now) / .seconds(1)) }
        let distance = remaining?.distance ?? 0
        content
            .modifier(PromptMotion.Entrance(distance: distance))
            .onChange(of: sentAt, initial: true) {
                guard let remaining else { return }
                withAnimation(.interpolatingSpring(PromptMotion.spring, initialVelocity: remaining.velocity)) {
                    settled = true
                }
            }
    }
}

private struct UserBubble: View {
    let id: String
    let prompt: UserPrompt
    let time: Date?
    @Environment(\.chatTheme) private var theme

    var body: some View {
        if let time {
            VStack(alignment: .trailing, spacing: MessageTimeLabel.spacing) {
                bubble
                MessageTimeLabel(date: time).padding(.trailing, MessageTimeLabel.inset)
            }
        } else {
            bubble
        }
    }

    private var bubble: some View {
        HStack {
            Spacer(minLength: MessageActionsOnHover.userMessageRoom)
            UserBubbleFace(id: id, prompt: prompt)
                .background { RewindBubbleBounds() }
                .modifier(PromptLaunch())
                .messageActionsOnHover(
                    prompt.text.isEmpty ? nil : prompt.text, name: "Message from You", fileExtension: "txt", edge: .leading,
                    promptID: id, isQuestionReply: !prompt.questionReplies.isEmpty
                )
        }
    }
}

private struct UserBubbleFace: View {
    @Environment(\.chatFind) private var find
    let id: String
    let prompt: UserPrompt
    @Environment(\.chatTheme) private var theme

    var body: some View {
        if theme.bubbles && find?.selected?.itemID != id {
            // The fold bounds the text; the cap catches what still grows too tall, such as large fonts.
            GlassHeightCap(text: prompt.text, name: "Message from You", fileExtension: "txt") {
                content(imageRadius: BubbleShape.radius - Self.imageInset)
            }
            .chatBubble(.user, inset: hasImages ? Self.imageInset : nil)
        } else if hasImages {
            content(imageRadius: Self.plainRadius - Self.imageInset)
                .padding(Self.imageInset)
                .background(theme.accent.opacity(0.14), in: .rect(cornerRadius: Self.plainRadius))
        } else {
            content(imageRadius: 0)
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(theme.accent.opacity(0.14), in: .rect(cornerRadius: Self.plainRadius))
        }
    }

    /// Even inset of a bubble with images: images keep it on every side, and their corner radius is the bubble radius
    /// minus it, so the corners are concentric; the text shares the inset to line up with the images.
    private static let imageInset: CGFloat = 10
    private static let plainRadius: CGFloat = 16

    private var hasImages: Bool { !prompt.images.isEmpty || !prompt.imagePaths.isEmpty }

    private func content(imageRadius: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if hasImages {
                HStack(spacing: 8) {
                    ForEach(Array(prompt.imageAttachments.enumerated()), id: \.offset) { _, attachment in
                        MessageAttachment(source: attachment) {
                            switch attachment {
                            case let .inline(image, path):
                                InlineImageThumbnail(image: image, path: path, size: 96, cornerRadius: imageRadius)
                            case let .file(path):
                                AttachmentThumbnail(path: path, size: 96, cornerRadius: imageRadius)
                            }
                        }
                    }
                }
            }
            ForEach(Array((prompt.audio ?? []).enumerated()), id: \.offset) { _, audio in
                if let path = audio.path {
                    MessageAttachment(source: .file(path), isImage: false) {
                        Label((path as NSString).lastPathComponent, systemImage: "waveform")
                            .lineLimit(1).truncationMode(.middle)
                    }
                } else {
                    Label("Audio", systemImage: "waveform")
                }
            }
            ForEach(Array(prompt.questionReplies.enumerated()), id: \.offset) { _, reply in
                QuestionReplyText(reply: reply)
            }
            if let mark = find?.highlight(id) {
                FindSourceText(text: prompt.text, style: theme.style)
                    .environment(\.findHighlight, mark)
            } else if TextFold(prompt.text) != nil {
                // Parts each short enough can still add up to a prompt too long for one row, so the fold takes all.
                FoldedPromptText(text: prompt.text)
            } else {
                // A prompt sent through Herdr is one paste, so a prompt of pasted parts only reads as typed text.
                let foldsPastes = prompt.parts.contains { if case .typed = $0 { true } else { false } }
                ForEach(Array(prompt.parts.enumerated()), id: \.offset) { index, part in
                    if case let .pasted(text) = part, foldsPastes, PastedBlock.isLong(text) {
                        PastedBlock(id: "\(id)-paste-\(index)", text: text)
                    } else {
                        Text(part.text).font(theme.style.bodyFont).lineSpacing(theme.style.lineSpacing)
                    }
                }
            }
        }
    }
}

/// An answer the prompt gives to a question of the agent: the question quoted on a secondary line, then the answer.
private struct QuestionReplyText: View {
    let reply: QuestionReply
    @Environment(\.chatTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Label("Re: \(reply.question)", systemImage: "arrowshape.turn.up.left")
                .labelStyle(CompactLabelStyle())
                .font(theme.caption).foregroundStyle(.secondary).lineLimit(2)
            Text(reply.answer).font(theme.style.bodyFont).lineSpacing(theme.style.lineSpacing)
        }
    }
}

/// Prompt text verbatim, as Claude Code shows it: Markdown would join Shift+Return lines with a space.
/// Long text shows its first and last lines (`TextFold`) around a button that opens the whole text in the text editor.
struct FoldedPromptText: View {
    let text: String
    /// Name of the file that shows the whole text.
    var title = "Message from You"
    @Environment(\.chatTheme) private var theme

    var body: some View {
        if let fold = TextFold(text) {
            VStack(alignment: .leading, spacing: 6) {
                lines(fold.head)
                WholeMessageButton(label: Self.hiddenLabel(fold.hiddenLines), text: text, name: title, fileExtension: "txt")
                if !fold.tail.isEmpty { lines(fold.tail) }
            }
        } else {
            lines(text)
        }
    }

    private func lines(_ text: String) -> some View {
        Text(text).font(theme.style.bodyFont).lineSpacing(theme.style.lineSpacing)
    }

    private static func hiddenLabel(_ count: Int) -> String {
        switch count {
        case 0: "Show Whole Message"
        case 1: "1 More Line"
        default: "\(count.formatted()) More Lines"
        }
    }
}

/// Secondary line in a shortened message that opens the whole `text` (`OpenMessageAction`): Markdown (`md`) rendered in
/// a window, other text in the text editor. Without the action or the text (still streaming), a plain label.
struct WholeMessageButton: View {
    let label: String
    let text: String?
    let name: String
    let fileExtension: String
    @Environment(\.chatTheme) private var theme
    @Environment(\.openMessage) private var openMessage

    var body: some View {
        if let openMessage, let text {
            Button {
                if isMarkdown {
                    openMessage.showWindow(text, name, fileExtension)
                } else {
                    openMessage(text, name: name, fileExtension: fileExtension)
                }
            } label: {
                labelView.contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(isMarkdown ? "Open the whole message in a window" : "Open the whole message in the text editor")
        } else {
            labelView
        }
    }

    private var isMarkdown: Bool { fileExtension == "md" }

    private var labelView: some View {
        Label(label, systemImage: "ellipsis").font(theme.caption).opacity(0.7)
    }
}

/// Long pasted text beside typed text, folded to one line until expanded.
private struct PastedBlock: View {
    let id: String
    let text: String
    @Environment(RowExpansion.self) private var expansion
    @Environment(\.chatTheme) private var theme

    static func isLong(_ text: String) -> Bool {
        text.count > 600 || TextFold.lineCount(text) > 8
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DisclosureLine(id: id) {
                Text("Pasted · \(TextFold.lineCount(text)) lines").font(theme.caption).foregroundStyle(.secondary)
            }
            if expansion.isExpanded(id) {
                FoldedPromptText(text: text, title: "Pasted Text")
                    .padding(.leading, 16)
            }
        }
        .clipped()
    }
}

/// Image preview of a local file, or its name when it is no image.
struct AttachmentThumbnail: View {
    let path: String
    let size: CGFloat
    var cornerRadius: CGFloat = 8

    var body: some View {
        if let image = NSImage(contentsOfFile: path) {
            Image(nsImage: image).resizable().scaledToFill()
                .frame(width: size, height: size * 0.75)
                .clipShape(.rect(cornerRadius: cornerRadius, style: .continuous))
                .help(path)
        } else {
            Label((path as NSString).lastPathComponent, systemImage: "doc")
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: size * 1.6)
                .help(path)
        }
    }
}

/// Preview of image data embedded in the transcript.
private struct InlineImageThumbnail: View {
    let image: InlineImage
    let path: String?
    let size: CGFloat
    var cornerRadius: CGFloat = 8

    var body: some View {
        if let nsImage = NSImage(data: image.data) {
            Image(nsImage: nsImage).resizable().scaledToFill()
                .frame(width: size, height: size * 0.75)
                .clipShape(.rect(cornerRadius: cornerRadius, style: .continuous))
                .help(path ?? image.mediaType)
        } else {
            Label(image.mediaType, systemImage: "photo").help(path ?? image.mediaType)
        }
    }
}

/// One-line event in secondary text: thinking, turn end, notice.
struct MarkerRow: View {
    let symbol: String
    let text: String
    /// Puts icon and text in the columns of the fold row of a turn.
    var alignsWithTurns = true
    @Environment(\.chatTheme) private var theme

    var body: some View {
        Label(text, systemImage: symbol).font(theme.caption).foregroundStyle(.tertiary)
            .labelStyle(CompactLabelStyle(iconWidth: alignsWithTurns ? theme.fold.iconWidth : 16))
            .padding(.leading, alignsWithTurns ? theme.foldInset : 0)
    }
}

struct CompactLabelStyle: LabelStyle {
    var iconWidth: CGFloat = 16

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: FoldLayout.spacing) {
            configuration.icon.frame(width: iconWidth)
            configuration.title
        }
    }
}

/// Header line of a collapsible row; the whole line toggles.
struct DisclosureLine<Content: View>: View {
    let id: String
    @ViewBuilder let content: Content
    @Environment(RowExpansion.self) private var expansion

    var body: some View {
        Button {
            withAnimation(.snappy(duration: 0.2)) { expansion.toggle(id) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .rotationEffect(.degrees(expansion.isExpanded(id) ? 90 : 0))
                    .foregroundStyle(.tertiary)
                    .frame(width: 10)
                content
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

struct ToolRow: View {
    let tool: ToolUse
    @Environment(\.chatTheme) private var theme
    @Environment(RowExpansion.self) private var expansion

    var body: some View {
        let state = ToolPresentation.state(of: tool)
        VStack(alignment: .leading, spacing: 6) {
            DisclosureLine(id: tool.id) {
                ToolStateIcon(state: state, symbol: ToolPresentation.symbol(for: tool.kind))
                Text(ToolPresentation.displayName(tool.name)).fontWeight(.medium)
                Text(Self.title(of: tool)).font(theme.captionCode).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                if let code = tool.kind.command?.exitCode, code != 0 {
                    Text("Exit \(code)").foregroundStyle(.red).fixedSize()
                }
                if let stat = ToolPresentation.diffStat(of: tool) {
                    Text("+\(stat.added)").foregroundStyle(.green)
                    Text("−\(stat.removed)").foregroundStyle(.red)
                }
                Spacer(minLength: 0)
            }
            .font(theme.caption)
            if state == .failed, !expansion.isExpanded(tool.id) {
                Text(tool.output?.split(separator: "\n").first.map(String.init) ?? "Failed")
                    .font(theme.captionCode).foregroundStyle(.red).lineLimit(2)
                    .padding(.leading, 38)
            }
            if expansion.isExpanded(tool.id) {
                VStack(alignment: .leading, spacing: 8) {
                    ToolDetailView(detail: ToolPresentation.detail(of: tool))
                    if let output = tool.output, !output.isEmpty, !Self.hidesResult(tool) {
                        OutputBlock(text: output, isError: state == .failed)
                    }
                }
                .padding(.leading, 16)
            }
        }
        .clipped()
    }

    /// Commands without their `cd` and environment prefixes; the expanded detail shows the full command.
    private static func title(of tool: ToolUse) -> String {
        guard let command = tool.kind.command?.command, !command.isEmpty else { return tool.summary }
        return ShellCommandText.short(command)
    }

    /// Results of finished text edits only repeat the file path.
    private static func hidesResult(_ tool: ToolUse) -> Bool {
        guard tool.status == .completed, case let .edit(changes) = tool.kind else { return false }
        return !changes.contains { if case .notebookCell = $0.patch { true } else { false } }
    }
}

struct ToolStateIcon: View {
    let state: ToolPresentation.State
    let symbol: String

    var body: some View {
        Group {
            switch state {
            case .running: ChatSpinner()
            case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
            case .succeeded: Image(systemName: symbol).foregroundStyle(.secondary)
            }
        }
        .frame(width: 16)
    }
}

private struct ToolDetailView: View {
    let detail: ToolPresentation.Detail
    @Environment(\.chatTheme) private var theme

    var body: some View {
        switch detail {
        case let .diff(path, edits):
            VStack(alignment: .leading, spacing: 6) {
                if let path {
                    Text(path).font(theme.captionCode).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                }
                ForEach(Array(edits.enumerated()), id: \.offset) { _, lines in DiffView(lines: lines) }
            }
        case let .command(command):
            OutputBlock(text: command, isError: false, prefix: "$ ")
        case let .input(json):
            OutputBlock(text: json, isError: false)
        case .none:
            EmptyView()
        }
    }
}

/// Edit diff: lines soft-wrapped in one text view, with a gutter sign and a tinted background per line.
struct DiffView: View {
    let lines: [DiffLine]
    static let maximumLines = 400
    @Environment(\.chatTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            let font = MarkdownFonts(style: theme.style).code(scale: ChatTheme.captionCodeScale, italic: false)
            MarkdownTextRepresentable(content: CodeText.diff(Array(lines.prefix(Self.maximumLines)), font: font), fillsWidth: true)
            if lines.count > Self.maximumLines {
                Text("\(lines.count - Self.maximumLines) more lines").font(theme.captionCode).foregroundStyle(.secondary).padding(6)
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.codeBlock, in: .rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator.opacity(0.6)))
    }
}

/// Monospaced tool output, cut to `previewLines` lines until expanded.
struct OutputBlock: View {
    let content: AttributedString
    let isError: Bool
    static let previewLines = 16
    @State private var showsAll = false
    @Environment(\.chatTheme) private var theme

    init(text: String, isError: Bool, prefix: String = "") {
        content = AttributedString(prefix + text)
        self.isError = isError
    }

    /// Output with terminal styles (local slash commands).
    init(styled: StyledText) {
        content = styled.attributed
        isError = false
    }

    var body: some View {
        let breaks = content.characters.indices.filter { content.characters[$0] == "\n" }
        let lineCount = breaks.count + 1
        let cut = !showsAll && lineCount > Self.previewLines
        VStack(alignment: .leading, spacing: 4) {
            ScrollView(.horizontal) {
                Text(cut ? AttributedString(content[..<breaks[Self.previewLines - 1]]) : content)
                    .font(theme.captionCode)
                    .foregroundStyle(isError ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
                    .fixedSize()
                    .padding(8)
            }
            .scrollIndicators(.never)
            if cut {
                Button("Show all \(lineCount) lines") { showsAll = true }
                    .buttonStyle(.link).font(theme.caption).padding([.leading, .bottom], 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isError ? Color.red.opacity(0.08) : Color.codeBlock, in: .rect(cornerRadius: 8))
    }
}

/// Subagent started by a Task or Agent call: its prompt and final report, collapsed to a titled card.
struct SubagentRow: View {
    let tool: ToolUse
    let renderer: any MarkdownRenderer
    @Environment(\.chatTheme) private var theme
    @Environment(RowExpansion.self) private var expansion

    var body: some View {
        let subagent = tool.kind.subagent ?? SubagentCall()
        let state = ToolPresentation.state(of: tool)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                DisclosureLine(id: tool.id) {
                    ToolStateIcon(state: state, symbol: "person.2")
                    Text(subagent.agentType ?? "Subagent").fontWeight(.medium)
                    Text(subagent.description ?? tool.summary).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                    if state == .running { Text("Running").foregroundStyle(.tertiary) }
                }
                OpenSubagentButton(toolUseID: tool.id)
            }
            .font(theme.caption)
            if expansion.isExpanded(tool.id) {
                if let prompt = subagent.prompt, !prompt.isEmpty {
                    section("Prompt") { renderer.render(prompt, style: theme.style) }
                }
                if let output = tool.output, !output.isEmpty {
                    section(state == .failed ? "Error" : "Report") {
                        if state == .failed {
                            OutputBlock(text: output, isError: true)
                        } else {
                            renderer.render(output, style: theme.style)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 12))
        .clipped()
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator.opacity(0.6)))
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(theme.caption).foregroundStyle(.secondary)
            content()
        }
    }
}

private struct CompactBoundaryRow: View {
    let id: String
    let summary: String?
    let whileIdle: Bool
    let renderer: any MarkdownRenderer
    @Environment(\.chatTheme) private var theme
    @Environment(RowExpansion.self) private var expansion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            DividerRow {
                if summary == nil {
                    label
                } else {
                    DisclosureLine(id: id) { label }
                }
            }
            if let summary, expansion.isExpanded(id) {
                renderer.render(summary, style: theme.style).markdownSecondary()
            }
        }
        .clipped()
    }

    private var label: some View {
        Label(whileIdle ? "Compacted while idle" : "Context compacted", systemImage: "rectangle.compress.vertical")
    }
}

/// Separator line across the column with a caption in the middle, for a break in the conversation.
private struct DividerRow<Caption: View>: View {
    @ViewBuilder let caption: Caption
    @Environment(\.chatTheme) private var theme

    var body: some View {
        HStack(spacing: 10) {
            line
            caption.font(theme.caption).foregroundStyle(.secondary).fixedSize()
            line
        }
    }

    private var line: some View {
        Rectangle().fill(.separator).frame(height: 1)
    }
}
