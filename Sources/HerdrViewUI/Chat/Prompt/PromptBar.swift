import AgentKit
import AppKit
import PerfKit
import SwiftUI
import UniformTypeIdentifiers

/// Floating prompt bar: attachments, multi-line input, attach, send or interrupt.
/// A slash command completion list opens above the bar while a command name is typed.
struct PromptBar: View {
    @Binding var draft: String
    @Binding var attachments: [URL]
    /// The agent runs a turn: the trailing button interrupts instead of sending.
    let isWorking: Bool
    /// Height of the chat, which bounds the input height (`PromptHeightLimit`).
    let availableHeight: CGFloat
    /// Commands offered for completion while a slash command name is typed.
    let commands: [SlashCommandInfo]
    /// Transient hint shown in place of the placeholder while the draft is empty ("Press Ctrl+C again to exit").
    var hint: String?
    /// Placeholder while idle; nil for the one of the main conversation.
    var placeholder: String?
    /// Why the session takes no prompt yet (conversation loading or failed); shown as placeholder, and nothing sends
    /// while set. The draft stays editable, so text typed meanwhile is kept.
    var blockedReason: String?
    var onWithdraw: (() -> Void)?
    var recallsQueue = false
    let onSend: () -> Void
    let onInterrupt: () -> Void
    let onError: (String) -> Void
    /// Return in an empty prompt with no attachments.
    var onSubmitEmpty: () -> Void = {}

    var questionKey: ((QuestionKey) -> Bool)?
    var acceptsText = true

    @State private var inputHeight: CGFloat = 18
    @AppStorage(PreferenceKey.promptHeightFraction) private var heightFraction: Double?
    @AppStorage(PreferenceKey.promptSpellCheck) private var checksSpelling = true
    @AppStorage(PreferenceKey.promptPredictions) private var showsPredictions = false
    /// Maximum input height when the current drag of the top edge began; nil while no drag runs.
    @State private var dragStart: CGFloat?
    @State private var hoversEdge = false
    @State private var selection = 0
    /// Draft for which the completion list was dismissed with Escape.
    @State private var dismissedFor: String?
    @Environment(\.chatTheme) private var theme
    @Environment(\.agentName) private var agentName

    private var completions: [SlashCommandInfo] {
        guard draft != dismissedFor, let query = SlashCompletion.query(in: draft) else { return [] }
        return Array(SlashCompletion.matches(query, in: commands).prefix(8))
    }

    private var canSend: Bool {
        blockedReason == nil && hasContent
    }

