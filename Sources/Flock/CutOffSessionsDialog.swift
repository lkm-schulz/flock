import FlockKit
import SwiftUI

/// List of sessions whose turn was cut off, with a choice of the ones to resume. `PausedSessions` and
/// `InterruptedSessions` supply the wording and the actions, and `CutOffDecision` holds the state, which outlives the
/// sheet. The presenter closes the sheet once no session is left.
struct CutOffSessionsDialog: View {
    struct Wording {
        let title: String
        let message: String
        /// Verb and progress of the button for the checked sessions.
        let resume: String, resuming: String
        /// Title and progress of the button that resumes no session.
        let endAll: String, ending: String
    }

    @Bindable var decision: CutOffDecision
    let wording: Wording
    /// Resumes the sessions and ends the other ones. Sessions that failed stay, with an issue.
    let decide: ([String]) -> Void

    private var resumed: [String] { decision.choices.resumed }

    private var resumeTitle: String {
        if decision.progress == .resuming { return wording.resuming }
        return switch resumed.count {
        case 0: wording.resume
        case 1: "\(wording.resume) 1 Session"
        case let count: "\(wording.resume) \(count) Sessions"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(wording.title).font(.headline)
                Text(wording.message).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 0) {
                Toggle(sources: $decision.choices.choices, isOn: \.resumes) { Text("All sessions").foregroundStyle(.secondary).padding(.leading, 4) }
                    .toggleStyle(.checkbox).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(.quaternary.opacity(0.5))
                Divider()
                ViewThatFits(in: .vertical) {
                    rows
                    ScrollView { rows }
                }
                // Ends within a row, which shows that the list scrolls.
                .frame(maxHeight: 352)
                .fixedSize(horizontal: false, vertical: true)
            }
            .background(.quaternary.opacity(0.4))
            .clipShape(.rect(cornerRadius: 10))
            if let issue = decision.issue { Text(issue).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button(decision.progress == .ending ? wording.ending : wording.endAll) { decide([]) }
                Button(resumeTitle) { decide(resumed) }
                    // Return must never end a session.
                    .keyboardShortcut(decision.choices.stopped.isEmpty ? .defaultAction : nil)
                    .buttonStyle(.borderedProminent).disabled(resumed.isEmpty)
            }
        }
        .disabled(decision.progress != nil)
        .padding(20)
        .frame(width: 500)
        .interactiveDismissDisabled()
        .task {
            // Codex reports token usage some time after the session reconnects.
            while !Task.isCancelled {
                if let latest = try? await FlockClient().perform(.cutOffStatuses).statuses { decision.receive(latest) }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(decision.entries, id: \.session.id) { workspace, session in
                if session.id != decision.entries.first?.session.id { Divider().padding(.leading, 12) }
                HStack {
                    Toggle(isOn: choice(session.id)) {
                        CutOffSessionLabel(workspace: workspace, session: session, status: decision.statuses[session.id],
                                           cachedUntil: decision.cachedUntil(session), issue: decision.issues[session.id])
                            .padding(.leading, 4)
                    }
                    .toggleStyle(.checkbox).frame(maxWidth: .infinity, alignment: .leading)
                    if decision.pending == session.id { ProgressView().controlSize(.small) }
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
            }
        }
    }

    private func choice(_ id: String) -> Binding<Bool> {
        Binding {
            resumed.contains(id)
        } set: { value in
            if let index = decision.choices.choices.firstIndex(where: { $0.id == id }) { decision.choices.choices[index].resumes = value }
        }
    }
}
