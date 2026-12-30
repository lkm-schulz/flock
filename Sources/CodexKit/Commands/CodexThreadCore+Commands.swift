import AgentKit
import Foundation
import HerdrKit

/// Slash commands the chat runs on a daemon thread through the app-server (`CodexCommandRoute`).
///
/// Contract:
/// - `skills(directory:)` reads `skills/list` for the directory (else the thread directory) and caches the result;
///   a failed read is logged, caches nothing and throws, so the next use reads again. `knownSkills` reads only while
///   nothing is cached.
/// - `route` routes built-ins without reading skills; any other `/<name>` needs the skill list, and while
///   `skills/list` fails, throws `AgentError.rejected` naming the failure instead of sending the text as a prompt.
/// - `recordCommand` shows the command as an app-only `slashCommand` item (the record a sent prompt waits for), and
///   `run` records every route but a skill, whose turn records the prompt, and adds an app-only `commandOutput` item after it for commands that return data. A failed `run` removes the
///   command item and throws `AgentError.rejected` with the server message.
/// - `/plan <prompt>` and skills follow the same delivery rules as plain prompts.
extension CodexThreadCore {
    func skills(directory: String?) async throws -> [CodexSkill] {
        var params: [String: JSONValue] = [:]
        if let directory = directory ?? settingsContext.directory { params["cwds"] = [.string(directory)] }
        let result: JSONValue
        do {
            result = try await call("skills/list", .object(params))
        } catch {
            log("codex: reading the skills of thread \(threadID) failed: \(CodexClient.reason(error))")
            throw error
        }
        let skills = CodexSkill.list(result)
        skillCache.withLock { $0 = skills }
        return skills
    }

    /// Cached skills, read once when none are cached.
    func knownSkills() async throws -> [CodexSkill] {
        if let cached = skillCache.withLock({ $0 }) { return cached }
        return try await skills(directory: nil)
    }

    /// The route of `command`; reads the skills only for a name no built-in takes and that can name a skill.
    func route(_ command: SlashCommand) async throws -> CodexCommandRoute {
        // Skill names hold no `/`; text such as `/Users/me/notes.md` is a prompt.
        guard CodexCommands.command(named: command.name) == nil, !command.name.contains("/") else {
            return CodexCommands.route(command, skills: [])
        }
        do {
            return CodexCommands.route(command, skills: try await knownSkills())
        } catch {
            throw AgentError.rejected(
                "Couldn't read the Codex skills (\(CodexClient.reason(error))), so /\(command.name) can't be checked as a skill. Send it again to retry."
            )
        }
    }

    /// Shows `command` as an app-only item, with `output` after it when given; returns its id.
    @discardableResult
    func recordCommand(_ command: SlashCommand, output: StyledText? = nil) -> String {
        let id = "command:\(UUID().uuidString)"
        var items = [ConversationItem(id: id, timestamp: Date(), content: .slashCommand(command))]
        if let output { items.append(ConversationItem(id: id + ":output", timestamp: Date(), content: .commandOutput(output))) }
        showLocal(.upsert(items))
        return id
    }

    func removeCommand(_ id: String) {
        showLocal(.remove([id, id + ":output"]))
    }

    func run(_ route: CodexCommandRoute, command: SlashCommand, submission: PromptSubmission, immediately: Bool) async throws {
        // A skill turn records its prompt (`$<name> ...`), which matches the sent text (`normalizedPromptText`).
        if case let .skill(skill, prompt) = route {
            let resolved = try await resolveSkills(in: prompt, leading: skill)
            let input: [JSONValue] = [
                ["type": "text", "text": .string(resolved.text), "text_elements": []],
            ] + resolved.items
            if immediately {
                try await sendNow(nil)
                return try await startOrSteer(input: input, clientID: submission.clientID)
            }
            return try await deliver(input: input, submission: submission)
        }
        let id = recordCommand(command)
        do {
            if let output = try await output(of: route, submission: submission, immediately: immediately) {
                showLocal(.upsert([ConversationItem(id: id + ":output", timestamp: Date(), content: .commandOutput(output))]))
            }
        } catch {
            removeCommand(id)
            throw error
        }
    }

