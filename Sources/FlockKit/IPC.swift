import AgentKit
import Foundation
import ShellKit

package enum FlockIPC {
    package static let installation = FlockInstallation.current
    package static let service = installation.serviceName(in: ProcessInfo.processInfo.environment)
    package static let version = 39

    package static var containingApp: URL? {
        let bundle = Bundle.main.bundleURL
        guard bundle.lastPathComponent == "FlockService.app" else { return nil }
        return bundle.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }
}

@objc(FlockServiceProtocol)
package protocol FlockServiceProtocol {
    func ping(reply: @escaping @Sendable (Int) -> Void)
    func perform(_ command: Data, version: Int, reply: @escaping @Sendable (Int, Data?, String?) -> Void)
    func snapshot(version: Int, reply: @escaping @Sendable (Int, Data?, String?) -> Void)
}

package final class FlockService: NSObject, NSXPCListenerDelegate, FlockServiceProtocol {
    private let engine: SessionEngine

    package init(engine: SessionEngine) {
        self.engine = engine
    }

    package func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == geteuid() else { return false }
        connection.exportedInterface = NSXPCInterface(with: FlockServiceProtocol.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    package func ping(reply: @escaping @Sendable (Int) -> Void) {
        reply(FlockIPC.version)
    }

    package func snapshot(version: Int, reply: @escaping @Sendable (Int, Data?, String?) -> Void) {
        dispatch(nil, version: version, reply: reply)
    }

    package func perform(_ command: Data, version: Int, reply: @escaping @Sendable (Int, Data?, String?) -> Void) {
        dispatch(command, version: version, reply: reply)
    }

    private func dispatch(_ data: Data?, version: Int, reply: @escaping @Sendable (Int, Data?, String?) -> Void) {
        guard version == FlockIPC.version else {
            reply(FlockIPC.version, nil, "Flock background service: unsupported protocol version")
            return
        }
        Task { [engine] in
            do {
                let response: Data
                if let data {
                    let command = try JSONDecoder().decode(FlockCommand.self, from: data)
                    response = try await JSONEncoder().encode(engine.perform(command))
                } else {
                    response = try await JSONEncoder().encode(engine.snapshot())
                }
                reply(version, response, nil)
            } catch {
                reply(version, nil, error.localizedDescription)
            }
        }
    }
}

private struct ServiceError: LocalizedError {
    let errorDescription: String?

    init(_ message: String) {
        errorDescription = message
    }
}

public struct FlockClient: Sendable {
    private let makeConnection: @Sendable () -> NSXPCConnection

    public init() {
        makeConnection = { NSXPCConnection(machServiceName: FlockIPC.service) }
    }

    init(endpoint: NSXPCListenerEndpoint) {
        makeConnection = { NSXPCConnection(listenerEndpoint: endpoint) }
    }

    public func snapshot() async throws -> Catalog {
        try JSONDecoder().decode(Catalog.self, from: await request(.snapshot))
    }

    public func perform(_ command: FlockCommand) async throws -> FlockUpdate {
        let timeout: Int = switch command {
        case .fork, .generateTitle, .reload, .handoff, .action(_, .rewindWithFiles): 90
        case .activity(_, _, true, _): 45
        case .account, .endPause: 30
        default: 15
        }
        let payload = try JSONEncoder().encode(command)
        do {
            let update = try JSONDecoder().decode(FlockUpdate.self, from: await request(.command(payload), timeout: .seconds(timeout)))
            // An error loses its type on the way from the service.
            if let required = update.signInRequired { throw required }
            return update
        } catch let error as ServiceError {
            // An already running service can still send the raw Claude Code rejection.
            switch command {
            case .action(_, .rewind), .interruptAndWithdraw:
                if let message = ClaudeRuntime.rewindMessage(error.errorDescription) { throw ServiceError(message) }
            default: break
            }
            throw error
        }
    }

    package func searchMessages(_ query: String, workspace: String?, limit: Int) async throws -> [MessageHit] {
        try await perform(.searchMessages(query, workspace: workspace, limit: limit)).hits ?? []
    }

    package func archivedMessages(_ sessionID: String) async throws -> [ConversationItem] {
        try await perform(.archivedMessages(sessionID)).items ?? []
    }

    package func sessionFacts(_ sessionID: String? = nil) async throws -> SessionFactsReport {
        try await perform(.sessionFacts(sessionID)).facts ?? SessionFactsReport()
    }

    package func lastExchange(_ sessionID: String) async throws -> SessionPreview? {
        try await perform(.lastExchange(sessionID)).lastExchange
    }

    package func ping() async throws {
        _ = try await request(.ping, timeout: .seconds(5))
    }

    enum Request {
        case ping
        case snapshot
        case command(Data)
    }

    func request(_ request: Request, timeout: Duration = .seconds(15)) async throws -> Data {
        let connection = makeConnection()
        connection.remoteObjectInterface = NSXPCInterface(with: FlockServiceProtocol.self)
        connection.resume()
        defer { connection.invalidate() }

        let (stream, response) = AsyncThrowingStream<Data, Error>.makeStream()
        let deadline = Task {
            try await Task.sleep(for: timeout)
            response.finish(throwing: ServiceError("Flock background service: request timed out"))
        }
        defer { deadline.cancel() }

        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            response.finish(throwing: error)
        }
        guard let manager = proxy as? FlockServiceProtocol else {
            throw ServiceError("Flock background service: invalid interface")
        }
        let receive: @Sendable (Int, Data?, String?) -> Void = { version, data, error in
            guard version == FlockIPC.version else {
                response.finish(throwing: ServiceError("Flock background service: incompatible version. Update the background service."))
                return
            }
            if let data {
                response.yield(data)
                response.finish()
            } else {
                response.finish(throwing: ServiceError(error ?? "Flock background service: missing snapshot"))
            }
        }
        switch request {
        case .ping:
            manager.ping { receive($0, Data(), nil) }
        case .command(let payload):
            manager.perform(payload, version: FlockIPC.version, reply: receive)
        case .snapshot:
            manager.snapshot(version: FlockIPC.version, reply: receive)
        }
        for try await data in stream { return data }
        throw CancellationError()
    }
}

extension FlockClient {
    package func updateStatus() async throws -> ServiceUpdateStatus {
        try await serviceUpdate(.updateStatus)
    }

    package func reserveUpdate(force: Bool) async throws -> ServiceUpdateStatus {
        try await serviceUpdate(.reserveUpdate(force: force))
    }

    package func cancelUpdate(_ token: UUID) async throws {
        _ = try await perform(.cancelUpdate(token))
    }

    private func serviceUpdate(_ command: FlockCommand) async throws -> ServiceUpdateStatus {
        guard let status = try await perform(command).serviceUpdate else {
            throw ServiceError("Flock background service: missing update status")
        }
        return status
    }
}
