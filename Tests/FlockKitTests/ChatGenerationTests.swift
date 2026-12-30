@testable import FlockKit
import Testing

struct ChatGenerationTests {
    @Test func cleanupNeverTruncatesDraftsOrRewritesCommands() throws {
        for draft in [" \n", "  /clear now", String(repeating: "🐦", count: 401)] {
            #expect(throws: RuntimeError.self) { try ChatGeneration.checkedDraft(draft) }
        }
        let draft = "Don't change `App.swift`.\nReview issue #42."
        #expect(try ChatGeneration.checkedDraft(draft) == draft)
    }

    @Test func notesAreBoundedAndKeepTheNewestInOrder() {
        let notes = (0..<40).map { "Note \($0) " + String(repeating: "x", count: 200) } + [" \n", "Found the\ncause", "Fixed it"]
        let input = ChatGeneration.noteInput(notes)
        #expect(input.hasSuffix("- Note 39 " + String(repeating: "x", count: 200) + "\n- Found the cause\n- Fixed it"))
        #expect(!input.contains("Note 0 "))
        #expect(input.utf8.count < 2600)
        #expect(ChatGeneration.noteInput([" "]).isEmpty)
    }
}
