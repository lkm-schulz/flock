import AgentKit
import KeymapKit
import ShellKit
import SwiftUI

struct FlockShortcutsSettings: View {
    let shortcuts: FlockShortcuts
    @Environment(AppServices.self) private var services
    @AppStorage(PreferenceKey.herdrPrefixEnabled) private var prefixEnabled = true
    @State private var search = ""
    @State private var recording: Recording?
    @State private var pendingPrefix: KeyChord?
    @State private var refusal: String?
    @State private var busy = false
    @State private var message: String?
    @State private var confirmReset = false
    @State private var source: AgentKind?
    @State private var confirmHerdr = false
    @State private var revealed: ShortcutEditor.Target?

    private struct Recording: Equatable {
        let id: ShortcutEditor.Target
        let replacing: [KeyChord]?
    }

    private var readOnly: Bool { busy || services.errors["Shortcut File"] != nil }

    @Environment(\.settingsSearch) private var settingsSearch

    var body: some View {
        let model = services.shortcutEditor(prefixEnabled: prefixEnabled)
        let filterRows = settingsSearch.filtersShortcuts
        ScrollViewReader { scroller in
        Form {
            Section {
                if !filterRows {
                    TextField("Filter shortcuts", text: $search)
                        .textFieldStyle(.roundedBorder)
                }
                ViewThatFits(in: .horizontal) {
                    HStack {
                        shortcutFiles
                        Spacer()
                        shortcutActions
                    }
                    VStack(alignment: .leading) {
                        shortcutFiles
                        shortcutActions
                    }
                }
                if let message { Text(message) }
                if let problem = services.errors["Shortcut File"] {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            } footer: {
                Text("Click a shortcut to change it. Flock reloads shortcuts.json automatically.")
            }
            if !model.issues.isEmpty {
                Section("Warnings") {
                    ForEach(Array(model.issues.enumerated()), id: \.offset) { _, issue in
                        HStack(alignment: .firstTextBaseline) {
                            ConflictMark()
                            Text(issue.message).textSelection(.enabled)
                            Spacer()
                            if let target = issue.target {
                                Button("Show") { reveal(target, with: scroller) }
                                    .buttonStyle(.link)
                            }
                        }
                    }
                }
            }
            ForEach(model.groups) { group in
                let rows = group.rows.filter {
                    let name = group.id + " " + $0.title
                    return $0.id == revealed || (search.isEmpty || name.localizedCaseInsensitiveContains(search))
                        && (!filterRows || settingsSearch.includesShortcut(name))
                }
                if !rows.isEmpty {
                    Section {
                        ForEach(rows) { row in
                            bindingRow(row, model: model, scroller: scroller)
                                .id(row.id)
                                .listRowBackground(revealed == row.id ? Color.accentColor.opacity(0.15) : nil)
                        }
                    } header: {
                        Text(group.id)
                    } footer: {
                        if group.id == "Windows" {
                            Text(prefixEnabled
                                ? "To record a sequence, press the prefix, then a second key."
                                : "Prefix sequences are off. Enable them in General.")
                        } else if group.id == "Chat" {
                            Text("Applies to all agent chats.")
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        }
        .onChange(of: search) { stop() }
        .onChange(of: settingsSearch.terms) { search = ""; stop() }
        .onChange(of: services.shortcutFile) { stop() }
        .onDisappear { stop() }
    }

    private var shortcutFiles: some View {
        HStack {
            fileLink(shortcuts.store.url)
        }
    }

    private var shortcutActions: some View {
        HStack {
            Menu("Import") {
                Button("From Herdr…") { confirmHerdr = true }
                ForEach(services.agents.kinds, id: \.self) { kind in
                    if let agent = services.agents.integration(for: kind), agent.chatKeySettings != nil {
                        Button("From \(agent.displayName)…") { source = kind }
                    }
                }
            }
            .fixedSize()
            .disabled(readOnly)
            .confirmationDialog(
                "Import shortcuts?", isPresented: Binding(get: { source != nil }, set: { if !$0 { source = nil } }),
                presenting: source
            ) { kind in
                Button("Import") { importKeys(kind) }
            } message: { kind in
                let name = services.agents.integration(for: kind)?.displayName ?? kind.rawValue
                let scope = kind == .claude ? "shared scrolling shortcuts and Claude Code actions" : "shared scrolling shortcuts"
                Text("Replace \(scope) in Flock with a copy from \(name)? Flock won’t change or track the original file.")
            }
            .confirmationDialog("Import shortcuts from Herdr?", isPresented: $confirmHerdr) {
                Button("Import") { importHerdr() }
            } message: {
                Text("Replace the Flock shortcuts your Herdr config.toml changes with a copy? Flock won’t change or track the original file.")
            }
            Button("Reset All…") { confirmReset = true }
                .disabled(readOnly || services.shortcutFile == FlockShortcutFile())
                .confirmationDialog("Reset all Flock shortcuts?", isPresented: $confirmReset) {
                    Button("Reset All", role: .destructive) { save { $0 = FlockShortcutFile() } }
                } message: {
                    Text("Remove all edits and imports from shortcuts.json. Flock will restore the built-in shortcuts.")
                }
        }
    }

    private func fileLink(_ url: URL) -> some View {
        Button(url.lastPathComponent) {
            do {
                if !FileManager.default.fileExists(atPath: url.path) {
                    let data = url == shortcuts.store.url ? try JSONEncoder().encode(FlockShortcutFile()) : Data()
                    try data.write(to: url, options: .withoutOverwriting)
                }
                if !NSWorkspace.shared.open(url) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            } catch {
                message = error.localizedDescription
            }
        }
        .buttonStyle(.link)
        .help(url.path)
    }

    /// Shows the row `target`, also when the filter hides it, and highlights it briefly.
    private func reveal(_ target: ShortcutEditor.Target, with scroller: ScrollViewProxy) {
        stop()
        revealed = target
        withAnimation { scroller.scrollTo(target, anchor: .center) }
        Task {
            try? await Task.sleep(for: .seconds(2))
            if revealed == target { withAnimation { revealed = nil } }
        }
    }

    /// Distance between a key field and the button beside the field.
    private static let fieldSpacing: CGFloat = 4

    private func bindingRow(_ row: ShortcutEditor.Row, model: ShortcutEditor, scroller: ScrollViewProxy) -> some View {
        // Prefix sequences do nothing while the prefix is off; editing keeps them in the file.
        let shown = row.sequences.filter { row.window == nil || $0.count == 1 || prefixEnabled }
        return LabeledContent {
            HStack(spacing: 0) {
                VStack(alignment: .trailing, spacing: 4) {
                    ForEach(shown, id: \.self) { sequence in
                        let conflicts = row.conflicts.filter { $0.keys == sequence }
                        HStack(spacing: Self.fieldSpacing) {
                            if !conflicts.isEmpty {
                                ConflictMark(help: "Also used by " + conflicts.map(\.name).joined(separator: ", "))
                            }
                            field(row, sequence, model)
                            Button("Remove Shortcut", systemImage: "minus") { change(row, sequence, to: nil, model) }
                                .disabled(row.isPrefix)
                                .opacity(row.isPrefix ? 0 : 1)
                                .help("Remove Shortcut")
                        }
                    }
                    if shown.isEmpty || recording == Recording(id: row.id, replacing: nil) {
                        field(row, nil, model).padding(.trailing, IconButtonLabelStyle.size + Self.fieldSpacing)
                    }
                }
                Button("Add Shortcut", systemImage: "plus") { start(Recording(id: row.id, replacing: nil)) }
                    .disabled(row.isPrefix || shown.isEmpty)
                    .opacity(row.isPrefix || shown.isEmpty ? 0 : 1)
                    .help("Add Shortcut")
                let edited = row.id.overridden(in: services.shortcutFile)
                Button("Reset Shortcut", systemImage: "arrow.counterclockwise") {
                    save { row.id.set(nil, in: &$0) }
                }
                .help("Reset Shortcut")
                .disabled(!edited)
                .opacity(edited ? 1 : 0)
            }
            .labelStyle(.iconButton)
            .buttonStyle(.borderless)
            .disabled(readOnly)
        } label: {
            Text(row.title)
            ForEach(row.conflicts.filter { shown.contains($0.keys) }, id: \.self) { conflict in
                // An inline link keeps the label font and wraps with the sentence; each line handles its own link.
                Text(Self.line(for: conflict))
                    .environment(\.openURL, OpenURLAction { _ in
                        reveal(conflict.other, with: scroller)
                        return .handled
                    })
                    .help("Show \(conflict.name)")
            }
            if recording?.id == row.id {
                if let refusal { Text(refusal).foregroundStyle(.orange) }
                else if pendingPrefix != nil { Text("Press the second key") }
                else { Text("Press Esc to cancel") }
            }
        }
    }

    private static func line(for conflict: ShortcutEditor.Conflict) -> AttributedString {
        var text = AttributedString("\(ChatKeysSettings.keys(conflict.keys)) also used by ")
        text.foregroundColor = .orange
        var name = AttributedString(conflict.name)
        name.link = URL(string: "flock:shortcut")
        return text + name
    }

    private func field(_ row: ShortcutEditor.Row, _ keys: [KeyChord]?, _ model: ShortcutEditor) -> some View {
        let target = Recording(id: row.id, replacing: keys)
        return KeyRecorderField(
            sequence: keys, isEditable: !readOnly, isRecording: recording == target, onStart: { start(target) }
        ) { input in
            guard recording == target, !readOnly else { return }
            switch input {
            case .cancel: stop()
            case .remove:
                if keys != nil && !row.isPrefix { change(row, keys, to: nil, model) } else { stop() }
            case let .chord(key):
                if row.window != nil, !row.isPrefix, pendingPrefix == nil, key == model.prefix {
                    pendingPrefix = key
                    refusal = nil
                    return
                }
                let sequence = pendingPrefix.map { [$0, key] } ?? [key]
                pendingPrefix = nil
                refusal = model.refusal(sequence, for: row)
                if refusal == nil { change(row, keys, to: sequence, model) }
            }
        }
    }

    private func start(_ target: Recording) {
        stop()
        recording = target
    }

    private func stop() {
        recording = nil
        pendingPrefix = nil
        refusal = nil
    }

    private func change(_ row: ShortcutEditor.Row, _ keys: [KeyChord]?, to new: [KeyChord]?, _ model: ShortcutEditor) {
        let values = model.encoded(row.changing(keys, to: new), for: row)
        save { row.id.set(values, in: &$0) }
    }

    private func save(_ update: @escaping @Sendable (inout FlockShortcutFile) -> Void) {
        stop()
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do { try await shortcuts.store.update(update) }
            catch { message = error.localizedDescription }
        }
    }

    private func importHerdr() {
        stop()
        busy = true
        Task {
            defer { busy = false }
            do {
                let count = try await shortcuts.importHerdr(from: FileKeymapSource().configURL)
                message = count == 0 ? "Herdr config.toml changes no shortcuts." : "Imported \(count) shortcuts from Herdr."
            } catch {
                message = "Couldn’t import from Herdr: \(error.localizedDescription)"
            }
        }
    }

    private func importKeys(_ kind: AgentKind) {
        guard let agent = services.agents.integration(for: kind), let settings = agent.chatKeySettings else { return }
        stop()
        busy = true
        Task {
            defer { busy = false }
            do {
                let count = try await shortcuts.importKeys(from: kind, settings: settings)
                message = "Imported from \(agent.displayName)." + (count == 0 ? "" : " Skipped \(count) scrolling shortcuts reserved for typing or menus.")
            } catch {
                message = error.localizedDescription
            }
        }
    }
}

extension AppServices {
    func shortcutEditor(prefixEnabled: Bool) -> ShortcutEditor {
        ShortcutEditor(
            file: shortcutFile, prefixEnabled: prefixEnabled,
            agents: agents.kinds.compactMap { kind in
                guard let keys = agentShortcuts[kind], let agent = agents.integration(for: kind) else { return nil }
                return (kind, agent.displayName, keys)
            }
        )
    }
}
