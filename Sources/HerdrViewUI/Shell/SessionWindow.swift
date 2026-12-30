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
    func sessionPreview(_ pane: PaneID) -> AnyView
    func sidebarFooter() -> AnyView
    func sessionDirectory(_ pane: PaneID) async throws -> String
    func sessionMenu(_ pane: PaneID, bindings: ShellKeyBindings?) -> AnyView
    func canGenerateTitle(_ pane: PaneID) -> Bool
    func generateTitle(_ pane: PaneID)
    func sessionID(_ pane: PaneID) -> String?
    func copySessionID(_ pane: PaneID)
    /// View shown instead of a session that cannot start yet. The default button of the view is active while `focused`.
    func launchBlocked(_ pane: PaneID, focused: Bool) -> AnyView?
    func terminal(_ pane: PaneID, control: Bool, attended: Bool) -> AnyView
    func edit(_ pane: PaneID, from anchor: SessionTitleAnchor, rename: Bool, details: @escaping @MainActor () -> SessionFolderInfo?)
    func beginDraft(_ workspace: WorkspaceID, useWorkspaceDirectory: Bool)
    func draftDirectory(_ workspace: WorkspaceID, focused: Bool) -> String?
    var canReopenSession: Bool { get }
    func reopenSession()
    func previewArchive(_ hit: MessageHit, restored: @escaping @MainActor () -> Void)
    func createWorkspace(directory: String?)
    func moveSession(_ pane: PaneID, to workspace: WorkspaceID, before next: PaneID?)
    /// Archive the selection in one catalog transaction or leave every session open.
    func archiveSessions(_ panes: [PaneID]) async throws
    func refreshSessions() async throws
}
