import AgentKit
import Foundation
import HerdrKit

/// Turns Claude Code transcript JSONL lines into `TranscriptRecord`s.
/// The transcript format is internal to Claude Code (record shapes in docs/research/claude-code.md): unknown record and
/// block types are skipped, never fatal.
/// Pure and thread-safe.
public enum TranscriptParser {
    /// Record types with content for the conversation. Lines of other types (`api-request`, `api-request-blob`,
    /// `queue-operation`, `last-prompt`, ...) are skipped before JSON decoding; some are several hundred kilobytes.
    static let parsedTypes: Set<String> = [
        "user", "assistant", "system", "attachment", "permission-mode", "ai-title", "custom-title", "pr-link",
    ]

    /// Record types that are nodes of the conversation graph when they carry a `uuid`.
    static let nodeTypes: Set<String> = ["user", "assistant", "system", "attachment"]

    /// Parses one line. `includeSidechains` keeps `isSidechain` records (needed for subagent transcript files).
    public static func records(line: Data, includeSidechains: Bool = false) -> [TranscriptRecord] {
        self.line(line, includeSidechains: includeSidechains).records
    }

    /// Parses one line with its node in the conversation graph.
    /// Sidechain records have no node unless `includeSidechains`: they belong to the graph of a subagent.
    public static func line(_ line: Data, includeSidechains: Bool = false) -> TranscriptLine {
        if let type = leadingType(line), !parsedTypes.contains(type) { return TranscriptLine(records: []) }
        guard let entry = try? JSONValue.parse(line), let type = entry["type"]?.stringValue else { return TranscriptLine(records: []) }
        if !includeSidechains, entry["isSidechain"]?.boolValue == true { return TranscriptLine(records: []) }
        return TranscriptLine(node: node(entry, type: type), records: records(entry, type: type))
    }

    private static func node(_ entry: JSONValue, type: String) -> TranscriptNode? {
        guard nodeTypes.contains(type), let uuid = entry["uuid"]?.stringValue else { return nil }
        let kind: TranscriptNode.Kind
        let content = entry["message"]?["content"]?.arrayValue
        if type == "assistant" {
            kind = .assistant(messageID: entry["message"]?["id"]?.stringValue)
        } else if type == "user", let content, !content.isEmpty,
                  content.allSatisfy({ $0["type"]?.stringValue == "tool_result" }) {
            kind = .toolResult
        } else {
            kind = .other
        }
        let parent = entry["parentUuid"]?.stringValue ?? entry["logicalParentUuid"]?.stringValue
        return TranscriptNode(uuid: uuid, parent: parent, kind: kind)
    }

    private static func records(_ entry: JSONValue, type: String) -> [TranscriptRecord] {
        let uuid = entry["uuid"]?.stringValue ?? UUID().uuidString
        let timestamp = entry["timestamp"]?.stringValue.flatMap(parseDate)

        switch type {
        case "user":
            if entry["isMeta"]?.boolValue == true { return metaRecords(entry, uuid: uuid, timestamp: timestamp) }
            return userRecords(entry, uuid: uuid, timestamp: timestamp)
        case "assistant":
            return assistantRecords(entry, uuid: uuid, timestamp: timestamp)
        case "system":
            return systemRecords(entry, uuid: uuid, timestamp: timestamp)
        case "attachment":
            return attachmentRecords(entry, uuid: uuid, timestamp: timestamp)
        case "permission-mode":
            return entry["permissionMode"]?.stringValue.flatMap(PermissionMode.init(rawValue:)).map { [.permissionMode($0)] } ?? []
        case "pr-link":
            guard let number = entry["prNumber"]?.intValue, number > 0 else { return [] }
            let url = entry["prUrl"]?.stringValue.flatMap(URL.init(string:))
            let webLink = url.flatMap { ["https", "http"].contains($0.scheme?.lowercased()) && $0.host != nil ? $0 : nil }
            return [.pullRequest(PullRequestInfo(number: number, url: webLink))]
        case "ai-title":
            return entry["aiTitle"]?.stringValue.map { [.title($0)] } ?? []
        case "custom-title":
            return entry["customTitle"]?.stringValue.map { [.customTitle($0)] } ?? []
        default:
            return []
        }
    }

