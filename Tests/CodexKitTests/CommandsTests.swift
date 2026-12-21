import AgentKit
@testable import CodexKit
import Foundation
import HerdrKit
import Testing

@Suite struct CodexCommandsTests {
    private let imagegen = CodexSkill(name: "imagegen", description: "Make images", path: "/s/imagegen/SKILL.md", scope: "system")

    @Test func catalogHoldsEachTUICommandOnce() {
        let names = CodexCommands.builtIns.map(\.name)
        #expect(Set(names).count == names.count)
        for name in ["compact", "review", "rename", "goal", "mcp", "skills", "hooks", "model", "permissions", "plan", "init", "new", "resume", "fork", "clear", "quit", "exit", "status", "diff"] {
            #expect(names.contains(name), "missing /\(name)")
        }
        for name in ["mention", "apps", "pets", "voice", "dot", "daybreak", "worktree", "rollout", "test-approval", "debug-config", "setup-default-sandbox"] {
            #expect(!names.contains(name), "unexpected /\(name)")
        }
        #expect(names.first == "model")
    }

    @Test func completionsWithoutTerminalOfferServerCommandsOnly() {
        let all = CodexCommands.completions(skills: [imagegen], terminal: true)
        #expect(all.map(\.name).contains("new"))
        #expect(all.last?.name == "imagegen")
        let bare = CodexCommands.completions(skills: [], terminal: false).map(\.name)
        #expect(bare.contains("compact") && bare.contains("mcp"))
        #expect(!bare.contains("new") && !bare.contains("status"))
    }

    @Test func builtInNamesWinOverSkills() {
        let review = CodexSkill(name: "review", path: "/s/review/SKILL.md")
        let names = CodexCommands.completions(skills: [review], terminal: true).map(\.name)
        #expect(names.count(where: { $0 == "review" }) == 1)
        #expect(CodexCommands.route(SlashCommand("review", arguments: "x"), skills: [review]) == .review(instructions: "x"))
    }

    @Test(arguments: [
        ("compact", "", CodexCommandRoute.compact),
        ("compact", "ignored words", .compact),
        ("review", "", .terminalView),
        ("review", "focus on auth", .review(instructions: "focus on auth")),
        ("rename", "", .terminalView),
        ("rename", "My thread", .rename("My thread")),
        ("goal", "", .goal(.show)),
        ("goal", "clear", .goal(.clear)),
        ("goal", "Pause", .goal(.status("paused"))),
        ("goal", "resume", .goal(.status("active"))),
        ("goal", "edit", .terminalView),
        ("goal", "ship the parser", .goal(.set("ship the parser"))),
        ("goooal", "", .goal(.show)),
        ("mcp", "", .mcp(verbose: false)),
        ("mcp", "verbose", .mcp(verbose: true)),
        ("mcp", "login docs", .terminal),
        ("skills", "", .skills),
        ("hooks", "", .hooks),
        ("plan", "", .plan(prompt: nil)),
        ("plan", "outline it", .plan(prompt: "outline it")),
        ("model", "", .terminalView),
        ("model", "gpt-6.1-sol", .model("gpt-6.1-sol", effort: nil)),
        ("model", "gpt-6.1-sol --reasoning=high", .model("gpt-6.1-sol", effort: "high")),
        ("model", "--reasoning low", .model(nil, effort: "low")),
        ("model", "gpt-6.1-sol --speed=fast", .terminal),
        ("model", "a b", .terminal),
        ("permissions", "", .terminalView),
        ("permissions", ":workspace", .terminal),
        ("status", "", .terminalView),
        ("status", "extra", .terminalView),
        ("resume", "", .terminalView),
        ("resume", "my-thread", .terminal),
        ("keymap", "debug", .terminalView),
        ("new", "", .terminalView),
        ("new", "side quest", .terminalView),
        ("fork", "", .terminalView),
        ("clear", "", .terminal),
        ("quit", "", .terminal),
        ("init", "", .terminal),
        ("clean", "", .terminal),
        ("cwd", "", .terminal),
        ("nosuchcommand", "", .prompt),
        ("Users/me/file.txt", "explain", .prompt),
    ])
    func route(name: String, arguments: String, expected: CodexCommandRoute) {
        #expect(CodexCommands.route(SlashCommand(name, arguments: arguments), skills: []) == expected)
    }

    @Test func skillRoutesWithItsPrompt() {
        let route = CodexCommands.route(SlashCommand("imagegen", arguments: "a cat"), skills: [imagegen])
        #expect(route == .skill(imagegen, prompt: "a cat"))
        let input = CodexThreadCore.skillInput(imagegen, prompt: "a cat")
        #expect(input[0]["text"]?.stringValue == "$imagegen a cat")
        #expect(input[1] == ["type": "skill", "name": "imagegen", "path": "/s/imagegen/SKILL.md"])
    }

