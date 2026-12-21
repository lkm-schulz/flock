import AgentKit
import KeymapKit
import ShellKit
import SwiftUI

/// The chat keymap (`AppServices.chatKeymap`): bindings per chat action with a single-chord recorder, problems with the
/// file, and per agent harness with matching key settings (`AgentIntegration.chatKeySettings`) an import and a confirmed
/// write.
struct ChatKeysSettings: View {
    /// The binding the recorder edits: `replacing` names the recorded binding, nil adds one.
    struct RecordingTarget: Hashable {
        var action: ChatKeyAction
        var replacing: [KeyChord]?
    }

    @Environment(AppServices.self) private var services
    @AppStorage(PreferenceKey.herdrPrefixEnabled) private var prefixEnabled = true
    @State private var recording: RecordingTarget?
    /// Why the last chord pressed while recording was refused.
    @State private var refusal: String?
    @State private var saveError: String?

    /// `recording` and `refusal` start the view mid-recording, for ChatHarness.
    init(recording: RecordingTarget? = nil, refusal: String? = nil) {
        _recording = State(initialValue: recording)
        _refusal = State(initialValue: refusal)
    }

    var body: some View {
        Form {
            Section {
                ForEach(ChatKeyAction.allCases, id: \.self) { action in
                    row(action)
                }
            } header: {
                Text("Bindings")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(problems, id: \.self) { problem in
                        Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                    HStack(alignment: .firstTextBaseline) {
                        Text(footer).foregroundStyle(.secondary)
                        Spacer()
                        Button("Restore Defaults") { save(.defaults, actions: ChatKeyAction.allCases) }
                            .disabled(!editable || ChatKeyAction.allCases.allSatisfy(keymap.isDefault))
                    }
                }
                .font(.caption)
                .textSelection(.enabled)
            }
            ForEach(harnesses, id: \.kind) { harness in
                HarnessKeysSection(kind: harness.kind, name: harness.name, settings: harness.settings, channel: services.channel)
            }
        }
        .formStyle(.grouped)
    }

    private var keymap: ChatKeymap { services.chatKeymap }
    private var editable: Bool { services.chatKeymaps != nil }
    private var bindings: ShellKeyBindings {
        ShellKeyBindings(keymap: services.keymap ?? .herdrDefaults, prefixEnabled: prefixEnabled, nativeSessions: services.makeSessionWindow != nil)
    }

    private func row(_ action: ChatKeyAction) -> some View {
        let sequences = keymap.sequences(for: action)
        let herdr = bindings
        let conflicts = Dictionary(uniqueKeysWithValues: sequences.map { sequence in
            (sequence, ChatKeyConflict.conflicts(of: sequence, for: action, in: keymap, bindings: herdr))
        })
        let notes = sequences.flatMap { sequence in conflicts[sequence, default: []].map { $0.message(for: sequence) } }
            + sequences.filter { $0.count > 1 }.map { "\(Self.keys($0)) is a key sequence; change it in chat-keys.json." }
        return LabeledContent {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .trailing, spacing: 6) {
                    ForEach(sequences, id: \.self) { sequence in
                        HStack(spacing: 6) {
                            if !conflicts[sequence, default: []].isEmpty {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .symbolRenderingMode(.multicolor)
                                    .help(conflicts[sequence, default: []].map { $0.message(for: sequence) }.joined(separator: "\n"))
                            }
                            field(action, sequence: sequence)
                            removeButton { save(keymap.removing(sequence, from: action), actions: [action]) }
                        }
                    }
                    if recording == RecordingTarget(action: action) {
                        HStack(spacing: 6) {
                            field(action, sequence: nil)
                            removeButton { stopRecording() }
                        }
                    } else if sequences.isEmpty {
                        Text("None").foregroundStyle(.tertiary)
                    }
                }
                HStack(spacing: 6) {
                    Button("Restore Default", systemImage: "arrow.uturn.backward") {
                        save(keymap.restoringDefault(for: action), actions: [action])
                    }
                    .help("Restore Default")
                    .opacity(keymap.isDefault(action) ? 0 : 1)
                    .disabled(keymap.isDefault(action))
                    Button("Add Binding", systemImage: "plus") { start(RecordingTarget(action: action)) }
                        .help("Add Binding")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .disabled(!editable)
            }
        } label: {
            Text(action.title)
            ForEach(notes, id: \.self) { Text($0) }
            if recording?.action == action, let refusal { Text(refusal).foregroundStyle(.orange) }
        }
    }

    private func field(_ action: ChatKeyAction, sequence: [KeyChord]?) -> some View {
        let target = RecordingTarget(action: action, replacing: sequence)
        return KeyRecorderField(
            sequence: sequence, isEditable: editable && (sequence?.count ?? 1) == 1, isRecording: recording == target,
            onStart: { start(target) }, onInput: { input($0, for: target) }
        )
    }

    private func removeButton(_ action: @escaping () -> Void) -> some View {
        Button("Remove Binding", systemImage: "minus", action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Remove Binding")
            .disabled(!editable)
    }

    private func start(_ target: RecordingTarget) {
        recording = target
        refusal = nil
    }

    private func stopRecording() {
        recording = nil
        refusal = nil
    }

    private func input(_ input: ChatKeyRecording.Input, for target: RecordingTarget) {
        guard recording == target else { return }
        switch input {
        case .cancel:
            stopRecording()
        case .remove:
            if let sequence = target.replacing { save(keymap.removing(sequence, from: target.action), actions: [target.action]) }
            stopRecording()
        case let .chord(chord):
            do {
                let edited = try keymap.recording(chord, for: target.action, replacing: target.replacing)
                save(edited, actions: [target.action])
                stopRecording()
            } catch {
                refusal = error.message
            }
        }
    }

    private func save(_ edited: ChatKeymap, actions: [ChatKeyAction]) {
        Task {
            do {
                try await services.saveChatKeys(edited, actions: actions)
                saveError = nil
            } catch {
                saveError = error.localizedDescription
            }
        }
    }

    private var problems: [String] {
        [services.errors["Chat Keys"], saveError].compactMap { $0 } + keymap.issues.map(\.message)
    }

    private var footer: String {
        let file = services.chatKeymaps.map { " Key sequences: \(($0.path as NSString).abbreviatingWithTildeInPath)." } ?? ""
        return "Click a binding and press a key. Delete removes the binding. Escape cancels. Window shortcuts take precedence.\(file)"
    }

    private var harnesses: [(kind: AgentKind, name: String, settings: any ChatKeySettings)] {
        services.agents.kinds.compactMap { kind in
            guard let integration = services.agents.integration(for: kind), let settings = integration.chatKeySettings else {
                return nil
            }
            return (kind, integration.displayName, settings)
        }
    }

    static func keys(_ sequence: [KeyChord]) -> String {
        sequence.map { MacKeyEquivalent($0).settingsDescription }.joined(separator: ", ")
    }
}

