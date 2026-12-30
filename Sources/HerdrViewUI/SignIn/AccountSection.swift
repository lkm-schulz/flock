import AgentKit
import SwiftUI

/// Account of an agent in Settings: status of the running sessions, usage limits, sign-in, and sign-out.
package struct AccountSection<Actions: View>: View {
    let agent: AgentKind
    /// Nil shows the plan of the account.
    let plan: String?
    let limits: [(title: String, used: String)]
    let writable: Bool
    let actions: Actions
    @Environment(AppServices.self) private var services
    @State private var id = UUID()
    @State private var confirmsSignOut = false

    package init(agent: AgentKind, plan: String?, limits: [(title: String, used: String)], writable: Bool,
                 @ViewBuilder actions: () -> Actions) {
        self.agent = agent
        self.plan = plan
        self.limits = limits
        self.writable = writable
        self.actions = actions()
    }

    package var body: some View {
        if let signIn = services.signIn, let details = signIn.agent(agent) {
            let account = signIn.account(agent)
            Section {
                rows(account, details)
                if let problem = signIn.errors[agent] ?? account.problem ?? account.checkProblem ?? signIn.updateProblem,
                   account.activity == nil {
                    Text(problem).foregroundStyle(.orange).textSelection(.enabled)
                }
            } footer: {
                HStack {
                    Spacer()
                    actions
                    if writable { buttons(account, details, signIn) }
                }
            }
            .onAppear { signIn.watch(agent, as: id) }
            .onDisappear { signIn.unwatch(id) }
            .confirmationDialog("Sign out of \(details.name) for all projects?", isPresented: $confirmsSignOut) {
                Button("Sign Out", role: .destructive) { Task { await signIn.perform(.signOut, on: agent) } }
            }
        }
    }

    @ViewBuilder private func rows(_ account: AgentAccount, _ details: SignInCenter.Agent) -> some View {
        LabeledContent("Account") {
            switch account.activity {
            case .signingIn: progress(details.prompt.waiting)
            case .restarting: progress("Restarting \(details.name)…")
            case nil:
                Text(account.statusLine)
                    .foregroundStyle(account.status == .signedOut ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .textSelection(.enabled)
            }
        }
        if account.status != .signedOut {
            if let plan = plan ?? account.plan { LabeledContent("Plan", value: plan) }
            ForEach(limits.indices, id: \.self) { LabeledContent(limits[$0].title, value: limits[$0].used) }
        }
        LabeledContent("Running sessions") {
            Text(account.sessionLine)
                .foregroundStyle(account.status == .restartRequired ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
        }
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(text)
        }
    }

    @ViewBuilder private func buttons(_ account: AgentAccount, _ details: SignInCenter.Agent, _ signIn: SignInCenter) -> some View {
        let busy = signIn.pending[agent] != nil
        switch (account.activity, account.status) {
        case (nil, _) where account.provider != nil: EmptyView()
        case (.signingIn, _): Button("Cancel") { Task { await signIn.perform(.cancel, on: agent) } }
        case (.restarting, _): EmptyView()
        case (nil, .signedIn):
            Button("Sign Out…") { confirmsSignOut = true }.disabled(busy)
            Button("Switch Account…") { signIn.open(agent, switching: true) }.disabled(busy)
        case (nil, .restartRequired): Button("Restart \(details.name)…") { signIn.open(agent) }.disabled(busy)
        case (nil, .signedOut), (nil, .unknown): Button("Sign In…") { signIn.open(agent) }.disabled(busy)
        }
    }
}

extension AgentAccount {
    /// Name of the account, or why there is none.
    package var statusLine: String {
        if let provider { return provider }
        return switch status {
        case .signedOut: "Signed out"
        case .unknown: "Unknown"
        case .signedIn, .restartRequired: name ?? "Signed in"
        }
    }

    var sessionLine: String {
        guard sessions > 0 else { return "None" }
        return switch status {
        case .signedOut: "\(sessions), cannot send messages"
        case .restartRequired: "\(sessions), still using the old sign-in"
        case .signedIn: "\(sessions), \(sessions == 1 ? "" : "all ")using this account"
        case .unknown: "\(sessions)"
        }
    }
}
