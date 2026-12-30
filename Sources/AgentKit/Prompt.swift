import Foundation

/// Image data sent with a prompt (Claude Code: base64 `image` block; Codex: `image` user input).
public struct InlineImage: Sendable, Hashable, Codable {
    /// MIME type, e.g. `image/png`.
    public var mediaType: String
    public var data: Data

    public init(mediaType: String, data: Data) {
        self.mediaType = mediaType
        self.data = data
    }
}

/// Part of a user prompt as the agent records the prompt.
public enum PromptPart: Sendable, Hashable, Codable {
    /// Text typed into the prompt.
    case typed(String)
    /// Text pasted into the prompt (Claude Code records it between `<pasted_content>` tags).
    case pasted(String)

    public var text: String {
        switch self {
        case let .typed(text), let .pasted(text): text
        }
    }
}

/// A prompt typed by the user, or queued while the agent worked.
/// Pasted images arrive as `images` with the prompt; an agent that records the source file of an image fills
/// `imagePaths`. A prompt can carry both for the same image.
public struct UserPrompt: Sendable, Hashable, Codable {
    /// Typed and pasted text, in order; image placeholders are removed when the prompt carries images.
    public var parts: [PromptPart]
    public var imagePaths: [String]
    /// Positions among images when paths represent separate attachments instead of sources for inline images.
    package var separateImagePathIndices: [Int]?

    package enum ImageAttachment: Equatable {
        case inline(InlineImage, path: String?)
        case file(String)
    }

    package var imageAttachments: [ImageAttachment] {
        guard !images.isEmpty else { return imagePaths.map(ImageAttachment.file) }
        guard let indices = separateImagePathIndices else {
            return images.enumerated().map { index, image in
                .inline(image, path: imagePaths.indices.contains(index) ? imagePaths[index] : nil)
            }
        }
        var result = images.map { ImageAttachment.inline($0, path: nil) }
        for (path, index) in zip(imagePaths, indices) {
            result.insert(.file(path), at: min(max(0, index), result.count))
        }
        return result
    }

    public struct AudioAttachment: Sendable, Hashable, Codable {
        /// Replayed uploads may have no local file.
        public let path: String?
        public let index: Int

        public init(path: String?, index: Int) {
            self.path = path
            self.index = index
        }
    }
    public var audio: [AudioAttachment]?
    public var hasAttachments: Bool { !images.isEmpty || !imagePaths.isEmpty || audio?.isEmpty == false }
    public var images: [InlineImage]
    /// Id the app sent with the prompt (`PromptInput.clientID`), echoed by agents that record one (Codex `clientId`);
    /// nil otherwise. Matches a pending prompt to its record without comparing text.
    public var clientID: String?
    /// Answers to questions the agent asked without waiting (Codex async questions), in the order sent. A prompt that
    /// only answers questions has no `parts`; the chat shows each reply instead of the text the agent received.
    public var questionReplies: [QuestionReply]

    /// Prompt text: the parts separated by a blank line.
    public var text: String { Self.joined(parts) }

    public init(
        parts: [PromptPart], imagePaths: [String] = [], images: [InlineImage] = [], clientID: String? = nil,
        questionReplies: [QuestionReply] = []
    ) {
        self.parts = parts
        self.imagePaths = imagePaths
        self.images = images
        self.clientID = clientID
        self.questionReplies = questionReplies
    }

    /// Restores attachment order before a rewind can discard the original turn.
    public func restoredAttachments(images: [URL]) throws -> [URL] {
        var files = images
        for clip in audio ?? [] {
            guard let path = clip.path else {
                throw AgentError.rejected("Couldn't restore audio: the original file path is unavailable.")
            }
            guard FileManager.default.isReadableFile(atPath: path) else {
                throw AgentError.rejected("Couldn't restore audio: can't read \(path).")
            }
            files.insert(URL(filePath: path), at: min(max(0, clip.index), files.count))
        }
        return files
    }

    /// Text of `parts`, parts separated by a blank line.
    public static func joined(_ parts: [PromptPart]) -> String {
        parts.map(\.text).joined(separator: "\n\n")
    }
}

/// The answer to one question, as a user prompt carries it.
public struct QuestionReply: Sendable, Hashable, Codable {
    /// `Question.id` of the question answered.
    public var questionID: String
    /// Question text as the reply quotes it; the agent may shorten it.
    public var question: String
    /// Chosen option label or free text.
    public var answer: String

    public init(questionID: String, question: String, answer: String) {
        self.questionID = questionID
        self.question = question
        self.answer = answer
    }
}

/// Harness message shown between conversation items: interruption, API error, warning or information.
public struct Notice: Sendable, Hashable, Codable {
    public enum Kind: String, Sendable, Hashable, Codable {
        /// The user stopped the turn; `text` is the marker text the agent records.
        case interrupted
        /// The API request failed; `text` is the error message.
        case apiError
        /// Warning or error the agent reports outside a turn result.
        case warning
        /// Other informational message.
        case info
        /// The agent lost its backend (an app-server restart, for example), so no turn runs until the session loads
        /// again; `text` tells what happened.
        case disconnected
        /// A code review began or ended; `text` is the banner (`Code review started: current changes`).
        case review
    }

    public var kind: Kind
    public var text: String
    public var command: String?

    public init(kind: Kind, text: String, command: String? = nil) {
        self.kind = kind
        self.text = text
        self.command = command
    }
}
