import AgentKit
import Foundation
import HerdrKit

struct ClaudePrompt {
    let prompt: PromptSubmission
    let content: JSONValue
    let imagePaths: [String]
    let text: String

    init(_ prompt: PromptSubmission) throws {
        self.prompt = prompt
        var paths: [String] = [], images: [String] = [], blocks: [JSONValue] = []
        let formats = ["png": "png", "jpg": "jpeg", "jpeg": "jpeg", "gif": "gif", "webp": "webp"]
        for file in prompt.files {
            guard file.isFileURL else { throw RuntimeError("Choose a local file.") }
            guard let format = formats[file.pathExtension.lowercased()] else { paths.append(file.path); continue }
            let bytes = try Data(contentsOf: file)
            images.append(file.path)
            blocks.append(["type": "image", "source": ["type": "base64", "media_type": .string("image/" + format),
                                                       "data": .string(bytes.base64EncodedString())]])
        }
        imagePaths = images
        text = (paths + [prompt.text]).filter { !$0.isEmpty }.joined(separator: "\n")
        if blocks.isEmpty { content = .string(text) }
        else {
            if !text.isEmpty { blocks.append(["type": "text", "text": .string(text)]) }
            content = .array(blocks)
        }
    }
}