private struct HarnessKeysSection: View {
    @Environment(AppServices.self) private var services
    let kind: AgentKind
    let name: String
    let settings: any ChatKeySettings
    let channel: AppChannel
    @State private var confirmingWrite = false
    @State private var running = false
    @State private var result: Result<String, Error>?

    var body: some View {
        Section {
            HStack {
                Button("Import from \(name)") { run { try await importKeys() } }
                Button("Write to \(name)…") { confirmingWrite = true }
                    .disabled(channel == .dev)
                if running { ProgressView().controlSize(.small) }
            }
            .disabled(running)
            if channel == .dev {
                Text("Development builds don’t change \(name) config; every \(name) session reads it. Write from the release build.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            switch result {
            case let .success(message):
                Text(message).font(.callout).textSelection(.enabled)
            case let .failure(error):
                Label(error.localizedDescription, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange).textSelection(.enabled)
            case nil:
                EmptyView()
            }
        } header: {
            Text(name)
        } footer: {
            Text(footer).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
        .confirmationDialog("Write chat keys to \(settings.configPath)?", isPresented: $confirmingWrite) {
            Button("Write") { run { try await writeKeys() } }
        } message: {
            Text("Changes only the \(name) entries of these actions and keeps one backup of the file. \(name) applies the keys outside the chat too.")
        }
    }

    /// Which keys the buttons cover; the other chat actions are named. A harness may bind one of them without the app
    /// syncing it (Claude Code `chat:sendNow`, whose Ctrl+X chord would shadow other agent chords in the chat).
    private var footer: String {
        let uncovered = ChatKeyAction.allCases.filter { !settings.actions.contains($0) }.map(\.title)
        let names = ListFormatter.localizedString(byJoining: uncovered)
        let gap = uncovered.isEmpty ? "" : " \(names) \(uncovered.count == 1 ? "isn't" : "aren't") synced with \(name)."
        return "Imports and writes the scroll keys in \(settings.configPath).\(gap)"
    }

    private func run(_ body: @escaping () async throws -> String) {
        running = true
        Task {
            do {
                result = .success(try await body())
            } catch {
                result = .failure(error)
            }
            running = false
        }
    }

    private func importKeys() async throws -> String {
        let skipped = try await services.importChatKeys(from: kind)
        return "Imported from \(name)." + Self.list(skipped, reason: "Left out (they edit the prompt)")
    }

    private func writeKeys() async throws -> String {
        let (changed, skipped) = try await services.writeChatKeys(to: kind)
        let status = changed ? "Written to \(settings.configPath)." : "\(settings.configPath) already matches."
        return status + Self.list(skipped, reason: "Left out (\(name) can’t bind them)")
    }

    private static func list(_ skipped: [ChatKeySync.Skipped], reason: String) -> String {
        guard !skipped.isEmpty else { return "" }
        let items = skipped.map { "\(ChatKeysSettings.keys($0.sequence)) (\($0.action.title))" }
        return "\n\(reason): \(items.joined(separator: ", "))."
    }
}
