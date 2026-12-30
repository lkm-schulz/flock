import AgentKit
import FlockKit
import HerdrViewUI
import StatuslineKit
import SwiftUI

/// Description of a session whose turn was interrupted or paused: name, workspace, agent, context, and idle time.
struct CutOffSessionLabel: View {
    let workspace: Catalog.Workspace
    let session: Catalog.Session
    let status: SessionStatus?
    /// End of the prompt cache, an estimate; nil while unknown.
    var cachedUntil: Date?
    let issue: String?

    var body: some View {
        VStack(alignment: .leading) {
            Text(session.name).lineLimit(1).help(session.name)
            Text("\(workspace.name) · \((session.provider.flatMap(Provider.init(rawValue:)) ?? .terminal).name)")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            TimelineView(.everyMinute) { _ in
                // The date of the timeline is the start of the minute, before an update in between.
                let details = details(now: Date())
                if !details.characters.isEmpty {
                    Text(details).font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                }
            }
            if let issue {
                Text(issue).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func details(now: Date) -> AttributedString {
        let context = status?.contextTokens.map { used in
            let window = status?.contextWindowSize.map { " of " + StatuslineFormat.tokens($0) } ?? ""
            return AttributedString("Context " + StatuslineFormat.tokens(used) + window)
        }
        let idle = (session.pause?.idleSince ?? status?.idleSince).map {
            AttributedString("idle " + StatuslineFormat.duration(Int(now.timeIntervalSince($0) * 1000)))
        }
        // A paused session gets the time with the wake.
        let cache = cachedUntil == nil && session.pause == nil ? AttributedString("cache state unknown") : cachedUntil.map { end in
            if now <= end { return AttributedString("likely cached") }
            var expired = AttributedString("cache may have expired")
            expired.foregroundColor = .orange
            return expired
        }
        let parts = [context, idle, cache].compactMap(\.self)
        return parts.dropFirst().reduce(parts.first ?? AttributedString()) { $0 + AttributedString(" · ") + $1 }
    }
}
