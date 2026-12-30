import FlockKit
import HerdrKit
import HerdrViewUI
import ShellKit
import SwiftUI
import UniformTypeIdentifiers

extension SessionDraft {
    convenience init(directory: String?) {
        self.init(initialDirectory: WorkspacePath(directory: directory)?.hint ?? "~")
    }
}

struct WorkspaceLanding: View {
    let scene: FlockScene
    let workspace: WorkspaceID
    let shortcuts: Bool
    let selectWorkspace: @MainActor (WorkspaceID) -> Void
    let finish: (@MainActor (PaneID?) -> Void)?

    var body: some View {
        if let space = scene.sessionStore.catalog.openWorkspaces.first(where: { $0.id == workspace.rawValue }) {
            SessionLauncher(scene: scene, space: space, shortcuts: shortcuts,
                            selectWorkspace: selectWorkspace, finish: finish, draft: scene.drafts[workspace])
        }
    }
}

private enum LauncherStyle {
    static let width: CGFloat = 460
    static let section: CGFloat = 20
    static let group: CGFloat = 14
    static let inset: CGFloat = 8
    static let labelGap: CGFloat = 6
    static let rowHeight: CGFloat = 44
    static let rowGap: CGFloat = 12
    static let iconWidth: CGFloat = 24
    static let row = RoundedRectangle(cornerRadius: 14)
    static let field = RoundedRectangle(cornerRadius: 8)
    static let selection = Color.accentColor.opacity(0.15)
    static let outline = Color.accentColor.opacity(0.6)
    static let hintGap: CGFloat = 5
    static let disabled = 0.55
}

private extension View {
    func launcherField() -> some View {
        self
            .textFieldStyle(.plain)
            .labelsHidden()
            .foregroundStyle(.primary)
            .padding(LauncherStyle.inset)
            .background(.fill.quaternary, in: LauncherStyle.field)
    }
}

private struct SessionLauncher: View {
    let scene: FlockScene
    let space: Catalog.Workspace
    let shortcuts: Bool
    let selectWorkspace: @MainActor (WorkspaceID) -> Void
    let finish: (@MainActor (PaneID?) -> Void)?
    let draft: SessionDraft?
    @State private var landing: SessionDraft?
    @State private var browsing = false
    @State private var addingFolders = false
    @State private var optionsExpanded = false
    @State private var roles = [SessionRole]()
    @State private var roleIssues = [String]()
    @State private var loadingRoles = false
    @State private var showingWorkspaces = false
    private enum Focus { case choices, resume, directory }
    @FocusState private var focus: Focus?

    private var completion: DirectoryCompletion { DirectoryCompletion(workspace: space.directory) }