    /// Value of `type` when the line starts with `{"type":"`, as Claude Code writes non-conversation records.
    /// Nil for other lines (conversation records start with `parentUuid`), which are decoded in full.
    static func leadingType(_ line: Data) -> String? {
        let prefix = Array(#"{"type":""#.utf8)
        guard line.count > prefix.count, line.prefix(prefix.count).elementsEqual(prefix) else { return nil }
        let rest = line.dropFirst(prefix.count).prefix(64)
        guard let end = rest.firstIndex(of: UInt8(ascii: "\"")) else { return nil }
        return String(decoding: rest[rest.startIndex..<end], as: UTF8.self)
    }

    /// Sum of the input, cache and output token counts of an API `usage` object; nil when none is present.
    static func contextTokens(_ usage: JSONValue?) -> Int? {
        let counts = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"]
            .compactMap { usage?[$0]?.intValue }
        return counts.isEmpty ? nil : counts.reduce(0, +)
    }

    // MARK: Record Types

    private static func userRecords(_ entry: JSONValue, uuid: String, timestamp: Date?) -> [TranscriptRecord] {
        var records: [TranscriptRecord] = []
        if let mode = entry["permissionMode"]?.stringValue.flatMap(PermissionMode.init(rawValue:)) {
            records.append(.permissionMode(mode))
        }
        let content = entry["message"]?["content"]
        if entry["isCompactSummary"]?.boolValue == true {
            let summary = TranscriptEntry(id: uuid, timestamp: timestamp, content: .compactBoundary(summary: text(of: content)))
            return records + [.compactSummary(summary)]
        }
        if let text = content?.stringValue {
            if let notification = TaskNotification(text: text, id: uuid, timestamp: timestamp) {
                return records + [.taskNotification(notification)]
            }
            if let item = userContent(text) { records.append(.entry(TranscriptEntry(id: uuid, timestamp: timestamp, content: item))) }
            return records
        }
        var texts: [String] = []
        var images: [InlineImage] = []
        let blocks = content?.arrayValue ?? []
        let resultCount = blocks.count { $0["type"]?.stringValue == "tool_result" }
        for block in blocks {
            switch block["type"]?.stringValue {
            case "text":
                if let text = block["text"]?.stringValue { texts.append(text) }
            case "image":
                if let image = inlineImage(block) { images.append(image) }
            case "tool_result":
                guard let id = block["tool_use_id"]?.stringValue else { continue }
                // `toolUseResult` describes the record as a whole, so it is attributed only when unambiguous.
                let run = resultCount == 1 ? entry["toolUseResult"] : nil
                let usage = SubagentUsage(
                    tokens: run?["totalTokens"]?.intValue, toolUses: run?["totalToolUseCount"]?.intValue,
                    durationMilliseconds: run?["totalDurationMs"]?.intValue
                )
                let result = ToolResult(
                    content: text(of: block["content"]), isError: block["is_error"]?.boolValue ?? false,
                    subagentID: run?["agentId"]?.stringValue,
                    subagentLaunchedAsync: run?["status"]?.stringValue == "async_launched",
                    subagentUsage: usage.isEmpty ? nil : usage, backgroundTaskID: run?["backgroundTaskId"]?.stringValue
                )
                records.append(.toolResult(toolUseID: id, result))
            default:
                continue
            }
        }
        guard !texts.isEmpty || !images.isEmpty else { return records }
        if images.isEmpty, let notification = TaskNotification(text: texts.joined(separator: "\n"), id: uuid, timestamp: timestamp) {
            return records + [.taskNotification(notification)]
        }
        if let item = promptContent(texts: texts, images: images) {
            records.append(.entry(TranscriptEntry(id: uuid, timestamp: timestamp, content: item)))
        }
        return records
    }

    /// User content of text blocks and image blocks; `[Image #N]` placeholders go when images come with the text.
    private static func promptContent(texts: [String], images: [InlineImage]) -> TranscriptEntry.Content? {
        let text = texts.joined(separator: "\n")
        guard !images.isEmpty else { return userContent(text) }
        var prompt = UserPrompt(text: "")
        if case let .userPrompt(parsed) = userContent(PromptText.removingImagePlaceholders(text)) { prompt = parsed }
        prompt.images = images
        return .userPrompt(prompt)
    }

    /// `isMeta` user records are harness context. Shown are the image source patch for a pasted image and a message
    /// the user sent to a running subagent, which Claude Code wraps in `midTurnMessage`.
    private static func metaRecords(_ entry: JSONValue, uuid: String, timestamp: Date?) -> [TranscriptRecord] {
        guard let parent = entry["parentUuid"]?.stringValue else { return [] }
        let content = entry["message"]?["content"]
        let texts = content?.stringValue.map { [$0] } ?? content?.arrayValue?.compactMap { $0["text"]?.stringValue } ?? []
        if entry["origin"]?["kind"]?.stringValue == "human", texts.count == 1,
           let message = midTurnMessage(texts[0]), let item = promptContent(texts: [message], images: []) {
            return [.entry(TranscriptEntry(id: uuid, timestamp: timestamp, content: item))]
        }
        var paths: [String] = []
        for text in texts {
            let (rest, found) = splitImages(text)
            guard rest.isEmpty, !found.isEmpty else { return [] }
            paths += found
        }
        return paths.isEmpty ? [] : [.imageSources(promptID: parent, paths: paths)]
    }

    /// Claude marks live assistant failures with an error code and saved failures with a flag.
    public static func isAPIError(_ entry: JSONValue) -> Bool {
        entry["type"] == "assistant" && (entry["isApiErrorMessage"]?.boolValue == true || entry["error"]?.stringValue != nil)
    }

    private static func assistantRecords(_ entry: JSONValue, uuid: String, timestamp: Date?) -> [TranscriptRecord] {
        let message = entry["message"]
        if isAPIError(entry) {
            let detail = text(of: message?["content"])
            let notice = Notice(kind: .apiError, text: detail.isEmpty ? (entry["error"]?.stringValue ?? "API error") : detail)
            return [.entry(TranscriptEntry(id: uuid, timestamp: timestamp, content: .notice(notice)))]
        }
        var records: [TranscriptRecord] = []
        let model = message?["model"]?.stringValue.flatMap { $0 == "<synthetic>" ? nil : $0 }
        if let model {
            records.append(.modelUsed(model: model, effort: entry["effort"]?.stringValue.flatMap(Effort.init(rawValue:))))
            if let tokens = contextTokens(message?["usage"]) { records.append(.contextTokens(tokens)) }
        }
        let usage = ClaudeUsage(message)
        for (index, block) in (message?["content"]?.arrayValue ?? []).enumerated() {
            func item(_ content: TranscriptEntry.Content) -> TranscriptRecord {
                var entry = TranscriptEntry(id: "\(uuid)-\(index)", timestamp: timestamp, content: content, model: model)
                entry.usage = usage
                return .entry(entry)
            }
            switch block["type"]?.stringValue {
            case "text":
                guard let text = block["text"]?.stringValue,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                records.append(item(.assistantText(text)))
            case "thinking", "redacted_thinking":
                // Claude Code records no thinking text; the duration sits on the record, not on the block.
                records.append(item(.thinking(durationMilliseconds: entry["thinkingDurationMs"]?.intValue)))
            case "tool_use", "server_tool_use":
                guard let callID = block["id"]?.stringValue else { continue }
                let name = block["name"]?.stringValue ?? "tool"
                let input = block["input"] ?? .object([:])
                let background = input["run_in_background"]
                let subagent = ["Task", "Agent"].contains(name)
                    ? SubagentInvocation(
                        agentType: input["subagent_type"]?.stringValue, description: input["description"]?.stringValue,
                        prompt: input["prompt"]?.stringValue,
                        runsInBackground: background?.boolValue ?? (background?.stringValue == "true")
                    )
                    : nil
                records.append(item(.toolCall(ToolCall(
                    id: callID, name: name, input: input, summary: toolSummary(input), subagent: subagent
                ))))
            default:
                continue
            }
        }
        return records
    }

    private static func systemRecords(_ entry: JSONValue, uuid: String, timestamp: Date?) -> [TranscriptRecord] {
        func record(_ content: TranscriptEntry.Content) -> [TranscriptRecord] {
            [.entry(TranscriptEntry(id: uuid, timestamp: timestamp, content: content))]
        }
        switch entry["subtype"]?.stringValue {
        case "compact_boundary":
            return record(.compactBoundary(summary: nil))
        case "turn_duration":
            guard let ms = entry["durationMs"]?.intValue else { return [] }
            let pending = entry["pendingBackgroundAgentCount"]?.intValue ?? 0
            return record(.turnEnded(durationMilliseconds: ms, pendingBackgroundAgents: pending))
        case "local_command":
            guard let text = entry["content"]?.stringValue else { return [] }
            // Claude Code 2.1.327 records the command line of a local command here, not in a user record.
            if let name = tagContent("command-name", in: text) {
                return record(.slashCommand(name: name, arguments: tagContent("command-args", in: text) ?? ""))
            }
            guard let output = tagContent("local-command-stdout", in: text) ?? tagContent("local-command-stderr", in: text)
            else { return [] }
            // Claude Code records the output with the ANSI styles of its terminal rendering (`/context`).
            let styled = StyledText(ansi: output)
            return styled.plain.isEmpty ? [] : record(.commandOutput(styled))
        case "agents_killed":
            return [.agentsKilled(AgentsKilled(id: uuid, timestamp: timestamp))]
        case "informational":
            guard let text = entry["content"]?.stringValue, !text.isEmpty else { return [] }
            let level = entry["level"]?.stringValue
            return record(.notice(Notice(kind: level == "warning" || level == "error" ? .warning : .info, text: text)))
        default:
            return []
        }
    }

    /// Prompts typed while Claude worked appear only as `queued_command` attachments, in the main session and in a
    /// subagent working through a turn.
    /// Task notifications use the same attachment (`commandMode` `task-notification`); peer messages stay hidden.
    private static func attachmentRecords(_ entry: JSONValue, uuid: String, timestamp: Date?) -> [TranscriptRecord] {
        guard let attachment = entry["attachment"], attachment["type"]?.stringValue == "queued_command" else { return [] }
        if attachment["commandMode"]?.stringValue == "task-notification" {
            guard var notification = TaskNotification(text: text(of: attachment["prompt"]), id: uuid, timestamp: timestamp)
            else { return [] }
            if notification.usage == nil, let usage = attachment["usage"] {
                let parsed = SubagentUsage(
                    tokens: usage["totalTokens"]?.intValue, toolUses: usage["toolUses"]?.intValue,
                    durationMilliseconds: usage["durationMs"]?.intValue
                )
                notification.usage = parsed.isEmpty ? nil : parsed
            }
            return [.taskNotification(notification)]
        }
        let origin = attachment["origin"]?["kind"]?.stringValue ?? entry["origin"]?["kind"]?.stringValue
        // A message sent to a subagent in the middle of its turn carries no `commandMode`, only the human origin.
        let mode = attachment["commandMode"]?.stringValue
        guard mode == "prompt" || (mode == nil && origin == "human") else { return [] }
        guard origin == nil || origin == "human" else { return [] }
        // A prompt with an image is a block array, like the content of a user record.
        let prompt = attachment["prompt"]
        let images = prompt?.arrayValue?.compactMap { $0["type"]?.stringValue == "image" ? inlineImage($0) : nil } ?? []
        guard let item = promptContent(texts: [text(of: prompt)], images: images) else { return [] }
        return [.entry(TranscriptEntry(id: uuid, timestamp: timestamp, content: item))]
    }

    // MARK: Helpers

    /// Text of a message sent mid-turn, as Claude Code 2.1.326 wraps it:
    /// `The user sent a new message while you were working:\n<text>\n\nThis is how Claude Code surfaces …`.
    static func midTurnMessage(_ text: String) -> String? {
        let head = "The user sent a new message while you were working:\n"
        guard text.hasPrefix(head) else { return nil }
        let body = text.dropFirst(head.count)
        let end = body.range(of: "\n\nThis is how Claude Code surfaces messages")?.lowerBound ?? body.endIndex
        let message = body[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? nil : message
    }

    /// Prompts typed by the user. Harness-injected text (system reminders, command output) starts with one of
    /// `harnessTags` and is hidden, except slash commands; other leading markup (`<div>`, `<T>`) is user text.
    /// Interrupt markers become notices.
    static func userContent(_ text: String) -> TranscriptEntry.Content? {
        if let name = tagContent("command-name", in: text) {
            return .slashCommand(name: name, arguments: tagContent("command-args", in: text) ?? "")
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[Request interrupted by user") {
            return .notice(Notice(kind: .interrupted, text: trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))))
        }
        if trimmed.isEmpty || startsWithHarnessTag(trimmed) || trimmed.hasPrefix("Base directory for this skill:") {
            return nil
        }
        let (rest, images) = splitImages(trimmed)
        return .userPrompt(UserPrompt(text: rest, imagePaths: images))
    }

    /// Tags Claude Code wraps injected user-role text in (seen in Claude Code 2.1.x transcripts).
    static let harnessTags: Set<String> = [
        "system-reminder", "task-notification", "local-command-caveat", "local-command-stdout", "local-command-stderr",
        "command-message", "command-args", "bash-input", "bash-stdout", "bash-stderr", "user-prompt-submit-hook",
        "new-diagnostics", "agent-message", "cross-session-message", "teammate-message", "persisted-output",
        "artifact-content-authored-by-others", "fork-boilerplate",
    ]

    private static func startsWithHarnessTag(_ text: String) -> Bool {
        guard text.hasPrefix("<"), let end = text.firstIndex(where: { $0 == ">" || $0.isWhitespace }) else { return false }
        return harnessTags.contains(String(text[text.index(after: text.startIndex)..<end]))
    }

    /// One-line description of a tool input.
    public static func toolSummary(_ input: JSONValue) -> String {
        if let questions = input["questions"]?.arrayValue {
            return questions.compactMap { $0["question"]?.stringValue }.joined(separator: " · ")
        }
        for key in ["description", "command", "file_path", "pattern", "url", "query", "prompt", "skill"] {
            if let value = input[key]?.stringValue, !value.isEmpty {
                return String(String(value.split(separator: "\n").first ?? "").prefix(160))
            }
        }
        return ""
    }

    private static func inlineImage(_ block: JSONValue) -> InlineImage? {
        guard let source = block["source"], source["type"]?.stringValue == "base64",
              let base64 = source["data"]?.stringValue, let data = Data(base64Encoded: base64) else { return nil }
        return InlineImage(mediaType: source["media_type"]?.stringValue ?? "image/png", data: data)
    }

    /// Text of a string or of the `text` blocks of a block array; other blocks are omitted.
    private static func text(of content: JSONValue?) -> String {
        if let text = content?.stringValue { return text }
        return content?.arrayValue?.compactMap { $0["text"]?.stringValue }.joined(separator: "\n") ?? ""
    }

    private static func splitImages(_ text: String) -> (String, [String]) {
        var paths: [String] = []
        var rest = text
        while let start = rest.range(of: "[Image: source: "), let end = rest[start.upperBound...].firstIndex(of: "]") {
            paths.append(String(rest[start.upperBound..<end]))
            rest.removeSubrange(start.lowerBound...end)
        }
        return (rest.trimmingCharacters(in: .whitespacesAndNewlines), paths)
    }

    /// Contents of every `<tag>` element in `text`, in order.
    static func allTagContents(_ tag: String, in text: String) -> [String] {
        var contents: [String] = []
        var rest = text[...]
        while let start = rest.range(of: "<\(tag)>"), let end = rest[start.upperBound...].range(of: "</\(tag)>") {
            contents.append(rest[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines))
            rest = rest[end.upperBound...]
        }
        return contents
    }

    static func tagContent(_ tag: String, in text: String) -> String? {
        guard let start = text.range(of: "<\(tag)>"), let end = text.range(of: "</\(tag)>"),
              start.upperBound <= end.lowerBound else { return nil }
        return text[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    package static func parseDate(_ text: String) -> Date? {
        (try? Date(text, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: .iso8601))
    }
}
