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
    /// Sending stays blocked while the draft remains editable.
    var blockedReason: String?
    var isConnecting = false
    var onWithdraw: (() -> Void)?
    var onQueue: (() -> Void)?
    var isShellPrompt = false
    let onSend: () -> Void
    let onInterrupt: () -> Void
    let onError: (String) -> Void
    /// Return in an empty prompt with no attachments.
    var onSubmitEmpty: () -> Void = {}

    var onCommandStart: (() -> Void)?
    var questionKey: ((QuestionKey) -> Bool)?
    var acceptsText = true

    @Environment(AppServices.self) private var services: AppServices?
    @State private var reviewingPrompt = false
    @State private var inputHeight: CGFloat = 18
    @AppStorage(PreferenceKey.promptHeightFraction) private var heightFraction: Double?
    @AppStorage(PreferenceKey.promptSpellCheck) private var checksSpelling = true
    @AppStorage(PreferenceKey.promptPredictions) private var showsPredictions = false
    @GestureState private var isResizing = false
    @State private var drag: (start: CGFloat, height: CGFloat)?
    @State private var hoversEdge = false
    @State private var selection = 0
    @State private var editor = PromptEditor()
    @State private var dismissedFor: SlashCompletion?
    @Environment(\.chatTheme) private var theme
    @Environment(\.agentName) private var agentName

    private var activeCommand: SlashCompletion? {
        onCommandStart == nil && commands.isEmpty ? nil : editor.completion(in: draft)
    }

    private var completions: [SlashCommandInfo] {
        guard let token = activeCommand, token != dismissedFor else { return [] }
        return Array(SlashCompletion.matches(token.query, in: commands, inline: token.range.location > 0).prefix(8))
    }

    private var canSend: Bool {
        blockedReason == nil && hasContent
    }

    private var hasContent: Bool {
        !attachments.isEmpty || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var promptPlaceholder: String {
        if let hint { return hint }
        if !isConnecting, let blockedReason { return blockedReason }
        if isWorking { return "Message \(agentName), or press Esc to interrupt" }
        return placeholder ?? "Message \(agentName), / for commands"
    }

    var body: some View {
        let _ = Perf.event("PromptBar.body", .views)
        let completions = completions
        let verticalInset = max(0, (Self.button - inputHeight) / 2)
        let displayedHeight = drag.map { $0.height - 2 * verticalInset } ?? inputHeight
        VStack(spacing: 8) {
            if !completions.isEmpty {
                CompletionList(commands: completions, selection: min(selection, completions.count - 1)) { complete($0) }
            }
            VStack(alignment: .leading, spacing: 8) {
                if !attachments.isEmpty { attachmentStrip.padding(.leading, Self.textInset) }
                HStack(alignment: .bottom, spacing: 2) {
                    PromptInput(
                        text: $draft, height: $inputHeight, editor: editor, maximumHeight: maximumInputHeight, font: nsFont, checksSpelling: checksSpelling, showsPredictions: showsPredictions, onKey: { handle($0, completions: completions) },
                        onSubmit: {
                            if canSend { onSend() } else if !hasContent { onSubmitEmpty() }
                        }, onPasteImage: pasteImage, onPasteFiles: { attachments += $0 },
                        onQueue: onQueue, questionKey: questionKey, acceptsText: acceptsText
                    )
                    .frame(height: displayedHeight)
                    .overlay(alignment: .topLeading) {
                        if draft.isEmpty {
                            Text(promptPlaceholder)
                                .font(theme.style.bodyFont).foregroundStyle(.tertiary).allowsHitTesting(false)
                                .lineLimit(1)
                        }
                    }
                    // A single line sits centered on the buttons; further lines grow upwards.
                    .padding(.vertical, verticalInset)
                    .padding(.leading, Self.textInset).padding(.trailing, 4)
                    if questionKey == nil {
                        if let cleanPrompt = services?.cleanPrompt, !draft.isEmpty, !isShellPrompt, !draft.hasPrefix("/") {
                            Button("Clean Up Prompt", systemImage: "wand.and.stars") { reviewingPrompt = true }
                                .buttonStyle(PromptButtonStyle(fill: nil))
                                .help("Review a cleaned-up prompt")
                                .popover(isPresented: $reviewingPrompt) {
                                    ChatAssist(title: "Review Prompt", loading: "Cleaning up prompt…",
                                               failure: "Couldn’t clean up prompt", draft: $draft, generate: cleanPrompt)
                                }
                        }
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
        .onChange(of: activeCommand) { previous, token in
            // Refresh skills once per command, since the catalog reads files on each call.
            if let token, previous?.range.location != token.range.location { onCommandStart?() }
            selection = 0
            if token != dismissedFor { dismissedFor = nil }
        }
    }

    private var limit: PromptHeightLimit { PromptHeightLimit(fraction: heightFraction) }

    private var maximumInputHeight: CGFloat {
        limit.maximum(available: availableHeight, lineHeight: PromptTextMeasure.lineHeight(of: nsFont))
    }

    private func resizedInput(from start: CGFloat, by translation: CGFloat) -> (height: CGFloat, limit: PromptHeightLimit) {
        limit.dragged(from: start, by: translation, available: availableHeight,
                      lineHeight: PromptTextMeasure.lineHeight(of: nsFont))
    }

    /// Top edge of the bar: dragging sets the maximum input height, double-clicking restores the default.
    private var resizeEdge: some View {
        Color.clear
            .frame(height: 8)
            .frame(maxWidth: .infinity)
            .contentShape(.rect)
            .overlay {
                Capsule().fill(.tertiary).frame(width: 36, height: 4)
                    .opacity(hoversEdge || isResizing ? 1 : 0)
                    .offset(y: 1)
            }
            .offset(y: -2)
            .pointerStyle(.frameResize(position: .top))
            .onHover { hoversEdge = $0 }
            .animation(.easeOut(duration: 0.15), value: hoversEdge)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .updating($isResizing) { _, active, _ in active = true }
                    .onChanged { value in
                        // Restoring a draft during the drag can change the measured input height.
                        let start = drag?.start ?? max(inputHeight, Self.button)
                        drag = (start, resizedInput(from: start, by: value.translation.height).height)
                    }
                    .onEnded { value in
                        guard let start = drag?.start else { return }
                        heightFraction = resizedInput(from: start, by: value.translation.height).limit.fraction
                        drag = nil
                    }
            )
            .onChange(of: isResizing) { if !isResizing { drag = nil } }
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
        } else if isConnecting {
            ChatSpinner(size: 16)
                .frame(width: Self.button, height: Self.button)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Connecting")
                .help("Connecting…")
        } else if isWorking, !canSend {
            Button("Interrupt", systemImage: "stop.fill", action: onInterrupt)
                .buttonStyle(PromptButtonStyle(fill: AnyShapeStyle(.quaternary)))
                .help("Interrupt (esc)")
        } else {
            if isWorking, let onQueue {
                Button("Queue", systemImage: "text.badge.plus", action: onQueue)
                    .buttonStyle(PromptButtonStyle(fill: nil))
                    .help("Queue for the next turn (⌘↩)")
            }
            Button(isShellPrompt ? "Review Command" : "Send", systemImage: isShellPrompt ? "terminal" : "arrow.up", action: onSend)
                .buttonStyle(PromptButtonStyle(fill: AnyShapeStyle(theme.accent), prominent: true))
                .disabled(!canSend)
                .help(isShellPrompt ? "Review local command (↩)" : sendHelp)
        }
    }

    /// Lists every key of the input, as the new line has no button and the queue button shows only while the agent works.
    private var sendHelp: String {
        ["Send (↩)", onQueue == nil ? nil : "Queue (⌘↩)", "New line (⇧↩)"].compactMap(\.self).joined(separator: "\n")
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
                                .inlineIconButton().buttonStyle(.plain).foregroundStyle(.secondary)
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
                if let token = activeCommand, token.isAtNameEnd,
                   completions.contains(where: { $0.name == token.query }) { return false }
                complete(completions[min(selection, completions.count - 1)])
            case .escape: dismissedFor = activeCommand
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
        guard let view = editor.view, view.string == draft,
              let token = SlashCompletion(in: draft, selection: view.selectedRange()) else { return }
        view.insertText(token.replacement(command), replacementRange: token.range)
        dismissedFor = SlashCompletion(in: view.string, selection: view.selectedRange())
    }

    private func pasteImage(_ image: NSImage) {
        do {
            attachments.append(try PastedImages.save(image, in: services?.attachmentStorage?.files))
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
    static var directory: URL { FileManager.default.temporaryDirectory.appending(path: "Flock/Pasted") }

    static func save(_ image: NSImage, in files: AttachmentFiles?) throws -> URL {
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        if let files { return try files.save(png) }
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
