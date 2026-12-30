import Foundation
import Observation

struct MissingSessionFolder: LocalizedError {
    let path: String
    var errorDescription: String? { "Additional folder unavailable: \(path)" }
}

@MainActor @Observable
package final class SessionDraft {
    package var launch: SessionLaunch
    package var launching: Provider?
    package var switchedAway = false
    package private(set) var focusRequest = 0

    package func reopen(useWorkspaceDirectory: Bool = false) {
        if useWorkspaceDirectory, launching == nil {
            launch.directory = launch.initialDirectory
            launch.resume = ""
            launch.additionalDirectories = []
            launch.newWorktree = false
            launch.role = nil
        }
        switchedAway = false
        focusRequest += 1
    }

    package init(initialDirectory: String) {
        launch = SessionLaunch(directory: initialDirectory)
    }

    package func sidebarDirectory(focused: Bool) -> String? {
        guard focused || !switchedAway else { return nil }
        return launch.sidebarDirectory(focused: focused)
    }
}

package struct SessionLaunch: Equatable {
    package static let providers: [Provider] = [.codex, .claude, .antigravity, .terminal]
    package var selection = Provider.codex
    package var directory: String {
        didSet { if directory != oldValue { role = nil } }
    }
    package var role: SessionRole?
    package var resume = ""
    package var additionalDirectories = [String]()
    package var newWorktree = false

    package var hasOptions: Bool { role != nil || newWorktree || !additionalDirectories.isEmpty }

    fileprivate let initialDirectory: String

    package init(directory: String) {
        initialDirectory = directory
        self.directory = directory
    }

    package func sidebarDirectory(focused: Bool) -> String? {
        focused || hasOptions || resumeID != nil || directory != initialDirectory ? directory : nil
    }

    package var resumeID: String? {
        let id = resume.trimmingCharacters(in: .whitespacesAndNewlines)
        return id.isEmpty ? nil : id
    }

    package func available(_ provider: Provider) -> Bool {
        if let role { return role.provider == provider }
        if newWorktree { return provider == .claude }
        return provider != .terminal || (resumeID == nil && additionalDirectories.isEmpty)
    }

    package func canStart(_ provider: Provider) -> Bool {
        available(provider) && (!hasOptions || resumeID == nil) && !directory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    package var selected: Provider { role?.provider ?? (available(selection) ? selection : (newWorktree ? .claude : .codex)) }

    package mutating func move(_ step: Int) {
        let choices = Self.providers.filter(available)
        let index = choices.firstIndex(of: selected) ?? 0
        selection = choices[(index + step + choices.count) % choices.count]
    }
}
