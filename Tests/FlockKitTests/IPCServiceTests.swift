@testable import FlockKit
import Foundation
import Testing

struct IPCServiceTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    private func makeService() -> FlockService {
        let file = RecoveryFile<Catalog>(url: directory.appending(path: "state.json"))
        return FlockService(engine: SessionEngine(file: file) { _ in
            throw RuntimeError("Unexpected agent launch")
        })
    }

    @Test func commandsAndSnapshotsShareStateAcrossConnections() async throws {
        let service = makeService()
        let listener = NSXPCListener.anonymous()
        listener.delegate = service
        listener.resume()
        defer {
            listener.invalidate()
            withExtendedLifetime(service) {}
            try? FileManager.default.removeItem(at: directory)
        }
        let client = FlockClient(endpoint: listener.endpoint)
        try await client.ping()
        let update = try await client.perform(.workspace(name: "Project", directory: directory.deletingLastPathComponent().path))
        let id = try #require(update.selected)
        let snapshot = try await client.snapshot()
        #expect(snapshot.openWorkspaces.map(\.id) == [id])
        #expect(snapshot.openWorkspaces.first?.name == "Project")

        do {
            _ = try await client.perform(.setClosed(workspace: "missing", closed: true))
            Issue.record("Missing workspace accepted")
        } catch {
            #expect(error.localizedDescription.contains("Workspace not found"))
        }
        await #expect(throws: (any Error).self) {
            try await client.request(.command(Data("invalid".utf8)))
        }
        #expect(try await client.snapshot().openWorkspaces.map(\.id) == [id])
    }

    @Test func updateLeaseExcludesOtherClientsAndOnlyOwnerCanCancel() async throws {
        let service = makeService()
        let listener = NSXPCListener.anonymous()
        listener.delegate = service
        listener.resume()
        defer {
            listener.invalidate()
            withExtendedLifetime(service) {}
            try? FileManager.default.removeItem(at: directory)
        }
        let client = FlockClient(endpoint: listener.endpoint)
        let other = FlockClient(endpoint: listener.endpoint)
        let status = try await client.updateStatus()
        #expect(status.blockers.isEmpty)
        #expect(status.reservation == nil)
        let reservation = try await client.reserveUpdate(force: false)
        let token = try #require(reservation.reservation)
        #expect(reservation.build == status.build)
        try await other.cancelUpdate(UUID())
        let second = try await other.reserveUpdate(force: true)
        #expect(second.reservation == nil)
        #expect(!second.blockers.isEmpty)
        let command = FlockCommand.workspace(name: "Project", directory: directory.deletingLastPathComponent().path)
        await #expect(throws: (any Error).self) { try await other.perform(command) }
        #expect(try await other.snapshot().openWorkspaces.isEmpty)
        try await client.cancelUpdate(token)
        #expect(try await other.perform(command).selected != nil)
    }

    @Test func timedOutRequestCannotCompleteNextRequest() async throws {
        let service = makeService()
        let listener = NSXPCListener.anonymous()
        listener.delegate = service
        defer {
            listener.invalidate()
            withExtendedLifetime(service) {}
        }
        let client = FlockClient(endpoint: listener.endpoint)
        // Delay acceptance until the first request has expired.
        do {
            _ = try await client.request(.ping, timeout: .milliseconds(20))
            Issue.record("Suspended listener answered a ping")
        } catch {
            #expect(error.localizedDescription.contains("timed out"))
        }
        listener.resume()
        #expect(try await client.snapshot().workspaces.isEmpty)
    }

    @Test func incompatibleVersionRejectsMutationBeforeExecution() async throws {
        let service = makeService()
        defer { try? FileManager.default.removeItem(at: directory) }
        let command = try JSONEncoder().encode(FlockCommand.workspace(name: "Project", directory: "/tmp"))
        let (version, data, error) = await withCheckedContinuation { continuation in
            service.perform(command, version: FlockIPC.version + 1) { version, data, error in
                continuation.resume(returning: (version, data, error))
            }
        }
        #expect(version == FlockIPC.version)
        #expect(data == nil)
        #expect(error?.contains("unsupported protocol version") == true)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }
}
