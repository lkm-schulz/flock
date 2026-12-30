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