    /// Runs `route`; the output to show, nil for commands that show their effect in the thread.
    private func output(of route: CodexCommandRoute, submission: PromptSubmission, immediately: Bool) async throws -> StyledText? {
        let thread: JSONValue = .string(threadID)
        switch route {
        case .compact:
            try await compact()
        case let .review(instructions):
            let target: JSONValue = instructions.isEmpty
                ? ["type": "uncommittedChanges"]
                : ["type": "custom", "instructions": .string(instructions)]
            _ = try await call("review/start", ["threadId": thread, "target": target, "delivery": "inline"])
        case let .rename(name):
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw AgentError.invalidResponse("Thread name cannot be empty.") }
            _ = try await call("thread/name/set", ["threadId": thread, "name": .string(name)])
        case .goal(.show):
            return CodexCommandOutput.goal(try await call("thread/goal/get", ["threadId": thread])["goal"])
        case .goal(.clear):
            let result = try await call("thread/goal/clear", ["threadId": thread, "origin": "user"])
            return CodexCommandOutput.goalCleared(result["cleared"]?.boolValue ?? false)
        case let .goal(.status(status)):
            let result = try await call("thread/goal/set", ["threadId": thread, "origin": "user", "status": .string(status)])
            return CodexCommandOutput.goal(result["goal"])
        case let .goal(.set(objective)):
            let result = try await call("thread/goal/set", [
                "threadId": thread, "origin": "user", "objective": .string(objective), "status": "active",
            ])
            return CodexCommandOutput.goal(result["goal"])
        case let .mcp(verbose):
            return CodexCommandOutput.mcp(try await mcpServers(verbose: verbose), verbose: verbose)
        case .approve:
            return offerDenials() ? nil : StyledText(spans: [.init("No recent auto-review denials in this thread.")])
        case .skills:
            return CodexCommandOutput.skills(try await skills(directory: nil))
        case .hooks:
            let result = try await call("hooks/list", ["threadId": thread])
            return CodexCommandOutput.hooks(result["data"]?.arrayValue ?? [])
        case let .plan(prompt):
            try await setSetting(SettingsMapper.collaboration, to: "plan")
            if let prompt {
                var submission = submission
                submission.text = prompt
                if immediately { try await sendNow(submission) }
                else { try await send(submission) }
            }
        case let .fast(enabled):
            let on = try await setFastMode(enabled.map { $0 ? "on" : "off" })
            return StyledText(spans: [.init(on ? "Fast Mode on for subsequent turns." : "Fast Mode off for subsequent turns.")])
        case let .model(model, effort):
            let known = settingsContext.models
            if let model {
                guard known.isEmpty || known.contains(model) else {
                    throw AgentError.invalidResponse("Model '\(model)' is unavailable. Use /model to see available models.")
                }
                try await setSetting(.model, to: model)
            }
            if let effort { try await setSetting(.effort, to: effort) }
        case .prompt, .skill, .unsupported:
            throw AgentError.invalidResponse("the command does not run through the app-server")
        }
        return nil
    }

    private static let nativeExtras = ["effort", "rewind", "default", "stop", "diff", "approve"]

    /// Codex needs both the $name in the prompt and a skill input with the catalog path.
    func resolveSkills(in text: String, leading: CodexSkill? = nil) async throws -> (text: String, items: [JSONValue]) {
        let mentions = SkillMentions(text, prefix: "/")
        var skills = leading.map { [$0] } ?? []
        var catalog: [CodexSkill]?
        for (_, name) in mentions.matches {
            guard !Self.nativeExtras.contains(name), CodexCommands.command(named: name) == nil,
                  !skills.contains(where: { $0.name == name }) else { continue }
            if catalog == nil { catalog = try await knownSkills() }
            if let skill = catalog?.first(where: { $0.name == name }) { skills.append(skill) }
        }
        var result = mentions.replacingPrefix(with: "$", for: Set(skills.map(\.name)))
        if let leading { result = "$" + leading.name + (result.isEmpty ? "" : " " + result) }
        return (result, skills.map { ["type": "skill", "name": .string($0.name), "path": .string($0.path)] })
    }

    /// Every page of `mcpServerStatus/list` for the thread.
    package func mcpServers(verbose: Bool) async throws -> [JSONValue] {
        var servers: [JSONValue] = []
        var cursor: JSONValue = .null
        repeat {
            var params: [String: JSONValue] = ["threadId": .string(threadID), "detail": verbose ? "full" : "toolsAndAuthOnly"]
            if cursor != .null { params["cursor"] = cursor }
            let page = try await call("mcpServerStatus/list", .object(params))
            servers += page["data"]?.arrayValue ?? []
            cursor = page["nextCursor"] ?? .null
        } while cursor != .null && servers.count < 1000
        return servers
    }
}

extension CodexThreadCore {
    package static func normalizedPromptText(_ text: String) -> String {
        let mentions = SkillMentions(text, prefix: "$")
        let normalized = mentions.replacingPrefix(with: "/", for: Set(mentions.matches.map(\.name)))
        return normalized.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    package func nativeCommands() async -> [SlashCommandInfo] {
        let skills = (try? await skills(directory: nil)) ?? []
        let extra = Self.nativeExtras
        return CodexCommands.completions(skills: skills.filter { !extra.contains($0.name) })
            + extra.map { name in
                CodexCommands.command(named: name)?.info ?? SlashCommandInfo(name: name, source: .builtIn)
            }
    }

    package static func nativeControl(_ command: SlashCommand) -> Bool {
        switch command.name {
        case "effort", "permissions", "model", "stop", "clean", "approve": return true
        case "rewind", "compact", "plan", "default": return command.arguments.isEmpty
        default:
            switch CodexCommands.route(command, skills: []) {
            case .goal, .mcp, .skills, .hooks, .rename, .fast: return true
            default: return false
            }
        }
    }

    package func submitNative(_ prompt: PromptSubmission, immediately: Bool) async throws {
        if prompt.files.isEmpty, let command = SlashCommand(parsing: prompt.text) {
            let route: CodexCommandRoute = if command.name == "review", command.arguments.isEmpty {
                .review(instructions: "")
            } else if command.name == "approve" {
                .approve
            } else {
                try await self.route(command)
            }
            if route == .unsupported {
                throw AgentError.unsupported("/\(command.name) with these arguments in Flock")
            }
            if route != .prompt {
                return try await run(route, command: command, submission: prompt, immediately: immediately)
            }
        }
        if immediately { try await sendNow(prompt) }
        else { try await send(prompt) }
    }
}
