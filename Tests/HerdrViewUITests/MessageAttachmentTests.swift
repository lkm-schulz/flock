import AgentKit
import Foundation
@testable import HerdrViewUI
import Testing

@MainActor
struct MessageAttachmentTests {
    @Test func embeddedImagePreservesSentBytesWithoutSourceFile() throws {
        let image = InlineImage(mediaType: "image/png", data: Data([1, 2, 3]))
        let attachment = UserPrompt.ImageAttachment.inline(image, path: "/missing/Screenshot.jpg")
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try attachment.fileURL(in: directory)
        #expect(url.lastPathComponent == "Screenshot.png")
        #expect(try Data(contentsOf: url) == image.data)
        #expect(try attachment.data() == image.data)
    }

    @Test func localFileResolvesUntilRemoved() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let attachment = UserPrompt.ImageAttachment.file(url.path)
        let bytes = Data([4, 5, 6])
        try bytes.write(to: url)
        #expect(try attachment.fileURL() == url)
        #expect(try attachment.data() == bytes)
        try FileManager.default.removeItem(at: url)
        #expect(throws: Error.self) { try attachment.fileURL() }
    }
}
