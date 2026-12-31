import AgentKit
import HerdrKit
import SwiftUI

/// Presents the sign-in window as a sheet of the window that shows the content.
private struct SignInHost: ViewModifier {
    /// Weak, because the window owns this view.
    private final class WindowReference { weak var window: NSWindow? }

    @State private var id = UUID()
    @State private var reference = WindowReference()
    @Environment(AppServices.self) private var services

    func body(content: Content) -> some View {
        if let signIn = services.signIn {
            content
                .onWindow {
                    reference.window = $0
                    signIn.attach($0, as: id)
                }
                // A reopened Settings window keeps its views, so `onWindow` does not run again after `onDisappear`.
                .onAppear { if let window = reference.window { signIn.attach(window, as: id) } }
                .onDisappear { signIn.detach(id) }
                .sheet(isPresented: Binding(get: { signIn.request?.host == id }, set: { if !$0 { signIn.decline() } })) {
                    SignInSheet(signIn: signIn)
                }
        } else {
            content
        }
    }
}

extension View {
    package func signInHost() -> some View { modifier(SignInHost()) }
}

package struct SignInSheet: View {
    let signIn: SignInCenter
    /// The last agent stays visible while the sheet closes.
    @State private var agent: SignInCenter.Agent?

    package init(signIn: SignInCenter) {
        self.signIn = signIn
        _agent = State(initialValue: signIn.request.flatMap { signIn.agent($0.agent) })
    }

    package var body: some View {
        VStack(spacing: 18) {
            if let agent {
                VStack(spacing: 12) {
                    AgentTile(symbol: agent.symbol, color: agent.tint, size: 44)
                    VStack(spacing: 5) { heading(agent) }
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                VStack(spacing: 8) { buttons(agent) }
                    .controlSize(.large)
                    .buttonSizing(.flexible)
            }
        }
        .padding(24)
        .frame(width: 330)
        .onChange(of: signIn.request?.agent) { _, kind in
            if let kind { agent = signIn.agent(kind) }
        }
    }

    @ViewBuilder private func heading(_ agent: SignInCenter.Agent) -> some View {
        switch signIn.step {
        case .choice:
            title(agent.name)
            detail(agent.prompt.message)
            if signIn.request?.switching == true, let note = agent.prompt.switching { detail(note) }
        case .waiting: progress(agent.prompt.waiting)
        case .restart:
            title("Restart \(agent.name) to finish signing in")
            detail(Self.restartReason(agent.name, turns: signIn.account(agent.id).runningTurns))
        case .restarting: progress("Restarting \(agent.name)…")
        }
        if let problem = signIn.problem {
            Text(problem).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
        }
    }

    static func restartReason(_ name: String, turns: Int?) -> String {
        let reason = "You signed in outside Flock, but \(name) still uses the old sign-in."
        guard let turns else { return reason + " Restarting interrupts all running \(name) turns." }
        guard turns > 0 else { return reason }
        return reason + " Restarting interrupts \(turns) running \(turns == 1 ? "turn" : "turns")."
    }

    private func title(_ text: String) -> some View {
        Text(text).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
    }

    private func detail(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary)
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            title(text)
        }
    }

    @ViewBuilder private func buttons(_ agent: SignInCenter.Agent) -> some View {
        switch signIn.step {
        case .choice:
            ForEach(agent.prompt.methods) { method in
                if method.id == agent.prompt.methods.first?.id {
                    Button(method.title) { signIn.signIn(method: method.id) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button(method.title) { signIn.signIn(method: method.id) }
                }
            }
            notNow
        case .waiting:
            Button("Cancel") { signIn.cancel() }.keyboardShortcut(.cancelAction)
        case .restart:
            // No default button: the window can open right after Return sent a message, and a second Return must not
            // interrupt running turns.
            Button("Restart \(agent.name)") { signIn.restart() }.buttonStyle(.borderedProminent)
            notNow
        case .restarting:
            Button("Close") { signIn.decline() }.keyboardShortcut(.cancelAction)
        }
    }

    private var notNow: some View {
        Button("Not Now") { signIn.decline() }.keyboardShortcut(.cancelAction)
    }
}

/// White symbol on a colored tile, as in the sidebar of System Settings.
package struct AgentTile: View {
    let symbol: String
    let color: Color
    let size: CGFloat

    package init(symbol: String, color: Color, size: CGFloat = 22) {
        self.symbol = symbol
        self.color = color
        self.size = size
    }

    package var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.55, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// Quiet line above the prompt of a chat whose last turn failed for lack of a sign-in.
struct SignInLine: View {
    let signIn: SignInCenter
    let agent: SignInCenter.Agent
    let pane: PaneID
    let open: () -> Void
    @Environment(\.chatTheme) private var theme

    var body: some View {
        let account = signIn.account(agent.id)
        if signIn.failedPanes.contains(pane) {
            HStack(spacing: 5) {
                Text(account.status == .restartRequired
                    ? "\(agent.name) still uses the old sign-in." : "\(agent.name) is signed out.")
                    .foregroundStyle(.orange)
                Button(account.status == .restartRequired ? "Restart \(agent.name)…" : "Sign In…", action: open)
                    .buttonStyle(.link)
                Spacer(minLength: 0)
            }
            .font(theme.caption)
            .padding(.horizontal, 14)
        }
    }
}
