import Foundation

/// Which paused or interrupted sessions the user wants to resume. At first the ones that are likely still in the prompt cache.
///
/// A choice of the user stays, also while the session is off the list for a moment. Every wake sets the other choices
/// again, because more caches may have expired.
package struct ResumeChoices: Equatable {
    package struct Choice: Identifiable, Equatable {
        package let id: String
        fileprivate let cachedUntil: Date?
        fileprivate let isCached: Bool
        fileprivate var chosen: Bool?
        package var resumes: Bool {
            get { chosen ?? isCached }
            set { chosen = newValue }
        }
    }

    package var choices: [Choice] = []
    /// Choices of undecided sessions that are off the list.
    private var absent: [Choice] = []
    private var slept: TimeInterval?

    package init() {}

    package var resumed: [String] { choices.filter(\.resumes).map(\.id) }
    package var stopped: [String] { choices.filter { !$0.resumes }.map(\.id) }

    /// Takes the end of the prompt cache per listed session, nil while unknown. `slept` grows with every wake.
    /// `undecided` names the sessions off the list that keep their choice.
    package mutating func update(_ sessions: [(id: String, cachedUntil: Date?)], undecided: Set<String> = [], slept: TimeInterval,
                                 now: Date = Date()) {
        let woke = slept != self.slept
        self.slept = slept
        let known = choices + absent, listed = Set(sessions.map(\.id))
        absent = known.filter { undecided.contains($0.id) && !listed.contains($0.id) }.map {
            woke ? Choice(id: $0.id, cachedUntil: $0.cachedUntil, isCached: $0.cachedUntil.map { $0 >= now } == true, chosen: $0.chosen) : $0
        }
        choices = sessions.map { id, end in
            let previous = known.first { $0.id == id }
            if let previous, !woke, previous.cachedUntil == end { return previous }
            return Choice(id: id, cachedUntil: end, isCached: end.map { $0 >= now } == true, chosen: previous?.chosen)
        }
    }
}
