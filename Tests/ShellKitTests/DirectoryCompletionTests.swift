import Foundation
import ShellKit
import Testing

@Suite struct DirectoryCompletionTests {
    @Test func resolvesAgainstHomeAndUpdatesFolderName() {
        let home = URL(filePath: "/Users/example", directoryHint: .isDirectory)
        let completion = DirectoryCompletion(home: home)
        #expect(completion.resolve("~").path == home.path)
        #expect(completion.resolve("~/").lastPathComponent == "example")
        #expect(completion.resolve("Code/../My Project/").path == "/Users/example/My Project")
        #expect(completion.resolve("/tmp/").path == "/tmp")
        #expect(completion.resolve("~/My Project/").lastPathComponent == "My Project")
    }

    @Test func workspacePathsUseCurrentDirectoryWithoutChangingHome() {
        let home = URL(filePath: "/Users/example", directoryHint: .isDirectory)
        let completion = DirectoryCompletion(home: home, workspace: "/Users/example/Code/app")
        #expect(completion.workspacePath(".") == "~/Code/app")
        #expect(completion.workspacePath("../agent/") == "~/Code/agent/")
        #expect(completion.workspacePath("~/Code") == "~/Code")
        #expect(completion.workspacePath("/tmp/") == "/tmp/")
        #expect(completion.workspacePath("/Users/example2") == "/Users/example2")
        #expect(completion.workspacePath("/") == "/")
    }

    @Test func inlineCompletionPreservesTypedTextAndCycles() throws {
        let input = "~/🐦/my"
        var matches = try #require(DirectoryMatches(input: input, paths: ["~/🐦/My Project/", "~/🐦/my folder/"]))
        #expect(matches.preview == "~/🐦/my Project/")
        #expect(matches.path == "~/🐦/My Project/")
        #expect((matches.preview as NSString).substring(with: matches.selection) == " Project/")
        matches.cycle(-1)
        #expect(matches.preview == "~/🐦/my folder/")
        matches.cycle(1)
        #expect(matches.path == "~/🐦/My Project/")
        #expect(DirectoryMatches(input: input, paths: []) == nil)
    }

    @Test func completesFoldersAndLinksWithLiteralSpaces() throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? files.removeItem(at: home) }
        for path in ["My Project/src", "my folder", ".hidden"] {
            try files.createDirectory(at: home.appending(path: path), withIntermediateDirectories: true)
        }
        try Data().write(to: home.appending(path: "My file"))
        try files.createSymbolicLink(at: home.appending(path: "link"), withDestinationURL: home.appending(path: "My Project"))
        let completion = DirectoryCompletion(home: home)
        let relative = DirectoryCompletion(home: home, workspace: home.appending(path: "My Project").path)
        #expect(relative.suggestions(for: "./s") == ["./src/"])
        #expect(relative.suggestions(for: "../li") == ["../link/"])
        #expect(completion.suggestions(for: "~") == ["~/"])
        #expect(completion.suggestions(for: "~/My") == ["~/My Project/", "~/my folder/"])
        #expect(completion.suggestions(for: "my") == ["my folder/", "My Project/"])
        #expect(completion.suggestions(for: "~/My Project/") == ["~/My Project/src/"])
        #expect(completion.suggestions(for: home.path + "/li") == [home.path + "/link/"])
        #expect(!completion.suggestions(for: "~/").contains("~/.hidden/"))
        #expect(completion.suggestions(for: "~/.h") == ["~/.hidden/"])
        #expect(completion.suggestions(for: "~/missing/").isEmpty)
    }
}
