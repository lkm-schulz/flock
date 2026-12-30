import AgentKit
import Foundation
import HerdrKit

/// Claude Code statusline state of one session, decoded from the JSON Claude Code passes to the statusline command.
/// Every field is optional: Claude Code omits fields it does not know yet.
public struct StatusSnapshot: Sendable, Hashable {
    public var sessionID: ClaudeSessionID?
    public var sessionName: String?
    public var modelID: String?
    public var modelDisplayName: String?
    public var effort: Effort?
    public var contextUsedPercentage: Double?
    public var contextRemainingPercentage: Double?
    public var contextWindowSize: Int?
    /// `exceeds_200k_tokens`: the latest response used more than 200k tokens, whatever the window size.
    public var exceeds200kTokens: Bool?
    /// Tokens in the context after the latest request: input plus cache creation plus cache read tokens of
    /// `context_window.current_usage` (the ccstatusline `context-length` value).
    public var contextTokens: Int?
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var costUSD: Double?
    /// Session wall-clock duration.
    public var durationMilliseconds: Int?
    public var apiDurationMilliseconds: Int?
    public var linesAdded: Int?
    public var linesRemoved: Int?
    public var currentDirectory: String?
    public var projectDirectory: String?
    public var fiveHourLimit: RateLimitWindow?
    public var sevenDayLimit: RateLimitWindow?
    public var spendLimit: SpendLimit?
    /// `workspace.added_dirs`.
    public var addedDirectories: [String]?
    /// Linked git worktree name (`workspace.git_worktree`), else the worktree session name (`worktree.name`).
    public var worktree: String?
    public var repository: RepositoryIdentity?
    public var pullRequest: PullRequestInfo?
    /// `agent.name`, set when Claude Code runs with `--agent` or agent settings.
    public var agentName: String?
    public var promptCache: PromptCache?
    public var thinkingEnabled: Bool?
    public var fastMode: Bool?
    /// Claude Code version.
    public var version: String?
    /// `output_style.name`, e.g. `default`.
    public var outputStyle: String?
    /// `vim.mode`, e.g. `NORMAL`; nil when vim mode is off.
    public var vimMode: String?
    /// Not part of the statusline JSON.
    public var git: GitStatus?
    /// Not part of the statusline JSON, which carries no permission mode; the chat fills it from the transcript.
    public var permissionMode: PermissionMode?
    /// When the statusline JSON was written.
    public var capturedAt: Date

    public init(
        sessionID: ClaudeSessionID? = nil, sessionName: String? = nil, modelID: String? = nil,
        modelDisplayName: String? = nil, effort: Effort? = nil, contextUsedPercentage: Double? = nil,
        contextWindowSize: Int? = nil, inputTokens: Int? = nil, outputTokens: Int? = nil, costUSD: Double? = nil,
        durationMilliseconds: Int? = nil, apiDurationMilliseconds: Int? = nil, linesAdded: Int? = nil,
        linesRemoved: Int? = nil, currentDirectory: String? = nil, projectDirectory: String? = nil,
        fiveHourLimit: RateLimitWindow? = nil, sevenDayLimit: RateLimitWindow? = nil, git: GitStatus? = nil,
        capturedAt: Date = Date(), contextTokens: Int? = nil, promptCache: PromptCache? = nil,
        thinkingEnabled: Bool? = nil, fastMode: Bool? = nil, version: String? = nil, outputStyle: String? = nil,
        vimMode: String? = nil
    ) {
        self.outputStyle = outputStyle
        self.vimMode = vimMode
        self.contextTokens = contextTokens
        self.promptCache = promptCache
        self.thinkingEnabled = thinkingEnabled
        self.fastMode = fastMode
        self.version = version
        self.sessionID = sessionID
        self.sessionName = sessionName
        self.modelID = modelID
        self.modelDisplayName = modelDisplayName
        self.effort = effort
        self.contextUsedPercentage = contextUsedPercentage
        self.contextWindowSize = contextWindowSize
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.costUSD = costUSD
        self.durationMilliseconds = durationMilliseconds
        self.apiDurationMilliseconds = apiDurationMilliseconds
        self.linesAdded = linesAdded
        self.linesRemoved = linesRemoved
        self.currentDirectory = currentDirectory
        self.projectDirectory = projectDirectory
        self.fiveHourLimit = fiveHourLimit
        self.sevenDayLimit = sevenDayLimit
        self.git = git
        self.capturedAt = capturedAt
    }