    private var hasContent: Bool {
        !attachments.isEmpty || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        let _ = Perf.event("PromptBar.body", .views)
        let completions = completions
        VStack(spacing: 8) {
            if !completions.isEmpty {
                CompletionList(commands: completions, selection: min(selection, completions.count - 1)) { complete($0) }
            }
            VStack(alignment: .leading, spacing: 8) {
                if !attachments.isEmpty { attachmentStrip.padding(.leading, Self.textInset) }
                HStack(alignment: .bottom, spacing: 2) {
                    PromptInput(
                        text: $draft, height: $inputHeight, maximumHeight: maximumInputHeight, font: nsFont, checksSpelling: checksSpelling, showsPredictions: showsPredictions, onKey: { handle($0, completions: completions) },
                        onSubmit: {
                            if canSend { onSend() } else if !hasContent { onSubmitEmpty() }
                        }, onPasteImage: pasteImage, onPasteFiles: { attachments += $0 },
                        questionKey: questionKey, acceptsText: acceptsText
                    )
                    // While the top edge is dragged the input shows its maximum height, so the drag has visible effect.
                    .frame(height: dragStart == nil ? inputHeight : maximumInputHeight)
                    .overlay(alignment: .topLeading) {
                        if draft.isEmpty {
                            Text(hint ?? blockedReason ?? (recallsQueue ? "Esc to edit the last queued message" : isWorking ? "Queue a message, or press Esc to interrupt" : placeholder ?? "Message \(agentName), / for commands"))
                                .font(theme.style.bodyFont).foregroundStyle(.tertiary).allowsHitTesting(false)
                                .lineLimit(1)
                        }
                    }
                    // A single line sits centred on the buttons; further lines grow upwards.
                    .padding(.vertical, max(0, (Self.button - inputHeight) / 2))
                    .padding(.leading, Self.textInset).padding(.trailing, 4)
                    if questionKey == nil {
                        Button("Attach Files", systemImage: "paperclip", action: chooseFiles)
                            .buttonStyle(PromptButtonStyle(fill: nil))
                            .help("Attach files or images")
                    }
                    trailingButton
                }
            }
            .padding(Self.inset)
            // The only glass layer of the bar: buttons inside use plain fills, never glass on glass.
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: Self.button / 2 + Self.inset))
            .overlay(alignment: .top) { resizeEdge }
        }
        .onChange(of: draft) { selection = 0 }
    }

    private var limit: PromptHeightLimit { PromptHeightLimit(fraction: heightFraction) }

    private var maximumInputHeight: CGFloat {
        limit.maximum(available: availableHeight, lineHeight: PromptTextMeasure.lineHeight(of: nsFont))
    }

    /// Top edge of the bar: dragging sets the maximum input height, double-clicking restores the default.
    private var resizeEdge: some View {
        Color.clear
            .frame(height: 8)
            .frame(maxWidth: .infinity)
            .contentShape(.rect)
            .overlay {
                Capsule().fill(.tertiary).frame(width: 36, height: 4)
                    .opacity(hoversEdge || dragStart != nil ? 1 : 0)
                    .offset(y: 1)
            }
            .offset(y: -2)
            .pointerStyle(.frameResize(position: .top))
            .onHover { hoversEdge = $0 }
            .animation(.easeOut(duration: 0.15), value: hoversEdge)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = dragStart ?? maximumInputHeight
                        dragStart = start
                        heightFraction = limit.dragged(from: start, by: value.translation.height, available: availableHeight).fraction
                    }
                    .onEnded { _ in dragStart = nil }
            )
            .onTapGesture(count: 2) { heightFraction = nil }
            .help("Drag to change the maximum prompt height; double-click to reset")
    }

    /// Diameter of the round buttons.
    static let button: CGFloat = 28
    /// Gap between the buttons and the bar edge, equal on every side so the button circles sit concentric
    /// with the bar corners (corner radius = button radius + inset).
    static let inset: CGFloat = 8
    /// Extra leading gap of the text, so it lines up with the corner curve rather than the edge.
    static let textInset: CGFloat = 6

    @ViewBuilder private var trailingButton: some View {
        if questionKey != nil, !acceptsText {
            EmptyView()
        } else if isWorking, !canSend {
            Button("Interrupt", systemImage: "stop.fill", action: onInterrupt)
                .buttonStyle(PromptButtonStyle(fill: AnyShapeStyle(.quaternary)))
                .help(recallsQueue ? "Interrupt (Ctrl+C)" : "Interrupt (Esc)")
        } else {
            Button("Send", systemImage: "arrow.up", action: onSend)
                .buttonStyle(PromptButtonStyle(fill: AnyShapeStyle(theme.accent), prominent: true))
                .disabled(!canSend)
                .help("Send (Return); Shift+Return inserts a line break")
        }
    }

    private var attachmentStrip: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(attachments, id: \.self) { url in
                    AttachmentThumbnail(path: url.path, size: 56)
                        .padding(4)
                        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
                        .overlay(alignment: .topTrailing) {
                            Button("Remove", systemImage: "xmark.circle.fill") { attachments.removeAll { $0 == url } }
                                .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                                .offset(x: 5, y: -5)
                        }
                }
            }
            .padding(.top, 5).padding(.trailing, 5)
        }
        .scrollIndicators(.never)
    }

    private var nsFont: NSFont {
        let size = theme.style.fontSize
        return theme.style.fontFamily.flatMap { NSFont(name: $0, size: size) } ?? .systemFont(ofSize: size)
    }

    private func handle(_ key: PromptKey, completions: [SlashCommandInfo]) -> Bool {
        if !completions.isEmpty {
            switch key {
            case .up: selection = (min(selection, completions.count - 1) + completions.count - 1) % completions.count
            case .down: selection = (min(selection, completions.count - 1) + 1) % completions.count
            case .tab: complete(completions[min(selection, completions.count - 1)])
            case .submit:
                // An exact name submits as typed; otherwise Return completes like Tab.
                let query = SlashCompletion.query(in: draft) ?? ""
                if completions.contains(where: { $0.name == query }) { return false }
                complete(completions[min(selection, completions.count - 1)])
            case .escape: dismissedFor = draft
            }
            return true
        }
        if key == .escape, let onWithdraw {
            onWithdraw()
            return true
        }
        if key == .escape, isWorking {
            onInterrupt()
            return true
        }
        return false
    }

    private func complete(_ command: SlashCommandInfo) {
        draft = SlashCompletion.completion(command)
    }

    private func pasteImage(_ image: NSImage) {
        do {
            attachments.append(try PastedImages.save(image))
        } catch {
            onError("Cannot attach the pasted image: \(error.localizedDescription)")
        }
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK { attachments += panel.urls }
    }
}