    @Test func viewsOpenOnlyWhereTheTUIShowsOne() {
        #expect(CodexCommands.opensView(SlashCommand("status")))
        #expect(CodexCommands.opensView(SlashCommand("review")))
        #expect(CodexCommands.opensView(SlashCommand("goal", arguments: "edit")))
        #expect(!CodexCommands.opensView(SlashCommand("review", arguments: "check the diff")))
        #expect(!CodexCommands.opensView(SlashCommand("mcp")))
        #expect(!CodexCommands.opensView(SlashCommand("compact")))
        #expect(CodexCommands.opensView(SlashCommand("new")))
    }

    @Test func skillListKeepsEnabledSkillsOnce() throws {
        let result = try JSONValue.parse(Data(#"""
        {"data":[{"cwd":"/p","skills":[
          {"name":"imagegen","description":"long","interface":{"shortDescription":"Make images"},"path":"/a","scope":"system","enabled":true},
          {"name":"off","description":"d","path":"/b","scope":"user","enabled":false},
          {"name":"lint","description":"Lint it","path":"/c","scope":"repo","enabled":true,"pluginId":null}
        ]},{"cwd":"/q","skills":[{"name":"imagegen","path":"/d","scope":"user","enabled":true}]}]}
        """#.utf8))
        let skills = CodexSkill.list(result)
        #expect(skills.map(\.name) == ["imagegen", "lint"])
        #expect(skills[0].description == "Make images")
        #expect(skills[0].info.source == .builtIn)
        #expect(skills[1].info.source == .project)
    }

    @Test func mcpOutputListsServersAndTools() throws {
        let servers = try JSONValue.parse(Data(#"""
        [{"name":"docs","runtimeStatus":"connected","authStatus":"oAuth","tools":{"search":{"name":"search"},"fetch":{"name":"fetch"}},"resources":[],"resourceTemplates":[]},
         {"name":"alpha","runtimeStatus":null,"authStatus":"notLoggedIn","tools":{},"toolsError":"timed out","resources":[],"resourceTemplates":[]}]
        """#.utf8)).arrayValue ?? []
        let plain = CodexCommandOutput.mcp(servers, verbose: false).plain
        #expect(plain.hasPrefix("MCP servers (2)\n• alpha  not logged in · 0 tools"))
        #expect(plain.contains("Tools unavailable: timed out"))
        #expect(plain.contains("• docs  connected · OAuth · 2 tools\n    fetch, search"))
        #expect(CodexCommandOutput.mcp([], verbose: false).plain.hasPrefix("No MCP servers configured."))
    }

    @Test func longNamesWrapAndDescriptionsClip() {
        let names = (1 ... 30).map { "tool_number_\($0)" }
        let lines = CodexCommandOutput.wrapped(names, width: 40)
        #expect(lines.allSatisfy { $0.count <= 40 })
        #expect(lines.joined(separator: " ").replacingOccurrences(of: ", ", with: ",").split(separator: ",").map(String.init) == names)
        #expect(CodexCommandOutput.clipped(String(repeating: "x", count: 200)).count == CodexCommandOutput.lineWidth)
    }

    @Test func hooksOutputGroupsByEvent() throws {
        let entries = try JSONValue.parse(Data(#"""
        [{"cwd":"/p","hooks":[
          {"eventName":"sessionStart","handlerType":"command","command":"./start.sh","displayOrder":0,"enabled":true,"trustStatus":"trusted","source":"user"},
          {"eventName":"preToolUse","handlerType":"command","command":"./guard.sh","matcher":"shell","displayOrder":1,"enabled":true,"trustStatus":"untrusted","source":"project"}
        ],"warnings":["old format"],"errors":[]}]
        """#.utf8)).arrayValue ?? []
        let plain = CodexCommandOutput.hooks(entries).plain
        #expect(plain.contains("SessionStart\n• ./start.sh  user"))
        #expect(plain.contains("PreToolUse\n• ./guard.sh  matcher shell · untrusted · project"))
        #expect(plain.hasSuffix("Warning: old format"))
    }

    @Test func goalOutput() throws {
        #expect(CodexCommandOutput.goal(nil).plain.hasPrefix("No goal set."))
        #expect(CodexCommandOutput.goal(.null).plain.hasPrefix("No goal set."))
        let goal = try JSONValue.parse(Data(#"{"objective":"Ship it","status":"usageLimited","tokensUsed":1200,"tokenBudget":5000,"timeUsedSeconds":75}"#.utf8))
        let plain = CodexCommandOutput.goal(goal).plain
        #expect(plain.hasPrefix("Goal  usage limited\nShip it\n1200 of 5000 tokens · 1m 15s"))
    }
}
