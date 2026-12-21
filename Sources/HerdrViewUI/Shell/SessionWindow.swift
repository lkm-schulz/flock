import HerdrKit
import ShellKit
import SwiftUI

@MainActor
package protocol SessionWindow: AnyObject {
    func searchMessages(_ query: String, workspace: String?, limit: Int) async throws -> [MessageHit]
    func controls(layout: Binding<SplitLayout>, collapsedWorkspaces: Binding<Set<WorkspaceID>>, token: UUID?) -> AnyView
    func workspaceDirectory(_ workspace: WorkspaceID) -> String?
    func landing(_ workspace: WorkspaceID, shortcuts: Bool,
                 selectWorkspace: @escaping @MainActor (WorkspaceID) -> Void,
                 finish: (@MainActor (PaneID?) -> Void)?) -> AnyView
    func sidebarFooter() -> AnyView
    func sessionDirectory(_ pane: PaneID) async throws -> String
    func sessionMenu(_ pane: PaneID, archiveShortcut: KeyboardShortcut?) -> AnyView
    func terminal(_ pane: PaneID, control: Bool, attended: Bool) -> AnyView
    func edit(_ pane: PaneID, from view: NSView)
    func beginDraft(_ workspace: WorkspaceID, useWorkspaceDirectory: Bool)
    func draftDirectory(_ workspace: WorkspaceID, focused: Bool) -> String?
    var canReopenSession: Bool { get }
    func reopenSession()
    func previewArchive(_ hit: MessageHit, restored: @escaping @MainActor () -> Void)
    func createWorkspace(directory: String?)
    func moveSession(_ pane: PaneID, to workspace: WorkspaceID, before next: PaneID?)
    func refreshSessions() async throws
}
