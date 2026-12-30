import FlockKit
import Foundation
import HerdrKit
import HerdrViewUI

struct FlockCommands: ShellSessionCommands {
    let sessionStore: SessionCatalogStore

    func markSeen(pane: PaneID) async throws {
        try await sessionStore.execute(.seen(pane.rawValue))
    }

    func createWorkspace(cwd: String?, label: String?, focus: Bool) async throws -> CreatedWorkspace {
        let directory = cwd ?? FileManager.default.homeDirectoryForCurrentUser.path
        let folder = URL(filePath: directory).lastPathComponent
        let name = label ?? (folder.isEmpty ? "Workspace" : folder)
        guard let id = try await sessionStore.execute(.workspace(name: name, directory: directory)) else {
            throw ShellCommandError("Couldn't open workspace: missing workspace ID")
        }
        let workspace = WorkspaceID(rawValue: id)
        let created = try await createTab(in: workspace, cwd: directory, label: nil, focus: focus)
        return CreatedWorkspace(workspace: workspace, tab: created.tab, rootPane: created.rootPane)
    }

    func renameWorkspace(_ workspace: WorkspaceID, to label: String) async throws {
        try await sessionStore.execute(.rename(id: workspace.rawValue, name: label))
    }

    func closeWorkspace(_ workspace: WorkspaceID) async throws {
        try await sessionStore.execute(.setClosed(workspace: workspace.rawValue, closed: true))
    }

    func moveWorkspace(_ workspace: WorkspaceID, to insertIndex: Int) async throws {
        try await sessionStore.execute(.reorder(id: workspace.rawValue, index: insertIndex))
    }

    func createTab(in workspace: WorkspaceID, cwd: String?, label: String?, focus: Bool) async throws -> CreatedTab {
        let space = await sessionStore.catalog.openWorkspaces.first { $0.id == workspace.rawValue }
        guard let space else { throw ShellCommandError("Couldn't open terminal: workspace closed") }
        let directory = cwd ?? space.directory ?? FileManager.default.homeDirectoryForCurrentUser.path
        guard let id = try await sessionStore.execute(.create(
            workspace: space.id, name: label ?? Provider.terminal.name, provider: .terminal, directory: directory, resume: nil
        )) else { throw ShellCommandError("Couldn't open terminal: missing session ID") }
        return CreatedTab(tab: TabID(rawValue: id), rootPane: PaneID(rawValue: id))
    }

    func renameTab(_ tab: TabID, to label: String) async throws {
        try await sessionStore.execute(.rename(id: tab.rawValue, name: label))
    }

    func closeTab(_ tab: TabID) async throws {
        try await sessionStore.execute(.archive(tab.rawValue))
    }

    func moveTab(_ tab: TabID, to insertIndex: Int) async throws {
        try await sessionStore.execute(.reorder(id: tab.rawValue, index: insertIndex))
    }

    func renamePane(_ pane: PaneID, to label: String?) async throws {
        let kind = await sessionStore.catalog.session(pane.rawValue)?.provider.flatMap(Provider.init(rawValue:)) ?? .terminal
        try await sessionStore.execute(.rename(id: pane.rawValue, name: label ?? kind.name))
    }

    func closePane(_ pane: PaneID) async throws {
        try await sessionStore.execute(.archive(pane.rawValue))
    }

    func sendKeys(_ keys: [PaneKey], to pane: PaneID) async throws {
        guard keys == [.ctrlC] || keys == [.escape] else {
            throw ShellCommandError("Couldn't send keys: this session doesn't support the shortcut")
        }
        try await sessionStore.execute(.interrupt(pane.rawValue))
    }
}