private struct CompletionList: View {
    let commands: [SlashCommandInfo]
    let selection: Int
    let choose: (SlashCommandInfo) -> Void
    @Environment(\.chatTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(commands.enumerated()), id: \.element.name) { index, command in
                Button { choose(command) } label: {
                    HStack(spacing: 10) {
                        Text("/\(command.name)").font(theme.style.codeFont).frame(minWidth: 120, alignment: .leading)
                        if let hint = command.argumentHint {
                            Text(hint).font(theme.style.codeFont).foregroundStyle(.tertiary).lineLimit(1)
                        }
                        Text(command.description ?? "").foregroundStyle(.secondary).lineLimit(1)
                        Spacer(minLength: 0)
                        if let origin = Self.origin(command.source) {
                            Text(origin).foregroundStyle(.tertiary).lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(index == selection ? theme.accent.opacity(0.18) : .clear, in: .rect(cornerRadius: 8))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
        .font(.callout)
        .padding(6)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
    }

    private static func origin(_ source: SlashCommandSource) -> String? {
        switch source {
        case .builtIn: nil
        case .user: "User"
        case .project: "Project"
        case let .plugin(name): name
        }
    }
}

/// Clipboard images written to PNG files, since Claude Code attaches images by path.
enum PastedImages {
    static var directory: URL { FileManager.default.temporaryDirectory.appending(path: "HerdrView/Pasted") }

    static func save(_ image: NSImage) throws -> URL {
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "pasted-\(UUID().uuidString.prefix(8)).png")
        try png.write(to: url)
        return url
    }
}

/// Round icon button of the prompt bar with a fixed diameter, so its circle stays concentric with the bar corner.
/// Without a fill the button shows only a faint circle on hover and press.
private struct PromptButtonStyle: ButtonStyle {
    let fill: AnyShapeStyle?
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, fill: fill, prominent: prominent)
    }

    private struct Face: View {
        let configuration: Configuration
        let fill: AnyShapeStyle?
        let prominent: Bool
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            configuration.label
                .labelStyle(.iconOnly)
                .font(.system(size: 13, weight: prominent ? .semibold : .regular))
                .foregroundStyle(prominent ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                .frame(width: PromptBar.button, height: PromptBar.button)
                .background {
                    if let fill {
                        Circle().fill(fill).opacity(isEnabled ? 1 : 0.35)
                    } else if hovering || configuration.isPressed {
                        Circle().fill(.quaternary)
                    }
                }
                .opacity(configuration.isPressed ? 0.75 : 1)
                .contentShape(Circle())
                .onHover { hovering = $0 }
        }
    }
}
