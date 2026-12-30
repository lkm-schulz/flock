import Foundation

/// What the files of an agent state about one session. Nil means unknown.
package struct SavedSession: Sendable, Equatable {
    /// Context of the last request.
    package struct Context: Sendable, Equatable {
        /// Nil also after a compaction without a later request.
        package var tokens: Int?
        package var window: Int?
        /// Model ID when the files don't state the window.
        package var model: String?
        package var date: Date?
        package var cacheExpiry: Date?

        package init(tokens: Int? = nil, window: Int? = nil, model: String? = nil, date: Date? = nil, cacheExpiry: Date? = nil) {
            self.tokens = tokens
            self.window = window
            self.model = model
            self.date = date
            self.cacheExpiry = cacheExpiry
        }
    }

    package var started: Date?
    /// Last activity.
    package var updated: Date?
    package var bytes: Int64
    /// Display name of the model of the last request.
    package var model: String?
    /// Nil only for an agent whose files never state the context, so that a context reported by the agent stays valid.
    package var context: Context?

    package init(started: Date? = nil, updated: Date? = nil, bytes: Int64, model: String? = nil, context: Context? = nil) {
        self.started = started
        self.updated = updated
        self.bytes = bytes
        self.model = model
        self.context = context
    }
}

/// Last prompt and the last reply after the prompt.
package struct SavedExchange: Sendable, Equatable {
    package var request: String?
    package var reply: String?

    package init(request: String?, reply: String?) {
        self.request = request
        self.reply = reply
    }

    /// Nil when `items` holds neither prompt nor reply.
    package init?(_ items: [ConversationItem]) {
        for item in items.reversed() {
            if case .userPrompt(let prompt) = item.content {
                request = prompt.text
                break
            }
            if reply == nil { reply = item.searchText }
        }
        if request == nil, reply == nil { return nil }
    }
}

package enum SavedSessionError: LocalizedError, Equatable {
    /// The agent has no file for the session.
    case missing
    /// The part of the file that is read holds no message.
    case messageNotFound

    package var errorDescription: String? {
        switch self {
        case .missing: "session file not found"
        case .messageNotFound: "last message not found in the last \(SavedSessionLimits.tail >> 20) MB of the session file"
        }
    }
}

/// Bytes a `SavedSessionSource` reads of one file: transcripts and rollouts reach over 100 MB.
package enum SavedSessionLimits {
    package static let head = 1 << 20
    package static let tail = 4 << 20
}

/// Session files of one agent.
///
/// Contract:
/// - Read-only: writes to no file of the agent and creates none.
/// - Bounded by `SavedSessionLimits` per session. Calls block, so callers run them off the actor and the main thread.
/// - `read` returns one result per ID. A missing file fails with `SavedSessionError.missing`, an unreadable one with the
///   reason; neither affects the other sessions.
/// - `lastExchange` returns nil when the file holds no message, or when the files of the agent never state messages. It
///   throws like `read`, and `SavedSessionError.messageNotFound` when a message can exist before the part that is read.
package protocol SavedSessionSource: Sendable {
    func read(_ ids: Set<String>) -> [String: Result<SavedSession, any Error>]
    func lastExchange(_ id: String) throws -> SavedExchange?
}
