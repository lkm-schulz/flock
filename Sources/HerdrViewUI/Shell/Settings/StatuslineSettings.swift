import AgentKit
import StatuslineKit
import SwiftUI

/// Status line editor: items in order with toggles, separator style, live preview, import from ccstatusline, reset.
/// Edits save after a short pause; the preview follows every change at once.
struct StatuslineSettings: View {
    @Environment(AppServices.self) private var services
    @State private var draft: StatuslineLayout?
    @State private var saveError: String?
    @State private var pendingImport: CCStatuslineImport?
    @State private var importNote: ImportNote?
    @State private var confirmsReset = false

    private struct ImportNote: Equatable {
        var text: String
        var isError: Bool
    }

    var body: some View {
        let layout = draft ?? services.statusline
        // The items List takes the height the window leaves; the Forms above and below keep their natural height.
        VStack(spacing: 0) {
            Form {
                Section("Preview") {
                    StatusBar(status: Self.sample, layout: layout)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Section {
                    Picker("Separator", selection: binding(\.separator)) {
                        Text("Space").tag(StatuslineSeparator.space)
                        Text("Dot \u{00B7}").tag(StatuslineSeparator.dot)
                        Text("Bar |").tag(StatuslineSeparator.bar)
                        Text("Slash /").tag(StatuslineSeparator.slash)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .frame(height: 190)
            VStack(alignment: .leading, spacing: 6) {
                Text("Items").font(.headline)
                // A grouped Form ignores `onMove`; a List gives the standard drag reorder.
                List {
                    ForEach(layout.items) { item in row(item) }
                        .onMove { from, to in edit { $0.items.move(fromOffsets: from, toOffset: to) } }
                }
                .listStyle(.bordered)
                .alternatingRowBackgrounds()
                .frame(minHeight: 120, maxHeight: .infinity)
                Text("Drag items to reorder. A joined item continues the text of the item before it, without separator.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            Form {
                Section {
                    HStack {
                        Button("Add Text") { edit { $0.items.append(.text("text", joinsPrevious: false)) } }
                        Spacer()
                        Button("Import from ccstatusline\u{2026}", action: readImport)
                        Button("Reset to Default\u{2026}") { confirmsReset = true }
                            .disabled(layout == .default)
                    }
                    if let importNote {
                        Text(importNote.text).font(.caption).foregroundStyle(importNote.isError ? .red : .secondary)
                            .textSelection(.enabled)
                    }
                    if let saveError {
                        Text(saveError).font(.caption).foregroundStyle(.red)
                    }
                }
            }
            .scrollDisabled(true)
            .frame(height: importNote == nil && saveError == nil ? 80 : 120)
            .formStyle(.grouped)
        }
        .confirmationDialog(
            "Replace the statusline with the ccstatusline layout?", isPresented: isConfirmingImport, presenting: pendingImport
        ) { result in
            Button("Replace") { apply(result) }.keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) {}
        } message: { result in
            Text("\(result.layout.items.count { $0.isEnabled }) items from \(Self.displayPath(CCStatuslineImport.defaultURL)) replace the current items.")
        }
        .confirmationDialog("Reset the statusline to the default layout?", isPresented: $confirmsReset) {
            Button("Reset", role: .destructive) {
                draft = .default
                importNote = nil
            }
            .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: services.statusline) { _, layout in if draft == nil || draft == layout { draft = nil } }
        .task(id: draft) {
            guard draft != nil else { return }
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            await save(draft)
        }
        // Closing Settings within the pause cancels the task above; the edit still saves.
        .onDisappear {
            let pending = draft
            Task { await save(pending) }
        }
    }

    private func row(_ item: StatuslineItem) -> some View {
        HStack(spacing: 8) {
            Toggle(isOn: itemBinding(item.id, \.isEnabled)) {
                if item.widget == .text {
                    TextField("Text", text: itemBinding(item.id, \.text), prompt: Text("Text"))
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 200)
                } else {
                    Label(item.widget.title, systemImage: item.widget.symbol)
                        .labelStyle(FixedIconLabelStyle())
                }
            }
            .toggleStyle(.checkbox)
            Spacer()
            if item.joinsPrevious {
                Image(systemName: "link").foregroundStyle(.secondary).help("Joined with the previous item")
            }
            if item.widget != .text {
                Text(item.widget.value(in: Self.sample, now: Self.sampleNow) ?? item.widget.placeholder(in: Self.sample) ?? "")
                    .foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            }
            Menu {
                if item.widget != .text {
                    Toggle("Show icon", isOn: itemBinding(item.id, \.showsIcon))
                }
                Toggle("Join with previous item", isOn: itemBinding(item.id, \.joinsPrevious))
                if item.widget == .text {
                    Divider()
                    Button("Remove", role: .destructive) { edit { $0.items.removeAll { $0.id == item.id } } }
                }
            } label: {
                Label("Options", systemImage: "ellipsis.circle")
            }
            .menuStyle(.button)
            // A borderless menu ignores the size of its label.
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .menuIndicator(.hidden)
            .fixedSize()
            .inlineIconButton()
            .help("Options for \(item.widget == .text ? "this text" : item.widget.title)")
        }
    }

    private var isConfirmingImport: Binding<Bool> {
        Binding { pendingImport != nil } set: { if !$0 { pendingImport = nil } }
    }

    private func readImport() {
        do {
            pendingImport = try CCStatuslineImport.read()
            importNote = nil
        } catch {
            importNote = ImportNote(text: error.localizedDescription, isError: true)
        }
    }

    private func apply(_ result: CCStatuslineImport) {
        draft = result.layout
        let count = result.layout.items.count { $0.isEnabled }
        var text = "Imported \(count) items from ccstatusline."
        if !result.skippedTypes.isEmpty {
            text += " Not imported, no matching item: \(result.skippedTypes.joined(separator: ", "))."
        }
        importNote = ImportNote(text: text, isError: false)
    }

    private func save(_ layout: StatuslineLayout?) async {
        guard let layout, layout != services.statusline else { return }
        do {
            try await services.statuslines.save(layout)
            saveError = nil
        } catch {
            saveError = "Cannot save the statusline: \(error.localizedDescription)"
        }
    }

    private func edit(_ change: (inout StatuslineLayout) -> Void) {
        var layout = draft ?? services.statusline
        change(&layout)
        draft = layout
    }

    private func binding<Value>(_ path: WritableKeyPath<StatuslineLayout, Value>) -> Binding<Value> {
        Binding { (draft ?? services.statusline)[keyPath: path] } set: { value in edit { $0[keyPath: path] = value } }
    }

    private func itemBinding<Value: Equatable>(_ id: UUID, _ path: WritableKeyPath<StatuslineItem, Value>) -> Binding<Value> {
        Binding {
            let layout = draft ?? services.statusline
            return layout.items.first { $0.id == id }.map { $0[keyPath: path] } ?? StatuslineItem(.text)[keyPath: path]
        } set: { value in
            edit { layout in
                guard let index = layout.items.firstIndex(where: { $0.id == id }) else { return }
                layout.items[index][keyPath: path] = value
            }
        }
    }

    private static func displayPath(_ url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return url.path.hasPrefix(home) ? "~" + url.path.dropFirst(home.count) : url.path
    }

    /// Fixed instant of the sample, so countdowns in the item list do not drift.
    static let sampleNow = Date()

    /// Session state covering every widget, for the preview and the item list. Each setting offers only its current
    /// value, so the preview names no agent-specific options.
    static let sample: SessionStatus = {
        var status = SessionStatus(
            settings: [
                AgentSetting(id: .model, label: "Model", current: "claude-opus-5-5", currentLabel: "Opus 5.5"),
                AgentSetting(
                    id: .effort, label: "Effort", options: [SettingOption(id: "high", label: "High", shortLabel: "high")],
                    current: "high"
                ),
                AgentSetting(
                    id: .mode, label: "Permission Mode",
                    options: [SettingOption(id: "acceptEdits", label: "Accept Edits", style: .autoEdit)], current: "acceptEdits"
                ),
            ],
            rateLimits: [
                RateLimit(
                    windowMinutes: RateLimit.fiveHours,
                    usage: RateLimitWindow(usedPercentage: 41, resetsAt: sampleNow.addingTimeInterval(7_920))
                ),
                RateLimit(
                    windowMinutes: RateLimit.sevenDays,
                    usage: RateLimitWindow(usedPercentage: 18, resetsAt: sampleNow.addingTimeInterval(302_400))
                ),
            ],
            capturedAt: sampleNow
        )
        status.sessionID = "4f2c9e1a-7b3d-4c8e-9f10-2a6b5d3e8c71"
        status.sessionName = "statusline settings"
        status.contextUsedPercentage = 34
        status.contextWindowSize = 1_000_000
        status.inputTokens = 148_200
        status.outputTokens = 6_400
        status.costUSD = 3.42
        status.durationMilliseconds = 2_710_000
        status.apiDurationMilliseconds = 1_260_000
        status.linesAdded = 214
        status.linesRemoved = 37
        status.currentDirectory = "/Users/me/Code/flock"
        status.projectDirectory = "/Users/me/Code/flock"
        status.git = GitStatus(branch: "feat/statusline", ahead: 2, hasUnstaged: true, hasUntracked: true)
        status.contextTokens = 340_000
        status.promptCache = PromptCache(expiresAt: sampleNow.addingTimeInterval(212), hitRatio: 0.94)
        status.thinkingEnabled = true
        status.fastMode = true
        status.version = "2.4.1"
        status.outputStyle = "default"
        status.vimMode = "NORMAL"
        status.contextRemainingPercentage = 66
        status.spendLimit = SpendLimit(usedPercentage: 24, usedUSD: 12, limitUSD: 50)
        status.addedDirectories = ["/Users/me/Code/notes"]
        status.worktree = "statusline"
        status.repository = RepositoryIdentity(host: "github.com", owner: "me", name: "flock")
        status.pullRequest = PullRequestInfo(number: 42, reviewState: "approved")
        status.agentName = "reviewer"
        status.exceeds200kTokens = true
        return status
    }()
}

/// Icon centred in a fixed-width box, so titles of a list line up whatever the symbol width.
private struct FixedIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon.frame(width: 20)
            configuration.title
        }
    }
}
