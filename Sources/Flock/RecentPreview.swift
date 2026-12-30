import FlockKit
import HerdrViewUI
import StatuslineKit
import SwiftUI

/// Preview of one session in the session browser: last context, facts, and the last exchange.
struct RecentPreview: View {
    let session: RecentSession
    let source: RecentSource
    /// Receives the facts of the session, read again when the preview opens.
    let update: (SessionFactsReport) -> Void
    let open: () -> Void
    @State private var exchange: SessionPreview?
    @State private var isLoading = true
    @State private var issue: String?
    @State private var factsIssue: String?
    /// Revision of the session the facts were last read for.
    @State private var factsRevision: RecentSession.Revision?
    @ScaledMetric private var width = NSFont.systemFontSize * 29

    private var facts: SessionFacts { session.facts }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.name).font(.headline).lineLimit(2)
                Text(subtitle).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            if session.provider != .terminal { context }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 4) {
                fact("Started", facts.started.map(RecentFormat.date))
                fact("Last active", facts.lastActive.map(RecentFormat.date))
                if !session.isOpen { fact("Archived", session.archivedAt.map(RecentFormat.date)) }
                fact("Messages", messages)
                fact("Size", facts.bytes.map(RecentFormat.size))
                if let notes = session.notes, !notes.isEmpty { fact("Notes", notes) }
            }
            if let factsIssue { Text(factsIssue).foregroundStyle(.secondary).textSelection(.enabled) }
            if session.provider != .terminal { lastExchange }
            HStack {
                Spacer()
                Button(session.actionTitle, action: open).keyboardShortcut(.defaultAction)
            }
        }
        // A popover inherits the line limit of the table cell.
        .lineLimit(nil)
        .padding()
        .frame(width: width)
        .task(id: session.revision) { await loadFacts() }
        .task(id: session.revision) { await loadExchange() }
    }

    private func loadFacts() async {
        do {
            let report = try await source.facts(session.id)
            guard !Task.isCancelled else { return }
            update(report)
            factsIssue = report.issue
            factsRevision = session.revision
        } catch {
            if !Task.isCancelled { factsIssue = "Couldn’t load session details: \(error.localizedDescription)" }
        }
    }

    private func loadExchange() async {
        do {
            let result = try await source.lastExchange(session.id)
            guard !Task.isCancelled else { return }
            exchange = result
            issue = nil
        } catch {
            guard !Task.isCancelled else { return }
            exchange = nil
            issue = "Couldn’t load messages: \(error.localizedDescription)"
        }
        isLoading = false
    }

    /// Earlier facts can miss a later request, which renews the cache.
    private var isCacheExpired: Bool {
        guard let expiry = facts.cacheExpiry, factsRevision == session.revision, !session.isWorking else { return false }
        return expiry <= Date()
    }

    private var subtitle: String {
        let agent = [session.provider.name, facts.model].compactMap(\.self).joined(separator: ", ")
        return [session.workspace, agent, session.isOpen ? "Open" : "Archived"].joined(separator: " · ")
    }

    private var messages: String? {
        facts.messages.map { count in
            count.formatted() + (facts.prompts.map { " (\($0.formatted()) from you)" } ?? "")
        }
    }

    private var context: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let tokens = facts.contextTokens {
                let count = RecentFormat.tokens(tokens)
                HStack(alignment: .firstTextBaseline) {
                    Text("\(count) tokens").fontWeight(.semibold)
                    Text(facts.contextWindow.map { "of \(StatuslineFormat.tokens($0)) in the last context" } ?? "in the last context")
                        .foregroundStyle(.secondary)
                }
                if let percentage = session.contextPercentage {
                    ProgressView(value: min(100, percentage), total: 100)
                        .accessibilityLabel("Context")
                }
                if isCacheExpired {
                    Text("Prompt cache expired. The first message sends all \(count) tokens again uncached.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                HStack {
                    Text("Last context")
                    Text(RecentFormat.unknown)
                }
                .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private var lastExchange: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let exchange {
                FittingScrollView(maxHeight: width / 2) {
                    VStack(alignment: .leading, spacing: 4) { LastExchange(preview: exchange) }
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
            } else if let issue {
                Text(issue).foregroundStyle(.secondary).textSelection(.enabled)
            } else if isLoading {
                InlineProgress("Loading messages…").foregroundStyle(.secondary)
            } else {
                Text("No recorded messages").foregroundStyle(.secondary)
            }
        }
    }

    private func fact(_ label: LocalizedStringKey, _ value: String?) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value ?? RecentFormat.unknown).lineLimit(3)
        }
    }
}

enum RecentFormat {
    static let unknown = "—"

    static func tokens(_ count: Int) -> String {
        // Tenths of a thousand carry no information at this size.
        StatuslineFormat.tokens(count >= 10_000 && count < 999_500 ? (count + 500) / 1000 * 1000 : count)
    }

    static func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }

    static func date(_ date: Date) -> String {
        let calendar = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDateInToday(date) { return "Today \(time)" }
        if calendar.isDateInYesterday(date) { return "Yesterday \(time)" }
        let isThisYear = calendar.isDate(date, equalTo: Date(), toGranularity: .year)
        let day = Date.FormatStyle.dateTime.month(.abbreviated).day()
        return date.formatted(isThisYear ? day.hour().minute() : day.year())
    }
}

extension RecentSession {
    var actionTitle: LocalizedStringKey { isOpen ? "Show" : "Resume" }
}