    var body: some View {
        ScrollView {
            if let draft = draft ?? landing {
                let request = shortcuts && !browsing && !addingFolders && draft.launching == nil ? draft.focusRequest : nil
                form(draft)
                    .disabled(draft.launching != nil)
                    .onChange(of: draft.launch) { _, _ in
                        let workspace = WorkspaceID(rawValue: space.id)
                        draft.switchedAway = false
                        if finish == nil, scene.drafts[workspace] == nil { scene.drafts[workspace] = draft }
                    }
                    .padding(LauncherStyle.section)
                    .frame(maxWidth: LauncherStyle.width)
                    .frame(maxWidth: .infinity)
                    .defaultFocus($focus, request == nil ? nil : .choices)
                    .task(id: request) {
                        guard request != nil else {
                            focus = nil
                            return
                        }
                        // The first update can precede window attachment or the sidebar finishing selection.
                        await Task.yield()
                        guard !Task.isCancelled, focus == nil else { return }
                        focus = .choices
                    }
                    .onExitCommand {
                        guard shortcuts, draft.launching == nil else { return }
                        if focus == .resume || focus == .directory {
                            focus = .choices
                        } else if finish != nil {
                            close(nil)
                        }
                    }
                    .fileImporter(isPresented: $browsing, allowedContentTypes: [.folder]) { result in
                        do { draft.launch.directory = completion.workspacePath(try result.get().path) }
                        catch { scene.sessionStore.actionError = error.localizedDescription }
                    }
            }
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .onAppear {
            if draft == nil && landing == nil { landing = SessionDraft(directory: space.directory) }
        }
    }

    private func form(_ draft: SessionDraft) -> some View {
        let resume = draft.launch.resumeID != nil
        return VStack(alignment: .leading, spacing: LauncherStyle.section) {
            VStack(alignment: .leading, spacing: LauncherStyle.labelGap) {
                Button { showingWorkspaces = true } label: {
                    HStack(spacing: LauncherStyle.inset) {
                        HStack(spacing: LauncherStyle.hintGap) {
                            Image(systemName: "folder").accessibilityHidden(true)
                            Text(space.name).lineLimit(1).truncationMode(.middle)
                        }
                        .foregroundStyle(.secondary)
                        if shortcuts && focus == .choices { key("W").fixedSize() }
                    }
                }
                .buttonStyle(HoverButtonStyle())
                .padding(.leading, -HoverButtonStyle.inset)
                .popupMenu(isPresented: $showingWorkspaces) {
                    let workspaces = scene.sessionStore.catalog.openWorkspaces
                    return workspaces.map { destination in
                        let duplicate = workspaces.contains { $0.id != destination.id && $0.name == destination.name }
                        let path = WorkspacePath(directory: destination.directory)?.hint ?? "~"
                        let title = duplicate ? "\(destination.name) (\(path))" : destination.name
                        return ClosureMenuItem(title, checked: destination.id == space.id) {
                            guard destination.id != space.id else { return }
                            draft.switchedAway = true
                            selectWorkspace(WorkspaceID(rawValue: destination.id))
                        }
                    }
                }
                .help("Switch workspace")
                Text(resume ? "Resume Session" : "New Session").font(.title2.bold())
            }
            choices(draft)
            resumeField(draft)
            directoryField(draft)
            if !resume || draft.launch.hasOptions { sessionOptions(draft) }
            hints(draft)
        }
    }

    private func choices(_ draft: SessionDraft) -> some View {
        VStack(spacing: LauncherStyle.inset) {
            ForEach(Array(SessionLaunch.providers.enumerated()), id: \.element) { index, provider in
                let selected = provider == draft.launch.selected
                let enabled = draft.launch.canStart(provider)
                Button { start(provider, draft) } label: {
                    HStack(spacing: LauncherStyle.rowGap) {
                        Image(systemName: provider.symbol)
                            .font(.title3.weight(.medium))
                            .frame(width: LauncherStyle.iconWidth)
                            .foregroundStyle(selected ? Color.accentColor : .primary)
                            .accessibilityHidden(true)
                        Text(provider.name).font(.headline)
                        Spacer(minLength: 0)
                        if draft.launching == provider {
                            ProgressView().controlSize(.small)
                        } else if selected && enabled {
                            Image(systemName: "return").imageScale(.small).foregroundStyle(.secondary)
                        }
                        if focus == .choices { key(String(index + 1)) }
                    }
                    .padding(.horizontal, LauncherStyle.group)
                    .frame(minHeight: LauncherStyle.rowHeight)
                    .contentShape(LauncherStyle.row)
                    .background(selected ? LauncherStyle.selection : .clear, in: LauncherStyle.row)
                    .glassEffect(.regular.interactive(), in: LauncherStyle.row)
                    .overlay {
                        if selected { LauncherStyle.row.strokeBorder(LauncherStyle.outline) }
                    }
                }
                .buttonStyle(.plain)
                .disabled(!enabled)
                .opacity(enabled ? 1 : LauncherStyle.disabled)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focus, equals: .choices)
        .onKeyPress { press in
            guard shortcuts, focus == .choices, press.modifiers.intersection([.command, .control, .option]).isEmpty
            else { return .ignored }
            switch press.key {
            case .upArrow: draft.launch.move(-1)
            case .downArrow: draft.launch.move(1)
            case .return: start(draft.launch.selected, draft)
            case "w": showingWorkspaces = true
            case "r": focus = .resume
            case "d": focus = .directory
            case .tab: focus = press.modifiers.contains(.shift) ? .directory : .resume
            default:
                guard let number = Int(press.characters), (1...SessionLaunch.providers.count).contains(number)
                else { return .ignored }
                start(SessionLaunch.providers[number - 1], draft)
            }
            return .handled
        }
    }

    private func resumeField(_ draft: SessionDraft) -> some View {
        @Bindable var draft = draft
        let resume = draft.launch.resumeID != nil
        return VStack(alignment: .leading, spacing: LauncherStyle.labelGap) {
            HStack { Text("Resume ID"); Spacer(); key("R") }.font(.subheadline.weight(.medium))
            TextField("Resume ID", text: $draft.launch.resume, prompt: Text("Optional"))
                .launcherField()
                .focused($focus, equals: .resume)
                .onKeyPress(keys: [.tab]) { press in
                    focus = press.modifiers.contains(.shift) ? .choices : .directory
                    return .handled
                }
                .onSubmit { start(draft.launch.selected, draft) }
            if resume {
                Text("Disconnect the previous client before resuming.")
                    .font(.caption)
            }
        }
        .foregroundStyle(focus == .resume || resume ? .primary : .secondary)
    }

    private func directoryField(_ draft: SessionDraft) -> some View {
        @Bindable var draft = draft
        return VStack(alignment: .leading, spacing: LauncherStyle.labelGap) {
            HStack {
                Text("Directory")
                Spacer()
                Button("Choose Folder…", systemImage: "folder") { browsing = true }
                    .inlineIconButton().buttonStyle(.borderless).help("Choose folder")
                key("D")
            }
            .font(.subheadline.weight(.medium))
            DirectoryInput(path: $draft.launch.directory, completion: completion, bordered: false) {
                start(draft.launch.selected, draft)
            }
            .launcherField()
            .focused($focus, equals: .directory)
        }
        .foregroundStyle(focus == .directory ? .primary : .secondary)
    }

    private func rolePicker(_ draft: SessionDraft) -> some View {
        let directory = completion.resolve(draft.launch.directory).path
        let selected = draft.launch.role
        return VStack(alignment: .leading, spacing: 4) {
            LabeledContent("Agent Role") {
                Menu {
                    Button { draft.launch.role = nil } label: {
                        if selected == nil { Label("Default", systemImage: "checkmark") }
                        else { Text("Default") }
                    }
                    ForEach([Provider.claude, .antigravity], id: \.self) { provider in
                        let options = roles.filter { $0.provider == provider }
                        if !options.isEmpty {
                            Section(provider.name) {
                                ForEach(options, id: \.self) { role in
                                    Button { draft.launch.role = role } label: {
                                        if selected == role { Label(role.name, systemImage: "checkmark") }
                                        else { Text(role.name) }
                                    }
                                    .disabled(provider == .antigravity && draft.launch.newWorktree)
                                }
                            }
                        }
                    }
                    if loadingRoles { Text("Loading roles…") }
                    else if roles.isEmpty && roleIssues.isEmpty { Text("No custom roles found") }
                } label: {
                    Text(selected.map { "\($0.provider.name) · \($0.name)" } ?? "Default").lineLimit(1)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            if let issue = roleIssues.first { Text(issue).foregroundStyle(.secondary).font(.caption) }
        }
        .task(id: optionsExpanded ? directory : nil) {
            guard optionsExpanded else { return }
            roles = []
            roleIssues = []
            loadingRoles = true
            defer { if !Task.isCancelled { loadingRoles = false } }
            do {
                try await Task.sleep(for: .milliseconds(250))
                let claude = await SessionRole.claude(directory: directory)
                try Task.checkCancellation()
                roles = claude.roles
                roleIssues = claude.issues
                guard (try? AgentCLI.executable(.antigravity)) != nil else { return }
                let other = try await SessionRole.antigravity(directory: directory)
                try Task.checkCancellation()
                roles += other
            } catch {
                if !Task.isCancelled { roleIssues.append(error.localizedDescription) }
            }
        }
    }

    private func sessionOptions(_ draft: SessionDraft) -> some View {
        @Bindable var draft = draft
        return DisclosureGroup(isExpanded: $optionsExpanded) {
            VStack(alignment: .leading, spacing: LauncherStyle.inset) {
                rolePicker(draft)
                Toggle("Start Claude Code in a new worktree", isOn: $draft.launch.newWorktree)
                    .disabled(draft.launch.role?.provider == .antigravity)
                ForEach(draft.launch.additionalDirectories, id: \.self) { path in
                    HStack {
                        Label(completion.workspacePath(path), systemImage: "folder")
                            .lineLimit(1).truncationMode(.middle).help(path)
                        Spacer()
                        Button("Remove Folder", systemImage: "minus.circle") {
                            draft.launch.additionalDirectories.removeAll { $0 == path }
                        }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("Remove \(path)")
                    }
                }
                Button("Add Folders…", systemImage: "folder.badge.plus") { addingFolders = true }
                    .fileImporter(isPresented: $addingFolders, allowedContentTypes: [.folder], allowsMultipleSelection: true) { result in
                        do {
                            for url in try result.get() {
                                let path = url.resolvingSymlinksInPath().path
                                if !draft.launch.additionalDirectories.contains(path) {
                                    draft.launch.additionalDirectories.append(path)
                                }
                            }
                        } catch { scene.sessionStore.actionError = error.localizedDescription }
                    }
                Text("The agent can access additional folders under its normal permissions.")
                    .font(.caption).foregroundStyle(.secondary)
                if draft.launch.resumeID != nil {
                    Text("Clear the resume ID or remove the session options to continue.")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            .padding(.top, LauncherStyle.labelGap)
        } label: {
            HStack {
                Text("Session Options").fontWeight(.medium)
                if !optionsExpanded {
                    if let role = draft.launch.role { Text(role.name).lineLimit(1).foregroundStyle(.secondary) }
                    if draft.launch.newWorktree { Text("Claude worktree").foregroundStyle(.secondary) }
                    if !draft.launch.additionalDirectories.isEmpty {
                        Text("+\(draft.launch.additionalDirectories.count)").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .font(.subheadline)
        .onChange(of: draft.launch.resumeID != nil) { _, resume in
            if resume && draft.launch.hasOptions { optionsExpanded = true }
        }
    }

    private func hints(_ draft: SessionDraft) -> some View {
        let editing = focus == .directory || focus == .resume
        return HStack(spacing: LauncherStyle.hintGap) {
            if focus == .directory {
                key("tab"); Text("complete")
                Spacer()
                key("→"); Text("accept")
            } else if editing {
                key("tab"); Text("next field")
            } else {
                key("↑↓"); Text("select")
            }
            if draft.launch.canStart(draft.launch.selected) {
                Spacer()
                key("↵"); Text(draft.launch.resumeID == nil ? "start" : "resume")
            }
            if editing {
                Spacer()
                key("esc"); Text("back")
            } else if finish != nil {
                Spacer()
                Button { close(nil) } label: { HStack { key("esc"); Text("cancel") } }
                    .buttonStyle(.plain)
            }
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    private func key(_ label: String) -> some View {
        Text(label).font(.caption.monospacedDigit().weight(.medium)).foregroundStyle(.secondary)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
    }

    private func close(_ pane: PaneID?) {
        scene.drafts.removeValue(forKey: WorkspaceID(rawValue: space.id))
        finish?(pane)
    }

    private func start(_ provider: Provider, _ draft: SessionDraft) {
        let launch = draft.launch
        guard draft.launching == nil, launch.canStart(provider) else { return }
        Task {
            await scene.signIn.attempt {
                guard draft.launching == nil else { return }
                draft.launching = provider
                defer { draft.launching = nil }
                let id = try await scene.sessionStore.execute(.create(
                    workspace: space.id, name: provider.name, provider: provider,
                    directory: completion.resolve(launch.directory).path, resume: launch.resumeID,
                    additionalDirectories: launch.additionalDirectories, newWorktree: launch.newWorktree,
                    agentRole: launch.role?.name
                ))
                if let id { close(PaneID(rawValue: id)) }
            } failed: { scene.sessionStore.actionError = $0.localizedDescription }
        }
    }
}
