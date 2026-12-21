import Foundation

/// Git state of the session working directory.
public struct GitStatus: Sendable, Hashable, Codable {
    public var branch: String?
    public var ahead: Int
    public var behind: Int
    public var hasStaged: Bool
    public var hasUnstaged: Bool
    public var hasUntracked: Bool
    public var hasConflicts: Bool

    public var isDirty: Bool { hasStaged || hasUnstaged || hasUntracked || hasConflicts }

    public init(
        branch: String?, ahead: Int = 0, behind: Int = 0, hasStaged: Bool = false, hasUnstaged: Bool = false,
        hasUntracked: Bool = false, hasConflicts: Bool = false
    ) {
        self.branch = branch
        self.ahead = ahead
        self.behind = behind
        self.hasStaged = hasStaged
        self.hasUnstaged = hasUnstaged
        self.hasUntracked = hasUntracked
        self.hasConflicts = hasConflicts
    }

    /// Decodes `git status --porcelain=v2 --branch` output; nil when the output has no branch header (no repository).
    public init?(porcelainV2 output: String) {
        var status = GitStatus(branch: nil)
        var sawHeader = false
        for line in output.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("# branch.head ") {
                sawHeader = true
                let head = String(line.dropFirst("# branch.head ".count))
                status.branch = head == "(detached)" ? nil : head
            } else if line.hasPrefix("# branch.ab ") {
                for part in line.dropFirst("# branch.ab ".count).split(separator: " ") {
                    if part.hasPrefix("+") { status.ahead = Int(part.dropFirst()) ?? 0 }
                    if part.hasPrefix("-") { status.behind = Int(part.dropFirst()) ?? 0 }
                }
            } else if line.hasPrefix("1 ") || line.hasPrefix("2 ") {
                // `1 XY ...`: X is the index (staged) state, Y the worktree state; `.` means unchanged.
                let xy = Array(line.dropFirst(2).prefix(2))
                if xy.count == 2 {
                    status.hasStaged = status.hasStaged || xy[0] != "."
                    status.hasUnstaged = status.hasUnstaged || xy[1] != "."
                }
            } else if line.hasPrefix("u ") {
                status.hasConflicts = true
            } else if line.hasPrefix("? ") {
                status.hasUntracked = true
            }
        }
        guard sawHeader else { return nil }
        self = status
    }
}

/// Usage of one rate-limit window.
public struct RateLimitWindow: Sendable, Hashable, Codable {
    public var usedPercentage: Double?
    public var resetsAt: Date?

    public init(usedPercentage: Double? = nil, resetsAt: Date? = nil) {
        self.usedPercentage = usedPercentage
        self.resetsAt = resetsAt
    }
}

/// Spend limit behind a Claude apps gateway (`rate_limits.spend_limit`); the dollar fields arrive later than the
/// percentage and may stay absent.
public struct SpendLimit: Sendable, Hashable, Codable {
    public var usedPercentage: Double?
    public var resetsAt: Date?
    public var usedUSD: Double?
    public var limitUSD: Double?
    /// Period of the limit as Claude Code reports it, e.g. `monthly`.
    public var period: String?

    public init(
        usedPercentage: Double? = nil, resetsAt: Date? = nil, usedUSD: Double? = nil, limitUSD: Double? = nil,
        period: String? = nil
    ) {
        self.usedPercentage = usedPercentage
        self.resetsAt = resetsAt
        self.usedUSD = usedUSD
        self.limitUSD = limitUSD
        self.period = period
    }
}

/// Repository identity from the `origin` remote (`workspace.repo`).
public struct RepositoryIdentity: Sendable, Hashable, Codable {
    public var host: String?
    /// Owner or namespace path, e.g. `group/subgroup` on GitLab.
    public var owner: String?
    public var name: String

    public init(host: String? = nil, owner: String? = nil, name: String) {
        self.host = host
        self.owner = owner
        self.name = name
    }
}

/// Open pull request or GitLab merge request of the current branch (`pr`).
public struct PullRequestInfo: Sendable, Hashable, Codable {
    public var number: Int
    public var url: URL?
    /// `approved`, `pending`, `changes_requested` or `draft`; may be absent.
    public var reviewState: String?
    public var isMergeRequest: Bool

    public init(number: Int, url: URL? = nil, reviewState: String? = nil, isMergeRequest: Bool = false) {
        self.number = number
        self.url = url
        self.reviewState = reviewState
        self.isMergeRequest = isMergeRequest
    }
}

/// Prompt cache state of the session (`prompt_cache`): the cache timer widget counts down to `expiresAt`.
public struct PromptCache: Sendable, Hashable, Codable {
    public var isWarm: Bool?
    public var expiresAt: Date?
    /// Cache lifetime, e.g. 3600 for `"ttl":"1h"`.
    public var ttlSeconds: Int?
    public var hitRatio: Double?

    public init(isWarm: Bool? = nil, expiresAt: Date? = nil, ttlSeconds: Int? = nil, hitRatio: Double? = nil) {
        self.isWarm = isWarm
        self.expiresAt = expiresAt
        self.ttlSeconds = ttlSeconds
        self.hitRatio = hitRatio
    }
}
