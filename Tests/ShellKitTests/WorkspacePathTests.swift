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
        let path = try #require(WorkspacePath(directory: home + "/Code/trc/repos/infra/umbra"))
        #expect(path.compactHints == [
            "~/Code/trc/repos/infra/umbra", "~/C/trc/repos/infra/umbra",
            "~/C/t/repos/infra/umbra", "~/C/t/r/infra/umbra", "~/C/t/r/i/umbra",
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
