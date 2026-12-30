import AgentKit
import HerdrKit
import KeymapKit
import PerfKit
import ShellKit
import SwiftUI
import ThemeKit

/// Chat with the agent in one pane: conversation, streaming text, pending requests, prompt bar, status. Controls follow
/// the `AgentCapabilities` of the session.
/// Window chrome (title, toolbar, Open in Terminal) belongs to the shell; this view only fills its split.
struct ChatView: View {
    @Environment(\.chatFind) private var find
    let pane: PaneID
    /// The chat mirrors a pane another split controls (`SplitLayout.controls`): the transcript stays live, but nothing
    /// sends input to the pane.
    let readOnly: Bool
    /// Subagent whose transcript the chat shows in place of the main conversation; nil for the main conversation.
    @Binding var selection: TranscriptNavigation.Selection?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWindow) private var openWindow
    @Environment(AppServices.self) private var services
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.keyViewRegistrar) private var keyViewRegistrar
    @Environment(\.paneInteraction) private var paneInteraction
    @Environment(\.terminalDialogs) private var terminalDialogs
    @Environment(\.transcriptScrollObserver) private var scrollObserver
    /// Conversation state of the session, shared with every view of it and cached while hidden (`ChatFeeds`).
    private var feed: ChatFeed? { sessionID.flatMap(services.chatFeeds.feed(for:)) }
    /// The feed as the view last showed it, while the view is kept hidden (`isShownInWindow` false); reading the frozen
    /// copy instead of the feed keeps feed changes from updating hidden views.
    @State private var snapshot: FrozenFeed?
    // Read the current feed on the first visible pass. Keep motion off until onChange releases the snapshot.
    private var frozen: FrozenFeed? { isShown ? nil : snapshot }
    @Environment(\.isShownInWindow) private var isShown
    private var conversationState: Conversation { frozen?.conversation ?? feed?.conversation ?? Self.noConversation }
    private var items: [ConversationItem] { conversationState.items }
    /// Items the agent recorded, without live text.
    private var committedItems: [ConversationItem] { items.filter { !$0.isProvisional } }
    private var runningShells: [BackgroundShell] { frozen?.runningShells ?? feed?.runningShells ?? [] }
    private var compacting: Compacting? { conversationState.compacting }
    /// The queue the agent lists; empty while the session has no queue (a read-only backend may have left one).
    private var queuedPrompts: [QueuedPrompt] {
        capabilities.contains(.queuedPrompts) ? conversationState.queuedPrompts : []
    }
    /// Label of the first chat binding of send now, for a session that sends now itself or through its terminal.
    private var sendNowKey: String? {
        guard capabilities.contains(.sendNow) || capabilities.contains(.terminalKeys) else { return nil }
        return services.chatKeymap.sequences(for: .sendNow).first.map { $0.map { MacKeyEquivalent($0).description }.joined(separator: " ") }
    }
    private var status: SessionStatus? { frozen.map(\.status) ?? feed?.status }
    private var requests: [AgentRequest] { frozen?.requests ?? feed?.requests ?? [] }
    @State private var questionDraft: QuestionDraft?
    private var questionRequest: (request: AgentRequest, questions: [Question])? {
        guard services.makeSessionWindow != nil, acceptsInput,
              let request = requests.first, case let .questions(questions) = request.kind, !questions.isEmpty else { return nil }
        return (request, questions)
    }

    private var answeringQuestion: Bool { viewedSubagent == nil && questionRequest != nil }

    /// The conversation stream delivered its first element for the current session; until then the conversation loads.
    private var conversationLoaded: Bool { frozen?.loaded ?? feed?.loaded ?? false }
    /// The session once its conversation loaded; each change to a loaded session runs `contentLoaded` once per view.
    private var loadedSession: AgentSessionID? { conversationLoaded ? sessionID : nil }
    /// Reason the conversation stream failed (`ChatFeed.failure`).
    private var conversationFailure: String? { frozen.map(\.failure) ?? feed?.failure }
    /// The conversation has not delivered its first items yet: the stream has not reset, or its first reset is an empty
    /// incomplete one (a session still attaching, as Codex reports before its thread history arrives).
    private var awaitsConversation: Bool {
        conversationFailure == nil && (!conversationLoaded || (!conversationState.isComplete && items.isEmpty))
    }
    /// Sending requires a connection and a conversation stream to confirm prompt receipts.
    private var promptBlockedReason: String? {
        if conversationFailure != nil { return "The conversation is unavailable" }
        if isConnecting { return "Connecting…" }
        return awaitsConversation ? "Loading the conversation…" : nil
    }
    private static let noConversation = Conversation()
    /// Prompt text and attachments, stored per pane in `AppServices.drafts` so switching panes keeps them.
    private var draft: String {
        get { services.drafts[pane].text }
        nonmutating set { services.drafts[pane].text = newValue }
    }

    private var attachments: [URL] {
        get { services.drafts[pane].attachments }
        nonmutating set { services.drafts[pane].attachments = newValue }
    }

    /// Edits by the user (typing, paste, drop, history, external editor); an edit marks the pane seen. Writes the app
    /// makes on its own (input taken over from the pane, a lost prompt restored) set `draft` directly and mark nothing,
    /// so showing a pane never counts as reading it.
    private var draftBinding: Binding<String> {
        Binding { draft } set: {
            paneInteraction?()
            draft = $0
        }
    }

    private var attachmentsBinding: Binding<[URL]> {
        Binding { attachments } set: {
            paneInteraction?()
            attachments = $0
        }
    }
    @State private var actionError: String?
    @State private var expansion = RowExpansion()
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var isAtBottom = true
    @State private var window = TranscriptWindow()
    @State private var heights = TranscriptHeights()
    @State private var follow = ScrollFollow()
    @State private var followOffset: CGFloat = 0
    @State private var awaitingFollowScroll = false
    /// Height of the conversation including the bottom bar, which bounds the prompt input height.
    @State private var chatHeight: CGFloat = 600
    @State private var confirmsClear = false
    @State private var shellPrompt: ShellPrompt?
    @State private var submittingShell = false
    @State private var leftoverShells: LeftoverShells?
    /// User prompt a Rewind to Here action asks to confirm a rewind to.
    @State private var rewindCandidate: ConversationItem?
    @State private var forking = false
    @State private var showsRewind = false
    @State private var selectedRewindID: String?
    @State private var closingRewindPicker = false
    @State private var rewindEffect: RewindEffect?
    @State private var historyHidden = false
    @State private var diffDirectory: String?
    @State private var slashCommands: [SlashCommandInfo] = []
    /// Sent prompts until their transcript records appear; shown as pending bubbles.
    @State private var pending = PendingPrompts()
    // Confirmation replaces a pending row with a transcript row. Only animate explicit user actions.
    @State private var pendingMotion = false
    @State private var draftMotion = false
    @State private var sentAt: ContinuousClock.Instant?
    @State private var queuedDeliveries: [String: Task<Void, Never>] = [:]
    @State private var recalling = false
    @State private var lastSend: (prompt: PromptSubmission, receipt: UUID, delivery: Task<Void, Never>)?
    @State private var isDropTarget = false
    @AppStorage(PreferenceKey.chatBubbles) private var bubbles = true
    @AppStorage(PreferenceKey.messageTimes) private var messageTimeStyle = MessageTimeStyle.every
    @AppStorage(PreferenceKey.chatWidth) private var width = ChatWidth.medium
    @AppStorage(PreferenceKey.chatScrollLine) private var scrollLine = Double(KeyScrollSteps.standard.line)
    @AppStorage(PreferenceKey.chatScrollPage) private var scrollPage = Double(KeyScrollSteps.standard.pageFraction)
    @State private var keyTarget = ChatKeyTarget()
    @State private var menuRequests = ChatMenuRequests()
    @State private var history = PromptHistory()
    @State private var rewindTrigger = RewindTrigger()
    @State private var exitKeys = ExitKeyPress()
    @State private var sessionWait = SessionWait()
    /// Why the chat shows no conversation (`AppServices.sessionProblem`), polled while the chat shows.
    @State private var sessionProblem: SessionProblem?
    /// The action of `sessionProblem` runs.
    @State private var isFixingSessionProblem = false
    /// Row of the subagent tray selected with Down from the empty prompt, as in the Claude Code agent panel.
    @State private var trayKeys = RowKeySelection<SubagentTray.Row>()
    /// Messages sent to each subagent, keyed by `Subagent.id`; pending until its transcript records them.
    @State private var subagentMessages: [String: [SubagentMessages.Send]] = [:]
    /// A message to a subagent is being delivered; the agent panel takes one at a time.
    @State private var isSendingToSubagent = false
    /// Key of the shown "press again to exit" hint; cleared after `ExitKeyPress.window`.
    @State private var exitHint: ExitKeyPress.Key?
    /// Keys the hint names: the sequence of the last interrupt or exit press.
    @State private var exitHintKeys: [KeyChord] = []
    /// Running external editor session; ends when the editor exits, the prompt is sent or the view goes away.
    @State private var editorSession: EditorSession?
    /// Seconds an idle agent may take to record a sent prompt before the send counts as failed.
    private static let receiptTimeout: Duration = .seconds(8)
    /// Time the agent may take to show a withdrawn prompt in its input, and the prompt record to reach the conversation.
    private static let withdrawalRestoreTimeout: Duration = .milliseconds(1500)

    init(
        pane: PaneID, readOnly: Bool = false, selection: Binding<TranscriptNavigation.Selection?> = .constant(nil),
        expansion: RowExpansion = RowExpansion()
    ) {
        self.pane = pane
        self.readOnly = readOnly
        _selection = selection
        _expansion = State(initialValue: expansion)
    }

    /// Observed for this pane only: a Herdr event about another pane leaves the chat alone.
    private var agent: Agent? { services.session.agent(in: pane) }
    private var session: (any AgentSession)? { agent.flatMap(services.agents.session(for:)) }
    private var sessionID: AgentSessionID? { agent.flatMap(services.agents.sessionID(of:)) }
    private var capabilities: AgentCapabilities { session?.capabilities ?? [] }
    /// The chat sends nothing to the pane: a mirror of a pane another split controls, or a session the chat can only
    /// follow (`AgentSession.readOnlyReason`).
    private var acceptsInput: Bool { !readOnly && session?.readOnlyReason == nil }
    private var menuState: AgentMenuState {
        AgentMenuState(
            agentName: agentName, agentKind: agent?.kind,
            capabilities: isConnecting ? capabilities.subtracting(.rewind) : capabilities,
            settings: status?.settings ?? [], isWorking: isWorking,
            hasPrompt: lastPrompt != nil
        )
    }

    /// Product name of the agent for copy, e.g. `Claude Code`.
    private var agentName: String { services.agents.integration(for: agent?.kind)?.displayName ?? "Agent" }
    // The catalog and transcript arrive independently. Keep the greeting while the first empty reset catches up.
    private var isConnecting: Bool {
        conversationFailure == nil && (agent?.status == .connecting || (agent?.hasSent == false && awaitsConversation))
    }
    private var agentWorking: Bool { agent?.status == .working }
    /// Herdr reports the agent working only after the `PreCompact` hook ran, so a compaction counts as work by itself.
    /// Herdr also reports it working while Claude Code waits for background agents after the turn ended. A phase the
    /// session reports (Codex) replaces the Herdr status, which misses async questions and subagent turns.
    private var agentState: AgentPhase {
        if frozen == nil, feed?.withdrawalAwaitingIdle == true, compacting == nil { return .idle }
        return AgentPhase(agentWorking: agentWorking, conversation: conversationState, reported: status?.phase)
    }
    private var isWorking: Bool { agentState.isTurnRunning }
    private var isIdle: Bool { !isConnecting && agentState == .idle }
    private var awaitingQueueConfirmation: Bool {
        agent?.kind == .codex && pending.receipts.contains { receipt in
            receipt.submissionState == .queued && !queuedPrompts.contains { $0.clientID == receipt.clientID }
        }
    }
    private var theme: ChatTheme { ChatTheme(services.theme, scheme: colorScheme, bubbles: bubbles) }
    private var sessionDirectory: String? { status?.currentDirectory ?? agent?.cwd ?? status?.projectDirectory }
    /// Project whose commands and skills the slash completion offers.
    private var projectDirectory: String? { status?.projectDirectory ?? status?.currentDirectory ?? agent?.cwd }
    /// The draft goes through `PromptSubmission` text normalized as the agent records it (`PromptReceipt`).
    private var normalize: (String) -> String { session.map { session in session.normalizedPromptText } ?? { $0 } }
    /// Maximum width of the transcript column and the prompt bar.
    private var readingWidth: CGFloat { width.points.map { CGFloat($0) } ?? .infinity }
    /// Smallest distance of chat content (prompt bar, transcript, subagent views) from the split edge. The status strip
    /// of a collapsed sidebar (`SplitDock.inset`) is narrower and floats over this margin.
    static let sideMargin: CGFloat = 16
    /// Margin on both sides of the transcript text; the icons of fold rows hang into it.
    static let transcriptMargin: CGFloat = 24

    private var chatWithPromptActions: some View {
        content
            .environment(\.forkAtPrompt, services.forkSession != nil && canRewindToPrompt && !forking ? PromptAction { id in
                if let item = committedItems.first(where: { $0.id == id }) { fork(before: item) }
            } : nil)
            .environment(\.forkAfterReply, services.forkSession != nil && canRewindToPrompt && !forking ? PromptAction { id in
                let messages = committedItems
                guard let index = messages.firstIndex(where: { $0.id == id }) else { return }
                let next = messages.dropFirst(index + 1).first {
                    if case .userPrompt = $0.content { return true }
                    return false
                }
                fork(before: next, restoreDraft: false)
            } : nil)
            .environment(\.rewindToPrompt, canRewindToPrompt && draft.isEmpty && attachments.isEmpty ? PromptAction { id in
                confirmRewind(committedItems.first { $0.id == id })
            } : nil)
    }

    var body: some View {
        let _ = Perf.event("ChatView.body", .views)
        chatWithPromptActions
            .foregroundStyle(theme.foreground)
            .tint(theme.accent)
            .environment(\.chatTheme, theme)
            .environment(\.agentName, agentName)
            .environment(\.markdownDirectory, sessionDirectory.map {
                URL(filePath: $0, directoryHint: .isDirectory)
            })
            .environment(\.openMessage, OpenMessageAction { text, title, fileExtension in
                let directory = sessionDirectory.map { URL(filePath: $0, directoryHint: .isDirectory) }
                let document = MessageDocument(text: text, title: title, fileExtension: fileExtension, directory: directory)
                openWindow(id: MessageWindow.id, value: document)
            } open: { text, name, fileExtension in
                Task {
                    do {
                        try await MessageFiles.open(text, name: name, fileExtension: fileExtension)
                    } catch {
                        actionError = "Couldn't open the message in the text editor: \(error.localizedDescription)"
                    }
                }
            })
            .environment(\.chatMenuRequests, menuRequests)
            .environment(expansion)
            .attachmentDrop(
                isEnabled: acceptsInput && !answeringQuestion, isTargeted: $isDropTarget, attach: { attachmentsBinding.wrappedValue += $0 },
                onError: { actionError = $0 }
            )
            .leftoverShellsDialog($leftoverShells) { leftover in
                perform { try await leftover.session.stopShells(leftover.shells, of: leftover.subagent) }
            }
            .sheet(item: $shellPrompt) { prompt in
                ShellPromptSheet(prompt: prompt) { runShellPrompt(prompt) }
                    .disabled(submittingShell)
                    .interactiveDismissDisabled(submittingShell)
            }
            .confirmationDialog("Clear the conversation?", isPresented: $confirmsClear) {
                Button("Clear", role: .destructive) {
                    if let start = services.startFreshSession {
                        perform {
                            let next = try await start(pane)
                            services.windows.reveal(next)
                        }
                    } else { control(.command(SlashCommand("clear"))) }
                }
                    .keyboardShortcut(.defaultAction)
                Button("Cancel", role: .cancel) {}
            } message: {
                if services.startFreshSession != nil {
                    Text("Start a new conversation with \(agentName). The current session stays available in Library.")
                } else {
                    Text("\(agentName) starts a new session in this pane. Use /resume to return to the old session.")
                }
            }
            .confirmationDialog(
                "Rewind the conversation?", isPresented: Binding { rewindCandidate != nil } set: { if !$0 { rewindCandidate = nil } },
                presenting: rewindCandidate
            ) { item in
                Button("Rewind", role: .destructive) { rewind(to: item) }
                    .keyboardShortcut(.defaultAction)
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Rewinding removes the entire turn containing this message and all later turns. The selected message returns to the editor. Files stay unchanged.")
            }
            .sheet(isPresented: $showsRewind, onDismiss: { closingRewindPicker = false; selectedRewindID = nil }) {
                RewindPicker(
                    items: committedItems, messageID: selectedRewindID, projectDirectory: projectDirectory,
                    fileSession: capabilities.contains(.fileRewind) ? session : nil
                ) { item, preview in
                    closingRewindPicker = true
                    rewind(to: item, preview: preview)
                    showsRewind = false
                }
            }
            .sheet(isPresented: Binding(get: { diffDirectory != nil }, set: { if !$0 { diffDirectory = nil } })) {
                if let diffDirectory { WorkspaceDiffSheet(directory: diffDirectory).environment(\.chatTheme, theme) }
            }
            .task(id: sessionID) { await holdFeed(session) }
            .task(id: pane) { await pollSessionProblem() }
            .onChange(of: isShown, initial: true) { _, shown in
                if !shown { rewindEffect = nil }
                snapshot = shown ? nil : FrozenFeed(feed)
                // A chat kept hidden registers only on showing; the window model rejects a chat its split does not show.
                if shown { keyViewRegistrar?.registerChat(keyTarget) }
            }
            .onChange(of: loadedSession, initial: true) { _, loaded in
                if loaded != nil { contentLoaded() }
            }
            .onChange(of: reduceMotion) { if reduceMotion { rewindEffect = nil } }
            // Ends a wait once the session shows or the agent goes away, so a later start waits anew.
            .onChange(of: sessionID) {
                shellPrompt = nil
                window.jumpToEnd()
                isAtBottom = true
                rewindEffect = nil
                observeSessionWait()
            }
            .onChange(of: requests.first?.id) { _, id in
                if id != questionDraft?.id { questionDraft = nil }
            }
            .onChange(of: agent == nil) { observeSessionWait() }
            .task(id: projectDirectory) { await loadSlashCommands() }
            .task(id: pending) { await awaitReceipts() }
            .task(id: editorSession) { await runEditor() }
            .task(id: exitHint) {
                guard exitHint != nil else { return }
                try? await Task.sleep(for: ExitKeyPress.window)
                if !Task.isCancelled { exitHint = exitKeys.hint() }
            }
            .onAppear {
                if isShown { snapshot = nil }
                PaneSwitchProbe.appeared(pane)
                keyTarget.perform = { action, sequence, promptFocused in
                    handleKey(action, sequence: sequence, promptFocused: promptFocused)
                }
                keyTarget.canRewind = { canRewind }
                keyTarget.showRewind = { showsRewind = true }
                keyTarget.rewindToLastPrompt = {
                    guard canRewindToPrompt else {
                        actionError = "Couldn't rewind: wait until \(agentName) is idle"
                        return
                    }
                    confirmRewind(lastPrompt)
                }
                keyTarget.chooseSetting = { setting, option in control(.setting(setting, option)) }
                keyTarget.interrupt = interrupt
                keyTarget.compact = { if let session { perform { try await session.compact() } } }
                if isShown { keyViewRegistrar?.registerChat(keyTarget) }
            }
            // The cache detaches the host before updating isShown. SwiftUI can skip the hidden update.
            .onDisappear { snapshot = FrozenFeed(feed) }
            .onChange(of: menuState, initial: true) { _, state in keyTarget.menu = state }
            .onChange(of: items.count, initial: true) {
                pending.reconcile(with: items, normalize: normalize)
                history.update(items.compactMap { item in
                    if case let .userPrompt(prompt) = item.content { prompt.text } else { nil }
                })
            }
            // Typing, attaching or switching the transcript returns the keyboard to the prompt, as in Claude Code.
            .onChange(of: draft) { trayKeys.clear() }
            .onChange(of: attachments) { trayKeys.clear() }
            .onChange(of: selection) {
                trayKeys.clear()
                paneInteraction?()
            }
    }

    @ViewBuilder private var content: some View {
        if agent == nil {
            ContentUnavailableView(
                "No Agent", systemImage: "bubble.left.and.bubble.right",
                description: Text("Pane \(pane.rawValue) runs no agent.")
            )
            .splitPlaceholder()
        } else if session == nil {
            Group {
                if let sessionProblem {
                    ContentUnavailableView {
                        Label("\(agentName) Chat Unavailable", systemImage: "exclamationmark.bubble")
                    } description: {
                        Text(sessionProblem.message)
                    } actions: {
                        if let action = sessionProblem.action {
                            HStack {
                                Button(action.title) { fixSessionProblem(with: action) }
                                    .disabled(isFixingSessionProblem)
                                if isFixingSessionProblem { ChatSpinner(size: 16) }
                            }
                            if let actionError { Text(actionError).foregroundStyle(.red) }
                        }
                    }
                } else if sessionWait.phase == .missing {
                    ContentUnavailableView(
                        "No \(agentName) Session", systemImage: "questionmark.bubble",
                        description: Text("Herdr reports no \(agentName) session ID for this pane. Restart \(agentName) or run /resume in the pane.")
                    )
                } else {
                    ContentUnavailableView {
                        Label { Text("Starting \(agentName)…") } icon: { ProgressView() }
                    }
                }
            }
            .splitPlaceholder()
            // Herdr records the session ID of a starting agent without an event (herdr 0.9.5); poll until it shows.
            .task {
                while !Task.isCancelled {
                    observeSessionWait()
                    try? await Task.sleep(for: sessionWait.phase == .missing ? .seconds(1) : .milliseconds(250))
                    await services.session.refresh()
                }
            }
        } else {
            conversation.splitBackground()
                // Measure outside the bottom bar so resizing the composer cannot change its own limit.
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { chatHeight = $0 }
        }
    }

    /// Main or subagent transcript with the prompt bar.
    @ViewBuilder private var conversation: some View {
        if let session, let subagent = viewedSubagent {
            SubagentTranscriptView(
                subagent: subagent, session: session, readingWidth: readingWidth, sent: subagentMessages[subagent.id] ?? [],
                back: showMain, stop: capabilities.contains(.subagentMessages) ? stopAction(for: subagent) : nil
            ) {
                bottomBar
            }
        } else {
            transcriptList.environment(\.openSubagentTranscript, OpenSubagentAction(pane: pane, perform: openSubagent))
        }
    }

    /// Integrations report problems without an event (an unreachable app-server, an unmatched pane); polls once a second.
    private func pollSessionProblem() async {
        while !Task.isCancelled {
            let problem = services.sessionProblem(for: pane)
            if problem != sessionProblem { sessionProblem = problem }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// Runs the action of the session problem once at a time; a failure shows as the action error. The problem itself
    /// goes away with the next poll once the cause is gone, so a success shows no message.
    private func fixSessionProblem(with action: IntegrationSetup.Action) {
        guard !isFixingSessionProblem else { return }
        isFixingSessionProblem = true
        actionError = nil
        Task {
            defer { isFixingSessionProblem = false }
            do {
                _ = try await action.perform()
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func observeSessionWait() {
        sessionWait.observe(hasAgent: agent != nil, hasSession: session != nil, at: ProcessInfo.processInfo.systemUptime)
    }

    /// The selected subagent once the main transcript lists it.
    private var viewedSubagent: Subagent? {
        selection?.resolve(session: sessionID, in: conversationState.subagents)
    }

    private var subagentList: SubagentList { SubagentList(subagents: conversationState.subagents, items: items) }

    private func openSubagent(_ id: String) {
        guard let sessionID else { return }
        selection = TranscriptNavigation.Selection(session: sessionID, subagent: id)
    }

    private func showMain() { selection = nil }

    /// Opens the output file of a background shell in the default text editor.
    private func openOutput(of shell: BackgroundShell) {
        paneInteraction?()
        guard let path = shell.outputFile else { return }
        Task {
            guard FileManager.default.fileExists(atPath: path) else {
                actionError = "Output file \(path) no longer exists."
                return
            }
            do {
                try await ExternalEditor.openInDefaultTextEditor(URL(fileURLWithPath: path))
            } catch {
                actionError = "Could not open \(path): \(error.localizedDescription)"
            }
        }
    }

    private var canStopShells: Bool { capabilities.contains(.stopBackgroundShells) && acceptsInput }

    private var shellStop: ((BackgroundShell) -> Void)? {
        guard canStopShells, let session else { return nil }
        return { shell in perform { try await session.stopBackgroundShell(shell.id) } }
    }

    private var shellsStop: (() -> Void)? {
        guard canStopShells, let session else { return nil }
        return { perform { try await session.stopBackgroundShells() } }
    }

    private var trayRows: [SubagentTray.Row] {
        SubagentTray.rows(subagentList, viewing: viewedSubagent?.id)
    }

    /// Down in the empty prompt: selects the first tray row; false without rows or with a draft.
    private func enterTray() -> Bool {
        guard draft.isEmpty, attachments.isEmpty else { return false }
        return trayKeys.enter(trayRows)
    }

    /// Return with a tray row selected: opens it.
    private func openTraySelection() {
        guard let row = trayKeys.selected(in: trayRows) else { return }
        trayKeys.clear()
        switch row {
        case .main: showMain()
        case let .agent(id): openSubagent(id)
        }
    }

    private var blocks: [ConversationBlock] { blocks(for: pending) }

    private func blocks(for pending: PendingPrompts) -> [ConversationBlock] {
        if let rewindEffect { return rewindEffect.blocks }
        // A request that shows its item in full replaces the item while pending.
        let replaced = Set(requests.filter(\.showsItem).compactMap(\.itemID))
        let running = isWorking && !pending.awaitsTurnStart(queued: queuedPrompts)
        if frozen == nil, let feed { return feed.blocks(running: running, replaced: replaced) }
        return conversationState.transcriptBlocks(
            running: running, replaced: replaced, settingChanges: status?.settingChanges ?? []
        )
    }

    private var provisionalReplies: [ConversationItem] {
        if frozen == nil, let feed { return feed.provisionalReplies }
        return ConversationTurns.provisionalReplies(items)
    }

    private var windowEdges: (earlier: Bool, later: Bool) {
        let all = blocks.dropping(emptyRunningTurn: compacting != nil)
        let range = window.range(in: all)
        return (range.lowerBound > 0, range.upperBound < all.count)
    }

    static let rowSpacing: CGFloat = 14
    private static let transcriptInset: CGFloat = 20

    private struct TranscriptGeometry: Equatable {
        let edge: ScrollEdge
        let range: Range<Int>
        let session: AgentSessionID?
        let showsWorking: Bool
        let update: ContinuousClock.Instant?
    }

    private var transcriptList: some View {
        // The feed updates before onChange reconciles receipts. Use one snapshot for both sides of the handoff.
        var receipts = pending
        if !receipts.isEmpty { receipts.reconcile(with: items, normalize: normalize) }
        let all = blocks(for: receipts).dropping(emptyRunningTurn: compacting != nil)
        let visibleBlocks = all[window.range(in: all)]
        let showsEnd = visibleBlocks.endIndex == all.count
        let visibleSession = isShown && snapshot == nil && !awaitsConversation && showsEnd ? loadedSession : nil
        let streaming = provisionalReplies
        let runningReplyID = all.runningReplyID
        let live = visibleSession != nil && !reduceMotion && isAtBottom
            && find?.isOpen != true && rewindEffect == nil && !follow.isUserScrolling && follow.keyScrollTarget == nil
        let arrivals = live ? feed?.arrivals : nil
        let update = arrivals?.latest
        let showsWorking = isWorking && visibleBlocks.reversed().contains { block in
            if case let .work(work) = block { return work.isRunning }
            return false
        }
        let reservation = compacting == nil && rewindEffect == nil && conversationFailure == nil
            ? receipts.workingReservation(queued: queuedPrompts, lastItem: items.last) : nil
        let measuring = rewindEffect?.succeeded == true && !closingRewindPicker && rewindEffect?.plan == nil
        return ScrollView {
            // A lazy stack can leave the viewport above a live reply empty when tall rows skew
            // height estimates. Measure the current transcript window together.
            VStack(alignment: .leading, spacing: Self.rowSpacing) {
                let times = MessageTimes.times(
                    in: messageTimeStyle == .every ? visibleBlocks : all[...], style: messageTimeStyle,
                    pendingPrompt: receipts.awaitsTurnStart(queued: queuedPrompts), runningReplyID: runningReplyID
                )
                if visibleBlocks.startIndex > 0 {
                    TranscriptWindowEdge(edge: .earlier, jumpToStart: jumpToStart)
                } else if !conversationState.isComplete, !items.isEmpty, conversationFailure == nil {
                    EarlierHistoryLoadingRow()
                }
                let confirmation = receipts.latestConfirmation
                ForEach(visibleBlocks) { block in
                    TranscriptBlockView(
                        block: block, renderer: services.markdown, time: times[block.id], runningReply: block.id == runningReplyID
                    ).equatable()
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heights.rows[block.id] = $0 }
                        .onDisappear { heights.rows[block.id] = nil }
                        .environment(\.promptSentAt, block.id == confirmation && !reduceMotion ? sentAt : nil)
                        .environment(\.measuringRewind, measuring ? block.id : nil)
                        .background { if measuring { RewindBounds(key: .row(block.id)) } }
                        .modifier(RewindRow(step: rewindEffect?.plan?.steps[block.id], rewinding: rewindEffect != nil))
                }
                if !showsEnd {
                    TranscriptWindowEdge(edge: .later, jumpToStart: jumpToStart)
                }
                if showsEnd {
                    endRows(streaming: streaming, pending: receipts, reservation: showsWorking ? nil : reservation)
                }
            }
            .scrollTargetLayout()
            .task(id: pending.confirmedStart) { await expireWorkingSpace() }
            .onChange(of: isWorking) { if isWorking { pending.confirmedStart = nil } }
            .padding(.top, visibleBlocks.startIndex == 0 ? (find?.topSpacing(for: all.first) ?? 0) : 0)
            .padding(.horizontal, Self.transcriptMargin).padding(.top, Self.transcriptInset)
            // The queue container occupies one row spacing even when empty.
            .padding(.bottom, Self.transcriptInset - (showsEnd ? Self.rowSpacing : 0))
            .frame(maxWidth: readingWidth)
            .holdsWidthDuringLiveResize(rewinding: rewindEffect != nil)
            .environment(\.hasStreamingReply, !streaming.isEmpty)
            .environment(\.fadeWorkingRow, live && reservation == .confirmed && showsWorking)
            .environment(\.reserveReplyTime, MessageTimes.reserveReplyTime(
                style: messageTimeStyle, lastBlock: all.last, streaming: streaming.last, lastItem: items.last
            ))
            .environment(\.finishingTurnID, live && receipts.isEmpty && compacting == nil && !historyHidden ? all.finishingTurnID : nil)
            .environment(\.liveChatMotion, live)
            .environment(\.chatArrivals, arrivals)
            .offset(y: followOffset)
            // Once for the whole list: per-row selection modifiers cost several times more while scrolling.
            .textSelection(.enabled)
        }
        .overlay {
            ZStack {
                if let failure = conversationFailure, items.isEmpty {
                    ContentUnavailableView {
                        Label("Conversation Unavailable", systemImage: "exclamationmark.bubble")
                    } description: {
                        Text(failure)
                    } actions: {
                        Button("Try Again", action: retryConversation)
                    }
                } else if awaitsConversation && !isEmptyConversation {
                    ContentUnavailableView {
                        Label { Text("Loading Conversation…") } icon: { ProgressView() }
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                } else if let sessionID, isEmptyConversation {
                    Text(EmptyChatGreeting.phrase(seed: sessionID.value))
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(24)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: isEmptyConversation)
            .animation(.easeOut(duration: 0.2), value: awaitsConversation)
        }
        .scrollPosition($position)
        .transcriptScrollAnchor(followsEnd: find?.isOpen != true && isAtBottom && showsEnd && rewindEffect == nil)
        .bottomBarFade()
        .onScrollPhaseChange { old, phase in
            follow.isUserScrolling = phase.isUserScrolling
            if phase.isUserScrolling {
                follow.keyScrollTarget = nil
                awaitingFollowScroll = false
            }
            isAtBottom = showsEnd && ScrollFollowPolicy.isAtBottom(
                isAtBottom, edge: follow.edge, userScrollEnded: old.isUserScrolling && !phase.isUserScrolling
            )
        }
        .onScrollGeometryChange(for: TranscriptGeometry.self) {
            TranscriptGeometry(edge: ScrollEdge($0), range: visibleBlocks.indices, session: visibleSession, showsWorking: showsWorking, update: update)
        } action: { old, new in
            let edge = new.edge
            let previous = follow.edge
            follow.edge = edge
            scrollObserver?.observe(pane, readOnly, edge)
            guard rewindEffect == nil else { return }
            if let target = follow.keyScrollTarget, edge.keyScrollEnded(at: target) { follow.keyScrollTarget = nil }
            if old.range != new.range { window.reindex(visibleBlocks) }
            if pageTranscript(at: edge, blocks: visibleBlocks, all: all) { return }
            guard find?.isOpen != true else { return }
            let step = ScrollFollowPolicy.step(
                isAtBottom: isAtBottom && showsEnd, edge: edge, previous: previous,
                userScrolling: follow.isUserScrolling,
                keyScrollTarget: follow.keyScrollTarget
            )
            let grew = edge.contentHeight > old.edge.contentHeight && edge.containerHeight == old.edge.containerHeight
            let incoming = new.update != nil && old.update != new.update
            let insertingWork = !old.showsWorking && new.showsWorking
            let ease = live && new.session == old.session && !follow.isUserScrolling && follow.keyScrollTarget == nil
                && (insertingWork || (incoming && grew) || awaitingFollowScroll || followOffset != 0)
            // The follow scroll can arrive after the row changes the content height.
            awaitingFollowScroll = ease && step.scrollToBottom
            if ease { easeFollowInsertion(from: old.edge, to: edge) }
            let atEnd = showsEnd && step.isAtBottom
            if isAtBottom != atEnd { isAtBottom = atEnd }
            if step.scrollToBottom { followEnd() }
        }
        .overlay(alignment: .bottom) {
            if !isAtBottom || !showsEnd {
                Button("Jump to Latest", systemImage: "arrow.down", action: jumpToLatest)
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .foregroundStyle(.secondary)
                // The chat tint is the accent colour; a neutral glass keeps the button calm.
                .tint(nil)
                .padding(.bottom, 12)
                .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .bottom)))
            }
        }
        .animation(.snappy(duration: 0.2), value: isAtBottom)
        .onChange(of: isAtBottom) {
            if isAtBottom && showsEnd {
                window.followEnd()
            } else if !isAtBottom {
                window.pin(in: all)
            }
        }
        // One bar for the prompt and the status line, attached to the scroll view itself, so the soft edge effect
        // spans both and the transcript fades out under them without a dividing line.
        .transcriptScrollEdges()
        .background { if measuring { RewindBounds(key: .viewport) } }
        .coordinateSpace(name: RewindFrames.space)
        .onPreferenceChange(RewindFrames.self) { frames in
            if measuring, let effect = rewindEffect, let plan = effect.layout(in: frames, bottomGap: Self.transcriptInset - Self.rowSpacing) {
                rewindEffect?.plan = plan
            }
        }
        .transaction { transaction in
            if historyHidden && rewindEffect == nil {
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        }
        .opacity(historyHidden ? 0 : 1)
        .task(id: historyHidden && rewindEffect == nil) {
            guard historyHidden, rewindEffect == nil else { return }
            // Rows can report a temporary bottom before the new window finishes layout.
            try? await Task.sleep(for: RewindMotion.historyLayout)
            if !Task.isCancelled { revealHistory() }
        }
        .task(id: rewindEffect?.plan != nil) {
            guard let plan = rewindEffect?.plan else { return }
            await animateRewind(plan)
        }
        .overlay(alignment: .topTrailing) {
            if let find, find.isOpen {
                ChatFindBar(find: find, items: items)
                    .task(id: find.selected) {
                        guard let hit = find.selected else { return }
                        follow.keyScrollTarget = nil
                        isAtBottom = false
                        if let index = all.firstIndex(where: { $0.containsMessage(hit.itemID) }) {
                            window.reveal(index, in: all)
                            await Task.yield()
                            guard !Task.isCancelled else { return }
                            position.scrollTo(id: all[index].id, anchor: .center)
                        } else if items.contains(where: { $0.id == hit.itemID && $0.isProvisional }) {
                            window.jumpToEnd()
                            position.scrollTo(edge: .bottom)
                        }
                    }
            }
        }
        .safeAreaBar(edge: .bottom, spacing: 0) { bottomBar }
    }

    /// Align the shared row before the next frame. The two windows can have very different heights.
    private func pageTranscript(at edge: ScrollEdge, blocks: ArraySlice<ConversationBlock>, all: [ConversationBlock]) -> Bool {
        let viewport = edge.containerHeight - edge.insetTop - edge.insetBottom
        guard viewport > 0, edge.contentHeight > 0, blocks.indices == window.range(in: all),
              let first = blocks.first, let last = blocks.last else { return false }
        let nearTop = edge.offset + edge.insetTop <= Self.transcriptInset
        let nearBottom = edge.distanceToBottom <= Self.transcriptInset
        let fill = edge.contentHeight - viewport <= Self.transcriptInset + ScrollEdge.tolerance
        if fill && (blocks.startIndex > 0 || blocks.endIndex < all.count) {
            // SwiftUI can coalesce repeated size changes inside a single geometry callback.
            // Fill tall panes one layout pass at a time, retaining every row that already fits.
            let current = window
            DispatchQueue.main.async {
                guard window == current, follow.edge == edge, rewindEffect == nil else { return }
                if blocks.startIndex > 0 {
                    window.shift(.earlier, in: all, visible: blocks.count)
                    if isAtBottom {
                        window.followEnd()
                        position.scrollTo(edge: .bottom)
                    } else {
                        position.scrollTo(id: first.id, anchor: .top)
                    }
                } else {
                    window.shift(.later, in: all, visible: blocks.count)
                }
            }
            return true
        }
        if blocks.startIndex > 0 && nearTop && (!isAtBottom || follow.isUserScrolling) {
            let visible = heights.covering(viewport, ids: blocks.lazy.map(\.id), spacing: Self.rowSpacing)
            follow.keyScrollTarget = nil
            window.shift(.earlier, in: all, visible: visible)
            isAtBottom = false
            position.scrollTo(id: first.id, anchor: .top)
            return true
        }
        if nearBottom && blocks.endIndex < all.count {
            let visible = heights.covering(viewport, ids: blocks.reversed().lazy.map(\.id), spacing: Self.rowSpacing)
            follow.keyScrollTarget = nil
            isAtBottom = false
            window.shift(.later, in: all, visible: visible)
            position.scrollTo(id: last.id, anchor: .bottom)
            return true
        }
        return false
    }

    /// Rows after the last transcript block: streaming replies, compaction, background wait and pending prompts.
    @ViewBuilder private func endRows(
        streaming: [ConversationItem], pending: PendingPrompts, reservation: PendingPrompts.WorkingReservation?
    ) -> some View {
        ForEach(streaming) { item in
            if case let .assistantText(text) = item.content {
                ReplyView(texts: [text], renderer: services.markdown, itemIDs: [item.id], isStreaming: true)
            }
        }
        if let compacting {
            CompactingRow(trigger: compacting.trigger)
        }
        if case let .waitingForBackgroundAgents(count) = agentState {
            BackgroundWaitRow(count: count)
        }
        if reservation == .confirmed { workingSpace }
        let entries = pending.entries(queued: queuedPrompts, items: items)
        VStack(spacing: Self.rowSpacing) {
            ForEach(entries) { entry in
                let startsTurn = reservation == .pending(entry.id)
                PendingPromptRow(
                    text: entry.text, fileCount: entry.fileCount, isQueued: entry.isListed || (isWorking && entry.queuedClientID != nil),
                    sendingTimeStyle: startsTurn ? messageTimeStyle : nil,
                    sendNowKey: sendNowKey, edit: queueAction(.edit, for: entry), dismiss: queueAction(.dismiss, for: entry)
                )
                .transition(reduceMotion ? .identity : PromptMotion.transition)
                if startsTurn {
                    workingSpace.frame(maxWidth: .infinity).overlay(alignment: .trailing) {
                        if messageTimeStyle == .off {
                            Text("Sending").font(theme.caption).foregroundStyle(.tertiary)
                                .padding(.trailing, MessageTimeLabel.inset)
                        }
                    }
                }
            }
        }
        .animation(reduceMotion ? nil : PromptMotion.send, value: pendingMotion)
        // Keep confirmed receipts from fading out during a scroll, but let unchanged rows move with disclosures.
        .transaction(value: entries.map(\.id)) { $0.animation = nil }
        .padding(.bottom, entries.isEmpty ? 0 : Self.rowSpacing)
    }

    private func expireWorkingSpace() async {
        guard let id = pending.confirmedStart else { return }
        if !isWorking { try? await Task.sleep(for: Self.receiptTimeout) }
        if !Task.isCancelled, pending.confirmedStart == id { pending.confirmedStart = nil }
    }

    private var workingSpace: some View {
        let work = TurnWork(items: [], isRunning: true, durationMilliseconds: nil)
        return TranscriptBlockView(block: .work(work), renderer: services.markdown).hidden()
    }

    private func animatePromptChange(restoresDraft: Bool) {
        guard !reduceMotion else { return }
        pendingMotion.toggle()
        if restoresDraft { draftMotion.toggle() }
    }

    // Offset the column until layout settles, then animate without changing scroll position.
    private func easeFollowInsertion(from previous: ScrollEdge, to edge: ScrollEdge) {
        let movement = edge.offset - previous.offset
        guard followOffset != 0 || movement > 0 else { return }
        let scheduled = followOffset != 0
        followOffset = min(max(0, followOffset + movement), Self.transcriptInset * 2)
        guard !scheduled else { return }
        DispatchQueue.main.async {
            withAnimation(ChatMotion.animation) { followOffset = 0 }
        }
    }

    private func followEnd() {
        follow.scrollToEnd(while: { isAtBottom && rewindEffect == nil }) {
            Perf.event("chat.follow.scroll", .chat)
            position.scrollTo(edge: .bottom)
        }
    }

    private func jumpToLatest() {
        window.jumpToEnd()
        follow.keyScrollTarget = nil
        isAtBottom = true
        withAnimation { position.scrollTo(edge: .bottom) }
    }

    private func jumpToStart() {
        window.jumpToStart()
        follow.keyScrollTarget = nil
        isAtBottom = false
        position.scrollTo(edge: .top)
    }

    private var isEmptyConversation: Bool {
        rewindEffect == nil && conversationFailure == nil && !isWorking && items.isEmpty
            && pending.receipts.isEmpty && queuedPrompts.isEmpty
            && (agent?.hasSent == false || (conversationLoaded && conversationState.isComplete))
    }

    /// The status bar shows even before the session reports status, as it holds the setting menus.
    private var statusSnapshot: SessionStatus { status ?? SessionStatus() }

    private var bottomBar: some View {
        let requests = requests
        let subagents = subagentList
        let viewing = viewedSubagent?.id
        return GlassEffectContainer(spacing: 10) {
            VStack(spacing: 8) {
                if questionRequest == nil, let request = requests.first {
                    RequestCard(request: request, queued: requests.count - 1, renderer: services.markdown) { response in
                        reply(to: request, with: response)
                    }
                    .id(request.id)
                    .disabled(!acceptsInput)
                }
                if let actionError {
                    ActionErrorBanner(message: actionError) { self.actionError = nil }
                }
                if let sessionProblem {
                    ChatNotice(
                        symbol: "exclamationmark.triangle", title: "Unavailable", message: sessionProblem.message,
                        action: sessionProblem.action.map { action in
                            ChatNotice.Action(title: action.title) { fixSessionProblem(with: action) }
                        }
                    )
                    .disabled(isFixingSessionProblem)
                }
                // Without items the transcript shows the failure in full.
                if let conversationFailure, !items.isEmpty {
                    ChatNotice(
                        symbol: "exclamationmark.triangle", title: "Not Updating", message: conversationFailure,
                        action: ChatNotice.Action(title: "Try Again", perform: retryConversation)
                    )
                }
                if readOnly {
                    ChatNotice.viewOnly
                } else if let reason = session?.readOnlyReason {
                    ChatNotice(symbol: "terminal", title: "Terminal Only", message: reason)
                } else if viewedSubagent == nil, let (request, questions) = questionRequest {
                    QuestionEditor(
                        questions: questions, requiresExplicitAnswer: request.requiresExplicitAnswer, cancellationID: request.formCancellationID,
                        queued: requests.count - 1, renderer: services.markdown, availableHeight: chatHeight,
                        state: Binding(
                            get: { questionDraft?.editing(for: request.id, questions: questions) ?? QuestionEditing() },
                            set: { questionDraft = QuestionDraft(id: request.id, questions: questions, state: $0) }
                        )
                    ) { response in
                        reply(to: request, with: response)
                    }
                    .id(questions)
                    .id(request.id)
                } else if let subagent = viewedSubagent {
                    if subagent.isFinished || !capabilities.contains(.subagentMessages) {
                        SubagentInputNotice(isFinished: subagent.isFinished, stop: stopAction(for: subagent), back: showMain)
                    } else {
                        PromptBar(
                            draft: draftBinding, attachments: attachmentsBinding, isWorking: false, availableHeight: chatHeight,
                            commands: [], hint: promptHint, placeholder: "Message \(subagent.description)",
                            onSend: { send(to: subagent) }, onInterrupt: {}, onError: { actionError = $0 },
                            onSubmitEmpty: openTraySelection
                        )
                    }
                } else {
                    if let signIn = services.signIn, let kind = sessionID?.kind, let agent = signIn.agent(kind) {
                        SignInLine(signIn: signIn, agent: agent, pane: pane) {
                            // The user didn't press Send, so the draft stays a draft after the sign-in.
                            signIn.open(kind)
                        }
                    }
                    PromptBar(
                        draft: draftBinding, attachments: attachmentsBinding, isWorking: isWorking, availableHeight: chatHeight,
                        commands: capabilities.contains(.slashCommands) ? slashCommands : [], hint: promptHint,
                        blockedReason: promptBlockedReason, isConnecting: isConnecting, onWithdraw: withdrawOnEscape,
                        onQueue: queueHandler, isShellPrompt: isShellPrompt,
                        onSend: { send() }, onInterrupt: interrupt, onError: { actionError = $0 }, onSubmitEmpty: openTraySelection,
                        onCommandStart: { Task { await loadSlashCommands() } }
                    )
                    .phaseAnimator([false, true], trigger: draftMotion) { bar, lifted in
                        bar.offset(y: lifted ? PromptMotion.returnLift : 0)
                    } animation: { lifted in
                        lifted ? nil : PromptMotion.bubble
                    }
                }
                HStack(spacing: 8) {
                    StatusBar(status: statusSnapshot, layout: services.statusline, perform: { action in
                        if action == .command(SlashCommand("clear")) { confirmsClear = true } else { control(action) }
                    }, readOnly: !acceptsInput, canCompact: services.makeSessionWindow == nil || capabilities.contains(.compaction))
                    // The status bar takes the width the menus leave and fits its row to that width.
                    .frame(maxWidth: .infinity, alignment: .leading)
                    BackgroundShellsMenu(
                        shells: runningShells, openOutput: openOutput(of:),
                        stop: shellStop, stopAll: shellsStop
                    )
                        .fixedSize()
                    FinishedSubagentsMenu(list: subagents, viewing: viewing, open: openSubagent).fixedSize()
                }
                .padding(.horizontal, 12)
                SubagentTray(
                    list: subagents, session: session, viewing: viewing, selected: trayKeys.selected(in: trayRows),
                    open: openSubagent, showMain: showMain
                )
            }
        }
        .padding(.horizontal, Self.sideMargin).padding(.bottom, 10)
        .frame(maxWidth: readingWidth + 2 * Self.sideMargin)
        .frame(maxWidth: .infinity)
    }

    private var promptHint: String? {
        if exitHint != nil { return Self.exitHintText(exitHintKeys, archive: services.makeSessionWindow != nil) }
        if trayKeys.isActive { return "Return to open the selected agent, Esc to go back" }
        return nil
    }

    /// Stops `subagent` (`AgentSession.interrupt(subagent:)`), then asks about the commands it left running; nil without
    /// the capability.
    private func stopAction(for subagent: Subagent) -> (() -> Void)? {
        guard let session, capabilities.contains(.interruptSubagent) else { return nil }
        return {
            perform {
                let shells = try await session.interrupt(subagent: subagent)
                if !shells.isEmpty { leftoverShells = LeftoverShells(session: session, subagent: subagent, shells: shells) }
            }
        }
    }

    /// Sends the draft to the running `subagent` (`AgentSession.message(_:toSubagent:)`).
    private func send(to subagent: Subagent) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = attachments
        guard !text.isEmpty || !files.isEmpty, !isSendingToSubagent, let session else { return }
        // In the transcript of a subagent, Claude Code runs /compact, /clear and /rewind on the main conversation after
        // a confirmation dialog, which would take the keys meant to return to the main conversation.
        if isShellPrompt {
            actionError = "Return to Main to run a shell command."
            return
        }
        if text.hasPrefix("/") {
            actionError = "Slash commands act on the main conversation. Return to Main to run them."
            return
        }
        draft = ""
        attachments = []
        editorSession = nil
        isSendingToSubagent = true
        subagentMessages[subagent.id, default: []].append(.init(text: text))
        perform {
            defer { isSendingToSubagent = false }
            do {
                try await session.message(PromptSubmission(text: text, files: files), toSubagent: subagent)
            } catch {
                // The message went out; keeping it pending and the draft empty avoids a second delivery.
                if case AgentError.deliveredWithProblem = error { throw error }
                restore(text, files: files, to: subagent)
                throw error
            }
        }
    }

    /// Takes a message that did not reach `subagent` out of the pending messages and back into an empty draft.
    private func restore(_ text: String, files: [URL], to subagent: Subagent) {
        if let index = subagentMessages[subagent.id]?.lastIndex(where: { $0.text == text }) { subagentMessages[subagent.id]?.remove(at: index) }
        if draft.isEmpty, attachments.isEmpty {
            draft = text
            attachments = files
        }
    }

    private var isShellPrompt: Bool {
        services.makeSessionWindow != nil && ShellPrompt.matches(draft)
    }

    private func runShellPrompt(_ prompt: ShellPrompt) {
        guard shellPrompt?.id == prompt.id, !submittingShell else { return }
        guard let session, capabilities.contains(.shellCommand),
              draft.drop(while: { $0.isWhitespace }) == "!" + prompt.command,
              attachments.isEmpty, agent?.cwd == prompt.directory else {
            shellPrompt = nil
            actionError = "Couldn’t run command: the draft or session folder changed"
            return
        }
        let original = draft
        submittingShell = true
        perform {
            defer {
                submittingShell = false
                if shellPrompt?.id == prompt.id { shellPrompt = nil }
            }
            try await session.runShellCommand(prompt.command, directory: prompt.directory)
            if draft == original {
                draft = ""
                editorSession = nil
            }
        }
    }

    private func send() {
        guard let session else { return }
        submitDraft(delivery: .steer) { try await session.send($0) }
    }

    private var queueHandler: (() -> Void)? {
        guard capabilities.contains(.queuedPrompts), !immediateCommand else { return nil }
        return { queueDraft() }
    }

    private var immediateCommand: Bool {
        if isShellPrompt { return true }
        guard attachments.isEmpty, let command = SlashCommand(parsing: draft.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        if session?.handlesLocally(command) == true || session?.opensTerminalDialog(command) == true { return true }
        if slashCommands.contains(where: { $0.name == command.name && $0.source != .builtIn }) { return false }
        if command.arguments.isEmpty, slashCommands.contains(where: { $0.name == command.name && $0.source == .builtIn }) { return true }
        return command.arguments.isEmpty && ["clear", "fork", "diff", "rewind"].contains(command.name)
    }

    private func queueDraft() {
        guard let session, !immediateCommand else { return }
        submitDraft(delivery: .queue) { try await session.send($0) }
    }

    /// Send now (`AgentKeyAction.sendNow`): the queued prompts and the draft go out right away. `keys` are the send-now
    /// keys of the agent terminal, for a session without capability `sendNow`; an idle terminal agent gets the draft
    /// alone, as the key submits only the draft there.
    private func sendNow(keys: [KeyChord]) -> ChatKeyResult {
        guard let session, promptBlockedReason == nil else { return .passOn }
        let hasDraft = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
        if capabilities.contains(.sendNow) {
            // The queue can become visible before submit returns. Flock rejects overlapping sends.
            let deliveries = Array(queuedDeliveries.values)
            let flush: @MainActor (PromptSubmission?) async throws -> Void = { prompt in
                for delivery in deliveries { await delivery.value }
                try await session.sendNow(prompt)
            }
            if hasDraft {
                submitDraft { try await flush($0) }
            } else {
                perform { try await flush(nil) }
            }
            return .handled
        }
        guard capabilities.contains(.terminalKeys), !keys.isEmpty else { return .passOn }
        let paneKeys = keys.map { PaneKey(rawValue: $0.description) }
        guard isWorking else {
            if hasDraft { send() }
            return .handled
        }
        if hasDraft {
            submitDraft { prompt in
                try await session.send(prompt)
                try await services.commands.sendKeys(paneKeys, to: pane)
            }
        } else {
            perform { try await services.commands.sendKeys(paneKeys, to: pane) }
        }
        return .handled
    }

    /// Moves the draft into a pending receipt and hands it to `deliver`; a failure puts the draft back.
    private func submitDraft(delivery mode: PromptSubmission.Delivery? = nil, _ deliver: @escaping @MainActor (PromptSubmission) async throws -> Void) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = attachments
        guard !text.isEmpty || !files.isEmpty, promptBlockedReason == nil else { return }
        guard let session else { return }
        if isShellPrompt {
            guard capabilities.contains(.shellCommand) else {
                actionError = "Use the native CLI for ! commands. Your draft hasn’t been sent."
                return
            }
            guard !isWorking else {
                actionError = "Wait until the agent is idle to run a shell command."
                return
            }
            guard files.isEmpty else {
                actionError = "Remove attachments before running a shell command."
                return
            }
            do { shellPrompt = try ShellPrompt(draft: draft, directory: agent?.cwd ?? "") }
            catch { actionError = error.localizedDescription }
            return
        }
        if files.isEmpty, let command = SlashCommand(parsing: text), openNativeDialog(command) {
            draft = ""
            editorSession = nil
            return
        }
        if files.isEmpty, text == "/clear", services.startFreshSession != nil {
            draft = ""
            confirmsClear = true
            return
        }
        if files.isEmpty, let command = SlashCommand(parsing: text), capabilities.contains(.terminalDialogs),
           session.opensTerminalDialog(command), let terminalDialogs {
            openDialog(command, typed: text, in: terminalDialogs)
            return
        }
        draft = ""
        attachments = []
        editorSession = nil
        if files.isEmpty, let command = SlashCommand(parsing: text), session.handlesLocally(command) {
            perform {
                do { try await session.run(command) }
                catch {
                    if draft.isEmpty { draft = text }
                    throw error
                }
            }
            return
        }
        // Pending from the start, so the prompt shows at once, also while the agent works and queues it.
        var receipt = PromptReceipt(text: text, files: files, before: items)
        let queue = isWorking && mode == .queue
        receipt.submissionState = queue ? .queued : (isWorking ? .working : .idle)
        sentAt = reduceMotion ? nil : .now
        pending.add(receipt)
        animatePromptChange(restoresDraft: false)
        let prompt = PromptSubmission(text: text, files: files, clientID: receipt.clientID, delivery: mode)
        let host = services.signIn?.activeHost
        let delivery = perform { [receipt] in
            defer { queuedDeliveries[prompt.clientID] = nil }
            var taken: TerminalDraft?
            do {
                // Text left in the terminal input would go out in front of the prompt.
                taken = try await takePaneInput()
                if taken != nil { throw PaneInputTaken(agent: agentName) }
                try services.attachmentStorage?.files.mark(Set(files), as: .submitted)
                try await deliver(prompt)
            } catch {
                pending.remove(receipt.id)
                if lastSend?.receipt == receipt.id { lastSend = nil }
                let untouched = draft.isEmpty && attachments.isEmpty
                if untouched {
                    draft = text
                    attachments = files
                } else {
                    draft = [text, draft].filter { !$0.isEmpty }.joined(separator: "\n\n")
                    attachments = files + attachments
                }
                if let taken { adopt(taken) }
                guard let required = error as? SignInRequired, let signIn = services.signIn else { throw error }
                // The message never left, so Flock sends it after the sign-in, unless the user changes the draft.
                let held = services.drafts[pane]
                signIn.open(required.kind, in: host) {
                    guard untouched, services.drafts[pane] == held, self.session?.id == session.id else { return }
                    submitDraft(delivery: mode, deliver)
                }
            }
        }
        if queue {
            queuedDeliveries[prompt.clientID] = delivery
        }
        lastSend = hasNativeRewind && !isWorking ? (prompt, receipt.id, delivery) : nil
    }

    /// Answers `request`; when the agent keeps its dialog open after an approval (`RequestOutcome.needsTerminal`), the
    /// split shows the terminal.
    private func reply(to request: AgentRequest, with response: RequestResponse) {
        guard let session else { return }
        paneInteraction?()
        Task {
            guard await services.respond(to: request, of: session, with: response) == .needsTerminal else { return }
            if let terminalDialogs {
                terminalDialogs(.ignoredApproval, pane: pane)
            } else {
                actionError = TerminalDialog.ignoredApproval.notice(agent: agentName)
            }
        }
    }

    /// Runs a slash command whose terminal dialog the chat cannot show: the split shows the terminal until the dialog
    /// closes. No pending prompt: Claude Code records such commands only once the dialog closes, if at all.
    private func openDialog(_ command: SlashCommand, typed text: String, in dialogs: TerminalDialogOpener) {
        guard canOpenDialog else {
            actionError = "\(agentName) opens \(command.text) only while idle. Wait until \(agentName) finishes, then send it again."
            return
        }
        draft = ""
        editorSession = nil
        perform {
            // Text left in the terminal input would go out in front of the command.
            if let taken = try await takePaneInput() {
                draft = text
                adopt(taken)
                throw PaneInputTaken(agent: agentName)
            }
            dialogs(.command(command), pane: pane)
        }
    }

    /// Empties the terminal input of the agent and returns its text (`AgentSession.terminalDraft`); nil when the input
    /// is empty, no input shows or the session takes no terminal input. Throws when the input holds pasted content the
    /// screen does not show, or does not empty.
    private func takePaneInput() async throws -> TerminalDraft? {
        guard let session, capabilities.contains(.terminalInput),
              let taken = try await session.terminalDraft(items: items)
        else { return nil }
        try await session.clearTerminalDraft(taken)
        return taken
    }

    /// Puts text taken from the terminal input in front of the draft. Text matching a recorded prompt is what a rewind
    /// restores (docs/research/claude-code.md, Rewind And Branches): `clearTerminalDraft` then ends the conversation
    /// before that prompt, as Claude Code shows it, until the next record arrives.
    private func adopt(_ taken: TerminalDraft) {
        draft = draft.isEmpty ? taken.text : taken.text + "\n" + draft
    }

    /// Herdr confirms only that the text reached the pane; the conversation confirms that the agent submitted it.
    /// While the agent works it queues the prompt, so only idle time counts towards the timeout, and none while the
    /// agent lists a pending prompt in its queue (Codex starts its queue after an interrupt only once the turn ended).
    private func awaitReceipts() async {
        let step = Duration.milliseconds(250)
        var idle = Duration.zero
        while !Task.isCancelled {
            pending.reconcile(with: items, normalize: normalize)
            if pending.isEmpty { return }
            if !isWorking, !pending.entries(queued: queuedPrompts, items: items).contains(where: \.isListed) { idle += step }
            if idle >= Self.receiptTimeout {
                let lost = pending.removeAll()
                if draft.isEmpty, attachments.isEmpty, let receipt = lost.last {
                    draft = receipt.text
                    attachments = receipt.files
                }
                // Claude Code reports a refused slash command only in the pane, never in the transcript.
                actionError = if services.makeSessionWindow != nil {
                    "\(agentName) did not confirm the prompt. Check the conversation before sending again."
                } else if let text = lost.last?.text, text.hasPrefix("/"), let command = text.split(separator: " ").first {
                    "\(agentName) did not run \(command). The Terminal view shows the reason."
                } else {
                    "\(agentName) did not record the prompt. The text may still sit in the pane input; check the Terminal view before sending again."
                }
                return
            }
            try? await Task.sleep(for: step)
        }
    }

    private func loadSlashCommands() async {
        guard let session, capabilities.contains(.slashCommands) else { return }
        slashCommands = await session.commands(
            projectDirectory: projectDirectory.map { URL(filePath: $0, directoryHint: .isDirectory) }
        )
    }

    private enum QueueAction { case edit, dismiss }

    private func queueAction(_ action: QueueAction, for entry: PendingPromptEntry) -> (@MainActor () -> Void)? {
        guard !recalling, acceptsInput, let session, session.capabilities.contains(.recallQueued),
              entry.isListed || isWorking, let clientID = entry.queuedClientID else { return nil }
        if action == .edit, pending.submission(for: entry) == nil { return nil }
        return { recallQueued(clientID, from: session, action: action) }
    }

    private func recallQueued(_ clientID: String, from session: any AgentSession, action: QueueAction) {
        guard !recalling else { return }
        recalling = true
        Task {
            defer { recalling = false }
            await queuedDeliveries[clientID]?.value
            let prompt: PromptSubmission?
            let entries = pending.entries(queued: queuedPrompts, items: items)
            guard let entry = entries.first(where: { $0.queuedClientID == clientID }) else {
                if actionError == nil { actionError = "Couldn't recall the message: it's no longer queued." }
                return
            }
            if action == .dismiss {
                prompt = nil
            } else {
                guard let submission = pending.submission(for: entry) else {
                    actionError = "Couldn't recall the message: the original prompt is unavailable"
                    return
                }
                prompt = submission
            }
            await perform {
                try await session.recallQueued(clientID: clientID)
                animatePromptChange(restoresDraft: prompt != nil)
                if let prompt {
                    editorSession = nil
                    pending.restore(prompt, into: &services.drafts[pane])
                } else {
                    pending.dismiss(clientID: clientID)
                }
            }.value
        }
    }

    private var withdrawOnEscape: (() -> Void)? {
        guard let session, let sent = lastSend, pending.awaitsReply(in: items) else { return nil }
        return { [feed] in
            perform {
                // The send and interrupt travel on separate connections. Escape can overtake a new turn.
                await sent.delivery.value
                guard lastSend?.receipt == sent.receipt else { return }
                lastSend = nil
                guard try await session.interruptAndWithdraw(clientID: sent.prompt.clientID) else { return }
                animatePromptChange(restoresDraft: true)
                feed?.didWithdraw(clientID: sent.prompt.clientID)
                pending.restore(sent.prompt, into: &services.drafts[pane])
            }
        }
    }

    /// Escape to the pane. Before Claude answers a prompt sent from this chat, Escape withdraws the prompt instead: Claude
    /// Code moves it back into its input and drops it from the conversation (docs/research/claude-code.md, Withdrawn
    /// Prompts), and the chat moves it into the draft.
    private func interrupt() {
        guard let session else { return }
        let withdraws = pending.awaitsReply(in: committedItems) && capabilities.contains(.terminalInput)
        perform {
            try await session.interrupt()
            if withdraws { try await adoptWithdrawnPrompt() }
        }
    }

    /// Takes the prompt Claude Code moved back into its input after Escape; no effect when the input stays empty, which
    /// means the Escape stopped a turn that had already answered.
    private func adoptWithdrawnPrompt() async throws {
        let clock = ContinuousClock()
        let restoreDeadline = clock.now + Self.withdrawalRestoreTimeout
        while true {
            try await Task.sleep(for: .milliseconds(100))
            if await inputHoldsText() { break }
            if clock.now >= restoreDeadline { return }
        }
        // The takeover finds the prompt record, so the chat can hide it, only once the conversation holds it.
        let recordDeadline = clock.now + Self.withdrawalRestoreTimeout
        while !pending.isEmpty, clock.now < recordDeadline {
            pending.reconcile(with: items, normalize: normalize)
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let taken = try await takePaneInput() else { return }
        adopt(taken)
        pending.withdraw(taken.text)
    }

    /// The terminal input of the agent shows text. A failed read counts as text: the takeover that follows reports the
    /// failure.
    private func inputHoldsText() async -> Bool {
        guard let session else { return false }
        let read: Result<TerminalDraft?, any Error>
        do { read = .success(try await session.terminalDraft(items: items)) } catch { read = .failure(error) }
        return TerminalInputText.isShown(in: read)
    }

    private func openAgentSettings(_ command: SlashCommand) -> Bool {
        guard let tab = services.selectAgentSettings?(pane, command, statusSnapshot) else { return false }
        UserDefaults.standard.set(tab.rawValue, forKey: PreferenceKey.settingsTab)
        openWindow(id: SettingsView.windowID)
        return true
    }

    private func openNativeDialog(_ command: SlashCommand) -> Bool {
        if !slashCommands.contains(where: { $0.name == command.name && $0.source != .builtIn }),
           openAgentSettings(command) { return true }
        guard command.arguments.isEmpty else { return false }
        switch command.name {
        case "diff" where capabilities.contains(.workspaceDiff):
            if let directory = sessionDirectory { diffDirectory = directory }
            else { actionError = "The session directory is unavailable." }
        case "fork" where services.forkSession != nil:
            fork(before: nil)
        case "rewind" where hasNativeRewind:
            if canRewindToPrompt { showsRewind = true }
            else { actionError = "Couldn't rewind: wait until \(agentName) is idle" }
        default: return false
        }
        return true
    }

    private func control(_ action: ChatControls.Action) {
        if case .command(let command) = action, openNativeDialog(command) { return }
        perform {
            guard let session else { return }
            switch action {
            case let .setting(setting, value): try await session.setSetting(setting, to: value)
            case let .command(command): try await session.run(command)
            }
        }
    }

    /// Not while background agents run: the dialogs were not probed in that state. While Claude works, Claude Code
    /// queues a typed command as prompt text.
    private var canOpenDialog: Bool {
        session != nil && capabilities.contains(.terminalDialogs) && viewedSubagent == nil && isIdle
    }

    private var hasNativeRewind: Bool { capabilities.contains(.rewind) && !capabilities.contains(.terminalDialogs) }

    private var canRewind: Bool {
        (canOpenDialog || (hasNativeRewind && canRewindToPrompt)) && draft.isEmpty && attachments.isEmpty
    }

    /// Rewind to a prompt (capability `rewind`): only idle in the main conversation of a chat that sends input.
    private var canRewindToPrompt: Bool {
        rewindEffect == nil && session != nil && capabilities.contains(.rewind) && acceptsInput && viewedSubagent == nil && isIdle
    }

    /// Last committed user prompt, the target of the agent menu Rewind item.
    private var lastPrompt: ConversationItem? {
        committedItems.last { if case .userPrompt = $0.content { true } else { false } }
    }

    private func revealHistory() {
        withAnimation(.easeOut(duration: RewindMotion.reveal)) { historyHidden = false }
    }

    private func animateRewind(_ plan: RewindEffect.Plan) async {
        follow.keyScrollTarget = nil
        let y = plan.scrollY(from: follow.edge)
        for step in plan.steps.values {
            withAnimation(.easeInOut(duration: RewindMotion.fade).delay(step.delay)) {
                step.disappearing = true
            }
        }
        withAnimation(.easeInOut(duration: RewindMotion.travel)) {
            position.scrollTo(y: y)
            historyHidden = plan.distant
        }
        do {
            try await Task.sleep(for: .seconds(RewindMotion.travel))
        } catch {
            historyHidden = false
            return
        }
        // The animated scroll has already covered the visible distance. A second animation
        // here would scroll through the removed history as the window changes.
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            rewindEffect = nil
            window.jumpToEnd()
            isAtBottom = true
            position = ScrollPosition(edge: .bottom)
        }
    }

    private func fork(before item: ConversationItem?, restoreDraft: Bool = true) {
        guard let start = services.forkSession, !forking else { return }
        guard acceptsInput, viewedSubagent == nil, isIdle, rewindEffect == nil else {
            actionError = "Couldn't fork: wait until the main conversation is idle"
            return
        }
        forking = true
        perform {
            defer { forking = false }
            var text = ""
            var files: [URL] = []
            if restoreDraft, let item, case let .userPrompt(prompt) = item.content {
                text = prompt.text
                files = try restoredAttachments(prompt)
            }
            let next = try await start(pane, item?.id)
            services.drafts[next].text = text
            services.drafts[next].attachments = files
            services.windows.reveal(next)
        }
    }

    private func restoredAttachments(_ prompt: UserPrompt) throws -> [URL] {
        let images = try prompt.imageAttachments.map { attachment in
            switch attachment {
            case let .file(path): return URL(filePath: path)
            case let .inline(image, _):
                guard let decoded = NSImage(data: image.data) else { throw AgentError.rejected("Couldn't restore the image: invalid data") }
                return try PastedImages.save(decoded, in: services.attachmentStorage?.files)
            }
        }
        return try prompt.restoredAttachments(images: images)
    }

    private func confirmRewind(_ item: ConversationItem?) {
        guard let item else { return }
        if capabilities.contains(.fileRewind) {
            selectedRewindID = item.id
            showsRewind = true
        } else {
            rewindCandidate = item
        }
    }

    private func rewind(to item: ConversationItem, preview: FileRewindPreview? = nil) {
        guard let session, canRewindToPrompt, case let .userPrompt(prompt) = item.content,
              let lastSeenPromptID = lastPrompt?.id else {
            actionError = "Couldn't rewind: the conversation changed or \(agentName) is busy"
            return
        }
        perform {
            guard draft.isEmpty, attachments.isEmpty else {
                throw AgentError.rejected("Clear the draft before rewinding.")
            }
            // Prepare attachments before removing the only copy in the transcript.
            let files = hasNativeRewind ? try restoredAttachments(prompt) : []
            if !reduceMotion, isShown {
                rewindEffect = RewindEffect(blocks: blocks, target: item.id)
            }
            do {
                if let preview {
                    try await session.rewindWithFiles(beforePrompt: item.id, lastSeenPromptID: lastSeenPromptID, preview: preview)
                } else {
                    try await session.rewind(beforePrompt: item.id, lastSeenPromptID: lastSeenPromptID)
                }
            } catch {
                rewindEffect = nil
                throw error
            }
            draftBinding.wrappedValue = [prompt.text, draft].filter { !$0.isEmpty }.joined(separator: "\n")
            attachments = files + attachments
            // The native text view reports the restored draft height on the next layout pass.
            if rewindEffect != nil {
                try? await Task.sleep(for: RewindMotion.composerLayout)
                rewindEffect?.succeeded = true
            }
        }
    }

    /// Agent key action routed to this chat (`WindowModel.performAgentBinding`); the window already checked the
    /// capabilities the action requires.
    private func handleKey(_ route: AgentKeyAction, sequence: [KeyChord], promptFocused: Bool) -> ChatKeyResult {
        guard session != nil else { return .passOn }
        // A read-only chat still scrolls.
        if !acceptsInput {
            guard case .scroll = route else { return .passOn }
        }
        if answeringQuestion {
            switch route {
            case .history, .cancel: return .passOn
            case .externalEditor, .queueSubmit, .sendNow: return .handled
            default: break
            }
        }
        // While a tray row is selected, Up and Down move the selection and Escape returns to the prompt
        // (`footer:up`, `footer:down`, `footer:clearSelection`).
        if trayKeys.isActive {
            switch route {
            case let .history(offset):
                trayKeys.move(by: offset, in: trayRows)
                return .handled
            case .cancel:
                trayKeys.clear()
                return .handled
            default: break
            }
        }
        // A subagent transcript has its own scroll view and no prompt history; Escape returns to the main conversation.
        if viewedSubagent != nil {
            switch route {
            case .cancel:
                showMain()
                return .handled
            case let .history(offset):
                return promptFocused && offset > 0 && enterTray() ? .handled : .passOn
            case .externalEditor, .scroll, .queueSubmit, .sendNow: return .passOn
            default: break
            }
        }
        switch route {
        case let .openMenu(menu):
            return menuRequests.request(menu) ? .handled : .passOn
        case .toggleFastMode:
            // The Codex adapter resolves a toggle against the latest acknowledged tier.
            let snapshot = status?.setting(.fastMode) == nil ? status?.fastMode : nil
            let argument = snapshot.map { $0 ? "off" : "on" } ?? ""
            control(.command(SlashCommand("fast", arguments: argument)))
        case let .slashCommand(name):
            control(.command(SlashCommand(name)))
        case .externalEditor:
            editorSession = EditorSession(draft: draft)
        case let .history(offset):
            guard promptFocused else { return .passOn }
            // Like Claude Code: Up in an empty prompt edits the queued prompts before it walks history.
            if offset < 0, recalling || (draft.isEmpty && attachments.isEmpty && awaitingQueueConfirmation) { return .handled }
            if offset < 0, draft.isEmpty, attachments.isEmpty, capabilities.contains(.queuedPrompts), let session,
               let queued = pending.recallQueued(working: isWorking, queued: queuedPrompts, items: items) {
                animatePromptChange(restoresDraft: true)
                draft = queued
                perform { try await session.discardQueuedPrompts([queued]) }
                return .handled
            }
            guard let text = history.move(by: offset, draft: draft) else {
                return offset > 0 && enterTray() ? .handled : .passOn
            }
            draftBinding.wrappedValue = text
        case .scroll(.top) where windowEdges.earlier:
            jumpToStart()
        case .scroll(.bottom) where windowEdges.later:
            jumpToLatest()
        case let .scroll(scroll):
            // A held key repeats faster than the animation runs: each step starts from the pending target, not from
            // the offset the animation has reached.
            var from = follow.edge
            if let target = follow.keyScrollTarget { from.offset = target }
            let steps = KeyScrollSteps(line: scrollLine, pageFraction: scrollPage)
            let offset = from.offset(after: scroll, steps: steps)
            follow.keyScrollTarget = offset
            isAtBottom = ScrollFollowPolicy.step(keyScrollTo: offset, edge: from).isAtBottom && !windowEdges.later
            let y = from.scrollPositionY(after: scroll, steps: steps)
            withAnimation(.snappy(duration: 0.15)) { position.scrollTo(y: y) }
        case .interrupt:
            return pressExitKey(.interrupt, sequence: sequence)
        case .exit:
            return pressExitKey(.exit, sequence: sequence)
        case .interruptTurn:
            return interruptTurn()
        case .cancel:
            if !promptFocused || !isWorking, let withdrawOnEscape {
                withdrawOnEscape()
                return .handled
            }
            // The focused prompt interrupts on Escape itself, after dismissing its completions.
            if isWorking, !promptFocused { return interruptTurn() }
            // Herdr may report the agent working only after a prompt sent a moment ago, when Escape already withdraws it.
            if !isWorking, draft.isEmpty, attachments.isEmpty, pending.awaitsReply(in: committedItems) {
                interrupt()
                return .handled
            }
            // While working or with text, Escape stays with the prompt (interrupt, dismiss completions).
            guard rewindTrigger.press(idleWithEmptyDraft: canRewind) else { return .passOn }
            guard hasNativeRewind else { return .startRewind }
            showsRewind = true
            return .handled
        case .cycleMode:
            guard !sequence.isEmpty, let session, capabilities.contains(.cycleMode) else { return .passOn }
            perform {
                _ = try await session.cycleMode(pressing: sequence.map { PaneKey(rawValue: $0.description) })
            }
        case .queueSubmit:
            guard capabilities.contains(.queuedPrompts) else { return .passOn }
            queueDraft()
        case .sendNow:
            return sendNow(keys: sequence)
        case .sendKeys:
            guard !sequence.isEmpty, capabilities.contains(.terminalKeys) else { return .passOn }
            perform { try await services.commands.sendKeys(sequence.map { PaneKey(rawValue: $0.description) }, to: pane) }
        }
        return .handled
    }

    /// Stops the running turn, as the stop button does; passes the key on while no turn runs.
    private func interruptTurn() -> ChatKeyResult {
        guard isWorking, capabilities.contains(.interrupt) else { return .passOn }
        interrupt()
        return .handled
    }

    /// The second idle press archives a native session or sends the exit sequence to the agent terminal.
    private func pressExitKey(_ key: ExitKeyPress.Key, sequence: [KeyChord]) -> ChatKeyResult {
        let terminal = services.agents.integration(for: agent?.kind)?.terminalExitKeys
        let archive = services.makeSessionWindow != nil && !isConnecting && !isWorking && requests.isEmpty
        let effect = exitKeys.press(
            key, working: isWorking, canInterrupt: capabilities.contains(.interrupt),
            draftEmpty: draft.isEmpty && attachments.isEmpty, canExit: terminal != nil || archive
        )
        exitHintKeys = sequence
        exitHint = exitKeys.hint()
        let paneKey: PaneKey = key == .interrupt ? .ctrlC : "ctrl+d"
        switch effect {
        case .interrupt:
            interrupt()
        case .clearDraft:
            draftBinding.wrappedValue = ""
            attachmentsBinding.wrappedValue = []
            editorSession = nil
        case .passOn:
            return .passOn
        case .forward:
            guard terminal != nil else { return .passOn }
            perform { try await services.commands.sendKeys([paneKey], to: pane) }
        case .arm:
            guard terminal != nil || archive else { return .passOn }
        case .quit:
            if archive {
                perform { try await services.commands.closePane(pane) }
                return .handled
            }
            guard let terminal else { return .passOn }
            let presses = key == .interrupt ? terminal.interruptPresses : terminal.exitPresses
            perform { try await services.commands.sendKeys(Array(repeating: paneKey, count: presses), to: pane) }
        }
        return .handled
    }

    private static func exitHintText(_ keys: [KeyChord], archive: Bool) -> String {
        let label = keys.map { MacKeyEquivalent($0).description }.joined(separator: " ")
        return "Press \(label.isEmpty ? "the key" : label) again to \(archive ? "archive this session" : "exit")"
    }

    private func runEditor() async {
        guard let session = editorSession else { return }
        do {
            for try await text in ExternalEditor.edits(of: session.draft) {
                guard editorSession == session else { return }
                // Editors end files with a newline; a prompt does not.
                draftBinding.wrappedValue = String(text.reversed().drop { $0.isNewline }.reversed())
            }
        } catch {
            guard editorSession == session else { return }
            actionError = "Couldn't edit the prompt externally: \(error.localizedDescription)"
        }
        if editorSession == session { editorSession = nil }
    }

    /// Runs a user action on the pane (send, interrupt, control, forwarded keys); the action marks the pane seen.
    @discardableResult
    private func perform(_ action: @escaping @MainActor () async throws -> Void) -> Task<Void, Never> {
        paneInteraction?()
        return attempt(action)
    }

    /// Runs `action` and shows its failure in the chat; marks nothing seen.
    @discardableResult
    private func attempt(_ action: @escaping @MainActor () async throws -> Void) -> Task<Void, Never> {
        let host = services.signIn?.activeHost
        return Task {
            do {
                try await action()
                actionError = nil
            } catch let required as SignInRequired where services.signIn != nil {
                services.signIn?.open(required.kind, in: host) { attempt(action) }
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func retryConversation() {
        if let feed { services.chatFeeds.retry(feed) }
    }

    /// Keeps the feed of `session` open until the view goes away or the session changes.
    private func holdFeed(_ session: (any AgentSession)?) async {
        guard let session else { return }
        let feed = services.chatFeeds.open(session)
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
        services.chatFeeds.close(feed)
    }

    /// The chat shows the loaded conversation: also when the split returns from the terminal, after a rewind among
    /// others, so the takeover matches the terminal input against the whole conversation each time.
    private func contentLoaded() {
        PaneSwitchProbe.contentShown(pane)
        // A read-only mirror leaves the input to the split controlling the pane, a read-only session to the terminal.
        guard acceptsInput else { return }
        // Automatic on every showing of the chat, so no interaction.
        attempt { if let taken = try await takePaneInput() { adopt(taken) } }
    }
}

private struct EditorSession: Hashable {
    let id = UUID()
    let draft: String
}

private struct ActionErrorBanner: View {
    let message: String
    let dismiss: () -> Void
    @Environment(\.chatTheme) private var theme

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            Text(message).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            Button("Dismiss", systemImage: "xmark", action: dismiss)
                .inlineIconButton().buttonStyle(.borderless)
        }
        .font(.callout)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .glassEffect(.regular.tint(.red.opacity(0.15)), in: .rect(cornerRadius: 16))
    }
}

/// Send stopped because the terminal input of the agent held text, which the draft now holds.
private struct PaneInputTaken: LocalizedError {
    /// Product name of the agent.
    let agent: String
    var errorDescription: String? {
        "The \(agent) input held text, which is now in the prompt. Review the prompt and send it again."
    }
}

/// Values of a `ChatFeed` at one moment; all are copy-on-write values, so a copy costs no conversation copy.
private struct FrozenFeed {
    var conversation: Conversation
    var runningShells: [BackgroundShell]
    var status: SessionStatus?
    var requests: [AgentRequest]
    var loaded: Bool
    var failure: String?

    @MainActor init(_ feed: ChatFeed?) {
        conversation = feed?.conversation ?? Conversation()
        runningShells = feed?.runningShells ?? []
        status = feed?.status
        requests = feed?.requests ?? []
        loaded = feed?.loaded ?? false
        failure = feed?.failure
    }
}

/// First row of a transcript whose older history still loads (`Conversation.isComplete` false).
private struct EarlierHistoryLoadingRow: View {
    @Environment(\.chatTheme) private var theme

    var body: some View {
        HStack(spacing: 8) {
            ChatSpinner(size: 16)
            Text("Loading earlier messages…")
        }
        .font(theme.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
    }
}
