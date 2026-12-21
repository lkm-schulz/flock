import AgentKit
import ClaudeKit

extension StatusSnapshot {
    /// Snapshot as the chat shows it: the Claude adapter mapping, with the permission mode the sample sets.
    var session: SessionStatus {
        ClaudeSettings.sessionStatus(self, transcriptModel: nil, transcriptEffort: nil, mode: permissionMode)
    }
}