    /// Decodes statusline JSON (fields per docs/research/claude-code.md#statusline). Unknown fields are ignored;
    /// `prompt_id`, `transcript_path` and the prompt cache miss statistics have no field.
    public init(statusline json: JSONValue, capturedAt: Date) {
        func limit(_ value: JSONValue?) -> RateLimitWindow? {
            guard let value else { return nil }
            let resets: Date? = value["resets_at"]?.doubleValue.map { Date(timeIntervalSince1970: $0) }
                ?? value["resets_at"]?.stringValue.flatMap { try? Date($0, strategy: .iso8601) }
            return RateLimitWindow(usedPercentage: value["used_percentage"]?.doubleValue, resetsAt: resets)
        }
        let context = json["context_window"], cost = json["cost"]
        let usage = context?["current_usage"]
        let usageTokens = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]
            .compactMap { usage?[$0]?.intValue }
        let cache = json["prompt_cache"].map { cache in
            PromptCache(
                isWarm: cache["warm"]?.boolValue,
                expiresAt: cache["expires_at"]?.doubleValue.map { Date(timeIntervalSince1970: $0) },
                ttlSeconds: cache["ttl"]?.stringValue.flatMap(Self.seconds),
                hitRatio: cache["hit_ratio"]?.doubleValue
            )
        }
        self.init(
            sessionID: json["session_id"]?.stringValue.map(ClaudeSessionID.init(rawValue:)),
            sessionName: json["session_name"]?.stringValue,
            modelID: json["model"]?["id"]?.stringValue,
            modelDisplayName: json["model"]?["display_name"]?.stringValue,
            effort: json["effort"]?["level"]?.stringValue.flatMap(Effort.init(rawValue:)),
            contextUsedPercentage: context?["used_percentage"]?.doubleValue,
            contextWindowSize: context?["context_window_size"]?.intValue,
            inputTokens: context?["total_input_tokens"]?.intValue,
            outputTokens: context?["total_output_tokens"]?.intValue,
            costUSD: cost?["total_cost_usd"]?.doubleValue,
            durationMilliseconds: cost?["total_duration_ms"]?.intValue,
            apiDurationMilliseconds: cost?["total_api_duration_ms"]?.intValue,
            linesAdded: cost?["total_lines_added"]?.intValue,
            linesRemoved: cost?["total_lines_removed"]?.intValue,
            currentDirectory: json["workspace"]?["current_dir"]?.stringValue ?? json["cwd"]?.stringValue,
            projectDirectory: json["workspace"]?["project_dir"]?.stringValue,
            fiveHourLimit: limit(json["rate_limits"]?["five_hour"]),
            sevenDayLimit: limit(json["rate_limits"]?["seven_day"]),
            capturedAt: capturedAt,
            contextTokens: usageTokens.isEmpty ? nil : usageTokens.reduce(0, +),
            promptCache: cache,
            thinkingEnabled: json["thinking"]?["enabled"]?.boolValue,
            fastMode: json["fast_mode"]?.boolValue,
            version: json["version"]?.stringValue,
            outputStyle: json["output_style"]?["name"]?.stringValue,
            vimMode: json["vim"]?["mode"]?.stringValue
        )
        contextRemainingPercentage = context?["remaining_percentage"]?.doubleValue
        exceeds200kTokens = json["exceeds_200k_tokens"]?.boolValue
        if let spend = json["rate_limits"]?["spend_limit"], let window = limit(spend) {
            spendLimit = SpendLimit(
                usedPercentage: window.usedPercentage, resetsAt: window.resetsAt, usedUSD: spend["used_usd"]?.doubleValue,
                limitUSD: spend["limit_usd"]?.doubleValue, period: spend["period"]?.stringValue
            )
        }
        let workspace = json["workspace"]
        addedDirectories = workspace?["added_dirs"]?.arrayValue?.compactMap(\.stringValue)
        worktree = workspace?["git_worktree"]?.stringValue ?? json["worktree"]?["name"]?.stringValue
        if let repo = workspace?["repo"], let name = repo["name"]?.stringValue {
            repository = RepositoryIdentity(host: repo["host"]?.stringValue, owner: repo["owner"]?.stringValue, name: name)
        }
        if let pr = json["pr"], let number = pr["number"]?.intValue {
            pullRequest = PullRequestInfo(
                number: number, url: pr["url"]?.stringValue.flatMap(URL.init(string:)),
                reviewState: pr["review_state"]?.stringValue, isMergeRequest: pr["kind"]?.stringValue == "mr"
            )
        }
        agentName = json["agent"]?["name"]?.stringValue
    }

    /// Seconds of a duration such as `5m`, `1h` or `300s`.
    static func seconds(_ text: String) -> Int? {
        guard let unit = text.last, let value = Int(text.dropLast()) else { return Int(text) }
        switch unit {
        case "s": return value
        case "m": return value * 60
        case "h": return value * 3600
        default: return nil
        }
    }
}
