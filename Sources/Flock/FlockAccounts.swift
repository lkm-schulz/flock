import AgentKit
import FlockKit
import HerdrViewUI

/// Account requests to the background service.
struct FlockAccounts: AccountControl {
    func accounts(watching: [AgentKind]) async throws -> AccountOverview {
        try await overview(.accounts(watching: watching.compactMap(Self.provider)))
    }

    func perform(_ action: AccountAction, on agent: AgentKind) async throws -> AccountOverview {
        guard let provider = Self.provider(agent) else { throw AgentError.unsupported("Sign-in") }
        return try await overview(.account(provider, action))
    }

    func confirm(_ message: ReturnedPrompt, placed: Bool) async throws {
        _ = try await FlockClient().perform(.promptReturned(session: message.session, clientID: message.prompt.clientID, placed: placed))
    }

    private func overview(_ command: FlockCommand) async throws -> AccountOverview {
        guard let overview = try await FlockClient().perform(command).accounts else {
            throw AgentError.invalidResponse("The background service sent no account")
        }
        return overview
    }

    private static func provider(_ kind: AgentKind) -> Provider? { Provider.agents.first { $0.kind == kind } }
}

extension SignInCenter {
    static func flock() -> SignInCenter {
        SignInCenter(agents: Provider.agents.compactMap { provider in
            provider.signInPrompt.map {
                Agent(id: provider.kind, name: provider.name, symbol: provider.symbol, tint: provider.tint, prompt: $0)
            }
        }, control: FlockAccounts())
    }
}
