import AgentKit
import ClaudeKit

extension StatusSnapshot {
    /// Snapshot as the chat shows it: the mapping of `ClaudeSettings`, with the permission mode the sample sets.
    var session: SessionStatus {
        ClaudeSettings.sessionStatus(self, transcriptModel: nil, transcriptEffort: nil, mode: permissionMode)
    }
}
