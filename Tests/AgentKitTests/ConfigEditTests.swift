import AgentKit
import Foundation
import HerdrKit
import Testing

@Suite struct JSONTextTests {
    private func edited(_ text: String, _ change: (inout [String: JSONValue]) -> Void) throws -> String {
        var object = try #require(try JSONValue.parse(Data(text.utf8)).objectValue)
        change(&object)
        return String(decoding: try JSONText.edited(Data(text.utf8), to: .object(object)), as: UTF8.self)
    }

    @Test func replacesOneMemberAndKeepsOtherText() throws {
        let text = """
        {
          "z": 1.0,
          "big": 12345678901234567890,
          "hooks": {"old": true},
          "a": [1, 2]
        }

        """
        let result = try edited(text) { $0["hooks"] = ["new": 1] }
        #expect(result == """
        {
          "z": 1.0,
          "big": 12345678901234567890,
          "hooks": {
            "new": 1
          },
          "a": [1, 2]
        }

        """)
    }

    @Test func editsNestedMemberOnly() throws {
        let text = #"{"statusLine": {"padding": 1.50, "command": "x"}, "n": 1e3}"#
        let result = try edited(text) {
            guard case var .object(line)? = $0["statusLine"] else { return }
            line["command"] = "y"
            $0["statusLine"] = .object(line)
        }
        #expect(result == #"{"statusLine": {"padding": 1.50, "command": "y"}, "n": 1e3}"#)
    }

    @Test func appendsMembersWithSiblingIndentation() throws {
        let text = "{\n    \"b\": 2,\n    \"a\": 1\n}\n"
        let result = try edited(text) { $0["c"] = ["d": true] }
        #expect(result == "{\n    \"b\": 2,\n    \"a\": 1,\n    \"c\": {\n      \"d\": true\n    }\n}\n")
    }

    @Test func fillsEmptyObject() throws {
        #expect(try edited("{}") { $0["k"] = "v" } == "{\n  \"k\": \"v\"\n}")
        #expect(try edited(#"{"s": {}}"#) {
            $0["s"] = ["k": 1]
        } == "{\"s\": {\n  \"k\": 1\n}}")
        #expect(try edited("{\n  \"s\": {}\n}") {
            $0["s"] = ["k": 1]
        } == "{\n  \"s\": {\n    \"k\": 1\n  }\n}")
    }

    @Test func keysWithEscapesAndStringsWithBraces() throws {
        let text = #"{"a\"}": "{[", "b": "x"}"#
        let result = try edited(text) { $0["b"] = "y" }
        #expect(result == #"{"a\"}": "{[", "b": "y"}"#)
    }

    @Test func editsArrayElementsInPlaceAndAppendsWithElementIndent() throws {
        let text = """
        {
          "bindings": [
            {"context": "Chat", "bindings": {"ctrl+g": "chat:externalEditor"}},
            {
              "context": "Scroll",
              "bindings": {
                "alt+k": "scroll:lineUp"
              }
            }
          ]
        }
        """
        let result = try edited(text) {
            guard case var .array(blocks)? = $0["bindings"], case var .object(scroll) = blocks[1],
                  case var .object(entries)? = scroll["bindings"] else { return }
            entries["alt+j"] = "scroll:lineDown"
            scroll["bindings"] = .object(entries)
            blocks[1] = .object(scroll)
            blocks.append(["context": "Task", "bindings": [:]])
            $0["bindings"] = .array(blocks)
        }
        #expect(result == """
        {
          "bindings": [
            {"context": "Chat", "bindings": {"ctrl+g": "chat:externalEditor"}},
            {
              "context": "Scroll",
              "bindings": {
                "alt+k": "scroll:lineUp",
                "alt+j": "scroll:lineDown"
              }
            },
            {
              "bindings": {},
              "context": "Task"
            }
          ]
        }
        """)
        // A shorter array has no element mapping; it gets new text.
        #expect(try edited(#"{"a": [1, 2]}"#) { $0["a"] = [1] } == "{\"a\": [\n  1\n]}")
    }

    @Test func refusesRemovalAndNonObjects() throws {
        #expect(throws: (any Error).self) { try edited(#"{"a": 1, "b": 2}"#) { $0["a"] = nil } }
        #expect(throws: (any Error).self) { try JSONText.edited(Data("[1]".utf8), to: ["a": 1]) }
    }
}

@Suite struct ConfigFileTests {
    let root = FileManager.default.temporaryDirectory.appending(path: "config-file-\(UUID().uuidString)")

    @Test func redoesEditWhenFileChangedMeanwhile() throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "c.json")
        try Data("one".utf8).write(to: file)
        var races = 1
        var seen: [String] = []
        let changed = try ConfigFile.update(file, beforeReplace: {
            if races > 0 {
                races -= 1
                try? Data("two".utf8).write(to: file)
            }
        }) { data in
            let text = String(decoding: data ?? Data(), as: UTF8.self)
            seen.append(text)
            return Data((text + "+").utf8)
        }
        #expect(changed)
        #expect(seen == ["one", "two"])
        #expect(try String(contentsOf: file, encoding: .utf8) == "two+")
        // The backup is the content before the first change and is not overwritten by the retry.
        #expect(try String(contentsOf: URL(filePath: file.path + ConfigFile.backupSuffix), encoding: .utf8) == "one")
    }

    @Test func keepsFirstBackupAcrossRename() throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "c.json")
        let legacy = URL(filePath: file.path + ".herdr-view.bak")
        try Data("original".utf8).write(to: legacy)
        try Data("current".utf8).write(to: file)
        try ConfigFile.update(file) { _ in Data("edited".utf8) }
        #expect(try Data(contentsOf: legacy) == Data("original".utf8))
        #expect(!fm.fileExists(atPath: file.path + ConfigFile.backupSuffix))
    }

    @Test func givesUpWhenFileKeepsChanging() throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "c.json")
        try Data("0".utf8).write(to: file)
        var writes = 0
        let error = #expect(throws: AgentError.self) {
            try ConfigFile.update(file, attempts: 2, beforeReplace: {
                writes += 1
                try? Data("\(writes)".utf8).write(to: file)
            }) { _ in Data("mine".utf8) }
        }
        #expect(error?.localizedDescription.contains("kept changing") == true)
        #expect(error?.localizedDescription.contains(file.resolvingSymlinksInPath().path) == true)
        #expect(writes == 2)
        #expect(try String(contentsOf: file, encoding: .utf8) == "2")
    }

    @Test func unchangedEditLeavesFileAndNoBackup() throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "c.json")
        try Data("same".utf8).write(to: file)
        #expect(try !ConfigFile.update(file) { $0 })
        #expect(try !ConfigFile.update(file) { _ in nil })
        #expect(!fm.fileExists(atPath: file.path + ConfigFile.backupSuffix))
    }
}
