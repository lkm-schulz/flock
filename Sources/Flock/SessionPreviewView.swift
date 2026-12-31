import FlockKit
import HerdrKit
import FlockUI
import SwiftUI

struct SessionPreviewView: View {
    let id: String
    let sessionStore: SessionCatalogStore
    @AppStorage(LocalGeneration.Key.summaries, store: LocalGeneration.preferences) private var policy = LocalGeneration.automatic
    @ScaledMetric private var width = NSFont.systemFontSize * 26

    var body: some View {
        VStack(alignment: .leading) {
            if sessionStore.outdatedSettings.contains(PaneID(rawValue: id)),
               let session = sessionStore.catalog.session(id),
               session.native, session.handoffTerminalID == nil, session.provider.flatMap(Provider.init)?.canReload == true {
                let reload = ReloadSessionButton(id: session.id, status: session.status, sessionStore: sessionStore)
                Label("Settings have changed", systemImage: OutdatedSettingsIcon.symbol)
                    .font(.headline)
                Text(reload.isIdle || reload.isReloading
                     ? "Reload this session to apply the new settings."
                     : "Reload when the session is idle.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                reload.labelStyle(.titleOnly)
                Divider()
            }
            FittingScrollView(maxHeight: width) {
                ActivityDetail(id: id, scope: .preview, policy: policy)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .padding()
        .frame(width: width)
    }
}

extension Text {
    /// Text of an agent with its inline Markdown styles.
    init(agentMarkdown source: String) {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        if let content = try? AttributedString(markdown: source, options: options) {
            self.init(content)
        } else {
            self.init(verbatim: source)
        }
    }
}

/// Last prompt of the user and the reply after the prompt.
struct LastExchange: View {
    let preview: SessionPreview
    var isClamped = false

    var body: some View {
        if let request = preview.request {
            Text("You").font(.caption).foregroundStyle(.secondary)
            Text(request).lineLimit(isClamped ? 2 : nil)
        }
        if let update = preview.update {
            Text("Agent").font(.caption).foregroundStyle(.secondary)
            Text(agentMarkdown: update).lineLimit(isClamped ? 4 : nil)
        }
    }
}

struct ReloadSessionButton: View {
    let id: String
    let status: String
    let sessionStore: SessionCatalogStore

    var isIdle: Bool { ["idle", "done"].contains(status) }
    var isReloading: Bool { sessionStore.reloading.contains(id) }

    var body: some View {
        Button(isReloading ? "Reloading…" : "Reload Session", systemImage: OutdatedSettingsIcon.symbol) {
            Task {
                do { try await sessionStore.reload(id) }
                catch { sessionStore.actionError = error.localizedDescription }
            }
        }
        .disabled(isReloading || !isIdle)
    }
}

struct ActivityDetail: View {
    let id: String
    let scope: ActivityScope
    let policy: LocalGeneration
    @State private var report: SessionActivityReport?
    @State private var issue: String?
    @State private var generating = false
    @State private var page = 0

    private struct Load: Equatable {
        let page: Int
        let policy: LocalGeneration
    }

    // Queue visible rows in the app so closing a digest can cancel queued work before IPC.
    private static var previous: Task<Void, Never>?

    private static func generate(_ id: String, scope: ActivityScope, page: Int) async throws -> FlockUpdate {
        let task = Task { [previous] in
            await previous?.value
            try Task.checkCancellation()
            return try await FlockClient().perform(.activity(session: id, scope: scope, generate: true, page: page))
        }
        previous = Task { _ = await task.result }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: scope == .preview ? 8 : nil) {
            if let report {
                if scope == .catchUp {
                    if let readIssue = report.readIssue {
                        Text(readIssue).foregroundStyle(.secondary)
                    } else if report.hasReadBoundary {
                        Text(report.unseen == 1 ? "1 new turn" : "\(report.unseen) new turns")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        Text("No earlier visit recorded").foregroundStyle(.secondary)
                    }
                }
                if scope == .catchUp, report.earlier || report.page > 0 {
                    HStack {
                        Button("Earlier") { page = report.page + 1 }.disabled(!report.earlier)
                        Button("Newer") { page = report.page - 1 }.disabled(report.page == 0)
                    }
                }
                if scope != .digest, report.page == 0, let blocking = report.preview.blocking {
                    Label("Waiting for you", systemImage: "person.crop.circle.badge.questionmark").font(.headline)
                    Text(blocking)
                    Divider()
                }
                if let summary = report.summary, policy != .off {
                    let total = scope == .catchUp ? report.unseen : report.turns
                    let heading = report.page > 0 ? "Earlier activity" : total > report.covered ? "Recent highlights" : "Recent activity"
                    if scope != .digest {
                        Label(heading, systemImage: "sparkles")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text(agentMarkdown: summary)
                    if report.exchanges.count > report.covered {
                        Text("Only the last \(report.covered) of \(report.exchanges.count) turns could be summarized.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else if report.page == 0 {
                    LastExchange(preview: report.preview, isClamped: scope != .preview)
                    if report.preview.request == nil && report.preview.update == nil && report.activity == nil {
                        Text("No messages yet").foregroundStyle(.secondary)
                    }
                }
                if let activity = report.activity, scope != .preview || report.preview.update == nil {
                    if scope == .digest, report.summary != nil {
                        ActivityDisclosure(title: "Tool activity") {
                            Text(activity).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(activity).font(.caption).foregroundStyle(.secondary).lineLimit(scope == .digest ? 2 : nil)
                    }
                }
                if scope == .catchUp, !report.exchanges.isEmpty {
                    ActivityDisclosure(title: "Conversation excerpts (\(report.exchanges.count))") {
                        ForEach(report.exchanges.indices, id: \.self) { index in
                            let exchange = report.exchanges[index]
                            VStack(alignment: .leading) {
                                if let request = exchange.request { Text(request).fontWeight(.medium) }
                                if let update = exchange.update { Text(agentMarkdown: update).foregroundStyle(.secondary) }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical)
                        }
                    }
                }
                if generating { InlineProgress("Summarizing…").font(.subheadline).foregroundStyle(.secondary) }
            } else if issue == nil {
                InlineProgress("Loading activity…").font(.subheadline).foregroundStyle(.secondary)
            }
            if let issue { Text(issue).foregroundStyle(.secondary) }
        }
        .task(id: Load(page: page, policy: policy)) {
            report = nil
            issue = nil
            generating = false
            do {
                let client = FlockClient()
                let result = try await client.perform(.activity(session: id, scope: scope, generate: false, page: page))
                try Task.checkCancellation()
                guard let snapshot = result.activity else {
                    issue = "Couldn’t load activity: session unavailable"
                    return
                }
                report = snapshot
                guard snapshot.summary == nil, policy.allowed,
                      snapshot.preview.update != nil || snapshot.activity != nil || snapshot.page > 0 else { return }
                // Avoid inference for rows that only pass through the viewport.
                try await Task.sleep(for: .milliseconds(350))
                generating = true
                let response = try await Self.generate(id, scope: scope, page: page)
                try Task.checkCancellation()
                report = response.activity ?? snapshot
                generating = false
            } catch {
                if !Task.isCancelled {
                    generating = false
                    issue = "Couldn’t load activity: \(error.localizedDescription)"
                }
            }
        }
    }
}

private struct ActivityDisclosure<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder let content: Content
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            content
        } label: {
            Text(title)
                .contentShape(Rectangle())
                .onTapGesture { withAnimation { expanded.toggle() } }
        }
    }
}
