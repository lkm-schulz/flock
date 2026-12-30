import AgentKit
import FlockKit
@testable import HerdrViewUI
import HerdrKit
import SwiftUI
import ThemeKit

/// Screenshots of signing in, light and dark: the sign-in window of every agent over a chat with a held message, every
/// step of the window, the window after a failed session (sidebar row and line above the prompt), and the account in
/// Settings. A card stands in for the sheet, which is a window of its own and so missing from the image.
@MainActor
enum SignInShots {
    private struct Control: AccountControl {
        let agent: Provider
        let account: AgentAccount
        func accounts(watching: [AgentKind]) -> AccountOverview {
            AccountOverview(accounts: [agent.kind.rawValue: account])
        }
        func perform(_ action: AccountAction, on agent: AgentKind) -> AccountOverview { accounts(watching: []) }
        func confirm(_ prompt: ReturnedPrompt, placed: Bool) {}
    }

    static func run(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for dark in [false, true] {
            for provider in Provider.agents { window("window-\(provider.kind.rawValue)", provider, account(.signedOut), dark, directory) }
            window("waiting", .codex, account(.signedOut) { $0.activity = .signingIn }, dark, directory)
            window("restart", .codex, account(.restartRequired) { $0.runningTurns = 2 }, dark, directory)
            window("restart-unknown", .codex, account(.restartRequired), dark, directory)
            window("switch", .antigravity, account(.signedIn), dark, directory, switching: true)
            window("restarting", .codex, account(.restartRequired) { $0.activity = .restarting }, dark, directory)
            window("failed", .codex, account(.signedOut) { $0.problem = "Login was not completed" }, dark, directory, attempted: true)
            window("background", nil, account(.signedOut) { $0.failedSessions = [SampleChat.pane.rawValue] }, dark, directory)
            settings(dark, directory)
        }
    }

    private static func account(_ status: AgentAccount.Status, _ change: (inout AgentAccount) -> Void = { _ in }) -> AgentAccount {
        var account = AgentAccount(status: status, name: "name@example.com", plan: "Pro")
        account.sessions = 4
        change(&account)
        return account
    }

    private static func center(_ agent: Provider, _ account: AgentAccount) -> SignInCenter {
        SignInCenter(agents: Provider.agents.compactMap { provider in
            provider.signInPrompt.map {
                let look: (String, Color) = switch provider {
                case .codex: ("chevron.left.forwardslash.chevron.right", .indigo)
                case .claude: ("sun.max", .orange)
                default: ("sparkles", .blue)
                }
                return .init(id: provider.kind, name: provider.name, symbol: look.0, tint: look.1, prompt: $0)
            }
        }, control: Control(agent: agent, account: account), openPage: { _ in })
    }

    private static func window(_ name: String, _ provider: Provider?, _ account: AgentAccount, _ dark: Bool, _ directory: URL,
                               attempted: Bool = false, switching: Bool = false) {
        let services = SampleChat.services(request: nil, theme: dark ? .vesper : .system, idle: true)
        let signIn = center(provider ?? .claude, account)
        services.signIn = signIn
        services.drafts[SampleChat.pane].text = "Add date, size, and message count to the session browser"
        let (shell, _) = DockShots.window(splits: 1, dark: dark, sidebar: .expanded, services: services)
        if let provider {
            signIn.open(provider.kind, switching: switching)
            if attempted { signIn.signIn(method: "") }
        }
        let view = shell.overlay {
            if provider != nil {
                Color.black.opacity(0.35).overlay {
                    SignInSheet(signIn: signIn)
                        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 20))
                }
                .ignoresSafeArea()
            }
        }
        write(view, name, CGSize(width: 1000, height: 560), dark, directory)
    }

    private static func settings(_ dark: Bool, _ directory: URL) {
        let states: [(String, AgentAccount)] = [
            ("signed-in", account(.signedIn)), ("signed-out", account(.signedOut)),
            ("waiting", account(.signedOut) { $0.activity = .signingIn }), ("restart", account(.restartRequired)),
            ("provider", account(.signedIn) { ($0.provider, $0.plan) = ("Amazon Bedrock", nil) }),
            ("check-failed", account(.unknown) { $0.checkProblem = "Couldn’t check the account: codex: command timed out" }),
        ]
        for (name, account) in states {
            let services = SampleChat.services(request: nil, theme: dark ? .vesper : .system)
            services.signIn = center(.codex, account)
            services.start()
            let form = Form {
                AccountSection(agent: .codex, plan: nil, limits: [("5 hours limit", "42% used")], writable: true) {}
            }
            .formStyle(.grouped).environment(services)
            write(form, "settings-\(name)", CGSize(width: 520, height: 260), dark, directory)
        }
    }

    private static func write(_ view: some View, _ name: String, _ size: CGSize, _ dark: Bool, _ directory: URL) {
        let url = directory.appending(path: "sign-in-\(name)-\(dark ? "dark" : "light").png")
        Snapshot.write(view, size: size, dark: dark, to: url, settle: .milliseconds(1500))
        print(url.path)
    }
}
