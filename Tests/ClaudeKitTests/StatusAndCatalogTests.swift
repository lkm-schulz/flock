@testable import ClaudeKit
import AgentKit
import Foundation
import HerdrKit
import Testing

@Suite struct StatuslineTests {
    /// Statusline JSON of Claude Code 2.1.326, trimmed.
    static let sample = #"""
    {"session_id":"s1","effort":{"level":"medium"},"model":{"id":"claude-haiku-5-5","display_name":"Haiku 5.5"},
     "workspace":{"current_dir":"/tmp/proj"},"version":"2.1.326",
     "cost":{"total_cost_usd":0.17,"total_duration_ms":648342},
     "context_window":{"context_window_size":1000000,"current_usage":{"input_tokens":2,"output_tokens":3,
       "cache_creation_input_tokens":100,"cache_read_input_tokens":47398},"used_percentage":6},
     "prompt_cache":{"warm":true,"ttl":"1h","expires_at":1794909666,"hit_ratio":0.5},
     "fast_mode":false,"thinking":{"enabled":true},"output_style":{"name":"default"},"vim":{"mode":"INSERT"}}
    """#

    /// Fields of newer Claude Code versions: spend limit, repository, pull request, worktree, agent.
    static let extended = #"""
    {"context_window":{"used_percentage":30,"remaining_percentage":70},"exceeds_200k_tokens":true,
     "rate_limits":{"spend_limit":{"used_percentage":24,"used_usd":12,"limit_usd":50,"period":"monthly"}},
     "workspace":{"added_dirs":["/a","/b"],"git_worktree":"wt","repo":{"host":"github.com","owner":"me","name":"app"}},
     "pr":{"number":12,"url":"https://github.com/me/app/pull/12","review_state":"changes_requested"},
     "agent":{"name":"reviewer"}}
    """#

    @Test func decodesStatuslineExtras() throws {
        let status = StatusSnapshot(statusline: try JSONValue.parse(Data(Self.sample.utf8)), capturedAt: Date())
        #expect(status.contextTokens == 47500)
        #expect(status.promptCache == PromptCache(
            isWarm: true, expiresAt: Date(timeIntervalSince1970: 1_794_909_666), ttlSeconds: 3600, hitRatio: 0.5
        ))
        #expect(status.thinkingEnabled == true)
        #expect(status.fastMode == false)
        #expect(status.version == "2.1.326")
        #expect(status.outputStyle == "default")
        #expect(status.vimMode == "INSERT")
    }

    @Test func decodesNewerFields() throws {
        let status = StatusSnapshot(statusline: try JSONValue.parse(Data(Self.extended.utf8)), capturedAt: Date())
        #expect(status.contextRemainingPercentage == 70)
        #expect(status.exceeds200kTokens == true)
        #expect(status.spendLimit == SpendLimit(usedPercentage: 24, usedUSD: 12, limitUSD: 50, period: "monthly"))
        #expect(status.addedDirectories == ["/a", "/b"])
        #expect(status.worktree == "wt")
        #expect(status.repository == RepositoryIdentity(host: "github.com", owner: "me", name: "app"))
        #expect(status.pullRequest == PullRequestInfo(
            number: 12, url: URL(string: "https://github.com/me/app/pull/12"), reviewState: "changes_requested"
        ))
        #expect(status.agentName == "reviewer")
        #expect(status.permissionMode == nil)
    }
}

@Suite struct SlashCommandCatalogTests {
    static func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @Test func discoversCommandsSkillsAndPlugins() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "catalog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let claude = root.appending(path: "home/.claude"), project = root.appending(path: "project")
        let plugin = root.appending(path: "cache/tools/1.0.0")
        try Self.write("---\ndescription: \"Review a PR\"\nargument-hint: <pr>\n---\nBody\n", to: claude.appending(path: "commands/review-pr.md"))
        try Self.write("Deploy the app\n\nMore text\n", to: claude.appending(path: "commands/ops/deploy.md"))
        try Self.write("---\ndescription: user version\n---\n", to: claude.appending(path: "commands/shared.md"))
        try Self.write("---\ndescription: shadowed\n---\n", to: claude.appending(path: "commands/compact.md"))
        try Self.write("---\nname: caveman\ndescription: >\n  Terse voice,\n  every fact kept.\n---\n", to: claude.appending(path: "skills/caveman/SKILL.md"))
        try Self.write("---\nname: internal\nuser-invocable: false\n---\n", to: claude.appending(path: "skills/internal/SKILL.md"))
        try Self.write("no skill file", to: claude.appending(path: "skills/synced/README"))
        try Self.write("---\ndescription: project version\n---\n", to: project.appending(path: ".claude/commands/shared.md"))
        try Self.write("---\ndescription: Lint it\n---\n", to: plugin.appending(path: "commands/lint.md"))
        try Self.write(#"{"enabledPlugins":{"tools@market":true,"off@market":true}}"#, to: claude.appending(path: "settings.json"))
        try Self.write(#"{"enabledPlugins":{"off@market":false}}"#, to: project.appending(path: ".claude/settings.json"))
        try Self.write(#"""
        {"version":2,"plugins":{
         "tools@market":[{"scope":"user","installPath":"\#(plugin.path)"}],
         "off@market":[{"scope":"user","installPath":"\#(plugin.path)"}]}}
        """#, to: claude.appending(path: "plugins/installed_plugins.json"))

        let commands = await FileSlashCommandCatalog(claudeDirectory: claude).commands(projectDirectory: project)
        let custom = commands.filter { $0.source != .builtIn }
        #expect(custom == [
            SlashCommandInfo(name: "shared", description: "project version", source: .project),
            SlashCommandInfo(name: "ops:deploy", description: "Deploy the app", source: .user),
            SlashCommandInfo(name: "review-pr", description: "Review a PR", argumentHint: "<pr>", source: .user),
            SlashCommandInfo(name: "caveman", description: "Terse voice, every fact kept.", source: .user),
            SlashCommandInfo(name: "tools:lint", description: "Lint it", source: .plugin("tools")),
        ])
        #expect(commands.first { $0.name == "compact" }?.source == .builtIn)
        #expect(Set(commands.map(\.name)).count == commands.count)
    }
}
