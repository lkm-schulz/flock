import Foundation
import ShellKit
import Testing

struct WorkspacePathTests {
    @Test func showsFullDirectoryForWorkspacesWithTheSameFolderName() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = try #require(WorkspacePath(directory: home + "/Code/work/api"))
        #expect(path.hint == "~/Code/work/api")
        #expect(path.directory == home + "/Code/work/api")
        #expect(WorkspacePath(directory: home + "/Code/personal/api/")?.hint == "~/Code/personal/api")
    }

    @Test func shortensParentsFromLeftToRight() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = try #require(WorkspacePath(directory: home + "/Code/team/repos/infra/tools"))
        #expect(path.compactHints == [
            "~/Code/team/repos/infra/tools", "~/C/team/repos/infra/tools",
            "~/C/t/repos/infra/tools", "~/C/t/r/infra/tools", "~/C/t/r/i/tools",
        ])
    }

    @Test func preservesRootHiddenInitialsAndSingleCharacters() {
        #expect(WorkspacePath(directory: "/a/.config/👩‍💻team/app")?.compactHints == [
            "/a/.config/👩‍💻team/app", "/a/.c/👩‍💻team/app", "/a/.c/👩‍💻/app",
        ])
        #expect(WorkspacePath(directory: "/")?.compactHints == ["/"])
        #expect(WorkspacePath(directory: "/tmp")?.compactHints == ["/tmp"])
    }

    @Test func preservesAbsolutePathsAndHandlesMissingDirectories() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(WorkspacePath(directory: home + "/Code/herdr-view")?.hint == "~/Code/herdr-view")
        #expect(WorkspacePath(directory: "/Volumes/Work Drive/api")?.hint == "/Volumes/Work Drive/api")
        #expect(WorkspacePath(directory: "/tmp")?.hint == "/tmp")
        #expect(WorkspacePath(directory: "/")?.hint == "/")
        #expect(WorkspacePath(directory: nil) == nil)
        #expect(WorkspacePath(directory: "") == nil)
    }
}
