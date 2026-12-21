import KeymapKit

package struct FlockAgentShortcut: Identifiable, Hashable, Sendable {
    package let id: String
    package let title: String
    package let sequences: [[KeyChord]]
    package let defaults: [[KeyChord]]

    package init(id: String, title: String, sequences: [[KeyChord]], defaults: [[KeyChord]]) {
        self.id = id
        self.title = title
        self.sequences = sequences
        self.defaults = defaults
    }
}

package struct FlockAgentShortcuts: Hashable, Sendable {
    package let keymap: AgentKeymap
    package let rows: [FlockAgentShortcut]

    package init(keymap: AgentKeymap, rows: [FlockAgentShortcut]) {
        self.keymap = keymap
        self.rows = rows
    }
}
